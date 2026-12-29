/*
 * qtb-session -- starts the browser and reports when it is ready to be
 * paused (DESIGN.md section 4). Runs as the browser user.
 *
 *   1. wait until the GUI agent is ready for X clients
 *      (/run/qtb/gui-started), connect to the X server
 *                                                 -> "session x-ready"
 *   2. start the browser in its own process group -> "session browser-exec"
 *   3. wait for a mapped top-level window larger than 200x100
 *                                                 -> "session window-mapped"
 *   4. wait until the browser's process group is quiet for 1 s (or 20 s
 *      have passed)
 *                                                 -> /run/qtb/session/ready,
 *                                                    "session ready"
 *   5. wait for the browser; exit with its status
 *
 * If the browser ends before step 4 is complete, /run/qtb/session/failed is
 * created first. Milestone lines go to stderr, which qtb-init connects to
 * the console; the browser itself never gets a console descriptor, and as
 * this process is not dumpable it cannot take that one either.
 *
 * A restart from inside the browser is a new process, which takes the old
 * one's place here: see consider_process().
 */
#include "common.h"
#include "x11.h"

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/inotify.h>
#include <sys/prctl.h>
#include <sys/signalfd.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

/* "Forked but didn't exec", in the flags of /proc/PID/stat; defined in the
 * kernel's own <linux/sched.h> only. */
#define PF_FORKNOEXEC 0x00000040

#define BROWSER_CMD_FILE  "/etc/qtb/browser.cmd"
#define BROWSER_ENV_FILE  "/etc/qtb/browser.env"
#define DEFAULT_CWD       "/opt/tor-browser/Browser"
#define DEFAULT_ARGV0     "./firefox.real"
#define HOOK_X_READY      "/usr/lib/qtb/on-x-ready"

#define CONFIG_MAX        65536   /* size limit of browser.cmd / browser.env */
#define ARGS_MAX          256
#define ENV_MAX           128

#define GUI_WAIT_MS       120000  /* give up if the GUI agent never gets ready */
#define GUI_POLL_MS       20      /* re-check interval without inotify */
#define X_WAIT_MS         10000   /* give up if the X server then does not answer */
#define WINDOW_MIN_WIDTH  200
#define WINDOW_MIN_HEIGHT 100
/*
 * The browser counts as quiet after QUIET_INTERVALS in a row in each of which
 * its process group used less than QUIET_PERCENT of one CPU. The last work of
 * its start, content processes started in advance, hangs on a 1 s timer: it
 * comes after a silence that was 0.20 to 0.44 s long where it was measured
 * (test/native/README.md) and that a faster CPU stretches towards 1 s. Four
 * intervals outlast that, two do not. A start that never gets quiet is called
 * ready QUIET_CAP_MS after the window was mapped.
 */
#define QUIET_INTERVAL_MS 250
#define QUIET_PERCENT     5
#define QUIET_INTERVALS   4
#define QUIET_CAP_MS      20000

/* How long to look for a successor of the browser while it is undecided
 * whether there is one, and how often (see adopt_successor()). */
#define SUCCESSOR_WAIT_MS 1000
#define SUCCESSOR_POLL_MS 2

/* The browser's environment (DESIGN.md section 5), before browser.env. */
static const char *const base_env[] = {
    "PATH=/usr/bin:/bin",
    "HOME=/home/user",
    "USER=user",
    "LOGNAME=user",
    "DISPLAY=:0",
    "TOR_PROVIDER=none",
    "TOR_SOCKS_IPC_PATH=" QTB_SOCKS_SOCKET,
    "DBUS_SESSION_BUS_ADDRESS=disabled:",
};
/* What the hook gets: the generic part of the above. */
#define HOOK_ENV_COUNT 5

static int signal_fd = -1;
static struct stat browser_file;   /* the file the browser is executed from */
static pid_t browser_group = -1;   /* its process group: the first browser's pid */
static pid_t browser_pid = -1;     /* the first browser, later its successors */
static bool browser_exited;
static int browser_status;
static unsigned browser_restarts;

