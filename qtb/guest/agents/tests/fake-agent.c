/*
 * fake-agent: stands in for qubes-gui in the native tests.
 *
 * The real agent needs a vchan to a GUI domain and cannot run without Xen.
 * What the X server side sees of it is small, and this program does exactly
 * that, in the same order (gui-agent/vmside.c, main and
 * wait_for_unix_socket):
 *
 *   1. fork; the child sets GUI_DOMID, closes its descriptors and executes
 *      /usr/bin/qubes-run-xorg (W and H come from the environment);
 *   2. the parent creates /var/run/xf86-qubes-socket with umask 0007,
 *      gives it to group qubes, listens and accepts the input driver.
 *
 * Step 2 can be delayed (-d MS) to widen the window in which the stock
 * start order makes the input driver sleep for a second; the tests use
 * that to show that qubes-run-xorg closes the window.
 *
 * After the driver connected the program prints "connected ms=<since the
 * fork>" and waits.  SIGTERM makes it stop the X server and exit 0; if the
 * X server exits by itself, it prints "xorg-exited" and exits 1.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define SOCKET_ADDRESS "/var/run/xf86-qubes-socket"
#define RUN_XORG       "/usr/bin/qubes-run-xorg"
#define GID_QUBES      98

static volatile sig_atomic_t got_term, got_child;

static void on_signal(int sig)
{
    if (sig == SIGCHLD)
        got_child = 1;
    else
        got_term = 1;
}

static long long now_ms(void)
{
    struct timespec ts;

    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0)
        return 0;
    return (long long)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

__attribute__((noreturn))
static void fail(const char *what)
{
    perror(what);
    exit(1);
}

/* Signals stay blocked except inside ppoll, so none can slip in between a
 * check of the flags and the wait.  fd < 0: wait for a signal only. */
static void wait_event(int fd, const sigset_t *unblocked, pid_t xpid)
{
    struct pollfd pfd = { .fd = fd, .events = POLLIN };
    int status;

    for (;;) {
        if (got_child && waitpid(xpid, &status, WNOHANG) == xpid) {
            printf("xorg-exited status=%d\n", status);
            exit(1);
        }
        got_child = 0;
        if (got_term) {
            if (kill(xpid, SIGTERM) != 0)
                fail("kill");
            if (waitpid(xpid, &status, 0) != xpid)
                fail("waitpid");
            printf("stopped xorg-status=%d\n", status);
            exit(0);
        }
        if (ppoll(&pfd, fd >= 0 ? 1 : 0, NULL, unblocked) > 0)
            return;
        if (errno != EINTR)
            fail("ppoll");
    }
}

int main(int argc, char **argv)
{
    struct sockaddr_un addr = { .sun_family = AF_UNIX, .sun_path = SOCKET_ADDRESS };
    struct sigaction sa = { .sa_handler = on_signal };
    struct timespec delay = { 0, 0 };
    sigset_t blocked, unblocked;
    long long start;
    mode_t old_umask;
    pid_t xpid;
    int lfd, fd, i;

    if (argc == 3 && strcmp(argv[1], "-d") == 0) {
        long ms = atol(argv[2]);

        delay.tv_sec = ms / 1000;
        delay.tv_nsec = ms % 1000 * 1000000L;
    } else if (argc != 1) {
        fprintf(stderr, "usage: fake-agent [-d delay_ms]\n");
        return 2;
    }

    if (sigemptyset(&blocked) || sigaddset(&blocked, SIGTERM) || sigaddset(&blocked, SIGINT) ||
        sigaddset(&blocked, SIGCHLD) || sigprocmask(SIG_BLOCK, &blocked, &unblocked) ||
        sigaction(SIGTERM, &sa, NULL) || sigaction(SIGINT, &sa, NULL) || sigaction(SIGCHLD, &sa, NULL))
        fail("signal setup");

    start = now_ms();
    xpid = fork();
    if (xpid < 0)
        fail("fork");
    if (xpid == 0) {
        if (sigprocmask(SIG_SETMASK, &unblocked, NULL) || setenv("GUI_DOMID", "0", 1))
            fail("child setup");
        for (i = 3; i < 256; i++)
            close(i);
        execl(RUN_XORG, "qubes-run-xorg", (char *)NULL);
        fail(RUN_XORG);
    }

    if ((delay.tv_sec || delay.tv_nsec) && nanosleep(&delay, NULL) != 0)
        fail("nanosleep");

    if (unlink(SOCKET_ADDRESS) != 0 && errno != ENOENT)
        fail("unlink " SOCKET_ADDRESS);
    lfd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (lfd < 0)
        fail("socket");
    old_umask = umask(0007);
    if (bind(lfd, (struct sockaddr *)&addr, sizeof(addr)) != 0)
        fail("bind " SOCKET_ADDRESS);
    umask(old_umask);
    if (chown(SOCKET_ADDRESS, (uid_t)-1, GID_QUBES) != 0)
        fail("chown " SOCKET_ADDRESS);
    if (listen(lfd, 5) != 0)
        fail("listen");
    printf("listening ms=%lld\n", now_ms() - start);
    fflush(stdout);

    wait_event(lfd, &unblocked, xpid);
    fd = accept(lfd, NULL, NULL);
    if (fd < 0)
        fail("accept");
    printf("connected ms=%lld\n", now_ms() - start);
    fflush(stdout);

    wait_event(-1, &unblocked, xpid);
    return 1;
}
