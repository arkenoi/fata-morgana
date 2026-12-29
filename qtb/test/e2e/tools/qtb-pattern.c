/*
 * qtb-pattern - stand-in for the browser in GUI tests.
 *
 *   qtb-pattern [-g WxH+X+Y] [-t TITLE] [-l LOGFILE]
 *
 * Maps one top-level window and paints the pattern of pattern.h into it.
 * Every key press advances the colour of the top-left cell, every button
 * press that of the bottom-right cell.  All events are appended to LOGFILE
 * (default: stdout) as
 *
 *     <CLOCK_MONOTONIC s.us> <event> [key=value ...]
 *
 * so a test can read back over qrexec what reached the client and when.
 * The program exits when the window is closed (WM_DELETE_WINDOW).
 */
#define _GNU_SOURCE
#include <X11/Xatom.h>
#include <X11/Xlib.h>
#include <X11/Xutil.h>
#include <X11/keysym.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#include "pattern.h"

static FILE *log_file;

static void die(const char *msg)
{
    fprintf(stderr, "qtb-pattern: %s\n", msg);
    exit(1);
}

__attribute__((format(printf, 1, 2)))
static void logline(const char *fmt, ...)
{
    struct timespec ts;
    va_list ap;

    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0)
        die("clock_gettime failed");
    fprintf(log_file, "%lld.%06ld ", (long long)ts.tv_sec, ts.tv_nsec / 1000);
    va_start(ap, fmt);
    vfprintf(log_file, fmt, ap);
    va_end(ap);
    fputc('\n', log_file);
    /* The log is read from another process while we run. */
    if (fflush(log_file) != 0)
        die("cannot write the log");
}

/* Position of the lowest set bit of a visual's colour mask. */
static int mask_shift(unsigned long mask)
{
    int s = 0;

    if (!mask)
        die("visual has an empty colour mask");
    while (!(mask & 1)) {
        mask >>= 1;
        s++;
    }
    return s;
}

/* 0xRRGGBB -> pixel value of an 8-bit-per-channel TrueColor visual. */
static unsigned long rgb_to_pixel(const Visual *v, uint32_t rgb)
{
    return ((unsigned long)((rgb >> 16) & 0xff) << mask_shift(v->red_mask)) |
           ((unsigned long)((rgb >> 8) & 0xff) << mask_shift(v->green_mask)) |
           ((unsigned long)(rgb & 0xff) << mask_shift(v->blue_mask));
}

static void paint(Display *dpy, Window win, GC gc, const Visual *vis,
                  int w, int h, unsigned keys, unsigned buttons)
{
    for (int row = 0; row < PAT_ROWS; row++) {
        for (int col = 0; col < PAT_COLS; col++) {
            int x0 = pat_edge(col, PAT_COLS, w), x1 = pat_edge(col + 1, PAT_COLS, w);
            int y0 = pat_edge(row, PAT_ROWS, h), y1 = pat_edge(row + 1, PAT_ROWS, h);

            XSetForeground(dpy, gc, rgb_to_pixel(vis, pat_cell_colour(col, row, keys, buttons)));
            XFillRectangle(dpy, win, gc, x0, y0, (unsigned)(x1 - x0), (unsigned)(y1 - y0));
        }
    }
    XFlush(dpy);
}

int main(int argc, char **argv)
{
    const char *geometry = "800x600+100+80", *title = "qtb-pattern", *logpath = NULL;
    int opt, x = 0, y = 0;
    unsigned int w = 0, h = 0, keys = 0, buttons = 0;

    while ((opt = getopt(argc, argv, "g:t:l:")) != -1) {
        switch (opt) {
        case 'g': geometry = optarg; break;
        case 't': title = optarg; break;
        case 'l': logpath = optarg; break;
        default:
            fprintf(stderr, "usage: qtb-pattern [-g WxH+X+Y] [-t TITLE] [-l LOGFILE]\n");
            return 2;
        }
    }
    log_file = logpath ? fopen(logpath, "a") : stdout;
    if (!log_file)
        die("cannot open the log file");

    int gmask = XParseGeometry(geometry, &x, &y, &w, &h);
    if (!(gmask & WidthValue) || !(gmask & HeightValue) || w < PAT_COLS * 8 || h < PAT_ROWS * 8)
        die("bad geometry (need at least 64x48)");

    Display *dpy = XOpenDisplay(NULL);
    if (!dpy)
        die("cannot open the display");
    int scr = DefaultScreen(dpy);
    Visual *vis = DefaultVisual(dpy, scr);
    if (vis->class != TrueColor || DefaultDepth(dpy, scr) < 24)
        die("need a TrueColor visual of depth 24 or more");

    XSetWindowAttributes swa = {
        .background_pixel = BlackPixel(dpy, scr),
        .event_mask = ExposureMask | KeyPressMask | ButtonPressMask | StructureNotifyMask,
    };
    Window win = XCreateWindow(dpy, RootWindow(dpy, scr), x, y, w, h, 0, CopyFromParent,
                               InputOutput, CopyFromParent, CWBackPixel | CWEventMask, &swa);
    /* Without a window manager the position hint is what places the window. */
    XSizeHints hints = { .flags = USPosition | USSize, .x = x, .y = y, .width = (int)w, .height = (int)h };
    XClassHint cls = { .res_name = (char *)"qtb-pattern", .res_class = (char *)"QtbPattern" };
    XSetWMNormalHints(dpy, win, &hints);
    XSetClassHint(dpy, win, &cls);
    XStoreName(dpy, win, title);
    Atom wm_delete = XInternAtom(dpy, "WM_DELETE_WINDOW", False);
    if (!XSetWMProtocols(dpy, win, &wm_delete, 1))
        die("XSetWMProtocols failed");
    GC gc = XCreateGC(dpy, win, 0, NULL);

    logline("start geometry=%ux%u+%d+%d title=%s", w, h, x, y, title);
    XMapWindow(dpy, win);

    int painted = 0;
    for (;;) {
        XEvent ev;

        XNextEvent(dpy, &ev);
        switch (ev.type) {
        case MapNotify:
            logline("mapped window=0x%lx", win);
            break;
        case ConfigureNotify:
            if ((unsigned)ev.xconfigure.width != w || (unsigned)ev.xconfigure.height != h) {
                w = (unsigned)ev.xconfigure.width;
                h = (unsigned)ev.xconfigure.height;
                logline("resized geometry=%ux%u", w, h);
            }
            break;
        case Expose:
            if (ev.xexpose.count != 0)
                break;
            paint(dpy, win, gc, vis, (int)w, (int)h, keys, buttons);
            /* A round trip: the server has executed the fills before we say so. */
            XSync(dpy, False);
            logline(painted ? "repainted" : "painted");
            painted = 1;
            break;
        case KeyPress:
            keys++;
            logline("key n=%u keycode=%u keysym=0x%lx state=0x%x", keys, ev.xkey.keycode,
                    XLookupKeysym(&ev.xkey, 0), ev.xkey.state);
            paint(dpy, win, gc, vis, (int)w, (int)h, keys, buttons);
            break;
        case ButtonPress:
            buttons++;
            logline("button n=%u button=%u x=%d y=%d", buttons, ev.xbutton.button,
                    ev.xbutton.x, ev.xbutton.y);
            paint(dpy, win, gc, vis, (int)w, (int)h, keys, buttons);
            break;
        case ClientMessage:
            if ((Atom)ev.xclient.data.l[0] == wm_delete) {
                logline("closed");
                XCloseDisplay(dpy);
                return 0;
            }
            break;
        default:
            break;
        }
    }
}