/* ---- configuration ------------------------------------------------------- */

struct launch {
    const char *cwd;
    char *argv[ARGS_MAX + 1];
    char *envp[sizeof(base_env) / sizeof(base_env[0]) + ENV_MAX + 1];
};

/* Split text into lines in place, dropping empty ones. Returns the count,
 * or -1 if there are more than max lines. */
static int split_lines(char *text, char **lines, int max)
{
    int count = 0;
    char *line = text;

    while (line && *line) {
        char *nl = strchr(line, '\n');

        if (nl)
            *nl = '\0';
        if (*line) {
            if (count == max)
                return -1;
            lines[count++] = line;
        }
        line = nl ? nl + 1 : NULL;
    }
    return count;
}

static size_t env_name_len(const char *entry)
{
    const char *eq = strchr(entry, '=');

    return eq ? (size_t)(eq - entry) : 0;
}

/* Add or replace: a line of browser.env overrides a base variable of the
 * same name instead of leaving two entries with undefined precedence. */
static int env_set(char **envp, size_t max, char *entry)
{
    size_t name = env_name_len(entry), i;

    for (i = 0; envp[i]; i++) {
        if (env_name_len(envp[i]) == name && strncmp(envp[i], entry, name) == 0) {
            envp[i] = entry;
            return 0;
        }
    }
    if (i == max)
        return -1;
    envp[i] = entry;
    envp[i + 1] = NULL;
    return 0;
}

/* Returns 0, or -1 after logging why the configuration is unusable. */
static int load_launch(struct launch *l)
{
    static char cmd_text[CONFIG_MAX], env_text[CONFIG_MAX];
    static char default_argv0[] = DEFAULT_ARGV0;
    char *lines[ARGS_MAX + 1];
    size_t env_max = sizeof(l->envp) / sizeof(l->envp[0]) - 1, i;
    int n;

    l->envp[0] = NULL;
    for (i = 0; i < sizeof(base_env) / sizeof(base_env[0]); i++) {
        /* envp is "char *[]" for execve(); the strings are not modified. */
        l->envp[i] = (char *)(uintptr_t)base_env[i];
        l->envp[i + 1] = NULL;
    }

    if (read_small_file(BROWSER_CMD_FILE, cmd_text, sizeof(cmd_text)) < 0) {
        if (errno != ENOENT) {
            log_event("error", "what=browser-cmd-unreadable errno=%d", errno);
            return -1;
        }
        l->cwd = DEFAULT_CWD;
        l->argv[0] = default_argv0;
        l->argv[1] = NULL;
    } else {
        /* line 1: working directory; every further line: one argument */
        n = split_lines(cmd_text, lines, ARGS_MAX + 1);
        if (n < 2) {
            log_event("error", "what=browser-cmd-invalid lines=%d", n);
            return -1;
        }
        l->cwd = lines[0];
        memcpy(l->argv, lines + 1, (size_t)(n - 1) * sizeof(char *));
        l->argv[n - 1] = NULL;
    }

    if (read_small_file(BROWSER_ENV_FILE, env_text, sizeof(env_text)) < 0) {
        if (errno != ENOENT) {
            log_event("error", "what=browser-env-unreadable errno=%d", errno);
            return -1;
        }
        return 0;
    }
    n = split_lines(env_text, lines, ENV_MAX);
    if (n < 0) {
        log_event("error", "what=browser-env-too-long");
        return -1;
    }
    for (i = 0; i < (size_t)n; i++) {
        if (lines[i][0] == '#')
            continue;
        if (env_name_len(lines[i]) == 0 || env_set(l->envp, env_max, lines[i]) < 0) {
            log_event("error", "what=browser-env-invalid line=%zu", i + 1);
            return -1;
        }
    }
    return 0;
}

/* ---- the browser's process group ------------------------------------------- */

struct process {
    pid_t pid, ppid, pgrp;
    char state;
    unsigned flags;                 /* PF_... */
    unsigned long long cpu_ticks;   /* utime+stime+cutime+cstime */
};

