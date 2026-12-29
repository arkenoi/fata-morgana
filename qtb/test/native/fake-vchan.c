/*
 * libvchan-xen.so.1 for test/native: the part of the Qubes vchan API that
 * qubes-gui uses (it is the only program left that uses the library once
 * the others have stand-ins), over a unix socket instead of shared memory
 * and event channels. With it the image's own qubes-gui runs natively, and
 * "a GUI daemon connects" is a connect() to /dev/qtb-native/vchan-6000.sock
 * (guid_stub.py). TEST ONLY.
 *
 * Differences that matter for what is measured: a socket buffer is larger
 * than the 4096-byte rings, so the agent never waits for the other side to
 * make room, and the time an event channel and a xenstore handshake take is
 * absent.
 */
#include <errno.h>
#include <poll.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

#include <libvchan.h>

struct libvchan {
    int listener;       /* -1 once connected */
    int fd;             /* -1 until connected */
    char path[64];
};

libvchan_t *libvchan_server_init(int domain, int port, size_t read_min, size_t write_min)
{
    struct sockaddr_un sa = { .sun_family = AF_UNIX };
    libvchan_t *c = calloc(1, sizeof(*c));

    (void)domain;
    (void)read_min;
    (void)write_min;
    if (!c)
        return NULL;
    c->fd = -1;
    (void)snprintf(c->path, sizeof(c->path), "/dev/qtb-native/vchan-%d.sock", port);
    strcpy(sa.sun_path, c->path);       /* 64 < 108 */
    c->listener = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (c->listener < 0 || (unlink(c->path) != 0 && errno != ENOENT) ||
        bind(c->listener, (struct sockaddr *)&sa, sizeof(sa)) != 0 || listen(c->listener, 1) != 0) {
        perror(c->path);
        if (c->listener >= 0)
            (void)close(c->listener);
        free(c);
        return NULL;
    }
    return c;
}

int libvchan_is_open(libvchan_t *c)
{
    char byte;
    ssize_t n;

    if (c->fd < 0)
        return c->listener < 0 ? VCHAN_DISCONNECTED : VCHAN_WAITING;
    n = recv(c->fd, &byte, 1, MSG_PEEK | MSG_DONTWAIT);
    if (n > 0 || (n < 0 && (errno == EAGAIN || errno == EINTR)))
        return VCHAN_CONNECTED;
    return VCHAN_DISCONNECTED;
}

int libvchan_wait(libvchan_t *c)
{
    if (c->fd >= 0)
        return 0;       /* called after poll() said so: nothing to clear */
    c->fd = accept(c->listener, NULL, NULL);
    if (c->fd < 0)
        return errno == EINTR ? 0 : -1;
    (void)close(c->listener);
    c->listener = -1;
    return 0;
}

EVTCHN libvchan_fd_for_select(libvchan_t *c)
{
    return c->fd >= 0 ? c->fd : c->listener;
}

int libvchan_data_ready(libvchan_t *c)
{
    int n = 0;

    if (c->fd < 0 || ioctl(c->fd, FIONREAD, &n) != 0)
        return 0;
    return n;
}

int libvchan_read(libvchan_t *c, void *data, size_t size)
{
    ssize_t n;

    do {
        n = read(c->fd, data, size);
    } while (n < 0 && errno == EINTR);
    return n > 0 ? (int)n : -1;         /* end of stream is an error here */
}

int libvchan_write(libvchan_t *c, const void *data, size_t size)
{
    ssize_t n;

    do {
        n = send(c->fd, data, size, MSG_NOSIGNAL);
    } while (n < 0 && errno == EINTR);
    return (int)n;
}

int libvchan_send(libvchan_t *c, const void *data, size_t size)
{
    size_t done = 0;

    while (done < size) {
        int n = libvchan_write(c, (const char *)data + done, size - done);

        if (n < 0)
            return -1;
        done += (size_t)n;
    }
    return (int)size;
}

void libvchan_close(libvchan_t *c)
{
    if (c->fd >= 0)
        (void)close(c->fd);
    if (c->listener >= 0)
        (void)close(c->listener);
    free(c);
}
