/*
 * vchan-ping - minimal vchan round-trip test using the *Qubes* libvchan API
 * (libvchan-xen, i.e. the same wrapper qubesdb and qrexec use on top of
 * Xen's libxenvchan).
 *
 *   vchan-ping server <peer-domid> <port>      (creates the ring, waits)
 *   vchan-ping client <peer-domid> <port> [count]
 *
 * The client sends "ping <n>\n", the server answers "pong <n> <uppercased
 * payload>\n".  Exit status 0 only if every round trip matched.
 */
#define _GNU_SOURCE
#include <ctype.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <libvchan.h>

static double now(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec + ts.tv_nsec / 1e9;
}

/* read one '\n'-terminated line; returns length or -1 */
static int recv_line(libvchan_t *c, char *buf, size_t max)
{
    size_t n = 0;
    while (n + 1 < max) {
        if (libvchan_recv(c, buf + n, 1) != 1)
            return -1;
        if (buf[n++] == '\n')
            break;
    }
    buf[n] = 0;
    return (int)n;
}

int main(int argc, char **argv)
{
    char buf[256], exp[256];
    libvchan_t *c;
    int dom, port, i, count = 3;

    if (argc < 4) {
        fprintf(stderr, "usage: %s server|client <peer-domid> <port> [count]\n", argv[0]);
        return 2;
    }
    dom = atoi(argv[2]);
    port = atoi(argv[3]);
    if (argc > 4)
        count = atoi(argv[4]);
    setvbuf(stdout, NULL, _IOLBF, 0);

    if (!strcmp(argv[1], "server")) {
        c = libvchan_server_init(dom, port, 4096, 4096);
        if (!c) {
            perror("libvchan_server_init");
            return 1;
        }
        printf("vchan-ping: server ready for domain %d port %d\n", dom, port);
        while (libvchan_is_open(c) == VCHAN_WAITING)
            libvchan_wait(c);
        printf("vchan-ping: client connected\n");
        for (;;) {
            int n = recv_line(c, buf, sizeof(buf));
            char *p;
            if (n <= 0)
                break;
            if (strncmp(buf, "ping ", 5)) {
                fprintf(stderr, "vchan-ping: unexpected '%s'\n", buf);
                return 1;
            }
            for (p = buf + 5; *p; p++)
                *p = toupper((unsigned char)*p);
            memcpy(buf, "pong ", 5);
            if (libvchan_send(c, buf, n) != n)
                break;
            printf("vchan-ping: server answered %s", buf);
        }
        printf("vchan-ping: server done (peer closed)\n");
        libvchan_close(c);
        return 0;
    }

    c = libvchan_client_init(dom, port);
    if (!c) {
        perror("libvchan_client_init");
        return 1;
    }
    printf("vchan-ping: connected to domain %d port %d\n", dom, port);
    for (i = 0; i < count; i++) {
        double t0 = now();
        int n = snprintf(buf, sizeof(buf), "ping %d hello-vchan\n", i);
        snprintf(exp, sizeof(exp), "pong %d HELLO-VCHAN\n", i);
        if (libvchan_send(c, buf, n) != n || recv_line(c, buf, sizeof(buf)) <= 0) {
            fprintf(stderr, "vchan-ping: I/O error on round %d\n", i);
            return 1;
        }
        if (strcmp(buf, exp)) {
            fprintf(stderr, "vchan-ping: mismatch: got '%s'\n", buf);
            return 1;
        }
        printf("vchan-ping: round %d ok in %.3f ms: %s", i, (now() - t0) * 1e3, buf);
    }
    libvchan_close(c);
    printf("vchan-ping: OK (%d round trips)\n", count);
    return 0;
}
