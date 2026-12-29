/*
 * qtb-init -- PID 1 of the qtb guest (DESIGN.md section 3).
 *
 * Order of work, and why:
 *    1. mounts, directories, sysctls
 *    2. /dev/xen permissions
 *    3. qrexec-agent            the only thing dom0 waits for: first
 *    4. page-cache warmer       in parallel with everything below; not with
 *                               qtb.prefetch=0 on the kernel command line
 *    5. writable overlays
 *    6. qubesdb                 gives the GUI domain, screen size, net mode
 *    7. RNG seed, clock offset
 *    8. qubes-gui (starts Xorg)
 *    9. qtb-socks
 *   10. eth0, in network mode "tcp" only
 *   11. qtb-session (starts the browser once the GUI agent is ready)
 *   12. supervise: reap, tell the session when the GUI agent is ready for
 *       clients, open the activation gate when a GUI daemon connects,
 *       restart qrexec-agent and qtb-socks
 *   13. power off when the session ends, when qubes-gui (and with it Xorg)
 *       dies, or on a fatal error; the reason is always logged.
 *
 * PID 1 never waits without a deadline for anything another program does.
 */
#include "common.h"
#include "net.h"
#include "qdb.h"

#include <arpa/inet.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <grp.h>
#include <linux/random.h>
#include <poll.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/inotify.h>
#include <sys/ioctl.h>
#include <sys/mount.h>
#include <sys/prctl.h>
#include <sys/random.h>
#include <sys/reboot.h>
#include <sys/resource.h>
#include <sys/signalfd.h>
#include <sys/stat.h>
#include <sys/sysinfo.h>
#include <sys/wait.h>
#include <sys/xattr.h>
#include <time.h>
#include <unistd.h>

/* ---- programs and files --------------------------------------------------- */

#define QREXEC_AGENT    "/usr/lib/qubes/qrexec-agent"
#define QUBESDB_DAEMON  "/usr/bin/qubesdb-daemon"
#define QUBESDB_RM      "/usr/bin/qubesdb-rm"
#define QUBESDB_READ    "/usr/bin/qubesdb-read"
#define QUBES_GUI       "/usr/bin/qubes-gui"
#define QTB_SOCKS       "/usr/lib/qtb/qtb-socks"
#define QTB_SESSION     "/usr/lib/qtb/qtb-session"
#define UPLINK_SERVICE  "/etc/qubes-rpc/qubes.WaitForNetworkUplink"
#define HOOK_ACTIVATED  "/usr/lib/qtb/on-activated"
#define PREFETCH_LIST   "/etc/qtb/prefetch.list"

/* Directories that get a writable overlay (DESIGN.md section 5). */
#define TB_DATA_DIR     "/opt/tor-browser/Browser/TorBrowser/Data"
#define HOME_DIR        "/home/user"
/* overlayfs keeps its marks in the trusted.* namespace of the upper layer. */
#define XATTR_PROBE     "trusted.qtb.probe"
/*
 * Asked for when the upper layer can hold those marks:
 *   redirect_dir  rename(2) of a directory that came with the image works
 *                 (without it: EXDEV, and not every caller copies instead);
 *   metacopy      chown, chmod or rename of an image file copies its
 *                 metadata up, not its data, which would be pinned RAM.
 * Both make overlayfs follow marks found in the upper layer. Here that layer
 * is a tmpfs of this boot, and trusted.* attributes can only be set by root.
 */
#define OVERLAY_FEATURES ",redirect_dir=on,metacopy=on"

/* ---- limits and deadlines -------------------------------------------------- */

/*
 * tmpfs sizes. Nothing here can be swapped out (the kernel has no swap), so
 * every tmpfs page is pinned RAM and each instance gets a bound. /run holds
 * sockets, small state files and daemon logs: a fixed size. The others are
 * writable by the browser user and scale with the qube's memory:
 *   overlays (profile, caches, home incl. downloads)  35 %
 *   /dev/shm                                           25 %
 *   /tmp                                               15 %
 * A download larger than the overlay bound fails with "no space left"
 * instead of pushing the browser into the OOM killer. The bounds do not add
 * up to a guarantee: all three full is 75 % of RAM.
 *
 * Directories below /run that somebody else than root writes to, or that
 * grow with what somebody else does, get an instance of their own
 * (make_bounded_dir()), fixed in size and in the number of files, which
 * cost kernel memory that no size limit counts:
 *   session  the browser user's: two readiness markers and the keyboard
 *            hook's record, under 1 KiB
 *   socks    qtbnet's: one socket
 *   log      root's, but an X client decides how much the GUI agent has to
 *            complain about, and the X server holds a descriptor of its log
 *   xorg     the X server's: its log, 30 KB at start and 1.6 MB a day
 */
#define RUN_TMPFS_BYTES     (16ULL << 20)
#define SMALL_TMPFS_BYTES   (1ULL << 20)
#define LOG_TMPFS_BYTES     (4ULL << 20)
#define BOUNDED_DIR_INODES  256
#define OVL_TMPFS_PERCENT   35
#define SHM_TMPFS_PERCENT   25
#define TMP_TMPFS_PERCENT   15

#define QUBESDB_SYNC_MS     30000
#define QUBESDB_READ_MS     10000
/* The one qubesdb question asked while supervising (at activation). */
#define LAYOUT_READ_MS      2000
#define GETRANDOM_WAIT_S    3
#define CLOCK_OFFSET_NS     ((int64_t)NSEC_PER_SEC)   /* +- this much */
#define SEED_MAX_BYTES      64       /* what dom0 sends (qubesvm.py) */

/* Restart delay of a supervised daemon: doubles per quick failure. */
#define RESTART_MIN_MS      100
#define RESTART_MAX_MS      5000
#define RESTART_RESET_MS    10000    /* lived this long: start over at MIN */

/* The GUI agent's status is followed by inotify; this is the re-check
 * interval if that could not be set up. */
#define STATUS_POLL_MS      100

/* Descriptor limit of every process in the guest: what a session on a
 * systemd distribution gets (soft 1024, hard 524288). The kernel's own
 * default hard limit is 4096, which the browser can exhaust. */
#define NOFILE_SOFT         1024
#define NOFILE_HARD         524288

#define DEFAULT_WIDTH       1920
#define DEFAULT_HEIGHT      1080
#define DEFAULT_SOCKS_PORT  9150

/* ---- state ------------------------------------------------------------------- */

enum child_id { C_AGENT, C_WARMER, C_GUI, C_SOCKS, C_SESSION, C_COUNT };

struct child {
    const char *name;
    pid_t pid;              /* 0: not running */
    bool exited;            /* ended; main loop has not acted on it yet */
    int status;
    uint64_t started_at;
    uint64_t restart_at;    /* 0: no restart scheduled */
    unsigned quick_failures;
};

static struct child children[C_COUNT] = {
    [C_AGENT]   = { .name = "qrexec-agent" },
    [C_WARMER]  = { .name = "prefetch" },
    [C_GUI]     = { .name = "qubes-gui" },
    [C_SOCKS]   = { .name = "qtb-socks" },
    [C_SESSION] = { .name = "qtb-session" },
};

static struct {
    char gui_domid[12];
    char width[8], height[8];
    const char *net_mode;
    char socks_port[8];
    char ip[INET_ADDRSTRLEN], gateway[INET_ADDRSTRLEN];
    bool have_ip, have_gateway;
} config = { .gui_domid = "0", .width = "1920", .height = "1080", .net_mode = "mux",
             .socks_port = "9150" };

