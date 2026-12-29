/*
 * qtb-xprobe - look at an X display from a test script.
 *
 *   qtb-xprobe list
 *       One line per viewable top-level window:
 *           id=0x... geometry=WxH+X+Y override=0|1 name=<WM_NAME>
 *
 *   qtb-xprobe watch [-n NAME] [-m WxH] [-t SECONDS]
 *                    [-p KEYS,BUTTONS | -c COLOURS | -f RRGGBB,PERCENT]
 *       Wait until a viewable top-level window exists whose title (_NET_WM_NAME
 *       or WM_NAME) contains NAME (any window without -n) and that is at least WxH large; print
 *           mapped t=<CLOCK_MONOTONIC> id=0x... geometry=WxH+X+Y name=...
 *       With -p go on waiting until the screen shows the qtb-pattern image
 *       for those counter values inside that window; print
 *           content-ok t=<CLOCK_MONOTONIC> polls=<n>
 *       For windows whose picture is not known in advance, a grid of 64x48
 *       points of the window is looked at instead:
 *         -c  wait until they have at least COLOURS different colours (a
 *             window that was mapped but never painted has one);
 *         -f  wait until at least PERCENT of them have the colour RRGGBB
 *             (a page with a known background).
 *       Exit 0, or 1 after SECONDS (default 60) with a line saying how far
 *       it got.  The waiting is done in this process because starting one
 *       process per poll would dominate the times on an emulated machine.
 *
 *   qtb-xprobe pattern [-d] (-w ID | -n NAME) KEYS,BUTTONS
 *       One check of the pattern; prints the first mismatch.  Exit 0 or 1.
 *
 *   qtb-xprobe hash [-d] (-w ID | -n NAME)
 *       Print "hash=<fnv1a-64 of the RGB bytes> geometry=WxH+X+Y".
 *       The same picture gives the same hash on any TrueColor server, so
 *       the value from the guest can be compared with the one from dom0.
 *
 *   qtb-xprobe close (-w ID | -n NAME)
 *       Ask the window to close the way a window manager does when its
 *       close button is clicked: a WM_PROTOCOLS message WM_DELETE_WINDOW.
 *       Exit 1 if there is no such window or it does not take the message.
 *
 *   qtb-xprobe shot [-d] [-w ID | -n NAME] FILE
 *       Write a binary PPM; the whole screen without -w/-n.
 *
 * Pixels are read from the root window at the window's position ("what the
 * screen shows").  With -d they are read from the window itself, which is
 * what a redirected (composited) window holds even when it is covered.
 */
#define _GNU_SOURCE
#include <X11/Xatom.h>
#include <X11/Xlib.h>
#include <X11/Xutil.h>
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#include "pattern.h"

struct target {
    Window id;
    int x, y, w, h;         /* position in root coordinates */
    int override_redirect;
    char name[256];
};

struct opts {
    const char *name;       /* substring of WM_NAME, or NULL */
    Window id;              /* explicit window, or None */
    int min_w, min_h;
    double timeout;
    int direct;             /* read the window instead of the root */
    enum { WANT_NOTHING, WANT_PATTERN, WANT_COLOURS, WANT_FILL } want;
    unsigned keys, buttons; /* WANT_PATTERN */
    unsigned colours;       /* WANT_COLOURS: at least this many */
    unsigned fill_rgb, fill_percent;    /* WANT_FILL */
};

/* The sample grid of -c and -f. */
#define GRID_COLS 64
#define GRID_ROWS 48

static Display *dpy;
static Window root;
static int x_error_seen;

static void die(const char *msg)
{
    fprintf(stderr, "qtb-xprobe: %s\n", msg);
    exit(2);
}

/* Windows come and go while we look at them; an error only means "retry". */
static int on_x_error(Display *d, XErrorEvent *e)
{
    (void)d;
    (void)e;
    x_error_seen = 1;
    return 0;
}