/* Fill *p from /proc/PID/stat; false if the process is gone or the line is
 * not what proc(5) describes. */
static bool read_process(const char *pid, struct process *p)
{
    char path[32], stat[1024], *rest;
    unsigned long long utime, stime;
    long long cutime, cstime;
    int n = snprintf(path, sizeof(path), "/proc/%s/stat", pid), ppid, pgrp;

    if (n < 0 || (size_t)n >= sizeof(path) || read_small_file(path, stat, sizeof(stat)) < 0)
        return false;
    /* "pid (comm) state ppid pgrp ..."; comm may contain anything, so start
     * after the last ')'. */
    rest = strrchr(stat, ')');
    if (!rest || sscanf(rest + 1, " %c %d %d %*d %*d %*d %u %*u %*u %*u %*u %llu %llu %lld %lld",
                        &p->state, &ppid, &pgrp, &p->flags, &utime, &stime, &cutime, &cstime) != 8)
        return false;
    p->pid = atoi(pid);
    p->ppid = ppid;
    p->pgrp = pgrp;
    /* The "children" fields keep the sum over a group from dropping when a
     * helper process ends and is reaped inside the group. */
    p->cpu_ticks = utime + stime + (cutime > 0 ? (unsigned long long)cutime : 0) +
                   (cstime > 0 ? (unsigned long long)cstime : 0);
    return true;
}

/* Call visit() for each process of the browser's group until it returns
 * false. Processes come and go meanwhile. Returns 0, or -1 if /proc cannot be
 * read. */
static int each_in_group(bool (*visit)(const struct process *p, void *arg), void *arg)
{
    DIR *proc = opendir("/proc");
    struct dirent *de;
    struct process p;

    if (!proc)
        return -1;
    while ((de = readdir(proc)) != NULL) {
        if (de->d_name[0] < '0' || de->d_name[0] > '9' || !read_process(de->d_name, &p) ||
            p.pgrp != browser_group)
            continue;
        if (!visit(&p, arg))
            break;
    }
    return closedir(proc);
}

static bool add_ticks(const struct process *p, void *arg)
{
    *(unsigned long long *)arg += p->cpu_ticks;
    return true;
}

/* CPU time of the whole group so far, in clock ticks. */
static int group_cpu_ticks(unsigned long long *ticks)
{
    unsigned long long sum = 0;

    if (each_in_group(add_ticks, &sum) < 0)
        return -1;
    *ticks = sum;
    return 0;
}

/* ---- children ------------------------------------------------------------------ */

/* Collect every child that has ended, the browser's orphans included. */
static void reap(void)
{
    int status;
    pid_t pid;

    while ((pid = waitpid(-1, &status, WNOHANG)) > 0) {
        if (pid == browser_pid) {
            browser_pid = -1;       /* the number is free for others now */
            browser_exited = true;
            browser_status = status;
        }
    }
}

/*
 * A change of the security level or the language, and "Restart" in
 * about:support, end in LaunchChild() of toolkit/xre/nsAppRunner.cpp: the
 * browser forks, the copy executes the same file without arguments (the
 * profile is in its environment), and the old process ends with status 0 at
 * once. Nothing else announces it. As this process is a child subreaper the
 * new browser is its child from the moment the old one can be waited for:
 * exit() hands the children over and then lets the parent know, in one
 * critical section of the kernel. A look at the group after a status of 0
 * therefore tells a restart from the end of the session.
 *
 * What else can be there then is not adopted, only reaped when it ends:
 *  - content processes and the server they are forked from run the same file
 *    with -contentproc (in a forked one the arguments are a single string,
 *    see SetProcessTitle()), background tasks with --backgroundtask;
 *  - glxtest and other helpers are other files.
 * In two cases only another look tells, and the end of a session waits for
 * it:
 *  - a copy that has not executed anything yet is the new browser on its way,
 *    or one that makes room for a sandboxed process;
 *  - a process that has just ended may have been a new browser, which has
 *    restarted in its turn since the directory was read.
 *
 * All this gives the browser nothing it did not have: it can stay alive as
 * long as it likes, and a process adopted here is waited for, no more.
 */
