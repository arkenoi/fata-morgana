/*
 * xshot: one X connection that takes pictures of a window on request.
 * TEST ONLY, part of test/native.
 *
 * Reads commands from stdin, answers each with one line on stdout; times are
 * CLOCK_MONOTONIC seconds, the clock of the guest's milestone lines.
 *
 *   shot WINDOW FILE            write the window's pixels (32 bits each, blue
 *                               first, no header) to FILE
 *       -> shot <begin> <end> <width> <height>
 *   wait WINDOW X Y RRGGBB MS   poll one pixel of the window every 2 ms
 *       -> color <time>   or   timeout <time>
 *   (an X error or a window that is gone)
 *       -> error <time>
 *
 * The window's own content is read, not the root window's: the agent
 * redirects every top-level window to a pixmap of its own (Composite), and
 * that pixmap is what a GUI daemon shows. Being connected all the time, the
 * program takes a picture without the cost of a start and a connection.
 */
#define _GNU_SOURCE
#include <X11/Xlib.h>
#include <X11/Xutil.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static int x_failed;

static int on_error(Display *dpy, XErrorEvent *ev)
{
    (void)dpy;
    (void)ev;
    x_failed = 1;
    return 0;
}

static double now(void)
{
    struct timespec ts;

    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0)
        return 0;
    return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

static XImage *grab(Display *dpy, Window w, int x, int y, unsigned width, unsigned height)
{
    XImage *im = XGetImage(dpy, w, x, y, width, height, AllPlanes, ZPixmap);

    if (im && im->bits_per_pixel != 32) {
        fprintf(stderr, "xshot: %d bits per pixel, 32 expected\n", im->bits_per_pixel);
        exit(1);
    }
    return im;
}

static int save(const XImage *im, const char *path)
{
    FILE *f = fopen(path, "we");
    int y, ok = f != NULL;

    for (y = 0; ok && y < im->height; y++)
        ok = fwrite(im->data + (size_t)y * (size_t)im->bytes_per_line, 4,
                    (size_t)im->width, f) == (size_t)im->width;
    if (f && fclose(f) != 0)
        ok = 0;
    if (!ok)
        fprintf(stderr, "xshot: %s: %s\n", path, strerror(errno));
    return ok;
}

static int shot(Display *dpy, Window w, const char *path)
{
    XWindowAttributes a;
    double begin = now(), end;
    XImage *im;
    int ok;

    if (!XGetWindowAttributes(dpy, w, &a) || x_failed)
        return 0;
    im = grab(dpy, w, 0, 0, (unsigned)a.width, (unsigned)a.height);
    end = now();
    if (!im)
        return 0;
    ok = save(im, path) && !x_failed;
    if (ok)
        printf("shot %.6f %.6f %d %d\n", begin, end, a.width, a.height);
    XDestroyImage(im);
    return ok;
}

static int wait_color(Display *dpy, Window w, int x, int y, unsigned long color, long ms)
{
    const struct timespec nap = { .tv_nsec = 2000000 };
    double limit = now() + (double)ms / 1000;

    for (;;) {
        XImage *im = grab(dpy, w, x, y, 1, 1);
        unsigned long pixel;
        double t = now();

        if (!im || x_failed)
            return 0;
        pixel = XGetPixel(im, 0, 0) & 0xffffff;
        XDestroyImage(im);
        if (pixel == color) {
            printf("color %.6f\n", t);
            return 1;
        }
        if (t >= limit) {
            printf("timeout %.6f\n", t);
            return 1;
        }
        (void)nanosleep(&nap, NULL);
    }
}

int main(void)
{
    Display *dpy = XOpenDisplay(NULL);
    char line[4096], path[3900];

    if (!dpy) {
        fprintf(stderr, "xshot: cannot open the display\n");
        return 1;
    }
    XSetErrorHandler(on_error);
    if (setvbuf(stdout, NULL, _IOLBF, 0) != 0)
        return 1;
    printf("connected %.6f\n", now());
    while (fgets(line, sizeof(line), stdin)) {
        unsigned long w, color;
        int x, y, ok = 0;
        long ms;

        x_failed = 0;
        if (sscanf(line, "shot %lx %3899s", &w, path) == 2)
            ok = shot(dpy, w, path);
        else if (sscanf(line, "wait %lx %d %d %lx %ld", &w, &x, &y, &color, &ms) == 5)
            ok = wait_color(dpy, w, x, y, color, ms);
        else
            fprintf(stderr, "xshot: unknown command: %s", line);
        if (!ok)
            printf("error %.6f\n", now());
    }
    XCloseDisplay(dpy);
    return 0;
}
