/*
 * tprobe -- test helper for guest/init (static, no dependencies). TEST ONLY:
 * it is never part of an image.
 *
 *   tprobe id                 print, on one line, who the caller is: ids,
 *                             groups, no_new_privs, process group, session,
 *                             umask, cwd, what descriptors 0-2 point to, and
 *                             the environment
 *   tprobe as UID GID GROUPS PROGRAM [ARG...]
 *                             GROUPS: comma-separated gids or "-" for none;
 *                             drop to that identity and exec PROGRAM
 *   tprobe argv0 NAME PROGRAM [ARG...]
 *                             exec PROGRAM with argv[0] = NAME
 *   tprobe pause              sleep until killed
 *   tprobe clock              print CLOCK_REALTIME and CLOCK_MONOTONIC, read
 *                             within a few microseconds of each other
 *   tprobe cat FILE           copy FILE to stdout
 *   tprobe nosysctl PROGRAM [ARG...]
 *                             exec PROGRAM so that it, and what it starts,
 *                             finds none of the sysctl files qtb-init writes
 *                             (they are not namespaced: a test of qtb-init on
 *                             the build machine would change that machine)
 *   tprobe takefd PID FD      try to take a copy of another process's
 *                             descriptor; on success write a line to it
 *   tprobe xwin [options]     a minimal X client playing the browser:
 *        -W n, -H n           window size (default 800x600)
 *        -d ms                wait before mapping the window (default 0)
 *        -g ms                map as 50x50 first, grow to WxH after ms
 *        -n                   never map a window
 *        -b ms                burn CPU for ms after mapping
 *        -p ms                then do nothing for ms ...
 *        -B ms                ... and burn CPU for ms once more
 *        -l ms                exit ms after that (default: on SIGUSR1)
 *        -q                   until SIGUSR1: exit with status 1 when the X
 *                             server is gone, as programs on Xlib do
 *        -x status            exit status (default 0)
 *        -k signal            end by this signal instead of exiting
 *        -o FILE              write the "id" line to FILE at start
 *        -D display           ":N" (default: $DISPLAY, else :0)
 *        -h KIND:ms           leave a helper process behind that lives for ms
 *                             (see start_helper())
 *        -u ms                before the end: take the window away and wait ms
 *        -e ms                at a restart: the forked copy waits for ms
 *                             before it executes the new browser
 *        -E                   at a restart: and then fails to
 *
 * A restart is what the browser does when its security level is changed: the
 * process forks, the copy executes the same program without arguments, the
 * first one exits. Here the options of the browsers to come are in the
 * variable QTB_TEST_NEXT, separated by "|" (single spaces, no quoting); each
 * browser that finds it set restarts at its end as the first of them.
 *
 * Called by another name (a symlink), it is a stand-in that costs as little
 * as possible, for measuring qtb-init's own time:
 *   qrexec-agent, qubes-gui, qtb-socks   pause
 *   qubesdb-daemon                       exit 0
 *   qubesdb-multiread                    cat /etc/qtb-test/qdb.txt
 *   qtb-session                          print "T session-exec monotonic=..."
 *                                        on stderr, exit 0 after 300 ms
 *   init-nosysctl                        "tprobe nosysctl /sbin/init", for a
 *                                        kernel's rdinit= option
 */
#define _GNU_SOURCE
#include "../src/x11.h"
#include "nosysctl.h"

#include <errno.h>
#include <fcntl.h>
#include <grp.h>
#include <poll.h>
#include <signal.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/prctl.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>

extern char **environ;

static int cmd_xwin(int argc, char **argv);

static void die(const char *what)
{
    fprintf(stderr, "tprobe: %s: %s\n", what, strerror(errno));
    exit(111);
}

static void sleep_ms(long ms)
{
    struct timespec ts = { .tv_sec = ms / 1000, .tv_nsec = (ms % 1000) * 1000000L };

    while (nanosleep(&ts, &ts) < 0 && errno == EINTR)
        continue;
}

