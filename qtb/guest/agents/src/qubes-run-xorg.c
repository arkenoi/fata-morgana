/*
 * qubes-run-xorg: start the X server for the Qubes GUI agent (qtb).
 *
 * The agent (qubes-gui, 4.4.x) forks and executes the fixed path
 * /usr/bin/qubes-run-xorg and treats the resulting pid as the X server, so
 * this program must end in an exec of Xorg.  It replaces the stock shell
 * script, which sources an init library, calls qubesdb-read three times,
 * runs sed, loginctl, a PAM helper, a login shell, xinit and Xsession.
 *
 * What it does, as root:
 *   1. computes the Xorg configuration for W x H (environment, default
 *      1920x1080) with the stock script's arithmetic and writes it to
 *      /run/qtb/xorg.conf;
 *   2. waits until the agent listens on the input socket, then hands the
 *      socket to the X user (no listener within 5 s: exit 1, no server);
 *   3. prepares the directories Xorg needs but may not create as an
 *      unprivileged user;
 *   4. drops to qtbx (990:990, no supplementary group) and executes Xorg
 *      on :0.
 *
 * "qubes-run-xorg --dump-config" prints the configuration and does nothing
 * else; the tests use it.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <grp.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/prctl.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>

#define XORG_BIN      "/usr/lib/xorg/Xorg"
/* The server's GLX extension module (it needs Mesa's software renderer). */
#define GLX_MODULE    "/usr/lib/xorg/modules/extensions/libglx.so"
#define RUN_DIR       "/run/qtb"
#define CONF_PATH     RUN_DIR "/xorg.conf"
#define XLOG_DIR      RUN_DIR "/xorg"
#define XLOG_PATH     XLOG_DIR "/Xorg.0.log"
#define X_SOCKET_DIR  "/tmp/.X11-unix"
/* The path the agent binds and the input driver connects to (both compiled
 * in: SOCKET_ADDRESS in vmside.c, option "Device" default in qubes.c). */
#define INPUT_SOCKET  "/var/run/xf86-qubes-socket"

/* DESIGN.md section 3, "Users". */
#define UID_X      990
#define GID_X      990

#define DEFAULT_W  1920u
#define DEFAULT_H  1080u
/* Limits of what is accepted from the environment.  The stock clock
 * formula reaches the driver's 11 MHz minimum only from 217 pixels of width
 * on; the upper bound (an 8K monitor is 7680 wide) keeps the initial
 * framebuffer at about 256 MiB. */
#define MIN_W      320u
#define MIN_H      200u
#define MAX_DIM    8192u

/* How long to wait for the agent's listening socket before giving up. */
#define SOCKET_WAIT_NS  (5LL * 1000 * 1000 * 1000)
#define SOCKET_POLL_NS  (500L * 1000)

struct geometry {
    unsigned w, h;
    unsigned gui_domid;
    int have_glx;
};

static long long mono_ns(void)
{
    struct timespec ts;

    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0)
        return 0;
    return (long long)ts.tv_sec * 1000000000LL + ts.tv_nsec;
}

/* Where milestone lines go: the console if it could be opened while still
 * root, stderr otherwise. */
static int log_fd = STDERR_FILENO;

/* One milestone line in the project's log format (DESIGN.md, "Log lines"). */
__attribute__((format(printf, 1, 2)))
static void milestone(const char *fmt, ...)
{
    char line[320];
    long long now = mono_ns();
    ssize_t written;
    int n, m;
    va_list ap;

    n = snprintf(line, sizeof(line), "qtb %lld.%06lld run-xorg ",
                 now / 1000000000LL, now % 1000000000LL / 1000);
    if (n < 0 || (size_t)n >= sizeof(line) - 1)
        return;
    va_start(ap, fmt);
    m = vsnprintf(line + n, sizeof(line) - 1 - (size_t)n, fmt, ap);
    va_end(ap);
    if (m < 0)
        return;
    n += m;
    if ((size_t)n > sizeof(line) - 2)
        n = (int)sizeof(line) - 2;
    line[n++] = '\n';
    /* A log line that cannot be written is not worth failing the start. */
    written = write(log_fd, line, (size_t)n);
    (void)written;
}

__attribute__((noreturn, format(printf, 1, 2)))
static void fatal(const char *fmt, ...)
{
    char msg[240];
    int saved = errno;
    va_list ap;

    va_start(ap, fmt);
    vsnprintf(msg, sizeof(msg), fmt, ap);
    va_end(ap);
    milestone("fatal msg=\"%s\" errno=%d", msg, saved);
    exit(1);
}