struct search {
    pid_t found;
    bool undecided;
};

static bool consider_process(const struct process *p, void *arg)
{
    static const char content[] = "-contentproc", task[] = "-backgroundtask";
    struct search *search = arg;
    char path[32], args[4096];
    struct stat exe;
    ssize_t len;
    int fd;

    if (p->ppid != getpid())
        return true;
    (void)snprintf(path, sizeof(path), "/proc/%d/exe", (int)p->pid);
    if (stat(path, &exe) < 0) {
        /* ENOENT: it has ended, or is about to. */
        search->undecided |= errno == ENOENT;
        return true;
    }
    if (exe.st_dev != browser_file.st_dev || exe.st_ino != browser_file.st_ino)
        return true;
    (void)snprintf(path, sizeof(path), "/proc/%d/cmdline", (int)p->pid);
    fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0)
        return true;
    /* The words looked for are among the first arguments. */
    len = read(fd, args, sizeof(args));
    if (close(fd) < 0 || len < 0 || memmem(args, (size_t)len, content, sizeof(content) - 1) ||
        memmem(args, (size_t)len, task, sizeof(task) - 1))
        return true;
    /* No arguments at all: execve() is not finished, or exit() has begun. */
    if (len == 0 || (p->flags & PF_FORKNOEXEC)) {
        search->undecided = true;
        return true;
    }
    search->found = p->pid;
    return false;
}

/* The browser has ended with status 0: go on with its successor, if there is
 * one. */
static void adopt_successor(void)
{
    const struct timespec pause = { .tv_nsec = SUCCESSOR_POLL_MS * NSEC_PER_MSEC };
    uint64_t start = mono_ns(), waited;

    for (;;) {
        struct search search = { 0 };

        if (each_in_group(consider_process, &search) < 0) {
            log_event("warn", "what=proc-unreadable errno=%d", errno);
            return;
        }
        if (search.found) {
            browser_pid = search.found;
            browser_exited = false;
            browser_restarts++;
            log_event("browser-restarted", "pid=%d", (int)browser_pid);
            return;
        }
        waited = mono_ns() - start;
        if (!search.undecided || waited >= SUCCESSOR_WAIT_MS * NSEC_PER_MSEC)
            break;
        (void)nanosleep(&pause, NULL);      /* cut short: looks earlier */
        reap();
    }
    log_debug("no-successor", "us=%llu", (unsigned long long)(waited / 1000));
}

/* Sleep until fd is readable, a child has ended, or the timeout passes
 * (timeout_ms < 0: no timeout). Returns true if fd is readable or closed. */
static bool wait_for_input(int fd, int timeout_ms)
{
    struct pollfd p[2] = {
        { .fd = signal_fd, .events = POLLIN },
        { .fd = fd, .events = POLLIN },
    };
    struct signalfd_siginfo info;

    if (poll(p, 2, timeout_ms) < 0)
        return false;
    if (p[0].revents) {
        /* Non-blocking descriptor: empty the queue, then collect every
         * child that has ended (one SIGCHLD can stand for several). */
        while (read(signal_fd, &info, sizeof(info)) > 0)
            continue;
        reap();
        if (browser_exited && WIFEXITED(browser_status) && WEXITSTATUS(browser_status) == 0)
            adopt_successor();
    }
    return fd >= 0 && p[1].revents != 0;
}

/* Child side: stdin from /dev/null; stdout and stderr to /dev/null too,
 * unless debugging (then stderr, the console, for both). */
static void child_stdio(void)
{
    int nullfd = open("/dev/null", O_RDWR);

    if (nullfd < 0 || dup2(nullfd, STDIN_FILENO) < 0)
        _exit(126);
    if (log_debug_enabled()) {
        if (dup2(STDERR_FILENO, STDOUT_FILENO) < 0)
            _exit(126);
    } else if (dup2(nullfd, STDOUT_FILENO) < 0 || dup2(nullfd, STDERR_FILENO) < 0) {
        _exit(126);
    }
    if (nullfd > STDERR_FILENO)
        (void)close(nullfd);
}