static double now(void)
{
    struct timespec ts;

    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0)
        die("clock_gettime failed");
    return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

static void nap_ms(long ms)
{
    struct timespec ts = { ms / 1000, (ms % 1000) * 1000000L };

    /* An early wake-up by a signal only shortens one poll interval. */
    while (nanosleep(&ts, &ts) != 0 && errno == EINTR)
        ;
}

/*
 * Copy the window's title into buf; returns 0 if it has none.
 *
 * XFetchName() is not enough: it only accepts WM_NAME of type STRING, and
 * the Qubes GUI daemon writes titles as UTF8_STRING (and _NET_WM_NAME).
 * The bytes are taken as they are; the test titles are ASCII.
 */
static int window_name(Window w, char *buf, size_t len)
{
    const Atom props[2] = { XInternAtom(dpy, "_NET_WM_NAME", False), XA_WM_NAME };

    buf[0] = '\0';
    for (int i = 0; i < 2; i++) {
        Atom type = None;
        int format = 0;
        unsigned long nitems = 0, left = 0;
        unsigned char *data = NULL;

        x_error_seen = 0;
        if (XGetWindowProperty(dpy, w, props[i], 0, (long)(len / 4), False, AnyPropertyType,
                               &type, &format, &nitems, &left, &data) != Success || x_error_seen)
            continue;
        if (data && format == 8 && nitems > 0)
            snprintf(buf, len, "%.*s", (int)nitems, (const char *)data);
        if (data)
            XFree(data);
        if (buf[0])
            return 1;
    }
    return 0;
}

/*
 * Depth-first search for a window with a matching WM_NAME below (and
 * including) w.  A reparenting window manager puts the named client window
 * one or two levels below the top-level frame.
 */
static Window find_named(Window w, const char *want, int depth, char *name, size_t len)
{
    Window r, parent, *kids = NULL, found = None;
    unsigned int n = 0;

    if (window_name(w, name, len) && (!want || strstr(name, want)))
        return w;
    if (depth == 0 || !XQueryTree(dpy, w, &r, &parent, &kids, &n))
        return None;
    for (unsigned int i = 0; i < n && found == None; i++)
        found = find_named(kids[i], want, depth - 1, name, len);
    if (kids)
        XFree(kids);
    return found;
}

/* Fill t from a window id; returns 0 if it is gone or not viewable. */
static int describe(Window w, struct target *t)
{
    XWindowAttributes a;
    Window child;

    x_error_seen = 0;
    if (!XGetWindowAttributes(dpy, w, &a) || x_error_seen)
        return 0;
    if (a.class != InputOutput || a.map_state != IsViewable)
        return 0;
    if (!XTranslateCoordinates(dpy, w, root, 0, 0, &t->x, &t->y, &child) || x_error_seen)
        return 0;
    t->id = w;
    t->w = a.width;
    t->h = a.height;
    t->override_redirect = a.override_redirect;
    return 1;
}

/* Call fn for every viewable top-level window; stop when fn returns nonzero. */
static int for_each_toplevel(const struct opts *o, int (*fn)(const struct target *, void *), void *arg)
{
    Window r, parent, *kids = NULL;
    unsigned int n = 0;
    int stop = 0;

    if (!XQueryTree(dpy, root, &r, &parent, &kids, &n))
        return 0;
    for (unsigned int i = 0; i < n && !stop; i++) {
        struct target t = { 0 };
        XWindowAttributes a;
        Window named;

        x_error_seen = 0;
        if (!XGetWindowAttributes(dpy, kids[i], &a) || x_error_seen || a.map_state != IsViewable)
            continue;
        named = find_named(kids[i], o->name, 3, t.name, sizeof(t.name));
        if (named == None) {
            /* Unnamed windows are listed, but never match a -n request. */
            if (o->name)
                continue;
            named = kids[i];
            t.name[0] = '\0';
        }
        if (!describe(named, &t) || t.w < o->min_w || t.h < o->min_h)
            continue;
        stop = fn(&t, arg);
    }
    if (kids)
        XFree(kids);
    return stop;
}