/* Parse a decimal number in [min, max]; anything else is rejected. */
static int parse_uint(const char *s, unsigned min, unsigned max, unsigned *out)
{
    unsigned long v;
    char *end;

    if (!s || *s < '0' || *s > '9')
        return -1;
    errno = 0;
    v = strtoul(s, &end, 10);
    if (errno || *end != '\0' || v < min || v > max)
        return -1;
    *out = (unsigned)v;
    return 0;
}

static void read_geometry(struct geometry *g)
{
    const char *w = getenv("W"), *h = getenv("H"), *d = getenv("GUI_DOMID");

    /* A screen size is taken whole or not at all: mixing one given value
     * with one default would produce a screen nobody asked for. */
    if (parse_uint(w, MIN_W, MAX_DIM, &g->w) != 0 ||
        parse_uint(h, MIN_H, MAX_DIM, &g->h) != 0) {
        if (w || h)
            milestone("bad-size w=\"%s\" h=\"%s\" using=%ux%u",
                      w ? w : "", h ? h : "", DEFAULT_W, DEFAULT_H);
        g->w = DEFAULT_W;
        g->h = DEFAULT_H;
    }
    /* Set by the agent from its -d argument; 0 is dom0. */
    if (parse_uint(d, 0, 32767, &g->gui_domid) != 0)
        g->gui_domid = 0;
    g->have_glx = access(GLX_MODULE, R_OK) == 0;
}

/*
 * The configuration, following the stock template and the arithmetic of the
 * stock qubes-run-xorg (qubes-gui-agent-linux 4.4.2, appvm-scripts):
 * a "QB<W>x<H>" mode with a 3-pixel blanking, a pixel clock that gives
 * about 50 kHz horizontally (capped at the driver's 300 MHz), sync ranges
 * that admit exactly that mode, and video memory for the screen plus one
 * full-HD screen.  The driver enlarges its framebuffer on demand when a
 * later RandR request needs more, so the stock qubesdb overrides
 * (/qubes-gui-videoram-min, -overhead) are not consulted.
 *
 * Differences from the stock template:
 *   - the font path is the server's built-in fonts only, and the compiled-in
 *     default directories are not added to it (no font files in the image);
 *   - whether the server offers GLX is decided by what the image ships:
 *     with the module file present the server loads it as it does by
 *     default, without it "glx" is disabled so that the server does not
 *     report a missing module as an error;
 *   - "glamoregl" is not loaded (see chroot-build.sh, video driver), and
 *     "fb" is not named because it is part of the server binary;
 *   - the screen saver and DPMS timers are off: after a long pause the
 *     server would otherwise see hours of idle time at once.
 * Input hot-plugging stays at the server's default (on) although there is
 * no udev daemon and nothing to plug: switching it off makes the server
 * insist on "kbd" and "mouse" devices and changes its default keyboard
 * rules from "evdev" to "base".
 */
static int format_config(const struct geometry *g, char *buf, size_t size)
{
    unsigned htotal = g->w + 3, vtotal = g->h + 3;
    unsigned clock = 50 * htotal / 1000;
    unsigned hsync, vrefresh;
    unsigned long mem_kb;
    int n;

    if (clock > 300)
        clock = 300;
    hsync = clock * 1000 / htotal;
    vrefresh = (unsigned)((unsigned long long)clock * 1000000ULL / htotal / vtotal);
    mem_kb = (unsigned long)g->w * g->h * 4 / 1024 + 1920UL * 1080 * 4 / 1024;

    n = snprintf(buf, size,
        "# Written by qubes-run-xorg at every start.\n"
        "Section \"ServerFlags\"\n"
        "        Option \"UseDefaultFontPath\" \"false\"\n"
        "        Option \"BlankTime\" \"0\"\n"
        "        Option \"StandbyTime\" \"0\"\n"
        "        Option \"SuspendTime\" \"0\"\n"
        "        Option \"OffTime\" \"0\"\n"
        "EndSection\n"
        "Section \"Files\"\n"
        "        FontPath \"built-ins\"\n"
        "EndSection\n"
        "%s"
        "Section \"ServerLayout\"\n"
        "        Identifier \"Default Layout\"\n"
        "        Screen 0 \"Screen0\" 0 0\n"
        "        InputDevice \"qubesdev pointer\"\n"
        "EndSection\n"
        "Section \"Device\"\n"
        "        Identifier \"Videocard0\"\n"
        "        Driver \"dummyqbs\"\n"
        "        VideoRam %lu\n"
        "        Option \"GUIDomID\" \"%u\"\n"
        "EndSection\n"
        "Section \"Monitor\"\n"
        "        Identifier \"Monitor0\"\n"
        "        HorizSync %u-%u\n"
        "        VertRefresh %u-%u\n"
        "        Modeline \"QB%ux%u\" %u %u %u %u %u %u %u %u %u\n"
        "EndSection\n"
        "Section \"Screen\"\n"
        "        Identifier \"Screen0\"\n"
        "        Device \"Videocard0\"\n"
        "        Monitor \"Monitor0\"\n"
        "        DefaultDepth 24\n"
        "        SubSection \"Display\"\n"
        "                Viewport 0 0\n"
        "                Depth 24\n"
        "                Modes \"QB%ux%u\"\n"
        "        EndSubSection\n"
        "EndSection\n"
        "Section \"InputDevice\"\n"
        "        Identifier \"qubesdev pointer\"\n"
        "        Driver \"qubes\"\n"
        "EndSection\n",
        g->have_glx ? "" :
            "Section \"Module\"\n"
            "        Disable \"glx\"\n"
            "EndSection\n",
        mem_kb, g->gui_domid,
        hsync, hsync + 1, vrefresh, vrefresh + 1,
        g->w, g->h, clock,
        g->w, g->w + 1, g->w + 2, htotal,
        g->h, g->h + 1, g->h + 2, vtotal,
        g->w, g->h);
    if (n < 0 || (size_t)n >= size)
        return -1;
    return n;
}