static void report_id(FILE *out, int argc, char **argv)
{
    gid_t groups[64];
    char buf[4096];
    int n = getgroups(64, groups), i;
    mode_t mask = umask(0);

    (void)umask(mask);
    fprintf(out, "uid=%d euid=%d gid=%d egid=%d groups=", (int)getuid(), (int)geteuid(),
            (int)getgid(), (int)getegid());
    for (i = 0; i < n; i++)
        fprintf(out, "%s%d", i ? "," : "", (int)groups[i]);
    fprintf(out, "%s nnp=%d pid=%d ppid=%d pgid=%d sid=%d umask=%03o", n > 0 ? "" : "none",
            prctl(PR_GET_NO_NEW_PRIVS, 0, 0, 0, 0), (int)getpid(), (int)getppid(),
            (int)getpgrp(), (int)getsid(0), (unsigned)mask);
    fprintf(out, " cwd=%s", getcwd(buf, sizeof(buf)) ? buf : "?");
    for (i = 0; i < 3; i++) {
        char link[32];
        ssize_t len;

        snprintf(link, sizeof(link), "/proc/self/fd/%d", i);
        len = readlink(link, buf, sizeof(buf) - 1);
        buf[len > 0 ? len : 0] = '\0';
        fprintf(out, " fd%d=%s", i, len > 0 ? buf : "closed");
    }
    fprintf(out, " argv=");
    for (i = 0; i < argc; i++)
        fprintf(out, "[%s]", argv[i]);
    fprintf(out, " env=");
    for (i = 0; environ[i]; i++)
        fprintf(out, "[%s]", environ[i]);
    fprintf(out, "\n");
}

static int cmd_as(int argc, char **argv)
{
    gid_t groups[16];
    size_t count = 0;
    char *list, *tok, *save;

    if (argc < 5) {
        fprintf(stderr, "usage: tprobe as UID GID GROUPS PROGRAM [ARG...]\n");
        return 2;
    }
    list = argv[3];
    if (strcmp(list, "-") != 0)
        for (tok = strtok_r(list, ",", &save); tok && count < 16; tok = strtok_r(NULL, ",", &save))
            groups[count++] = (gid_t)atoi(tok);
    if (setgroups(count, groups) < 0 || setgid((gid_t)atoi(argv[2])) < 0 ||
        setuid((uid_t)atoi(argv[1])) < 0)
        die("drop privileges");
    execvp(argv[4], argv + 4);
    die(argv[4]);
    return 111;
}

static int cmd_nosysctl(char **argv)
{
    if (nosysctl_install() < 0)
        die("seccomp filter");
    execv(argv[0], argv);
    die(argv[0]);
    return 111;
}

static void put32(unsigned char *p, uint32_t v)
{
    p[0] = (unsigned char)v;
    p[1] = (unsigned char)(v >> 8);
    p[2] = (unsigned char)(v >> 16);
    p[3] = (unsigned char)(v >> 24);
}

static void put16(unsigned char *p, unsigned v)
{
    p[0] = (unsigned char)v;
    p[1] = (unsigned char)(v >> 8);
}

static void x_create(struct x11 *x, uint32_t win, unsigned w, unsigned h)
{
    /* CreateWindow: depth CopyFromParent, class InputOutput, one value
     * (background pixel) */
    unsigned char req[36] = { 1, 0, 9, 0 };

    put32(req + 4, win);
    put32(req + 8, x->root);
    put16(req + 12, 10);
    put16(req + 14, 10);
    put16(req + 16, w);
    put16(req + 18, h);
    put16(req + 22, 1);
    put32(req + 28, 0x2);           /* CWBackPixel */
    put32(req + 32, 0x00336699);
    if (x11_request(x, req, sizeof(req)) < 0)
        die("CreateWindow");
}

static void x_map(struct x11 *x, uint32_t win)
{
    unsigned char req[8] = { 8, 0, 2, 0 };

    put32(req + 4, win);
    if (x11_request(x, req, sizeof(req)) < 0)
        die("MapWindow");
}

static void x_unmap(struct x11 *x, uint32_t win)
{
    unsigned char req[8] = { 10, 0, 2, 0 };

    put32(req + 4, win);
    if (x11_request(x, req, sizeof(req)) < 0)
        die("UnmapWindow");
}

static void x_resize(struct x11 *x, uint32_t win, unsigned w, unsigned h)
{
    /* ConfigureWindow with CWWidth | CWHeight */
    unsigned char req[20] = { 12, 0, 5, 0 };

    put32(req + 4, win);
    put16(req + 8, 0x4 | 0x8);
    put32(req + 12, w);
    put32(req + 16, h);
    if (x11_request(x, req, sizeof(req)) < 0)
        die("ConfigureWindow");
}