static int take_first(const struct target *t, void *arg)
{
    *(struct target *)arg = *t;
    return 1;
}

static int print_one(const struct target *t, void *arg)
{
    (void)arg;
    printf("id=0x%lx geometry=%dx%d+%d+%d override=%d name=%s\n",
           t->id, t->w, t->h, t->x, t->y, t->override_redirect, t->name);
    return 0;
}

/* Resolve -w / -n into a target; returns 0 if there is no such window now. */
static int resolve(const struct opts *o, struct target *t)
{
    if (o->id != None) {
        if (!describe(o->id, t))
            return 0;
        window_name(o->id, t->name, sizeof(t->name));
        return 1;
    }
    return for_each_toplevel(o, take_first, t);
}

/*
 * Fetch the pixels of a target (or of the whole screen if t is NULL).
 * Returns NULL if the server refused, e.g. because the window just went
 * away or reaches beyond the screen.
 */
static XImage *grab(const struct opts *o, const struct target *t)
{
    XImage *img;

    x_error_seen = 0;
    if (!t)
        img = XGetImage(dpy, root, 0, 0, (unsigned)DisplayWidth(dpy, DefaultScreen(dpy)),
                        (unsigned)DisplayHeight(dpy, DefaultScreen(dpy)), AllPlanes, ZPixmap);
    else if (o->direct)
        img = XGetImage(dpy, t->id, 0, 0, (unsigned)t->w, (unsigned)t->h, AllPlanes, ZPixmap);
    else
        img = XGetImage(dpy, root, t->x, t->y, (unsigned)t->w, (unsigned)t->h, AllPlanes, ZPixmap);
    if (img && x_error_seen) {
        XDestroyImage(img);
        img = NULL;
    }
    return img;
}

static int mask_shift(unsigned long mask)
{
    int s = 0;

    if (!mask)
        die("image has an empty colour mask");
    while (!(mask & 1)) {
        mask >>= 1;
        s++;
    }
    return s;
}

/* Where the three channels sit in a pixel value of img. */
struct layout {
    int rs, gs, bs;
};

static struct layout layout_of(const XImage *img)
{
    struct layout l = { mask_shift(img->red_mask), mask_shift(img->green_mask), mask_shift(img->blue_mask) };

    return l;
}

/* Pixel (x,y) of img as 0xRRGGBB (8 bits per channel visuals only). */
static uint32_t rgb_at(XImage *img, const struct layout *l, int x, int y)
{
    unsigned long p = XGetPixel(img, x, y);

    return (uint32_t)((p >> l->rs) & 0xff) << 16 | (uint32_t)((p >> l->gs) & 0xff) << 8 |
           (uint32_t)((p >> l->bs) & 0xff);
}

/*
 * Compare img with the pattern: five sample points per cell (the centre and
 * four points PAT_INSET pixels inside the corners).  Returns the number of
 * cells in which all five match; describes the first bad sample in msg.
 */
static int check_pattern(XImage *img, unsigned keys, unsigned buttons, char *msg, size_t len)
{
    const struct layout l = layout_of(img);
    int good = 0;

    msg[0] = '\0';
    for (int row = 0; row < PAT_ROWS; row++) {
        for (int col = 0; col < PAT_COLS; col++) {
            int x0 = pat_edge(col, PAT_COLS, img->width), x1 = pat_edge(col + 1, PAT_COLS, img->width) - 1;
            int y0 = pat_edge(row, PAT_ROWS, img->height), y1 = pat_edge(row + 1, PAT_ROWS, img->height) - 1;
            const int px[5] = { (x0 + x1) / 2, x0 + PAT_INSET, x1 - PAT_INSET, x0 + PAT_INSET, x1 - PAT_INSET };
            const int py[5] = { (y0 + y1) / 2, y0 + PAT_INSET, y0 + PAT_INSET, y1 - PAT_INSET, y1 - PAT_INSET };
            uint32_t want = pat_cell_colour(col, row, keys, buttons);
            int ok = 1;

            for (int i = 0; i < 5; i++) {
                uint32_t got = rgb_at(img, &l, px[i], py[i]);

                if (got == want)
                    continue;
                ok = 0;
                if (!msg[0])
                    snprintf(msg, len, "cell=%d,%d at=%d,%d got=#%06x want=#%06x",
                             col, row, px[i], py[i], got, want);
            }
            good += ok;
        }
    }
    return good;
}