static void write_all(int fd, const char *buf, size_t len, const char *what)
{
    while (len > 0) {
        ssize_t n = write(fd, buf, len);

        if (n < 0) {
            if (errno == EINTR)
                continue;
            fatal("write %s", what);
        }
        buf += n;
        len -= (size_t)n;
    }
}

/* A directory this program is responsible for: created if missing, owner
 * and mode set in any case. */
static void make_dir(const char *path, mode_t mode, uid_t uid, gid_t gid)
{
    if (mkdir(path, mode) != 0 && errno != EEXIST)
        fatal("mkdir %s", path);
    if (chown(path, uid, gid) != 0)
        fatal("chown %s", path);
    if (chmod(path, mode) != 0)
        fatal("chmod %s", path);
}

/*
 * Is somebody listening on the input socket?  1 yes, 0 not yet, -1 cannot
 * tell.
 *
 * Why this matters: the input driver connects when the server switches the
 * device on, and if that fails it logs "cannot open device; sleeping..."
 * and sleeps a full second before the next attempt (xf86-input-mfndev,
 * qubes.c, DEVICE_ON).  The agent forks this program first and binds the
 * socket afterwards, so nothing but scheduling luck orders the two.
 *
 * Why /proc/net/unix: a bound socket that is not listening yet refuses
 * connections, so the file's existence is not enough; and a test connection
 * would be taken by the agent for the X server.  The kernel lists every
 * unix socket with its path and with flag 0x10000 (__SO_ACCEPTCON) once
 * listen() was called.
 */
static int input_socket_listening(void)
{
    FILE *f = fopen("/proc/net/unix", "re");
    char *line = NULL;
    size_t cap = 0;
    int found = 0;

    if (!f)
        return -1;
    while (getline(&line, &cap, f) > 0) {
        unsigned flags;
        int pos = 0;
        size_t len;

        /* "Num RefCount Protocol Flags Type St Inode Path" */
        if (sscanf(line, "%*s %*x %*x %x %*x %*x %*u %n", &flags, &pos) != 1 || pos == 0)
            continue;
        len = strlen(line);
        if (len > 0 && line[len - 1] == '\n')
            line[len - 1] = '\0';
        if (strcmp(line + pos, INPUT_SOCKET) == 0 && (flags & 0x10000u)) {
            found = 1;
            break;
        }
    }
    free(line);
    if (fclose(f) != 0 && !found)
        return -1;
    return found;
}

/* Returns the time spent waiting, in microseconds; -1 if the socket did not
 * appear within the limit. */
static long long wait_for_input_socket(void)
{
    const struct timespec nap = { .tv_sec = 0, .tv_nsec = SOCKET_POLL_NS };
    long long start = mono_ns();

    for (;;) {
        int state = input_socket_listening();

        if (state == 1)
            break;
        if (state < 0) {
            /* No /proc: the best that is left is the file's existence. */
            struct stat st;

            if (stat(INPUT_SOCKET, &st) == 0 && S_ISSOCK(st.st_mode))
                break;
        }
        if (mono_ns() - start > SOCKET_WAIT_NS)
            return -1;
        nanosleep(&nap, NULL);
    }
    return (mono_ns() - start) / 1000;
}