/* A round trip, so that everything sent before has been processed. */
static void x_sync(struct x11 *x)
{
    unsigned char unit[X11_UNIT];
    int seq = x11_get_geometry(x, x->root);

    if (seq < 0)
        die("GetGeometry");
    do {
        if (x11_read_unit(x, unit) != 1)
            die("X connection");
    } while ((unit[0] & 0x7f) > X11_REPLY || x11_u16(unit + 2) != seq);
}

static void burn_ms(long ms)
{
    struct timespec start, now;
    volatile unsigned long spin = 0;

    clock_gettime(CLOCK_MONOTONIC, &start);
    do {
        spin++;
        clock_gettime(CLOCK_MONOTONIC, &now);
    } while ((now.tv_sec - start.tv_sec) * 1000 + (now.tv_nsec - start.tv_nsec) / 1000000 < ms);
}

static volatile sig_atomic_t asked_to_end;

static void on_usr1(int signo)
{
    (void)signo;
    asked_to_end = 1;
}

/* The program this process runs, by a name execve() can use. */
static char *own_path(void)
{
    static char path[4096];
    ssize_t len = readlink("/proc/self/exe", path, sizeof(path) - 1);

    if (len < 0)
        die("/proc/self/exe");
    path[len] = '\0';
    return path;
}

/*
 * KIND:ms, a process that outlives the browser and is none, in the browser's
 * process group unless noted:
 *   content   this program with -contentproc, plus a fork of that, which is
 *             how the browser's fork server and content processes look
 *   task      this program with --backgroundtask
 *   copy      a fork that never executes anything
 *   other     another file with the same content, without arguments
 *   session   this program without arguments in a session of its own
 */
static void start_helper(const char *spec)
{
    static char other[] = "/opt/tor-browser/Browser/firefox.real";
    static char content[] = "-contentproc", task[] = "--backgroundtask";
    char *path = own_path(), *time = strchr(spec, ':');
    pid_t pid;

    if (!time) {
        errno = EINVAL;
        die(spec);
    }
    pid = fork();
    if (pid < 0)
        die("fork");
    if (pid > 0)
        return;
    time++;
    if (!strncmp(spec, "copy:", 5)) {
        sleep_ms(atol(time));
        _exit(0);
    }
    if (setenv("QTB_TEST_SLEEP", time, 1) < 0 || (!strncmp(spec, "session:", 8) && setsid() < 0))
        die(spec);
    if (!strncmp(spec, "content:", 8))
        execv(path, (char *[]){ path, content, time, NULL });
    else if (!strncmp(spec, "task:", 5))
        execv(path, (char *[]){ path, task, time, NULL });
    else if (!strncmp(spec, "other:", 6))
        execv(other, (char *[]){ other, NULL });
    else
        execv(path, (char *[]){ path, NULL });
    die(spec);
}

/* The other end of start_helper(). Returns false if this is no helper. */
static bool helper(int argc, char **argv)
{
    const char *ms = getenv("QTB_TEST_SLEEP");

    if (!ms || (argc > 1 && strcmp(argv[1], "-contentproc") && strcmp(argv[1], "--backgroundtask")))
        return false;
    if (argc > 1 && !strcmp(argv[1], "-contentproc") && fork() < 0)
        die("fork");
    sleep_ms(atol(ms));
    return true;
}

/* Fork the next browser, if there is to be one. */
static void restart(long exec_delay, bool exec_fails)
{
    char *path = own_path();
    const char *next = getenv("QTB_TEST_NEXT");
    pid_t pid;

    if (!next || !*next)
        return;
    pid = fork();
    if (pid < 0)
        die("fork");
    if (pid > 0)
        return;
    sleep_ms(exec_delay);
    if (exec_fails)
        _exit(1);
    execv(path, (char *[]){ path, NULL });
    _exit(1);
}

/* Started without arguments by restart(): take the first options from
 * QTB_TEST_NEXT and leave the rest there. */