static int console_fd = -1;
static int signal_fd = -1;
static int inotify_fd = -1;
static int termination_signal;
static bool gui_started;        /* the agent's start was passed on: QTB_GUI_STARTED_FILE */
static bool activated;          /* QTB_ACTIVATED_FILE exists */
static bool upper_has_xattr;

/* qrexec-client-vm, run by qtb-socks, needs the agent's socket and the
 * vchan devices (group qubes) and the grant allocator (group qtbx, see
 * xen_device_permissions()). */
static const gid_t groups_net[] = { GID_QUBES, GID_QTBX };

static const char *const env_root[] = {
    "PATH=/usr/sbin:/usr/bin:/sbin:/bin", "HOME=/root", "USER=root", "LOGNAME=root", NULL,
};
static const char *const env_net[] = {
    "PATH=/usr/bin:/bin", "HOME=/", "USER=qtbnet", "LOGNAME=qtbnet", NULL,
};
static const char *const env_user[] = {
    "PATH=/usr/bin:/bin", "HOME=/home/user", "USER=user", "LOGNAME=user", "DISPLAY=:0", NULL,
};

/* ---- power off ------------------------------------------------------------------ */

/* The last lines of a daemon's log, for a power-off that needs explaining:
 * outside debug mode the daemons do not write to the console. */
static void dump_log_tail(const char *name)
{
    char path[64], text[2048], shown[256];
    char *line, *nl;
    ssize_t n = 0;
    size_t want;
    off_t end;
    int fd;

    if (snprintf(path, sizeof(path), QTB_LOG_DIR "/%s.log", name) >= (int)sizeof(path))
        return;
    fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0)
        return;
    end = lseek(fd, 0, SEEK_END);
    if (end > 0) {
        want = (size_t)end < sizeof(text) - 1 ? (size_t)end : sizeof(text) - 1;
        n = pread(fd, text, want, end - (off_t)want);
    }
    (void)close(fd);
    if (n <= 0)
        return;
    text[n] = '\0';
    for (line = text; *line; line = nl + 1) {
        nl = strchr(line, '\n');
        if (nl)
            *nl = '\0';
        if (*line) {
            sanitize(shown, sizeof(shown), line);
            log_event("log", "src=%s text=%s", name, shown);
        }
        if (!nl)
            break;
    }
}

static _Noreturn void power_off(bool explain, const char *fmt, ...)
    __attribute__((format(printf, 2, 3)));

static _Noreturn void power_off(bool explain, const char *fmt, ...)
{
    char reason[128];
    va_list ap;

    va_start(ap, fmt);
    if (vsnprintf(reason, sizeof(reason), fmt, ap) < 0)
        reason[0] = '\0';
    va_end(ap);
    if (explain && !log_debug_enabled()) {
        dump_log_tail(children[C_AGENT].name);
        dump_log_tail(children[C_GUI].name);
        dump_log_tail(children[C_SOCKS].name);
    }
    log_event("poweroff", "reason=%s", reason);
    sync();
    /* Does not return on success. */
    (void)reboot(RB_POWER_OFF);
    log_event("error", "what=reboot-failed errno=%d", errno);
    (void)reboot(RB_HALT_SYSTEM);
    /* Last resort: PID 1 ending is a kernel panic, the kernel is built to
     * reboot on panic, and Qubes destroys a qube that reboots. */
    _exit(1);
}

/* ---- small helpers ------------------------------------------------------------ */

static void make_dir(const char *path, mode_t mode, uid_t uid, gid_t gid)
{
    if ((mkdir(path, mode) < 0 && errno != EEXIST) || chown(path, uid, gid) < 0 ||
        chmod(path, mode) < 0)
        log_event("error", "what=mkdir-failed path=%s errno=%d", path, errno);
}

static int do_mount(const char *source, const char *target, const char *type,
                    unsigned long flags, const char *data)
{
    if (mount(source, target, type, flags, data) < 0) {
        log_event("error", "what=mount-failed target=%s errno=%d", target, errno);
        return -1;
    }
    return 0;
}

static bool is_mount_point(const char *path, const char *parent)
{
    struct stat a, b;

    return stat(path, &a) == 0 && stat(parent, &b) == 0 && a.st_dev != b.st_dev;
}

/* ---- children ------------------------------------------------------------------- */

/* Collect every child that has ended. Supervised children are only marked;
 * the main loop decides what their end means. Everything else (orphans,
 * hooks, helper commands) just must not stay a zombie. */
static void reap(pid_t wanted, bool *wanted_ended, int *wanted_status)
{
    int status, i;
    pid_t pid;

    while ((pid = waitpid(-1, &status, WNOHANG)) > 0) {
        if (pid == wanted) {
            *wanted_ended = true;
            *wanted_status = status;
            continue;
        }
        for (i = 0; i < C_COUNT; i++) {
            if (children[i].pid == pid) {
                children[i].pid = 0;
                children[i].exited = true;
                children[i].status = status;
            }
        }
    }
}

static void drain_signals(void)
{
    struct signalfd_siginfo info;

    while (read(signal_fd, &info, sizeof(info)) == (ssize_t)sizeof(info))
        if (info.ssi_signo != SIGCHLD)
            termination_signal = (int)info.ssi_signo;
}

/* Wait for one child, at most timeout_ms. On timeout the child is killed.
 * Returns true if it ended by itself; other children are reaped meanwhile. */
static bool wait_child(pid_t pid, int timeout_ms, int *status)
{
    uint64_t deadline = mono_ns() + (uint64_t)timeout_ms * NSEC_PER_MSEC;
    bool ended = false, killed = false;

    for (;;) {
        struct pollfd p = { .fd = signal_fd, .events = POLLIN };
        uint64_t now;

        reap(pid, &ended, status);
        if (ended)
            return !killed;
        now = mono_ns();
        if (now >= deadline) {
            if (killed)
                return false;   /* not even SIGKILL helped in time: move on */
            if (kill(pid, SIGKILL) < 0)
                return false;
            killed = true;
            deadline = now + NSEC_PER_SEC;
            continue;
        }
        if (poll(&p, 1, (int)((deadline - now) / NSEC_PER_MSEC) + 1) > 0)
            drain_signals();
    }
}

struct spawn {
    const char *const *argv;
    const char *const *envp;
    uid_t uid;
    gid_t gid;
    const gid_t *groups;
    size_t group_count;
    int output_fd;          /* stdout and stderr; -1: /dev/null */
};

static void drop_privileges(uid_t uid, gid_t gid, const gid_t *groups, size_t group_count)
{
    if (uid == 0)
        return;
    /* Order matters: groups can only be changed while still root. */
    if (setgroups(group_count, groups) < 0 || setgid(gid) < 0 || setuid(uid) < 0)
        _exit(126);
    /* Paranoia with a purpose: if the identity change did not stick, do
     * not run the program at all. */
    if (setuid(0) == 0 || getuid() != uid || geteuid() != uid || getgid() != gid)
        _exit(126);
}

static void child_setup(const struct spawn *s)
{
    sigset_t none;
    int nullfd;

    if (sigemptyset(&none) < 0 || sigprocmask(SIG_SETMASK, &none, NULL) < 0)
        _exit(126);
    /* Own session: no controlling terminal, signals to one daemon's group
     * never reach another. */
    if (setsid() < 0)
        _exit(126);
    nullfd = open("/dev/null", O_RDWR | O_CLOEXEC);
    if (nullfd < 0 || dup2(nullfd, STDIN_FILENO) < 0 ||
        dup2(s->output_fd >= 0 ? s->output_fd : nullfd, STDOUT_FILENO) < 0 ||
        dup2(s->output_fd >= 0 ? s->output_fd : nullfd, STDERR_FILENO) < 0)
        _exit(126);
    if (chdir("/") < 0)
        _exit(126);
    (void)umask(022);
    drop_privileges(s->uid, s->gid, s->groups, s->group_count);
}