static void child_signals(void)
{
    sigset_t none;

    if (sigemptyset(&none) < 0 || sigprocmask(SIG_SETMASK, &none, NULL) < 0)
        _exit(126);
}

static void run_hook(void)
{
    static char hook[] = HOOK_X_READY;
    char *argv[] = { hook, NULL };
    char *envp[HOOK_ENV_COUNT + 1];
    pid_t pid;
    int i;

    if (access(hook, X_OK) < 0)
        return;
    for (i = 0; i < HOOK_ENV_COUNT; i++)
        envp[i] = (char *)(uintptr_t)base_env[i];
    envp[HOOK_ENV_COUNT] = NULL;
    pid = fork();
    if (pid < 0) {
        log_event("warn", "what=hook-fork-failed errno=%d", errno);
        return;
    }
    if (pid == 0) {
        child_signals();
        child_stdio();
        execve(hook, argv, envp);
        _exit(127);
    }
    log_debug("hook-started", "pid=%d", (int)pid);
}

static int start_browser(const struct launch *l)
{
    int dir = open(l->cwd, O_PATH | O_DIRECTORY | O_CLOEXEC);
    pid_t pid;

    /* What a successor is recognised by. If this fails execve() will, too. */
    if (dir >= 0) {
        if (fstatat(dir, l->argv[0], &browser_file, 0) < 0)
            log_event("warn", "what=browser-file errno=%d", errno);
        (void)close(dir);
    }
    pid = fork();
    if (pid < 0)
        return -1;
    if (pid == 0) {
        /* Own process group: it is what the quiescence check measures and
         * where successors are looked for. */
        if (setpgid(0, 0) < 0 || chdir(l->cwd) < 0)
            _exit(126);
        child_signals();
        child_stdio();
        execve(l->argv[0], l->argv, l->envp);
        _exit(127);
    }
    /* Also from this side, so that the group exists before we look at it.
     * EACCES: the child has already called execve(), i.e. is past its own
     * setpgid(). */
    if (setpgid(pid, pid) < 0 && errno != EACCES)
        log_event("warn", "what=setpgid-failed errno=%d", errno);
    browser_pid = browser_group = pid;
    return 0;
}

/* ---- window detection ------------------------------------------------------ */

#define TRACKED_MAX 32

/* A mapped window that is a child of the root window and not of the kind
 * that menus and tooltips are. */
struct top_level {
    uint32_t id;                     /* 0: unused entry */
    int asked;                       /* sequence number of the GetGeometry request
                                      * in flight, 0: width and height are known */
    unsigned width, height;
};

struct tracker {
    struct x11 x;
    int sync_sequence;               /* the round trip made after selecting events */
    bool synced;
    struct top_level top[TRACKED_MAX];
};

/* The entry of a window; id 0 finds an unused one. */
static struct top_level *find_top(struct tracker *t, uint32_t id)
{
    size_t i;

    for (i = 0; i < TRACKED_MAX; i++)
        if (t->top[i].id == id)
            return &t->top[i];
    return NULL;
}

/* The browser's window: `current` for as long as it is mapped, else any that
 * is large enough. NULL if there is none. */
static const struct top_level *main_window(struct tracker *t, uint32_t current)
{
    size_t i;

    if (current && find_top(t, current))
        return find_top(t, current);
    for (i = 0; i < TRACKED_MAX; i++)
        if (t->top[i].id && !t->top[i].asked && t->top[i].width > WINDOW_MIN_WIDTH &&
            t->top[i].height > WINDOW_MIN_HEIGHT)
            return &t->top[i];
    return NULL;
}

