/*
 * xprobe: what the tests need to ask an X server, as one small client.
 *
 *   xprobe ready        wait (up to 60 s) until the server answers, then
 *                       print "qtb <CLOCK_MONOTONIC s> agents-test
 *                       x-accepting uid=<uid>": the moment a client that
 *                       was waiting on the socket gets its connection
 *   xprobe info         "uid=<uid> screen=<W>x<H> mm=<W>x<H> depth=<D>"
 *   xprobe map [S]      create a 200x100 window, map it, wait until the
 *                       server reports it mapped and viewable; "mapped
 *                       id=0x... viewable=1"; then keep it for S seconds
 *   xprobe keymap       "layout=<names from _XKB_RULES_NAMES> key29=<keysym
 *                       name of the key right of T>": the keysym is "y" on
 *                       a US keyboard and "z" on a German one, so it shows
 *                       what the server's keymap really is, not what a
 *                       property claims.
 *
 * The display is $DISPLAY.  Exit status 0 only if everything asked for was
 * obtained.
 */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#include <X11/XKBlib.h>
#include <X11/Xatom.h>
#include <X11/Xlib.h>
#include <X11/Xutil.h>

/* evdev key code of the key right of "T" (AD06), plus the X offset of 8. */
#define KEYCODE_AD06 29

static long long now_us(void)
{
    struct timespec ts;

    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0)
        return 0;
    return (long long)ts.tv_sec * 1000000LL + ts.tv_nsec / 1000;
}

/* Connecting fails while the socket does not exist and blocks while the
 * server is still initialising, so the first success is the moment the
 * server starts serving clients. */
static Display *open_when_ready(void)
{
    const struct timespec nap = { .tv_sec = 0, .tv_nsec = 500 * 1000 };
    long long start = now_us(), now;
    Display *dpy;

    while (!(dpy = XOpenDisplay(NULL))) {
        if (now_us() - start > 60 * 1000000LL)
            return NULL;
        nanosleep(&nap, NULL);
    }
    now = now_us();
    printf("qtb %lld.%06lld agents-test x-accepting uid=%u\n",
           now / 1000000, now % 1000000, (unsigned)getuid());
    fflush(stdout);
    return dpy;
}

static int cmd_info(Display *dpy)
{
    int s = DefaultScreen(dpy);

    printf("uid=%u screen=%dx%d mm=%dx%d depth=%d\n", (unsigned)getuid(),
           DisplayWidth(dpy, s), DisplayHeight(dpy, s),
           DisplayWidthMM(dpy, s), DisplayHeightMM(dpy, s), DefaultDepth(dpy, s));
    return 0;
}

static int cmd_map(Display *dpy, unsigned hold_seconds)
{
    int s = DefaultScreen(dpy);
    XWindowAttributes attr;
    XEvent ev;
    Window w;

    w = XCreateSimpleWindow(dpy, RootWindow(dpy, s), 10, 10, 200, 100, 0,
                            BlackPixel(dpy, s), WhitePixel(dpy, s));
    XSelectInput(dpy, w, StructureNotifyMask);
    XStoreName(dpy, w, "xprobe");
    XMapWindow(dpy, w);
    /* Nobody redirects the map request (no window manager in this image),
     * so the notification follows at once; a server that never sends it
     * leaves this client blocked, and the test's timeout reports it. */
    do {
        XNextEvent(dpy, &ev);
    } while (ev.type != MapNotify);
    if (!XGetWindowAttributes(dpy, w, &attr))
        return 1;
    printf("mapped id=0x%lx viewable=%d size=%dx%d uid=%u\n", w,
           attr.map_state == IsViewable, attr.width, attr.height, (unsigned)getuid());
    fflush(stdout);
    /* Lets a test look at the server while the window exists. */
    sleep(hold_seconds);
    return attr.map_state == IsViewable ? 0 : 1;
}

static int cmd_keymap(Display *dpy)
{
    Atom prop = XInternAtom(dpy, "_XKB_RULES_NAMES", True);
    unsigned char *data = NULL;
    unsigned long nitems = 0, left, i;
    const char *name;
    Atom type;
    KeySym sym;
    int format;

    printf("layout=");
    if (prop != None &&
        XGetWindowProperty(dpy, DefaultRootWindow(dpy), prop, 0, 1024, False, XA_STRING,
                           &type, &format, &nitems, &left, &data) == Success && data) {
        /* rules\0model\0layout\0variant\0options\0 */
        for (i = 0; i < nitems; i++)
            putchar(data[i] ? data[i] : '|');
        XFree(data);
    }
    sym = XkbKeycodeToKeysym(dpy, KEYCODE_AD06, 0, 0);
    name = sym == NoSymbol ? NULL : XKeysymToString(sym);
    printf(" key29=%s\n", name ? name : "none");
    return name ? 0 : 1;
}

int main(int argc, char **argv)
{
    Display *dpy;
    int rc;

    if (argc != 2 && !(argc == 3 && strcmp(argv[1], "map") == 0)) {
        fprintf(stderr, "usage: xprobe ready|info|map [seconds]|keymap\n");
        return 2;
    }
    dpy = strcmp(argv[1], "ready") == 0 ? open_when_ready() : XOpenDisplay(NULL);
    if (!dpy) {
        fprintf(stderr, "xprobe: cannot open display (uid %u)\n", (unsigned)getuid());
        return 1;
    }
    if (strcmp(argv[1], "ready") == 0)
        rc = 0;
    else if (strcmp(argv[1], "info") == 0)
        rc = cmd_info(dpy);
    else if (strcmp(argv[1], "map") == 0)
        rc = cmd_map(dpy, argc == 3 ? (unsigned)atoi(argv[2]) : 0);
    else if (strcmp(argv[1], "keymap") == 0)
        rc = cmd_keymap(dpy);
    else
        rc = 2;
    XCloseDisplay(dpy);
    return rc;
}