/* Every other descriptor of PID 1 is close-on-exec. */
static pid_t spawn(const struct spawn *s)
{
    pid_t pid = fork();

    if (pid == 0) {
        child_setup(s);
        /* execve() takes "char *const []" but does not modify anything. */
        execve(s->argv[0], (char *const *)(uintptr_t)s->argv,
               (char *const *)(uintptr_t)s->envp);
        log_event("error", "what=exec-failed path=%s errno=%d", s->argv[0], errno);
        _exit(127);
    }
    if (pid < 0)
        log_event("error", "what=fork-failed path=%s errno=%d", s->argv[0], errno);
    return pid;
}

static void spawn_tracked(enum child_id id, const struct spawn *s)
{
    struct child *c = &children[id];
    pid_t pid = spawn(s);

    c->exited = false;
    c->restart_at = 0;
    if (pid < 0) {
        /* Handled like a child that ended at once. */
        c->exited = true;
        c->status = 127 << 8;
        return;
    }
    c->pid = pid;
    c->started_at = mono_ns();
}

/* Where a daemon's stdout and stderr go: the console in debug mode,
 * otherwise a file on /run that power_off() can quote from. */
static int daemon_output(const char *name)
{
    char path[64];
    int fd;

    if (log_debug_enabled())
        return console_fd;
    if (snprintf(path, sizeof(path), QTB_LOG_DIR "/%s.log", name) >= (int)sizeof(path))
        return -1;
    fd = open(path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC | O_NOFOLLOW, 0600);
    if (fd < 0)
        log_event("warn", "what=log-open-failed name=%s errno=%d", name, errno);
    return fd;
}

static void close_output(int fd)
{
    if (fd >= 0 && fd != console_fd)
        (void)close(fd);
}

/* ---- step 1: mounts ----------------------------------------------------------- */

static void open_console(void)
{
    int nullfd;

    /* The kernel mounts devtmpfs before it starts init when it mounted the
     * root device itself; from an initramfs it does not. */
    if (!is_mount_point("/dev", "/") &&
        mount("devtmpfs", "/dev", "devtmpfs", MS_NOSUID, "mode=0755") < 0) {
        /* Nowhere to say so. Without /dev nothing can work. */
        (void)reboot(RB_POWER_OFF);
        _exit(1);
    }
    console_fd = open("/dev/console", O_WRONLY | O_NOCTTY | O_CLOEXEC | O_APPEND);
    if (console_fd >= 0 && console_fd <= STDERR_FILENO) {
        /* Started without stdio (no /dev/console in the root at that
         * time): keep the log descriptor clear of the numbers that are
         * about to be redirected. */
        int high = fcntl(console_fd, F_DUPFD_CLOEXEC, STDERR_FILENO + 1);

        (void)close(console_fd);
        console_fd = high;
    }
    log_init("init", console_fd);
    nullfd = open("/dev/null", O_RDWR | O_CLOEXEC);
    /* PID 1's own stdio: nothing reads stdin; stray output goes where the
     * log goes. Failure here is survivable, the log says so. */
    if (nullfd < 0 || dup2(nullfd, STDIN_FILENO) < 0 ||
        dup2(console_fd >= 0 ? console_fd : nullfd, STDOUT_FILENO) < 0 ||
        dup2(console_fd >= 0 ? console_fd : nullfd, STDERR_FILENO) < 0)
        log_event("warn", "what=stdio-setup-failed errno=%d", errno);
    if (nullfd > STDERR_FILENO)
        (void)close(nullfd);
}

/*
 * A directory below /run as a tmpfs of its own, bounded in bytes and in
 * files: whatever is put there, /run keeps its room for PID 1's files and
 * the daemons' sockets. If the mount fails the directory on /run still
 * serves, without the bound (do_mount() has logged the error).
 */
static void make_bounded_dir(const char *path, mode_t mode, uid_t uid, gid_t gid,
                             unsigned long long bytes)
{
    char opts[80];

    make_dir(path, mode, uid, gid);
    (void)snprintf(opts, sizeof(opts), "mode=%04o,uid=%u,gid=%u,size=%llu,nr_inodes=%d",
                   (unsigned)mode, (unsigned)uid, (unsigned)gid, bytes, BOUNDED_DIR_INODES);
    (void)do_mount("tmpfs", path, "tmpfs", MS_NOSUID | MS_NODEV | MS_NOEXEC, opts);
}

static void mount_filesystems(void)
{
    struct sysinfo si;
    unsigned long long ram = 1ULL << 30;
    char opts[64];

    if (sysinfo(&si) == 0)
        ram = (unsigned long long)si.totalram * si.mem_unit;

    (void)do_mount("proc", "/proc", "proc", MS_NOSUID | MS_NODEV | MS_NOEXEC, NULL);
    (void)do_mount("sysfs", "/sys", "sysfs", MS_NOSUID | MS_NODEV | MS_NOEXEC, NULL);

    make_dir("/dev/pts", 0755, 0, 0);
    (void)do_mount("devpts", "/dev/pts", "devpts", MS_NOSUID | MS_NOEXEC,
                   "mode=0620,ptmxmode=0666");

    make_dir("/dev/shm", 01777, 0, 0);
    (void)snprintf(opts, sizeof(opts), "mode=1777,size=%llu", ram / 100 * SHM_TMPFS_PERCENT);
    (void)do_mount("tmpfs", "/dev/shm", "tmpfs", MS_NOSUID | MS_NODEV, opts);

    (void)snprintf(opts, sizeof(opts), "mode=1777,size=%llu", ram / 100 * TMP_TMPFS_PERCENT);
    (void)do_mount("tmpfs", "/tmp", "tmpfs", MS_NOSUID | MS_NODEV, opts);
    /* Root-owned and sticky, as on any Linux system, before a non-root X
     * server would create it under its own name. */
    make_dir(X_SOCKET_DIR, 01777, 0, 0);

    (void)snprintf(opts, sizeof(opts), "mode=0755,size=%llu", RUN_TMPFS_BYTES);
    if (do_mount("tmpfs", "/run", "tmpfs", MS_NOSUID | MS_NODEV, opts) < 0)
        power_off(false, "fatal-no-run-tmpfs");
    /* Group qubes may enter (qrexec-client-vm run by qtbnet), the browser
     * user and the X server may not: the qrexec and qubesdb sockets live
     * here. */
    make_dir(QUBES_RUN_DIR, 0750, 0, GID_QUBES);
    make_dir(QTB_RUN_DIR, 0755, 0, 0);
    make_bounded_dir(QTB_SESSION_DIR, 0755, UID_USER, GID_USER, SMALL_TMPFS_BYTES);
    make_bounded_dir(QTB_SOCKS_DIR, 0755, UID_QTBNET, GID_QTBNET, SMALL_TMPFS_BYTES);
    make_bounded_dir(QTB_LOG_DIR, 0700, 0, 0, LOG_TMPFS_BYTES);
    /* qubes-run-xorg would create this one; it takes an existing one, and
     * sets the same owner and mode. */
    make_bounded_dir(QTB_XORG_DIR, 0750, UID_QTBX, 0, LOG_TMPFS_BYTES);
    make_dir(QTB_OVL_DIR, 0700, 0, 0);
    /* Its own tmpfs: what the browser user writes through the overlays is
     * accounted apart from /run, where the daemons keep their state. */
    (void)snprintf(opts, sizeof(opts), "mode=0700,size=%llu", ram / 100 * OVL_TMPFS_PERCENT);
    (void)do_mount("tmpfs", QTB_OVL_DIR, "tmpfs", MS_NOSUID | MS_NODEV, opts);
}