static int next_browser(void)
{
    static char options[4096], xwin[] = "xwin";
    char *argv[64] = { xwin }, *rest, *word, *save;
    const char *next = getenv("QTB_TEST_NEXT");
    int argc = 1;

    snprintf(options, sizeof(options), "%s", next);
    rest = strchr(options, '|');
    if (rest)
        *rest++ = '\0';
    if (setenv("QTB_TEST_NEXT", rest ? rest : "", 1) < 0)
        die("setenv");
    for (word = strtok_r(options, " ", &save); word && argc < 63; word = strtok_r(NULL, " ", &save))
        argv[argc++] = word;
    return cmd_xwin(argc, argv);
}

static int cmd_xwin(int argc, char **argv)
{
    unsigned w = 800, h = 600;
    long map_delay = 0, grow = -1, burn = 0, silence = 0, burn_again = 0, life = -1, exec_delay = 0;
    long after_unmap = -1;
    bool exec_fails = false;
    int status = 0, never = 0, sig = 0, need_x = 0, opt;
    const char *record = NULL, *display = getenv("DISPLAY");
    char path[64];
    struct x11 x;
    uint32_t win;

    optind = 1;
    while ((opt = getopt(argc, argv, "W:H:d:g:nb:p:B:l:qx:k:o:D:h:u:e:E")) != -1) {
        switch (opt) {
        case 'W': w = (unsigned)atoi(optarg); break;
        case 'H': h = (unsigned)atoi(optarg); break;
        case 'd': map_delay = atol(optarg); break;
        case 'g': grow = atol(optarg); break;
        case 'n': never = 1; break;
        case 'b': burn = atol(optarg); break;
        case 'p': silence = atol(optarg); break;
        case 'B': burn_again = atol(optarg); break;
        case 'l': life = atol(optarg); break;
        case 'q': need_x = 1; break;
        case 'x': status = atoi(optarg); break;
        case 'k': sig = atoi(optarg); break;
        case 'o': record = optarg; break;
        case 'D': display = optarg; break;
        case 'h': start_helper(optarg); break;
        case 'u': after_unmap = atol(optarg); break;
        case 'e': exec_delay = atol(optarg); break;
        case 'E': exec_fails = true; break;
        default: return 2;
        }
    }
    if (record) {
        FILE *f = fopen(record, "w");

        if (!f)
            die(record);
        report_id(f, argc, argv);
        fclose(f);
    }
    if (!display || display[0] != ':')
        display = ":0";
    snprintf(path, sizeof(path), "/tmp/.X11-unix/X%s", display + 1);
    if (x11_connect(&x, path) != 0)
        die(path);
    win = x.id_base | (1 & x.id_mask);

    sleep_ms(map_delay);
    if (!never) {
        if (grow >= 0) {
            x_create(&x, win, 50, 50);
            x_map(&x, win);
            x_sync(&x);
            sleep_ms(grow);
            x_resize(&x, win, w, h);
        } else {
            x_create(&x, win, w, h);
            x_map(&x, win);
        }
        x_sync(&x);
    }
    burn_ms(burn);
    sleep_ms(silence);
    if (burn_again)
        burn_ms(burn_again);
    if (life < 0) {
        /* Nothing is read from the server: the only news is its end. */
        struct pollfd p = { .fd = need_x ? x.fd : -1, .events = POLLRDHUP };

        /* Until SIGUSR1: the test decides when the "browser" is closed. */
        signal(SIGUSR1, on_usr1);
        while (!asked_to_end)
            if (poll(&p, 1, -1) > 0)
                return 1;
    } else {
        sleep_ms(life);
    }
    if (after_unmap >= 0) {
        x_unmap(&x, win);
        x_sync(&x);
        sleep_ms(after_unmap);
    }
    restart(exec_delay, exec_fails);
    if (sig)
        raise(sig);
    /* At once and with the X connection open, as the browser ends. */
    _exit(status);
}

static int cat_file(const char *path)
{
    char buf[65536];
    ssize_t n;
    int fd = open(path, O_RDONLY);

    if (fd < 0)
        die(path);
    while ((n = read(fd, buf, sizeof(buf))) > 0)
        if (write(STDOUT_FILENO, buf, (size_t)n) != n)
            die("write");
    return n < 0 ? 111 : 0;
}