/* Colours of the grid points, at the centre of each grid cell. */
static void sample_grid(XImage *img, uint32_t out[GRID_COLS * GRID_ROWS])
{
    const struct layout l = layout_of(img);

    for (int row = 0; row < GRID_ROWS; row++)
        for (int col = 0; col < GRID_COLS; col++)
            out[row * GRID_COLS + col] = rgb_at(img, &l, (2 * col + 1) * img->width / (2 * GRID_COLS),
                                                (2 * row + 1) * img->height / (2 * GRID_ROWS));
}

static int cmp_u32(const void *a, const void *b)
{
    uint32_t x = *(const uint32_t *)a, y = *(const uint32_t *)b;

    return (x > y) - (x < y);
}

/*
 * Does img show what the options ask for?  msg says what was seen, for the
 * timeout line and for the log.
 */
static int content_ok(XImage *img, const struct opts *o, char *msg, size_t len)
{
    uint32_t grid[GRID_COLS * GRID_ROWS];
    const unsigned total = GRID_COLS * GRID_ROWS;
    unsigned n = 0;

    if (o->want == WANT_PATTERN) {
        char where[160];
        int good = check_pattern(img, o->keys, o->buttons, where, sizeof(where));

        snprintf(msg, len, "cells=%d/%d %s", good, PAT_COLS * PAT_ROWS, where);
        return good == PAT_COLS * PAT_ROWS;
    }
    sample_grid(img, grid);
    if (o->want == WANT_COLOURS) {
        qsort(grid, total, sizeof(grid[0]), cmp_u32);
        for (unsigned i = 0; i < total; i++)
            n += i == 0 || grid[i] != grid[i - 1];
        snprintf(msg, len, "colours=%u", n);
        return n >= o->colours;
    }
    for (unsigned i = 0; i < total; i++)
        n += grid[i] == o->fill_rgb;
    snprintf(msg, len, "fill=%u%%", n * 100 / total);
    return n * 100 >= o->fill_percent * total;
}

static uint64_t hash_image(XImage *img)
{
    const struct layout l = layout_of(img);
    uint64_t h = 0xcbf29ce484222325ULL;

    for (int y = 0; y < img->height; y++) {
        for (int x = 0; x < img->width; x++) {
            uint32_t rgb = rgb_at(img, &l, x, y);

            for (int i = 16; i >= 0; i -= 8) {
                h ^= (rgb >> i) & 0xff;
                h *= 0x100000001b3ULL;
            }
        }
    }
    return h;
}

static int write_ppm(XImage *img, const char *path)
{
    const struct layout l = layout_of(img);
    FILE *f = fopen(path, "wb");
    unsigned char *line;
    int ok = 1;

    if (!f)
        return 0;
    line = malloc((size_t)img->width * 3);
    if (!line)
        die("out of memory");
    if (fprintf(f, "P6\n%d %d\n255\n", img->width, img->height) < 0)
        ok = 0;
    for (int y = 0; y < img->height && ok; y++) {
        for (int x = 0; x < img->width; x++) {
            uint32_t rgb = rgb_at(img, &l, x, y);

            line[3 * x] = (unsigned char)(rgb >> 16);
            line[3 * x + 1] = (unsigned char)(rgb >> 8);
            line[3 * x + 2] = (unsigned char)rgb;
        }
        if (fwrite(line, 3, (size_t)img->width, f) != (size_t)img->width)
            ok = 0;
    }
    free(line);
    if (fclose(f) != 0)
        ok = 0;
    return ok;
}