/*
 * Settings the kernel leaves open and a distribution's init closes. Written
 * before any other program runs, so nothing ever sees the defaults.
 *   protected_symlinks, _hardlinks   links planted in /tmp or /dev/shm
 *   protected_regular, _fifos        files planted there: refuse to open
 *                                    somebody else's with O_CREAT
 *   kptr_restrict                    kernel addresses in /proc read as 0, for
 *                                    root too
 *   dmesg_restrict                   the kernel log is root's
 *   bpf_jit_harden                   constants in filters (seccomp, sockets)
 *                                    are not copied into executable kernel
 *                                    memory as the program chose them. The
 *                                    file exists in the initial network
 *                                    namespace only.
 */
#define SYSCTL_DIR "/proc/sys/"

static const struct {
    const char *path;
    char value[2];
} sysctls[] = {
    { SYSCTL_DIR "fs/protected_symlinks", "1" },
    { SYSCTL_DIR "fs/protected_hardlinks", "1" },
    { SYSCTL_DIR "fs/protected_regular", "2" },
    { SYSCTL_DIR "fs/protected_fifos", "2" },
    { SYSCTL_DIR "kernel/kptr_restrict", "2" },
    { SYSCTL_DIR "kernel/dmesg_restrict", "1" },
    { SYSCTL_DIR "net/core/bpf_jit_harden", "2" },
};

static void set_sysctls(void)
{
    for (size_t i = 0; i < sizeof(sysctls) / sizeof(sysctls[0]); i++) {
        const char *name = sysctls[i].path + sizeof(SYSCTL_DIR) - 1;
        int fd = open(sysctls[i].path, O_WRONLY | O_CLOEXEC | O_NOFOLLOW | O_NOCTTY);

        if (fd < 0 && errno == ENOENT) {
            /* Not in this kernel: nothing to protect, or no way to. */
            log_debug("sysctl-missing", "name=%s", name);
            continue;
        }
        if (fd < 0 || write(fd, sysctls[i].value, 1) != 1)
            log_event("warn", "what=sysctl-failed name=%s errno=%d", name, errno);
        if (fd >= 0)
            (void)close(fd);
    }
}

/* Is word one of the words of the kernel command line? The whole word: a
 * longer one that contains it, or begins with it, is another option. */
static bool cmdline_has(const char *word)
{
    char text[4096], *token, *save;

    if (read_small_file("/proc/cmdline", text, sizeof(text)) < 0)
        return false;
    for (token = strtok_r(text, " \t\n", &save); token; token = strtok_r(NULL, " \t\n", &save))
        if (strcmp(token, word) == 0)
            return true;
    return false;
}

static void enable_debug(void)
{
    if (log_debug_enabled())
        return;
    log_set_debug(true);
    if (write_small_file(QTB_DEBUG_FILE, "", 0, 0644) < 0)
        log_event("warn", "what=debug-marker-failed errno=%d", errno);
    log_debug("debug-on", NULL);
}

/* ---- step 2: /dev/xen ----------------------------------------------------------- */

/*
 * Who may open which node in /dev/xen. A stock qube gives them all to group
 * qubes (udev-qubes-misc.rules) and has the X server in that group. The
 * kernel runs with xen_privcmd.unrestricted, so access to privcmd is access
 * to every hypercall this domain may make; here the nodes are given out one
 * by one:
 *
 *   gntalloc   the X server shares window contents with the GUI domain
 *              through it and needs no other Xen device; it is the one
 *              node of group qtbx.  A vchan server needs it too, which is
 *              why qtb-socks is given that group (start_socks()).
 *   evtchn, xenbus, privcmd, hypercall
 *              the rest of what qrexec-client-vm needs: it is a vchan
 *              server (event channel, xenstore), and the Qubes vchan
 *              library opens the hypercall interface to ask whether the
 *              peer domain is alive.  Group qubes: qtb-socks.
 *   anything else, gntdev (mapping pages another domain granted) included
 *              root only.  Of this image's programs only vchan clients map
 *              grants, and those are root's: the agents.
 *
 * The browser user is in neither group.
 */
static const struct {
    const char *name;
    gid_t gid;
} xen_nodes[] = {
    { "gntalloc", GID_QTBX },
    { "evtchn", GID_QUBES },
    { "xenbus", GID_QUBES },
    { "privcmd", GID_QUBES },
    { "hypercall", GID_QUBES },
};

static void xen_device_permissions(void)
{
    DIR *dir = opendir("/dev/xen");
    struct dirent *de;
    int count = 0;

    if (!dir) {
        log_event("warn", "what=no-dev-xen errno=%d", errno);
        return;
    }
    while ((de = readdir(dir)) != NULL) {
        gid_t gid = 0;
        mode_t mode = 0600;

        if (de->d_name[0] == '.')
            continue;
        for (size_t i = 0; i < sizeof(xen_nodes) / sizeof(xen_nodes[0]); i++) {
            if (strcmp(de->d_name, xen_nodes[i].name) == 0) {
                gid = xen_nodes[i].gid;
                mode = 0660;
            }
        }
        if (fchownat(dirfd(dir), de->d_name, 0, gid, AT_SYMLINK_NOFOLLOW) < 0 ||
            fchmodat(dirfd(dir), de->d_name, mode, 0) < 0)
            log_event("warn", "what=dev-xen-perms-failed name=%s errno=%d", de->d_name, errno);
        else
            count++;
    }
    (void)closedir(dir);
    log_debug("dev-xen", "nodes=%d", count);
}

/* ---- step 3: qrexec-agent -------------------------------------------------------- */

static void start_agent(void)
{
    /* There is no qrexec fork server in this guest (no session manager
     * starts one); without the option the agent tries to connect to one
     * for every call for the user before it forks itself. */
    static const char *const argv[] = { QREXEC_AGENT, "--no-fork-server", NULL };
    struct spawn s = { .argv = argv, .envp = env_root,
                       .output_fd = daemon_output(children[C_AGENT].name) };

    spawn_tracked(C_AGENT, &s);
    close_output(s.output_fd);
}

/* ---- step 4: page-cache warmer ----------------------------------------------------- */

/* Runs in a forked child without exec. Reads each listed file once, in
 * order; the data is thrown away, the page cache keeps it. */
static _Noreturn void warmer(void)
{
    static char list[65536], chunk[262144];
    uint64_t start = mono_ns();
    unsigned long long bytes = 0;
    unsigned files = 0, missing = 0;
    char *line, *nl;

    drop_privileges(UID_USER, GID_USER, NULL, 0);
    if (read_small_file(PREFETCH_LIST, list, sizeof(list)) < 0) {
        log_debug("prefetch-skipped", "errno=%d", errno);
        _exit(0);
    }
    for (line = list; *line; line = nl + 1) {
        int fd;

        nl = strchr(line, '\n');
        if (nl)
            *nl = '\0';
        if (*line && *line != '#') {
            fd = open(line, O_RDONLY | O_CLOEXEC | O_NOCTTY);
            if (fd < 0) {
                missing++;
            } else {
                ssize_t n;

                while ((n = read(fd, chunk, sizeof(chunk))) > 0)
                    bytes += (unsigned long long)n;
                (void)close(fd);
                files++;
            }
        }
        if (!nl)
            break;
    }
    log_debug("prefetch-done", "files=%u missing=%u bytes=%llu ms=%llu", files, missing, bytes,
              (unsigned long long)((mono_ns() - start) / NSEC_PER_MSEC));
    _exit(0);
}