static void handle_unit(struct tracker *t, const unsigned char *u)
{
    int code = u[0] & 0x7f, sequence = x11_u16(u + 2);
    uint32_t window = x11_u32(u + 8);
    struct top_level *top;
    size_t i;

    switch (code) {
    case X11_REPLY:
    case X11_ERROR:
        if (sequence == t->sync_sequence) {
            t->synced = true;
            break;
        }
        for (i = 0; i < TRACKED_MAX; i++) {
            top = &t->top[i];
            if (!top->id || top->asked != sequence)
                continue;
            top->asked = 0;
            if (code == X11_REPLY) {
                top->width = x11_u16(u + 16);
                top->height = x11_u16(u + 18);
            } else {
                top->id = 0;        /* the window is already gone again */
            }
        }
        break;
    case X11_MAP_NOTIFY:
        /* u[12]: override-redirect (menus, tooltips): not a main window. If
         * the table is full the window is ignored, which only matters for a
         * browser with that many windows open before it is ready. */
        top = u[12] || find_top(t, window) ? NULL : find_top(t, 0);
        if (!top)
            break;
        top->asked = x11_get_geometry(&t->x, window);
        if (top->asked > 0)
            top->id = window;
        break;
    case X11_CONFIGURE_NOTIFY:
        top = find_top(t, window);
        /* With a request in flight its answer is newer than this. */
        if (top && !top->asked) {
            top->width = x11_u16(u + 20);
            top->height = x11_u16(u + 22);
        }
        break;
    case X11_UNMAP_NOTIFY:
    case X11_DESTROY_NOTIFY:
        top = find_top(t, window);
        if (top)
            top->id = 0;
        break;
    default:
        break;
    }
}

/*
 * Wait until qtb-init reports that the GUI agent listens for the windows of
 * X clients. The agent learns of a window from the events of the root
 * window, which it selects just before it writes "started" to its status
 * file; it never lists the windows that exist already. A browser started
 * against a bare X server could therefore map its window unseen, and the
 * GUI daemon would never be told about it. That the X socket exists says
 * nothing about the agent: the server creates it long before.
 */
static int wait_for_gui_agent(void)
{
    uint64_t start = mono_ns(), waited_ms;
    int ifd = inotify_init1(IN_CLOEXEC | IN_NONBLOCK);
    /* The watch is set before the first look, so a marker created in
     * between still produces an event. */
    bool watching = ifd >= 0 && inotify_add_watch(ifd, QTB_RUN_DIR, IN_CREATE) >= 0;
    int ret = -1;

    for (;;) {
        struct pollfd p = { .fd = watching ? ifd : -1, .events = POLLIN };
        char events[1024];
        int wait_ms;

        waited_ms = (mono_ns() - start) / NSEC_PER_MSEC;
        if (path_exists(QTB_GUI_STARTED_FILE)) {
            log_debug("gui-agent-ready", "waited_ms=%llu", (unsigned long long)waited_ms);
            ret = 0;
            break;
        }
        if (waited_ms >= GUI_WAIT_MS) {
            log_event("error", "what=gui-agent-timeout ms=%d", GUI_WAIT_MS);
            break;
        }
        wait_ms = watching ? (int)(GUI_WAIT_MS - waited_ms) + 1 : GUI_POLL_MS;
        if (poll(&p, 1, wait_ms) > 0) {
            /* Only the wake-up matters; the marker is checked by name. */
            while (read(ifd, events, sizeof(events)) > 0)
                continue;
        }
    }
    if (ifd >= 0)
        (void)close(ifd);
    return ret;
}

/* Connect. The agent holds a connection to the server by now, so the first
 * attempt should succeed; a full listen queue is worth a few more. */
static int connect_x(struct x11 *x)
{
    uint64_t start = mono_ns();

    for (;;) {
        uint64_t waited_ms = (mono_ns() - start) / NSEC_PER_MSEC;
        struct timespec pause = { .tv_nsec = 2000000 };
        int r = x11_connect(x, X_SOCKET);

        if (r == 0)
            return 0;
        if (r == -2) {
            log_event("error", "what=x-setup-refused");
            return -1;
        }
        if (waited_ms >= X_WAIT_MS) {
            log_event("error", "what=x-server-timeout ms=%d errno=%d", X_WAIT_MS, errno);
            return -1;
        }
        /* An early wake-up only means one more attempt. */
        (void)nanosleep(&pause, NULL);
    }
}