static int cmd_watch(const struct opts *o)
{
    struct target t = { 0 };
    double deadline = now() + o->timeout;
    char msg[224] = "";
    int polls = 0;

    while (!resolve(o, &t)) {
        if (now() > deadline) {
            printf("timeout t=%.6f stage=mapped\n", now());
            return 1;
        }
        nap_ms(5);
    }
    printf("mapped t=%.6f id=0x%lx geometry=%dx%d+%d+%d name=%s\n",
           now(), t.id, t.w, t.h, t.x, t.y, t.name);
    if (fflush(stdout) != 0)
        die("cannot write to stdout");
    if (o->want == WANT_NOTHING)
        return 0;

    for (;;) {
        /* The window may still be moved or resized: look it up every time. */
        struct opts by_id = *o;
        XImage *img;

        by_id.id = t.id;
        polls++;
        img = resolve(&by_id, &t) ? grab(o, &t) : NULL;
        if (img) {
            int ok = content_ok(img, o, msg, sizeof(msg));

            XDestroyImage(img);
            if (ok) {
                printf("content-ok t=%.6f polls=%d geometry=%dx%d+%d+%d %s\n",
                       now(), polls, t.w, t.h, t.x, t.y, msg);
                return 0;
            }
        }
        if (now() > deadline) {
            printf("timeout t=%.6f stage=content %s\n", now(), msg);
            return 1;
        }
        nap_ms(5);
    }
}

static int cmd_pattern(const struct opts *o)
{
    struct target t = { 0 };
    char msg[160];
    XImage *img;
    int good;

    if (!resolve(o, &t) || !(img = grab(o, &t))) {
        printf("pattern no-window\n");
        return 1;
    }
    good = check_pattern(img, o->keys, o->buttons, msg, sizeof(msg));
    XDestroyImage(img);
    printf("pattern %s cells=%d/%d geometry=%dx%d+%d+%d %s\n",
           good == PAT_COLS * PAT_ROWS ? "ok" : "MISMATCH", good, PAT_COLS * PAT_ROWS,
           t.w, t.h, t.x, t.y, msg);
    return good == PAT_COLS * PAT_ROWS ? 0 : 1;
}

static int cmd_hash(const struct opts *o)
{
    struct target t = { 0 };
    XImage *img;

    if (!resolve(o, &t) || !(img = grab(o, &t))) {
        printf("hash no-window\n");
        return 1;
    }
    printf("hash=%016llx geometry=%dx%d+%d+%d\n",
           (unsigned long long)hash_image(img), t.w, t.h, t.x, t.y);
    XDestroyImage(img);
    return 0;
}

static int cmd_close(const struct opts *o)
{
    const Atom protocols = XInternAtom(dpy, "WM_PROTOCOLS", False);
    const Atom delete = XInternAtom(dpy, "WM_DELETE_WINDOW", False);
    struct target t = { 0 };
    Atom *offered = NULL;
    XEvent ev = { 0 };
    int n = 0, takes_it = 0;

    if (!resolve(o, &t)) {
        printf("close no-window\n");
        return 1;
    }
    if (XGetWMProtocols(dpy, t.id, &offered, &n)) {
        for (int i = 0; i < n; i++)
            takes_it |= offered[i] == delete;
        XFree(offered);
    }
    if (!takes_it) {
        printf("close id=0x%lx does not take WM_DELETE_WINDOW\n", t.id);
        return 1;
    }
    ev.xclient.type = ClientMessage;
    ev.xclient.window = t.id;
    ev.xclient.message_type = protocols;
    ev.xclient.format = 32;
    ev.xclient.data.l[0] = (long)delete;
    ev.xclient.data.l[1] = CurrentTime;
    x_error_seen = 0;
    if (!XSendEvent(dpy, t.id, False, NoEventMask, &ev))
        die("cannot send the message");
    XSync(dpy, False);
    if (x_error_seen) {
        printf("close id=0x%lx is gone\n", t.id);
        return 1;
    }
    printf("close t=%.6f id=0x%lx\n", now(), t.id);
    return 0;
}