static void start_warmer(void)
{
    pid_t pid = fork();

    if (pid == 0)
        warmer();
    if (pid < 0) {
        log_event("warn", "what=prefetch-fork-failed errno=%d", errno);
        return;
    }
    children[C_WARMER].pid = pid;
}

/* ---- step 5: overlays ------------------------------------------------------------- */

/* overlayfs records a removed or replaced directory of the lower layer in
 * an extended attribute of the upper one. On a tmpfs without them (kernel
 * built without CONFIG_TMPFS_XATTR) the overlays still mount, but the browser
 * gets EIO when it removes a directory that came with the image. That is too
 * easy to miss to leave unsaid. */
static void check_overlay_upper(void)
{
    if (setxattr(QTB_OVL_DIR, XATTR_PROBE, "", 0, 0) < 0) {
        log_event("warn", "what=tmpfs-without-xattr errno=%d effect=overlay-cannot-remove-image-directories",
                  errno);
        return;
    }
    upper_has_xattr = true;
    if (removexattr(QTB_OVL_DIR, XATTR_PROBE) < 0)
        log_event("warn", "what=xattr-probe-not-removed errno=%d", errno);
}

/* lower = the read-only directory of the image, upper and work on the
 * overlay tmpfs, mounted over the same path. */
static void mount_overlay(const char *name, const char *dir)
{
    char base[64], upper[80], work[80], opts[320];
    bool features = false;
    struct stat st;
    int len;

    if (stat(dir, &st) < 0 || !S_ISDIR(st.st_mode)) {
        log_event("error", "what=overlay-no-lower path=%s", dir);
        return;
    }
    (void)snprintf(base, sizeof(base), QTB_OVL_DIR "/%s", name);
    (void)snprintf(upper, sizeof(upper), "%s/upper", base);
    (void)snprintf(work, sizeof(work), "%s/work", base);
    make_dir(base, 0700, 0, 0);
    /* The root of the merged tree takes owner and mode from the upper
     * directory: copy them from the directory being covered. */
    make_dir(upper, st.st_mode & 07777, st.st_uid, st.st_gid);
    make_dir(work, 0700, 0, 0);
    len = snprintf(opts, sizeof(opts), "lowerdir=%s,upperdir=%s,workdir=%s", dir, upper, work);
    if (len < 0 || (size_t)len + sizeof(OVERLAY_FEATURES) > sizeof(opts)) {
        log_event("error", "what=overlay-path-too-long path=%s", dir);
        return;
    }
    /* Without attributes on the upper layer the kernel would drop the
     * features by itself, with a message nobody reads: do not ask. */
    if (upper_has_xattr) {
        strcpy(opts + len, OVERLAY_FEATURES);
        features = mount("overlay", dir, "overlay", MS_NOSUID | MS_NODEV, opts) == 0;
        if (!features) {
            /* A kernel that does not know an option refuses the mount. A
             * plain overlay still serves the browser. */
            log_event("warn", "what=overlay-features-refused name=%s errno=%d using=plain-overlay",
                      name, errno);
            opts[len] = '\0';
        }
    }
    if (!features && do_mount("overlay", dir, "overlay", MS_NOSUID | MS_NODEV, opts) < 0)
        return;
    log_debug("overlay", "name=%s redirect_dir=%s metacopy=%s", name, features ? "on" : "off",
              features ? "on" : "off");
}

/* ---- step 6: qubesdb ---------------------------------------------------------------- */

static void copy_checked(char *dst, size_t dstsz, const char *src, const char *what)
{
    if (strlen(src) >= dstsz) {
        log_event("warn", "what=config-value-too-long key=%s", what);
        return;
    }
    strcpy(dst, src);
}

static void apply_config(const struct qdb *db)
{
    const char *v;
    long a, b;
    char *x;

    v = qdb_get(db, QDB_DEBUG);
    if (v && strcmp(v, "1") == 0)
        enable_debug();

    v = qdb_get(db, QDB_GUI_DOMID);
    if (v && parse_decimal(v, 0, 65535, &a))
        (void)snprintf(config.gui_domid, sizeof(config.gui_domid), "%ld", a);
    else
        log_event("warn", "what=no-gui-domain using=0");

    v = qdb_get(db, QDB_SCREEN);
    if (v) {
        /* "<W>x<H>" */
        char text[16] = "";

        copy_checked(text, sizeof(text), v, "qtb-screen");
        x = strchr(text, 'x');
        if (x)
            *x = '\0';
        if (x && parse_decimal(text, 320, 16384, &a) && parse_decimal(x + 1, 200, 16384, &b)) {
            (void)snprintf(config.width, sizeof(config.width), "%ld", a);
            (void)snprintf(config.height, sizeof(config.height), "%ld", b);
        } else {
            log_event("warn", "what=bad-qtb-screen using=%dx%d", DEFAULT_WIDTH, DEFAULT_HEIGHT);
        }
    }

    v = qdb_get(db, QDB_NET);
    if (v && strcmp(v, "tcp") == 0)
        config.net_mode = "tcp";
    else if (v && strcmp(v, "qrexec") == 0)
        config.net_mode = "qrexec";
    else if (v && strcmp(v, "mux") != 0)
        log_event("warn", "what=bad-qtb-net using=mux");

    v = qdb_get(db, QDB_SOCKS_PORT);
    if (v) {
        if (parse_decimal(v, 1, 65535, &a))
            (void)snprintf(config.socks_port, sizeof(config.socks_port), "%ld", a);
        else
            log_event("warn", "what=bad-qtb-socks-port using=%d", DEFAULT_SOCKS_PORT);
    }

    /* Used by qtb-ready, which has no log to complain in. */
    v = qdb_get(db, QDB_READY_TIMEOUT);
    if (v && !parse_decimal(v, QDB_READY_TIMEOUT_MIN, QDB_READY_TIMEOUT_MAX, &a))
        log_event("warn", "what=bad-qtb-ready-timeout using=default");

    /* Addresses are handed to other programs: accept dotted quads only. */
    v = qdb_get(db, QDB_IP);
    if (v) {
        struct in_addr addr;

        config.have_ip = inet_pton(AF_INET, v, &addr) == 1;
        if (config.have_ip)
            copy_checked(config.ip, sizeof(config.ip), v, "qubes-ip");
    }
    v = qdb_get(db, QDB_GATEWAY);
    if (v) {
        struct in_addr addr;

        config.have_gateway = inet_pton(AF_INET, v, &addr) == 1;
        if (config.have_gateway)
            copy_checked(config.gateway, sizeof(config.gateway), v, "qubes-gateway");
    }
}

/* /run/qtb/qdb: "key=value" lines for the other components, keys as
 * qubesdb-multiread names them (no leading slash). The random seed is a
 * secret and stays out of this world-readable file. Replaced as a whole:
 * the file is rewritten at activation, when others may be reading it. */
