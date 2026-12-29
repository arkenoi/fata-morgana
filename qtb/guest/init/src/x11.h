/*
 * x11.h -- the few pieces of the X11 core protocol qtb-session needs, spoken
 * directly on the unix socket so that the program stays static (no Xlib, no
 * xcb). Little-endian byte order is requested from the server, and this code
 * only runs on x86-64, so wire structures are read and written in place.
 *
 * Reference: "X Window System Protocol", X Consortium Standard, version 11.
 */
#ifndef QTB_X11_H
#define QTB_X11_H

#include <stdint.h>

/* Every reply, error and core event starts with a 32-byte unit. */
#define X11_UNIT 32

/* First byte of a unit, with the "sent by SendEvent" bit masked off. */
enum {
    X11_ERROR = 0,
    X11_REPLY = 1,
    X11_DESTROY_NOTIFY = 17,
    X11_UNMAP_NOTIFY = 18,
    X11_MAP_NOTIFY = 19,
    X11_CONFIGURE_NOTIFY = 22,
    X11_GENERIC_EVENT = 35,
};

struct x11 {
    int fd;
    uint32_t root;          /* root window of screen 0 */
    uint16_t width, height; /* size of screen 0 in pixels */
    uint32_t id_base;       /* resource ids this client may allocate: */
    uint32_t id_mask;       /*   id_base | (n & id_mask) */
    uint16_t sequence;      /* sequence number of the last request sent */
};

/*
 * Connect to the server socket and do the connection setup without
 * authorisation data. Returns 0; -1 with errno set if the socket cannot be
 * reached (ENOENT, ECONNREFUSED: the server is not there yet); -2 if the
 * server answered but refused or the exchange was malformed.
 */
int x11_connect(struct x11 *x, const char *socket_path);

/* Send one complete request; `len` is a multiple of 4. Returns the sequence
 * number of the request (1..65535, wrapping), or -1 on a write error. */
int x11_request(struct x11 *x, const void *req, uint32_t len);

/* ChangeWindowAttributes: set the event mask of `window`. */
int x11_select_events(struct x11 *x, uint32_t window, uint32_t event_mask);

/* GetGeometry; the reply carries width and height at offsets 16 and 18. */
int x11_get_geometry(struct x11 *x, uint32_t drawable);

/*
 * Read the next reply, error or event into unit[32]; additional reply data
 * (and the body of generic events) is read and discarded. Blocks. Returns 1,
 * 0 at end of stream, -1 on error.
 */
int x11_read_unit(struct x11 *x, unsigned char unit[X11_UNIT]);

void x11_close(struct x11 *x);

/* Unaligned little-endian field access. */
static inline uint16_t x11_u16(const unsigned char *p)
{
    return (uint16_t)(p[0] | p[1] << 8);
}

static inline uint32_t x11_u32(const unsigned char *p)
{
    return (uint32_t)p[0] | (uint32_t)p[1] << 8 | (uint32_t)p[2] << 16 |
           (uint32_t)p[3] << 24;
}

#define X11_EVENT_MASK_SUBSTRUCTURE_NOTIFY 0x00080000u

#endif