static int cmd_shot(const struct opts *o, const char *path)
{
    struct target t = { 0 };
    int whole = o->id == None && !o->name;
    XImage *img;
    int ok;

    if (!whole && !resolve(o, &t)) {
        fprintf(stderr, "qtb-xprobe: no such window\n");
        return 1;
    }
    img = grab(o, whole ? NULL : &t);
    if (!img) {
        fprintf(stderr, "qtb-xprobe: cannot read the pixels\n");
        return 1;
    }
    ok = write_ppm(img, path);
    XDestroyImage(img);
    if (!ok) {
        fprintf(stderr, "qtb-xprobe: cannot write %s\n", path);
        return 1;
    }
    return 0;
}

static void parse_counters(const char *s, struct opts *o)
{
    if (sscanf(s, "%u,%u", &o->keys, &o->buttons) != 2)
        die("expected KEYS,BUTTONS");
}

int main(int argc, char **argv)
{
    struct opts o = { .timeout = 60.0 };
    const char *cmd = argc > 1 ? argv[1] : "";
    int opt, rc;

    optind = 2;
    while ((opt = getopt(argc, argv, "n:w:m:t:p:c:f:d")) != -1) {
        switch (opt) {
        case 'n': o.name = optarg; break;
        case 'w': o.id = (Window)strtoul(optarg, NULL, 0); break;
        case 'm':
            if (sscanf(optarg, "%dx%d", &o.min_w, &o.min_h) != 2)
                die("expected -m WxH");
            break;
        case 't': o.timeout = strtod(optarg, NULL); break;
        case 'p': o.want = WANT_PATTERN; parse_counters(optarg, &o); break;
        case 'c':
            o.want = WANT_COLOURS;
            if (sscanf(optarg, "%u", &o.colours) != 1)
                die("expected -c COLOURS");
            break;
        case 'f':
            o.want = WANT_FILL;
            if (sscanf(optarg, "%6x,%u", &o.fill_rgb, &o.fill_percent) != 2 || o.fill_percent > 100)
                die("expected -f RRGGBB,PERCENT");
            break;
        case 'd': o.direct = 1; break;
        default: die("unknown option (see the head of qtb-xprobe.c)");
        }
    }

    dpy = XOpenDisplay(NULL);
    if (!dpy)
        die("cannot open the display");
    root = DefaultRootWindow(dpy);
    XSetErrorHandler(on_x_error);

    if (!strcmp(cmd, "list") && optind == argc) {
        for_each_toplevel(&o, print_one, NULL);
        rc = 0;
    } else if (!strcmp(cmd, "watch") && optind == argc) {
        rc = cmd_watch(&o);
    } else if (!strcmp(cmd, "pattern") && optind + 1 == argc) {
        parse_counters(argv[optind], &o);
        rc = cmd_pattern(&o);
    } else if (!strcmp(cmd, "hash") && optind == argc) {
        rc = cmd_hash(&o);
    } else if (!strcmp(cmd, "close") && optind == argc) {
        rc = cmd_close(&o);
    } else if (!strcmp(cmd, "shot") && optind + 1 == argc) {
        rc = cmd_shot(&o, argv[optind]);
    } else {
        die("usage: qtb-xprobe list|watch|pattern|hash|close|shot ... (see the head of qtb-xprobe.c)");
    }
    XCloseDisplay(dpy);
    return rc;
}