static void write_qdb_file(const struct qdb *db)
{
    static char out[65536];
    ssize_t len = qdb_format(db, QDB_RANDOM_SEED, out, sizeof(out));

    if (len < 0)
        log_event("error", "what=qdb-file-failed errno=%d", EFBIG);
    else if (replace_small_file(QTB_QDB_FILE, out, (size_t)len, 0644) < 0)
        log_event("error", "what=qdb-file-failed errno=%d", errno);
}

/* ---- step 7: randomness and clock ----------------------------------------------------- */

/* dom0 writes base64(64 random bytes) to /qubes-random-seed. Credit it: the
 * source is the trusted side, and a freshly booted VM has little else. */
static void credit_seed(const char *base64)
{
    struct {
        int entropy_count;      /* bits */
        int buf_size;           /* bytes */
        unsigned char buf[SEED_MAX_BYTES];
    } pool;                     /* layout of struct rand_pool_info */
    ssize_t n = base64_decode(base64, pool.buf, sizeof(pool.buf));
    int fd;

    if (n <= 0) {
        log_event("warn", "what=bad-random-seed");
        return;
    }
    pool.entropy_count = (int)n * 8;
    pool.buf_size = (int)n;
    fd = open("/dev/urandom", O_WRONLY | O_CLOEXEC);
    if (fd < 0 || ioctl(fd, RNDADDENTROPY, &pool) < 0)
        log_event("warn", "what=seed-credit-failed errno=%d", errno);
    else
        log_debug("seed-credited", "bits=%d", pool.entropy_count);
    if (fd >= 0)
        (void)close(fd);
    explicit_bzero(&pool, sizeof(pool));
}

/* As the stock agent does (qubes-random-seed.sh): nobody else should read
 * the seed from qubesdb later. Not waited for; optional. */
static void remove_seed_key(void)
{
    static const char *const argv[] = { QUBESDB_RM, QDB_RANDOM_SEED, NULL };
    struct spawn s = { .argv = argv, .envp = env_root, .output_fd = -1 };

    if (access(QUBESDB_RM, X_OK) == 0)
        (void)spawn(&s);
}

static void on_alarm(int signo)
{
    (void)signo;    /* exists only to interrupt getrandom() */
}

/* A uniformly random number of nanoseconds in [-CLOCK_OFFSET_NS,
 * +CLOCK_OFFSET_NS]. Returns 0, or -1 with errno set. */
static int random_offset(int64_t *ns)
{
    const uint64_t span = 2 * (uint64_t)CLOCK_OFFSET_NS + 1;
    const uint64_t limit = UINT64_MAX - UINT64_MAX % span;
    struct sigaction sa = { .sa_handler = on_alarm };
    uint64_t r;

    /* getrandom() waits for the kernel's generator to be initialised. That
     * is immediate once the seed is credited; the alarm bounds the case
     * where there was no seed and the CPU has no RDRAND. */
    if (sigemptyset(&sa.sa_mask) < 0 || sigaction(SIGALRM, &sa, NULL) < 0)
        return -1;
    do {
        ssize_t got;

        (void)alarm(GETRANDOM_WAIT_S);
        got = getrandom(&r, sizeof(r), 0);
        (void)alarm(0);
        if (got != (ssize_t)sizeof(r))
            return -1;
    } while (r >= limit);       /* rejection sampling: no modulo bias */
    *ns = (int64_t)(r % span) - CLOCK_OFFSET_NS;
    return 0;
}

/* Shift the wall clock once (DESIGN.md section 8). The amount is not logged:
 * the console goes to a file in dom0 that outlives the qube. */
static void randomise_clock(void)
{
    struct timespec now;
    int64_t ns;

    if (random_offset(&ns) < 0 || clock_gettime(CLOCK_REALTIME, &now) < 0) {
        log_event("warn", "what=clock-offset-skipped errno=%d", errno);
        return;
    }
    ns += (int64_t)now.tv_sec * (int64_t)NSEC_PER_SEC + now.tv_nsec;
    if (ns < 0) {
        /* A clock within a second of 1970 was never set. */
        log_event("warn", "what=clock-offset-skipped errno=%d", ERANGE);
        return;
    }
    now.tv_sec = (time_t)(ns / (int64_t)NSEC_PER_SEC);
    now.tv_nsec = (long)(ns % (int64_t)NSEC_PER_SEC);
    if (clock_settime(CLOCK_REALTIME, &now) < 0)
        log_event("warn", "what=clock-offset-skipped errno=%d", errno);
    else
        log_debug("clock-offset-applied", NULL);
}

static void read_qubesdb(void)
{
    static const char *const daemon_argv[] = { QUBESDB_DAEMON, "0", NULL };
    static const char *const read_argv[] = { QUBESDB_MULTIREAD, "/", NULL };
    static char text[262144];
    static struct qdb db;
    struct spawn s = { .argv = daemon_argv, .envp = env_root,
                       .output_fd = daemon_output("qubesdb-daemon") };
    uint64_t start = mono_ns();
    const char *seed;
    int status = 0;
    ssize_t n;
    pid_t pid;

    /* The daemon forks; the process started here returns when the first
     * synchronisation with dom0 is complete. */
    pid = spawn(&s);
    close_output(s.output_fd);
    if (pid < 0)
        return;
    if (!wait_child(pid, QUBESDB_SYNC_MS, &status)) {
        log_event("warn", "what=timeout waiting=qubesdb-daemon ms=%d using=defaults",
                  QUBESDB_SYNC_MS);
        dump_log_tail("qubesdb-daemon");
        return;
    }
    if (!WIFEXITED(status) || WEXITSTATUS(status) != 0) {
        log_event("warn", "what=qubesdb-daemon-failed status=0x%x using=defaults",
                  (unsigned)status);
        /* Its own explanation, e.g. that it cannot create its log file
         * (/var/log/qubes must be writable). */
        dump_log_tail("qubesdb-daemon");
        return;
    }
    log_event("qubesdb-synced", "ms=%llu",
              (unsigned long long)((mono_ns() - start) / NSEC_PER_MSEC));

    n = run_capture(read_argv, (char *const *)(uintptr_t)env_root, text, sizeof(text),
                    QUBESDB_READ_MS, &pid);
    if (pid > 0 && !wait_child(pid, 1000, &status))
        n = -2;
    if (n < 0 || !WIFEXITED(status) || WEXITSTATUS(status) != 0) {
        log_event("warn", "what=%s waiting=qubesdb-multiread using=defaults",
                  n == -2 ? "timeout" : "read-failed");
        return;
    }
    qdb_parse(&db, text);
    if (db.overflow)
        log_event("warn", "what=too-many-vm-config-keys kept=%d", QDB_MAX_ENTRIES);
    apply_config(&db);
    write_qdb_file(&db);
    log_debug("qubesdb-read", "keys=%zu bytes=%zd", db.count, n);

    seed = qdb_get(&db, QDB_RANDOM_SEED);
    if (seed) {
        credit_seed(seed);
        remove_seed_key();
    } else {
        log_event("warn", "what=no-random-seed");
    }
    /* The buffer held the seed. */
    explicit_bzero(text, sizeof(text));
}

/* ---- steps 8 to 11 ------------------------------------------------------------------ */

static void start_gui(void)
{
    static char w[16], h[16];
    const char *const argv[] = { QUBES_GUI, "-d", config.gui_domid, NULL };
    const char *const envp[] = { env_root[0], env_root[1], env_root[2], env_root[3],
                                 "DISPLAY=:0", w, h, NULL };
    struct spawn s = { .argv = argv, .envp = envp,
                       .output_fd = daemon_output(children[C_GUI].name) };

    (void)snprintf(w, sizeof(w), "W=%s", config.width);
    (void)snprintf(h, sizeof(h), "H=%s", config.height);
    spawn_tracked(C_GUI, &s);
    close_output(s.output_fd);
}