/* ---- readiness ----------------------------------------------------------------- */

static void create_marker(const char *path)
{
    int fd = open(path, O_WRONLY | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0644);

    if (fd < 0 || close(fd) < 0)
        log_event("error", "what=marker-failed path=%s errno=%d", path, errno);
}

static int exit_code(int status)
{
    return WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
}

static _Noreturn void finish(bool ready)
{
    if (!ready)
        create_marker(QTB_FAILED_FILE);
    if (WIFEXITED(browser_status))
        log_event("browser-exit", "status=%d ready=%d", WEXITSTATUS(browser_status), ready);
    else
        log_event("browser-exit", "signal=%d ready=%d", WTERMSIG(browser_status), ready);
    exit(exit_code(browser_status));
}

static _Noreturn void fail(void)
{
    create_marker(QTB_FAILED_FILE);
    exit(1);
}

/* The quiet intervals since the browser's window was mapped. */
struct quiet {
    unsigned long long cpu_ticks;    /* of the group at the last look, which was */
    uint64_t looked_at;              /* at this time */
    int intervals;                   /* quiet ones in a row up to then */
};

static void quiet_begin(struct quiet *q)
{
    q->intervals = 0;
    q->looked_at = mono_ns();
    q->cpu_ticks = 0;
    if (group_cpu_ticks(&q->cpu_ticks) < 0)
        log_event("warn", "what=proc-unreadable errno=%d", errno);
}

/* An interval has passed: was it quiet? */
static void quiet_look(struct quiet *q, long ticks_per_sec)
{
    uint64_t now = mono_ns(), elapsed = now - q->looked_at;
    unsigned long long cpu_now = q->cpu_ticks;
    /* If /proc cannot be read, or the sum went backwards (a member of the
     * group was reaped by this process), call the interval busy. */
    bool busy = group_cpu_ticks(&cpu_now) < 0 || cpu_now < q->cpu_ticks ||
                (cpu_now - q->cpu_ticks) * (NSEC_PER_SEC / (unsigned long long)ticks_per_sec) * 100 >=
                    QUIET_PERCENT * elapsed;

    q->intervals = busy ? 0 : q->intervals + 1;
    q->cpu_ticks = cpu_now;
    q->looked_at = now;
}

/*
 * Steps 3 and 4. Both start again when the window goes away: a browser that
 * restarts itself takes its window with it, before or after its end, and the
 * new one has to come this far by itself. Returns when the browser is ready;
 * does not return if it ends before.
 */
static void wait_until_ready(struct tracker *t, long ticks_per_sec)
{
    struct quiet quiet = { 0 };
    uint64_t mapped_at = 0;
    uint32_t window = 0;
    unsigned restarts = browser_restarts;

    for (;;) {
        const struct top_level *top = main_window(t, window);
        unsigned char unit[X11_UNIT];
        int timeout_ms = -1;

        if (browser_exited)
            finish(false);
        if (top && top->id != window) {
            mapped_at = mono_ns();
            log_event("window-mapped", "id=0x%x w=%u h=%u", (unsigned)top->id, top->width, top->height);
            quiet_begin(&quiet);
        } else if (top && restarts != browser_restarts) {
            /* What is left of the old browser's window: its end is known
             * here before the X server has cleaned up behind it. */
            quiet_begin(&quiet);
        }
        window = top ? top->id : 0;
        restarts = browser_restarts;
        if (window) {
            uint64_t due = quiet.looked_at + QUIET_INTERVAL_MS * NSEC_PER_MSEC, now = mono_ns();

            if (now >= due) {
                bool quiesced;

                quiet_look(&quiet, ticks_per_sec);
                quiesced = quiet.intervals >= QUIET_INTERVALS;
                if (quiesced || now - mapped_at >= QUIET_CAP_MS * NSEC_PER_MSEC) {
                    create_marker(QTB_READY_FILE);
                    log_event("ready", "quiesced=%d ms_since_map=%llu", quiesced,
                              (unsigned long long)((mono_ns() - mapped_at) / NSEC_PER_MSEC));
                    return;
                }
                continue;
            }
            timeout_ms = (int)((due - now) / NSEC_PER_MSEC) + 1;
        }
        if (!wait_for_input(t->x.fd, timeout_ms))
            continue;
        if (x11_read_unit(&t->x, unit) != 1) {
            /* Without a server there is nothing left to detect; the browser
             * will notice too and end. */
            log_event("warn", "what=x-connection-lost");
            while (!browser_exited)
                (void)wait_for_input(-1, -1);
            finish(false);
        }
        handle_unit(t, unit);
    }
}

