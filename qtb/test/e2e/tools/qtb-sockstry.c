/*
 * qtb-sockstry - what does a SOCKS client get from a unix socket?
 *
 *   qtb-sockstry PATH
 *
 * Connects to PATH, sends the greeting Tor Browser starts with (SOCKS5, one
 * method: username/password) and reads until the other side ends the
 * connection, at most 10 s. Prints one line:
 *
 *   sockstry connect=ok received=<bytes> end=eof|reset|timeout
 *   sockstry connect=errno:<n>
 *
 * Exit status 0 if the connection was accepted, whatever came back.
 * Static, because it is copied into the guest for the test (the guest's
 * busybox has no program that opens a unix socket).
 */
#define _GNU_SOURCE
#include <errno.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

int main(int argc, char **argv)
{
    static const unsigned char greeting[] = { 5, 1, 2 };
    struct sockaddr_un addr = { .sun_family = AF_UNIX };
    const char *end = "timeout";
    size_t received = 0;
    int fd;

    if (argc != 2 || strlen(argv[1]) >= sizeof(addr.sun_path)) {
        fprintf(stderr, "usage: qtb-sockstry PATH\n");
        return 2;
    }
    memcpy(addr.sun_path, argv[1], strlen(argv[1]) + 1);
    if (signal(SIGPIPE, SIG_IGN) == SIG_ERR)
        return 2;
    fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (fd < 0 || connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        printf("sockstry connect=errno:%d\n", errno);
        return 1;
    }
    /* A closed gate may end the connection before this is sent: then the
     * write fails, and the read below says how the connection ended. */
    if (write(fd, greeting, sizeof(greeting)) < 0 && errno != EPIPE && errno != ECONNRESET)
        end = "write-error";
    for (;;) {
        struct pollfd p = { .fd = fd, .events = POLLIN };
        char buf[256];
        ssize_t n;

        if (poll(&p, 1, 10000) <= 0)
            break;
        n = read(fd, buf, sizeof(buf));
        if (n <= 0) {
            end = n == 0 ? "eof" : errno == ECONNRESET ? "reset" : "read-error";
            break;
        }
        received += (size_t)n;
    }
    printf("sockstry connect=ok received=%zu end=%s\n", received, end);
    return close(fd) != 0;
}