static void start_socks(void)
{
    const char *argv[10];
    struct spawn s = { .argv = argv, .envp = env_net, .uid = UID_QTBNET, .gid = GID_QTBNET,
                       .groups = groups_net,
                       .group_count = sizeof(groups_net) / sizeof(groups_net[0]) };
    int n = 0;

    argv[n++] = QTB_SOCKS;
    argv[n++] = "-m";
    argv[n++] = config.net_mode;
    if (strcmp(config.net_mode, "tcp") == 0) {
        if (!config.have_gateway) {
            /* Nothing to connect to; the uplink service reports the
             * same when dom0 asks. */
            log_event("error", "what=tcp-mode-without-gateway");
            return;
        }
        argv[n++] = "-H";
        argv[n++] = config.gateway;
        argv[n++] = "-P";
        argv[n++] = config.socks_port;
    }
    if (log_debug_enabled())
        argv[n++] = "-v";
    argv[n] = NULL;
    s.output_fd = daemon_output(children[C_SOCKS].name);
    spawn_tracked(C_SOCKS, &s);
    close_output(s.output_fd);
}

/* The uplink service does what is needed here, with patience: it waits for
 * the interface to appear. Used when eth0 is not there yet; not waited for. */
static void configure_network_later(void)
{
    static const char *const argv[] = { UPLINK_SERVICE, NULL };
    struct spawn s = { .argv = argv, .envp = env_root, .output_fd = console_fd };

    log_event("warn", "what=uplink-not-present-yet action=background-wait");
    (void)spawn(&s);
}

static void configure_network(void)
{
    const char *step;

    /* Loopback, as on every Linux system. Nothing listens on it. */
    if (net_link_up("lo") < 0)
        log_event("warn", "what=loopback-up-failed errno=%d", errno);

    if (strcmp(config.net_mode, "tcp") != 0) {
        /* Without a netvm dom0 writes no /qubes-ip. If it is there, the
         * qube has an uplink that this mode will never use. */
        if (config.have_ip)
            log_event("warn", "what=netvm-attached-but-unused mode=%s", config.net_mode);
        return;
    }
    if (!config.have_ip || !config.have_gateway) {
        log_event("error", "what=tcp-mode-without-address");
        return;
    }
    if (net_ifindex(QTB_UPLINK_IF) == 0)
        configure_network_later();
    else if (net_configure(QTB_UPLINK_IF, config.ip, config.gateway, &step) < 0)
        log_event("error", "what=uplink-failed step=%s errno=%d", step, errno);
    else
        log_debug("uplink-configured", "if=" QTB_UPLINK_IF);
}

static void start_session(void)
{
    static const char *const argv[] = { QTB_SESSION, NULL };
    /* No supplementary groups: in particular not "qubes". */
    struct spawn s = { .argv = argv, .envp = env_user, .uid = UID_USER, .gid = GID_USER,
                       .output_fd = console_fd };

    spawn_tracked(C_SESSION, &s);
}

/* ---- step 12: supervision --------------------------------------------------------------- */

/*
 * A preloaded disposable is used long after it booted, possibly under
 * another keyboard layout in dom0: bring the boot-time snapshot up to date
 * before the hook reads it. Bounded, like everything PID 1 waits for; if
 * qubesdb does not answer, the snapshot stays as it is.
 */
static void refresh_keyboard_layout(void)
{
    static const char *const argv[] = { QUBESDB_READ, QDB_KEYBOARD, NULL };
    static char file[65536], out[65536];
    static struct qdb db;
    uint64_t start = mono_ns();
    char value[128], shown[64];
    const char *old, *new = NULL;
    int status = 0;
    ssize_t n, len;
    pid_t pid;

    n = run_capture(argv, (char *const *)(uintptr_t)env_root, value, sizeof(value),
                    LAYOUT_READ_MS, &pid);
    if (pid > 0 && !wait_child(pid, 1000, &status))
        n = -2;
    /* qubesdb-read: status 2 says that the key does not exist. */
    if (n < 0 || !WIFEXITED(status) || (WEXITSTATUS(status) != 0 && WEXITSTATUS(status) != 2)) {
        log_event("warn", "what=%s waiting=qubesdb-read using=boot-keyboard-layout",
                  n == -2 ? "timeout" : "read-failed");
        return;
    }
    if (WEXITSTATUS(status) == 0) {
        value[strcspn(value, "\n")] = '\0';
        new = value;
    }

    /* No snapshot (qubesdb did not answer at boot): start an empty one. */
    if (read_small_file(QTB_QDB_FILE, file, sizeof(file)) < 0)
        file[0] = '\0';
    qdb_parse_file(&db, file);
    old = qdb_get(&db, QDB_KEYBOARD);
    if ((!old && !new) || (old && new && strcmp(old, new) == 0)) {
        log_debug("keyboard-layout", "changed=0 ms=%llu",
                  (unsigned long long)((mono_ns() - start) / NSEC_PER_MSEC));
        return;
    }
    if (!qdb_set(&db, QDB_KEYBOARD, new) || (len = qdb_format(&db, NULL, out, sizeof(out))) < 0) {
        log_event("error", "what=qdb-file-failed errno=%d", EFBIG);
        return;
    }
    if (replace_small_file(QTB_QDB_FILE, out, (size_t)len, 0644) < 0) {
        log_event("error", "what=qdb-file-failed errno=%d", errno);
        return;
    }
    sanitize(shown, sizeof(shown), new ? new : "");
    log_event("keyboard-layout", "changed=1 value=%s ms=%llu", shown,
              (unsigned long long)((mono_ns() - start) / NSEC_PER_MSEC));
}

static void run_activation_hook(void)
{
    static const char *const argv[] = { HOOK_ACTIVATED, NULL };
    struct spawn s = { .argv = argv, .envp = env_user, .uid = UID_USER, .gid = GID_USER,
                       .output_fd = log_debug_enabled() ? console_fd : -1 };

    if (access(HOOK_ACTIVATED, X_OK) == 0)
        (void)spawn(&s);
}

/* A GUI daemon has completed the handshake with the agent: somebody is
 * looking at this qube now (DESIGN.md section 6). Opening the gate is
 * one-way and comes first; the network must not wait for the keyboard. */
static void activate(void)
{
    if (write_small_file(QTB_ACTIVATED_FILE, "", 0, 0644) < 0) {
        log_event("error", "what=gate-open-failed errno=%d", errno);
        return;
    }
    activated = true;
    log_event("activated", NULL);
    refresh_keyboard_layout();
    run_activation_hook();
    /* Nothing further to watch for. */
    if (inotify_fd >= 0)
        (void)close(inotify_fd);
    inotify_fd = -1;
}

/*
 * The GUI agent writes "starting", then "started" once it listens for the
 * windows of X clients, then "connected" once a GUI daemon has completed the
 * handshake (and "started" again if that daemon goes away).
 *
 * "started" matters to the session: a window created before the agent
 * listens is never announced to the GUI daemon, and the agent does not go
 * looking for it later. The browser user cannot read the status file
 * (/run/qubes is for group qubes), so the fact is passed on as a file of
 * its own.
 */