/* pidfd_getfd(2): the kernel asks for the right to ptrace the process. */
static int cmd_takefd(pid_t pid, int fd)
{
    static const char line[] = "T taken descriptor\n";
    int pidfd = (int)syscall(SYS_pidfd_open, pid, 0), copy;

    if (pidfd < 0)
        die("pidfd_open");
    copy = (int)syscall(SYS_pidfd_getfd, pidfd, fd, 0);
    if (copy < 0)
        die("pidfd_getfd");
    if (write(copy, line, sizeof(line) - 1) != (ssize_t)sizeof(line) - 1)
        die("write to the taken descriptor");
    printf("taken\n");
    return 0;
}

/* Returns -1 if the name is not one of the stand-ins. */
static int stand_in(const char *name)
{
    struct timespec mono;

    if (!strcmp(name, "qrexec-agent") || !strcmp(name, "qubes-gui") || !strcmp(name, "qtb-socks"))
        for (;;)
            pause();
    if (!strcmp(name, "qubesdb-daemon"))
        return 0;
    if (!strcmp(name, "qubesdb-multiread"))
        return cat_file("/etc/qtb-test/qdb.txt");
    if (!strcmp(name, "init-nosysctl")) {
        static char init[] = "/sbin/init";

        return cmd_nosysctl((char *[]){ init, NULL });
    }
    if (!strcmp(name, "qtb-session")) {
        clock_gettime(CLOCK_MONOTONIC, &mono);
        fprintf(stderr, "T session-exec monotonic=%lld.%06ld\n", (long long)mono.tv_sec,
                mono.tv_nsec / 1000);
        sleep_ms(300);
        return 0;
    }
    return -1;
}

/* Of a number of tries the one with the least time between the two clocks. */
static int cmd_clock(void)
{
    struct timespec rt = { 0 }, mono = { 0 };
    long best = -1;
    int i;

    for (i = 0; i < 50; i++) {
        struct timespec before, now, after;
        long gap;

        if (clock_gettime(CLOCK_MONOTONIC, &before) < 0 || clock_gettime(CLOCK_REALTIME, &now) < 0 ||
            clock_gettime(CLOCK_MONOTONIC, &after) < 0)
            die("clock_gettime");
        gap = (after.tv_sec - before.tv_sec) * 1000000000L + after.tv_nsec - before.tv_nsec;
        if (best < 0 || gap < best) {
            best = gap;
            rt = now;
            mono = before;
        }
    }
    printf("realtime=%lld.%09ld monotonic=%lld.%09ld\n", (long long)rt.tv_sec, rt.tv_nsec,
           (long long)mono.tv_sec, mono.tv_nsec);
    return 0;
}

int main(int argc, char **argv)
{
    const char *name = argc > 0 ? strrchr(argv[0], '/') : NULL;
    int r;

    name = name ? name + 1 : (argc > 0 ? argv[0] : "");
    r = stand_in(name);
    if (r >= 0)
        return r;
    if (helper(argc, argv))
        return 0;
    if (argc == 1 && getenv("QTB_TEST_NEXT"))
        return next_browser();
    if (argc < 2) {
        fprintf(stderr, "usage: tprobe id|as|argv0|nosysctl|pause|clock|cat|takefd|xwin ...\n");
        return 2;
    }
    if (strcmp(argv[1], "id") == 0) {
        report_id(stdout, argc, argv);
        return 0;
    }
    if (strcmp(argv[1], "as") == 0)
        return cmd_as(argc - 1, argv + 1);
    if (strcmp(argv[1], "argv0") == 0 && argc >= 4) {
        char *program = argv[3];

        argv[3] = argv[2];
        execv(program, argv + 3);
        die(program);
    }
    if (strcmp(argv[1], "nosysctl") == 0 && argc >= 3)
        return cmd_nosysctl(argv + 2);
    if (strcmp(argv[1], "pause") == 0)
        for (;;)
            pause();
    if (strcmp(argv[1], "clock") == 0)
        return cmd_clock();
    if (strcmp(argv[1], "cat") == 0 && argc == 3)
        return cat_file(argv[2]);
    if (strcmp(argv[1], "takefd") == 0 && argc == 4)
        return cmd_takefd((pid_t)atoi(argv[2]), atoi(argv[3]));
    if (strcmp(argv[1], "xwin") == 0)
        return cmd_xwin(argc - 1, argv + 1);
    fprintf(stderr, "tprobe: unknown command %s\n", argv[1]);
    return 2;
}
