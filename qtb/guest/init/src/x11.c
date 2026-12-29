/* x11.c -- see x11.h. */
#include "x11.h"

#include <errno.h>
#include <fcntl.h>
#include <stddef.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

/* Core request opcodes used here. */
#define X_CHANGE_WINDOW_ATTRIBUTES 2
#define X_GET_GEOMETRY             14
#define CW_EVENT_MASK              0x00000800u

/* Upper bound for the connection setup data we are willing to read. A real
 * server sends a few kilobytes (vendor string, pixmap formats, screens). */
#define SETUP_MAX 65536

static int read_full(int fd, void *buf, size_t len)
{
    size_t done = 0;

    while (done < len) {
        ssize_t n = read(fd, (char *)buf + done, len - done);

        if (n < 0) {
            if (errno == EINTR)
                continue;
            return -1;
        }
        if (n == 0)
            return 0;
        done += (size_t)n;
    }
    return 1;
}

static int write_full(int fd, const void *buf, size_t len)
{
    size_t done = 0;

    while (done < len) {
        /* MSG_NOSIGNAL: a vanished server must be an error return, not a
         * SIGPIPE. */
        ssize_t n = send(fd, (const char *)buf + done, len - done, MSG_NOSIGNAL);

        if (n < 0) {
            if (errno == EINTR)
                continue;
            return -1;
        }
        done += (size_t)n;
    }
    return 0;
}

static int discard(int fd, size_t len)
{
    char sink[256];

    while (len > 0) {
        size_t chunk = len < sizeof(sink) ? len : sizeof(sink);
        int r = read_full(fd, sink, chunk);

        if (r <= 0)
            return r;
        len -= chunk;
    }
    return 1;
}

int x11_connect(struct x11 *x, const char *socket_path)
{
    /* byte order 'l', protocol 11.0, no authorisation name or data */
    static const unsigned char hello[12] = { 'l', 0, 11, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    static unsigned char setup[SETUP_MAX];
    struct sockaddr_un addr = { .sun_family = AF_UNIX };
    unsigned char head[8];
    size_t len, vendor_len, formats, screen;
    int saved;

    if (strlen(socket_path) >= sizeof(addr.sun_path)) {
        errno = ENAMETOOLONG;
        return -1;
    }
    strcpy(addr.sun_path, socket_path);
    memset(x, 0, sizeof(*x));
    x->fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (x->fd < 0)
        return -1;
    if (connect(x->fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        saved = errno;
        (void)close(x->fd);
        errno = saved;
        return -1;
    }
    if (write_full(x->fd, hello, sizeof(hello)) < 0 ||
        read_full(x->fd, head, sizeof(head)) != 1)
        goto refused;
    /* head[0]: 0 failed, 1 success, 2 authenticate. Bytes 6..7: length of
     * the rest in 4-byte units. */
    len = (size_t)x11_u16(head + 6) * 4;
    if (head[0] != 1 || len < 32 || len > sizeof(setup) ||
        read_full(x->fd, setup, len) != 1)
        goto refused;
    x->id_base = x11_u32(setup + 4);
    x->id_mask = x11_u32(setup + 8);
    vendor_len = x11_u16(setup + 16);
    formats = setup[21];
    /* 32 bytes fixed part, vendor padded to 4, 8 bytes per pixmap format,
     * then the first screen: root window, ..., width and height at +20. */
    screen = 32 + ((vendor_len + 3) & ~(size_t)3) + 8 * formats;
    if (setup[20] < 1 || screen + 24 > len)
        goto refused;
    x->root = x11_u32(setup + screen);
    x->width = x11_u16(setup + screen + 20);
    x->height = x11_u16(setup + screen + 22);
    return 0;
refused:
    (void)close(x->fd);
    x->fd = -1;
    return -2;
}

int x11_request(struct x11 *x, const void *req, uint32_t len)
{
    if (write_full(x->fd, req, len) < 0)
        return -1;
    x->sequence++;
    return x->sequence;
}

static void put_u32(unsigned char *p, uint32_t v)
{
    p[0] = (unsigned char)v;
    p[1] = (unsigned char)(v >> 8);
    p[2] = (unsigned char)(v >> 16);
    p[3] = (unsigned char)(v >> 24);
}

int x11_select_events(struct x11 *x, uint32_t window, uint32_t event_mask)
{
    /* opcode, unused, length in 4-byte units (4), window, value mask, value */
    unsigned char req[16] = { X_CHANGE_WINDOW_ATTRIBUTES, 0, 4, 0 };

    put_u32(req + 4, window);
    put_u32(req + 8, CW_EVENT_MASK);
    put_u32(req + 12, event_mask);
    return x11_request(x, req, sizeof(req));
}

int x11_get_geometry(struct x11 *x, uint32_t drawable)
{
    unsigned char req[8] = { X_GET_GEOMETRY, 0, 2, 0 };

    put_u32(req + 4, drawable);
    return x11_request(x, req, sizeof(req));
}

int x11_read_unit(struct x11 *x, unsigned char unit[X11_UNIT])
{
    int r = read_full(x->fd, unit, X11_UNIT);
    int code;

    if (r <= 0)
        return r;
    code = unit[0] & 0x7f;
    if (code == X11_REPLY || code == X11_GENERIC_EVENT) {
        uint32_t extra = x11_u32(unit + 4);

        /* Nothing we ask for has a large reply; a huge length means the
         * stream is not what we think it is. */
        if (extra > SETUP_MAX / 4) {
            errno = EPROTO;
            return -1;
        }
        r = discard(x->fd, (size_t)extra * 4);
        if (r <= 0)
            return r;
    }
    return 1;
}

void x11_close(struct x11 *x)
{
    if (x->fd >= 0)
        (void)close(x->fd);
    x->fd = -1;
}