int main(int argc, char **argv)
{
    static char config[4096];
    static char *const xorg_env[] = { "PATH=/usr/bin:/bin", NULL };
    static char *const xorg_argv[] = {
        XORG_BIN, ":0",
        "-nolisten", "tcp",
        /* By default the server reinitialises itself (drivers, input
         * devices, keymap) whenever its last client disconnects.  A client
         * that only probes the display before the GUI agent has connected
         * would trigger that in the middle of the start. */
        "-noreset",
        "-config", CONF_PATH,
        "-logfile", XLOG_PATH,
        NULL
    };
    int dump = argc == 2 && strcmp(argv[1], "--dump-config") == 0;
    struct geometry g;
    long long waited_us;
    int len, fd;

    if (argc != 1 && !dump) {
        fprintf(stderr, "usage: %s [--dump-config]   (W, H, GUI_DOMID from the environment)\n", argv[0]);
        return 2;
    }
    if (!dump) {
        /* Opened while still root, used for every line after the drop. */
        fd = open("/dev/console", O_WRONLY | O_NOCTTY | O_CLOEXEC);
        if (fd >= 0)
            log_fd = fd;
    }

    read_geometry(&g);
    len = format_config(&g, config, sizeof(config));
    if (len < 0)
        fatal("configuration does not fit");
    if (dump) {
        write_all(STDOUT_FILENO, config, (size_t)len, "stdout");
        return 0;
    }
    milestone("start w=%u h=%u gui_domid=%u", g.w, g.h, g.gui_domid);

    umask(022);
    if (chdir("/") != 0)
        fatal("chdir /");

    /* qtb-init creates /run/qtb and decides its mode; only make sure it is
     * there. */
    if (mkdir(RUN_DIR, 0755) != 0 && errno != EEXIST)
        fatal("mkdir %s", RUN_DIR);
    fd = open(CONF_PATH, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0644);
    if (fd < 0)
        fatal("open %s", CONF_PATH);
    write_all(fd, config, (size_t)len, CONF_PATH);
    if (close(fd) != 0)
        fatal("close %s", CONF_PATH);

    /* The server renames an existing log file and so needs a directory it
     * may write to; /run/qtb itself stays writable by root only. */
    make_dir(XLOG_DIR, 0750, UID_X, 0);
    /* An unprivileged server would create this directory itself, owned by
     * qtbx; a root-owned sticky directory is what clients expect. */
    make_dir(X_SOCKET_DIR, 01777, 0, 0);

    waited_us = wait_for_input_socket();
    if (waited_us < 0) {
        /* A server started now would wait for good: its input driver
         * retries, but the socket the agent creates later is root:qubes
         * 0770 and nobody is left to hand it to the X user.  Ending here
         * makes the agent exit ("Xorg exited"), and qtb-init powers the
         * qube off with that in its log. */
        errno = ETIMEDOUT;
        fatal("nobody listens on %s after %lld ms", INPUT_SOCKET, SOCKET_WAIT_NS / 1000000);
    }
    /* The agent leaves the socket root:qubes 0770 (or world-writable if it
     * finds no group "qubes").  Only the X server has business there. */
    if (chown(INPUT_SOCKET, UID_X, (gid_t)-1) != 0)
        fatal("chown %s", INPUT_SOCKET);
    if (chmod(INPUT_SOCKET, 0600) != 0)
        fatal("chmod %s", INPUT_SOCKET);

    /*
     * No supplementary group, in particular not "qubes": that group opens
     * the qrexec and qubesdb sockets in /run/qubes and the Xen devices for
     * vchans, event channels, xenstore and hypercalls.  The server needs
     * one Xen device, the grant allocator its video driver shares window
     * contents through, and qtb-init gives that one to group qtbx.  The
     * input socket was handed over by owner above.
     */
    if (setgroups(0, NULL) != 0)
        fatal("setgroups");
    if (setresgid(GID_X, GID_X, GID_X) != 0)
        fatal("setresgid");
    if (setresuid(UID_X, UID_X, UID_X) != 0)
        fatal("setresuid");
    if (setuid(0) == 0 || getuid() != UID_X || geteuid() != UID_X || getgid() != GID_X)
        fatal("privileges were not dropped");
    /* Neither the server nor the keymap compiler it starts gains anything
     * from a set-id program. */
    if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0)
        fatal("PR_SET_NO_NEW_PRIVS");

    milestone("exec input_socket_wait_us=%lld", waited_us);
    execve(XORG_BIN, xorg_argv, xorg_env);
    fatal("execve %s", XORG_BIN);
}