static void check_gui_status(void)
{
    char status[32];
    bool connected;

    if (activated || read_small_file(GUI_STATUS_FILE, status, sizeof(status)) < 0)
        return;
    connected = strncmp(status, "connected", strlen("connected")) == 0;
    if (!connected && strncmp(status, "started", strlen("started")) != 0)
        return;
    if (!gui_started) {
        /* The line first: the session reacts to the file at once, and the
         * log should show the two in the order they depend on each other. */
        gui_started = true;
        log_event("gui-started", NULL);
        /* If this fails the session gives up waiting; the gate below is
         * not held back by that. */
        if (write_small_file(QTB_GUI_STARTED_FILE, "", 0, 0644) < 0)
            log_event("error", "what=gui-started-marker-failed errno=%d", errno);
    }
    if (connected)
        activate();
}

static void watch_gui_status(void)
{
    inotify_fd = inotify_init1(IN_CLOEXEC | IN_NONBLOCK);
    /* The directory, not the file: the file does not exist yet, and the
     * agent removes it when it exits. */
    if (inotify_fd < 0 ||
        inotify_add_watch(inotify_fd, QUBES_RUN_DIR, IN_CLOSE_WRITE | IN_MOVED_TO) < 0) {
        log_event("error", "what=inotify-failed errno=%d", errno);
        if (inotify_fd >= 0)
            (void)close(inotify_fd);
        inotify_fd = -1;
    }
}

static void describe_status(int status, char *out, size_t outsz)
{
    if (WIFEXITED(status))
        (void)snprintf(out, outsz, "status=%d", WEXITSTATUS(status));
    else
        (void)snprintf(out, outsz, "signal=%d", WTERMSIG(status));
}

static void schedule_restart(struct child *c)
{
    uint64_t now = mono_ns();
    unsigned delay_ms = RESTART_MIN_MS;

    if (now - c->started_at >= RESTART_RESET_MS * NSEC_PER_MSEC)
        c->quick_failures = 0;
    /* 100, 200, 400 ... ms, capped; the shift count stays small. */
    if (c->quick_failures < 8)
        delay_ms <<= c->quick_failures;
    if (delay_ms > RESTART_MAX_MS || c->quick_failures >= 8)
        delay_ms = RESTART_MAX_MS;
    if (c->quick_failures < 8)
        c->quick_failures++;
    c->restart_at = now + delay_ms * NSEC_PER_MSEC;
}

/* Decide what the end of each supervised child means. */
static void act_on_exits(void)
{
    char how[24];
    int i;

    for (i = 0; i < C_COUNT; i++) {
        struct child *c = &children[i];

        if (!c->exited)
            continue;
        c->exited = false;
        describe_status(c->status, how, sizeof(how));
        switch (i) {
        case C_SESSION:
            /* The browser is gone: the purpose of this qube is over. */
            power_off(c->status != 0, "session-exit %s", how);
        case C_GUI:
            /* The agent exits when Xorg dies or cannot start. Without
             * a display there is nothing to show; do not linger. */
            power_off(true, "gui-agent-exit %s", how);
        case C_AGENT:
        case C_SOCKS:
            log_event("warn", "what=child-exit name=%s %s", c->name, how);
            schedule_restart(c);
            break;
        default:
            log_debug("child-exit", "name=%s %s", c->name, how);
            break;
        }
    }
}

static int restart_due(void)
{
    uint64_t now = mono_ns();
    int timeout_ms = -1, i;

    for (i = 0; i < C_COUNT; i++) {
        struct child *c = &children[i];
        int left;

        if (c->restart_at == 0)
            continue;
        if (now >= c->restart_at) {
            log_event("restart", "name=%s attempt=%u", c->name, c->quick_failures);
            if (i == C_AGENT)
                start_agent();
            else
                start_socks();
            continue;
        }
        left = (int)((c->restart_at - now) / NSEC_PER_MSEC) + 1;
        if (timeout_ms < 0 || left < timeout_ms)
            timeout_ms = left;
    }
    return timeout_ms;
}

static _Noreturn void supervise(void)
{
    bool none = false;
    int unused = 0;

    for (;;) {
        struct pollfd p[2] = {
            { .fd = signal_fd, .events = POLLIN },
            { .fd = inotify_fd, .events = POLLIN },
        };
        char events[1024];
        int timeout_ms;

        reap(-1, &none, &unused);
        act_on_exits();
        if (termination_signal)
            power_off(false, "signal-%d", termination_signal);
        check_gui_status();
        timeout_ms = restart_due();
        if (!activated && inotify_fd < 0 && (timeout_ms < 0 || timeout_ms > STATUS_POLL_MS))
            timeout_ms = STATUS_POLL_MS;
        /* A child may have ended between reap() and here: its SIGCHLD is
         * pending in the signalfd and makes poll() return at once. */
        if (poll(p, 2, timeout_ms) <= 0)
            continue;
        if (p[0].revents)
            drain_signals();
        if (p[1].revents) {
            /* Only the wake-up matters; check_gui_status() reads the
             * file itself. */
            while (read(inotify_fd, events, sizeof(events)) > 0)
                continue;
        }
    }
}

/* ---- main -------------------------------------------------------------------------------- */

int main(void)
{
    sigset_t mask;

    if (getpid() != 1) {
        /* Refuse: this program powers the machine off when it is done. */
        static const char msg[] = "qtb-init: must be run as PID 1\n";

        if (write(STDERR_FILENO, msg, sizeof(msg) - 1) < 0)
            return 1;
        return 1;
    }
    open_console();
    log_event("start", NULL);

    /* Nothing started from here ever needs to gain privileges through
     * execve(); the image has no setuid programs to begin with. */
    if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) < 0)
        log_event("warn", "what=no-new-privs-failed errno=%d", errno);
    (void)umask(022);
    if (setrlimit(RLIMIT_NOFILE, &(struct rlimit){ NOFILE_SOFT, NOFILE_HARD }) < 0)
        log_event("warn", "what=nofile-limit-failed errno=%d", errno);

    /* Signals are taken from a descriptor, in the main loop. */
    if (sigemptyset(&mask) < 0 || sigaddset(&mask, SIGCHLD) < 0 || sigaddset(&mask, SIGTERM) < 0 ||
        sigaddset(&mask, SIGINT) < 0 || sigprocmask(SIG_BLOCK, &mask, NULL) < 0 ||
        (signal_fd = signalfd(-1, &mask, SFD_CLOEXEC | SFD_NONBLOCK)) < 0)
        power_off(false, "fatal-signal-setup errno=%d", errno);

    mount_filesystems();
    if (cmdline_has("qtb.debug"))
        enable_debug();
    set_sysctls();
    if (sethostname("host", 4) < 0)
        log_event("warn", "what=sethostname-failed errno=%d", errno);

    xen_device_permissions();

    start_agent();
    log_event("qrexec-agent-started", "pid=%d", (int)children[C_AGENT].pid);

    if (cmdline_has("qtb.prefetch=0"))
        log_debug("prefetch-off", NULL);
    else
        start_warmer();

    check_overlay_upper();
    mount_overlay("data", TB_DATA_DIR);
    mount_overlay("home", HOME_DIR);

    read_qubesdb();
    randomise_clock();

    /* Before the agent that writes the status file is started. */
    watch_gui_status();
    start_gui();
    log_event("gui-agent-started", "pid=%d xid=%s w=%s h=%s", (int)children[C_GUI].pid,
              config.gui_domid, config.width, config.height);

    start_socks();
    configure_network();

    start_session();
    log_debug("session-started", "pid=%d net=%s", (int)children[C_SESSION].pid, config.net_mode);

    supervise();
}