/* ---- main -------------------------------------------------------------------- */

int main(void)
{
    static struct launch launch;
    static struct tracker tracker;
    long ticks_per_sec = sysconf(_SC_CLK_TCK);
    unsigned char unit[X11_UNIT];
    sigset_t mask;

    log_init("session", STDERR_FILENO);
    log_set_debug(path_exists(QTB_DEBUG_FILE));

    /* This process has the browser's uid and holds the console. Not
     * dumpable, it is closed to ptrace, pidfd_getfd() and /proc/PID/fd of
     * its own uid, whatever ptrace policy the kernel has. Programs executed
     * from here start out dumpable again. */
    if (prctl(PR_SET_DUMPABLE, 0, 0, 0, 0) < 0)
        log_event("warn", "what=set-dumpable-failed errno=%d", errno);
    /* Orphans of the browser become children of this process instead of
     * PID 1's. Not inherited by what is started from here. */
    if (prctl(PR_SET_CHILD_SUBREAPER, 1, 0, 0, 0) < 0)
        log_event("warn", "what=set-subreaper-failed errno=%d", errno);

    if (sigemptyset(&mask) < 0 || sigaddset(&mask, SIGCHLD) < 0 ||
        sigprocmask(SIG_BLOCK, &mask, NULL) < 0 ||
        (signal_fd = signalfd(-1, &mask, SFD_CLOEXEC | SFD_NONBLOCK)) < 0 ||
        ticks_per_sec <= 0) {
        log_event("error", "what=setup-failed errno=%d", errno);
        fail();
    }
    if (load_launch(&launch) < 0)
        fail();

    /* 1. GUI agent, X server */
    if (wait_for_gui_agent() < 0 || connect_x(&tracker.x) < 0)
        fail();
    log_event("x-ready", "w=%u h=%u", tracker.x.width, tracker.x.height);

    /* Select the events, then make one round trip: when its reply arrives
     * the server has processed the selection, so no window of a browser
     * started after this point can be missed. */
    if (x11_select_events(&tracker.x, tracker.x.root, X11_EVENT_MASK_SUBSTRUCTURE_NOTIFY) < 0 ||
        (tracker.sync_sequence = x11_get_geometry(&tracker.x, tracker.x.root)) < 0) {
        log_event("error", "what=x-request-failed errno=%d", errno);
        fail();
    }
    while (!tracker.synced) {
        if (x11_read_unit(&tracker.x, unit) != 1) {
            log_event("error", "what=x-connection-lost errno=%d", errno);
            fail();
        }
        handle_unit(&tracker, unit);
    }
    /* Windows that were there before the browser do not count. */
    memset(tracker.top, 0, sizeof(tracker.top));
    run_hook();

    /* 2. browser */
    if (start_browser(&launch) < 0) {
        log_event("error", "what=browser-fork-failed errno=%d", errno);
        fail();
    }
    log_event("browser-exec", "pid=%d", (int)browser_pid);

    /* 3. and 4. a window, quiet */
    wait_until_ready(&tracker, ticks_per_sec);
    /* Further events are of no interest and must not pile up in the
     * server's output queue for this client. */
    x11_close(&tracker.x);

    /* 5. the rest of the session */
    while (!browser_exited)
        (void)wait_for_input(-1, -1);
    finish(true);
}
