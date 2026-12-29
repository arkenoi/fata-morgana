/*
 * xwatch.c - timestamp window-map and first-paint events on an X display.
 *
 * Used by tbprobe.py to measure Tor Browser startup without touching the
 * browser: no marionette, no prefs, no extension.  It only observes the X
 * server, which is also what the Qubes GUI agent does.
 *
 * What it does
 *   1. Selects SubstructureNotify on the root window and prints a line for
 *      every CreateNotify / MapNotify / ConfigureNotify / UnmapNotify of a
 *      top-level window.
 *   2. The first mapped, non-override-redirect top-level window that is at
 *      least MINW x MINH becomes "the main window".
 *   3. From then on, every POLL ms it reads a few 1-pixel-high strips of the
 *      root window inside the main window's rectangle:
 *        - "chrome" strips: rows 6,14,...,86 below the top edge (tab strip
 *          and navigation toolbar of a Firefox window without WM frame),
 *        - "content" strips: rows at 30,45,60,75,90 % of the height.
 *      For each band it counts distinct pixel values and hashes the pixels,
 *      and prints a SAMPLE line whenever a hash changes.
 *      "blank" means a band holds exactly one colour.  A freshly mapped
 *      Firefox window is one flat colour; the first real frame of the UI has
 *      many colours in the chrome band (icons, text, separators).
 *
 * Every line starts with CLOCK_MONOTONIC seconds (same clock as Python's
 * time.monotonic()).  If -c CGROUP2_DIR is given, each line also carries the
 * cgroup's cumulative CPU time (cpu.stat usage/user/system, microseconds) and
 * its number of processes at that instant, so "CPU consumed until first
 * paint" needs no extra sampling.
 *
 * Build: gcc -O2 -o xwatch xwatch.c -lX11
 * Usage: xwatch [-d :N] [-i poll_ms] [-t timeout_s] [-w minw] [-h minh] [-c cgroupdir]
 */
#define _GNU_SOURCE
#include <X11/Xlib.h>
#include <X11/Xutil.h>
#include <poll.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

static const char *cgdir = NULL;

static double now(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec + ts.tv_nsec / 1e9;
}

/* Append " cpu_usec=.. user_usec=.. sys_usec=.. nprocs=.." from the cgroup. */
static void cg_suffix(char *buf, size_t len)
{
    buf[0] = 0;
    if (!cgdir)
        return;
    char path[512], line[256];
    long long usage = -1, user = -1, sys = -1;
    int nprocs = 0;
    snprintf(path, sizeof path, "%s/cpu.stat", cgdir);
    FILE *f = fopen(path, "r");
    if (f) {
        while (fgets(line, sizeof line, f)) {
            sscanf(line, "usage_usec %lld", &usage);
            sscanf(line, "user_usec %lld", &user);
            sscanf(line, "system_usec %lld", &sys);
        }
        fclose(f);
    }
    snprintf(path, sizeof path, "%s/cgroup.procs", cgdir);
    f = fopen(path, "r");
    if (f) {
        while (fgets(line, sizeof line, f))
            nprocs++;
        fclose(f);
    }
    snprintf(buf, len, " cpu_usec=%lld user_usec=%lld sys_usec=%lld nprocs=%d",
             usage, user, sys, nprocs);
}

static int xerr(Display *d, XErrorEvent *e)
{
    (void)d; (void)e;   /* windows may vanish under us; ignore */
    return 0;
}

#define MAXCOL 256
struct band { unsigned ncol; uint64_t hash; };

/* Read `n` rows (absolute root coordinates) of width w at x and summarise. */
static int sample_band(Display *dpy, Window root, int x, int w, const int *rows, int n,
                       struct band *out)
{
    uint32_t cols[MAXCOL];
    unsigned ncol = 0;
    uint64_t h = 1469598103934665603ULL;
    for (int r = 0; r < n; r++) {
        XImage *im = XGetImage(dpy, root, x, rows[r], w, 1, AllPlanes, ZPixmap);
        if (!im)
            return -1;
        for (int i = 0; i < w; i++) {
            uint32_t p = (uint32_t)XGetPixel(im, i, 0) & 0xffffff;
            h = (h ^ p) * 1099511628211ULL;
            unsigned k;
            for (k = 0; k < ncol; k++)
                if (cols[k] == p)
                    break;
            if (k == ncol && ncol < MAXCOL)
                cols[ncol++] = p;
        }
        XDestroyImage(im);
    }
    out->ncol = ncol;
    out->hash = h;
    return 0;
}

int main(int argc, char **argv)
{
    const char *dname = NULL;
    int poll_ms = 10, minw = 300, minh = 200, opt;
    double timeout = 120;
    while ((opt = getopt(argc, argv, "d:i:t:w:h:c:")) != -1) {
        switch (opt) {
        case 'd': dname = optarg; break;
        case 'i': poll_ms = atoi(optarg); break;
        case 't': timeout = atof(optarg); break;
        case 'w': minw = atoi(optarg); break;
        case 'h': minh = atoi(optarg); break;
        case 'c': cgdir = optarg; break;
        default:
            fprintf(stderr, "usage: xwatch [-d dpy] [-i poll_ms] [-t timeout_s] [-w minw] [-h minh] [-c cgroupdir]\n");
            return 2;
        }
    }
    Display *dpy = XOpenDisplay(dname);
    if (!dpy) {
        fprintf(stderr, "xwatch: cannot open display\n");
        return 1;
    }
    XSetErrorHandler(xerr);
    Window root = DefaultRootWindow(dpy);
    int sw = DisplayWidth(dpy, DefaultScreen(dpy)), sh = DisplayHeight(dpy, DefaultScreen(dpy));
    XSelectInput(dpy, root, SubstructureNotifyMask);
    XSync(dpy, False);
    setvbuf(stdout, NULL, _IOLBF, 0);

    char cg[256];
    double t_start = now();
    cg_suffix(cg, sizeof cg);
    printf("%.6f READY screen=%dx%d%s\n", t_start, sw, sh, cg);

    Window mainw = None;
    int mx = 0, my = 0, mw = 0, mh = 0;
    struct band last_c = {0, 0}, last_p = {0, 0};
    int have_last = 0;
    struct pollfd pfd = { ConnectionNumber(dpy), POLLIN, 0 };

    while (now() - t_start < timeout) {
        while (XPending(dpy)) {
            XEvent ev;
            XNextEvent(dpy, &ev);
            double t = now();
            cg_suffix(cg, sizeof cg);
            if (ev.type == CreateNotify && ev.xcreatewindow.parent == root) {
                XCreateWindowEvent *e = &ev.xcreatewindow;
                printf("%.6f CREATE win=0x%lx geom=%dx%d+%d+%d or=%d%s\n", t, e->window,
                       e->width, e->height, e->x, e->y, e->override_redirect, cg);
            } else if (ev.type == MapNotify && ev.xmap.event == root) {
                XWindowAttributes a;
                memset(&a, 0, sizeof a);
                XGetWindowAttributes(dpy, ev.xmap.window, &a);
                printf("%.6f MAP win=0x%lx geom=%dx%d+%d+%d or=%d%s\n", t, ev.xmap.window,
                       a.width, a.height, a.x, a.y, ev.xmap.override_redirect, cg);
                if (mainw == None && !ev.xmap.override_redirect && a.width >= minw && a.height >= minh) {
                    mainw = ev.xmap.window;
                    mx = a.x; my = a.y; mw = a.width; mh = a.height;
                    printf("%.6f MAINWIN win=0x%lx geom=%dx%d+%d+%d%s\n", t, mainw, mw, mh, mx, my, cg);
                }
            } else if (ev.type == ConfigureNotify && ev.xconfigure.event == root) {
                XConfigureEvent *e = &ev.xconfigure;
                printf("%.6f CONFIGURE win=0x%lx geom=%dx%d+%d+%d%s\n", t, e->window,
                       e->width, e->height, e->x, e->y, cg);
                if (e->window == mainw) {
                    mx = e->x; my = e->y; mw = e->width; mh = e->height;
                }
            } else if (ev.type == UnmapNotify && ev.xunmap.event == root) {
                printf("%.6f UNMAP win=0x%lx%s\n", t, ev.xunmap.window, cg);
            } else if (ev.type == DestroyNotify && ev.xdestroywindow.event == root) {
                printf("%.6f DESTROY win=0x%lx%s\n", t, ev.xdestroywindow.window, cg);
                if (ev.xdestroywindow.window == mainw)
                    mainw = None;
            }
        }
        if (mainw != None) {
            /* clip the window rectangle to the screen */
            int x0 = mx < 0 ? 0 : mx, x1 = mx + mw > sw ? sw : mx + mw;
            int y0 = my < 0 ? 0 : my, y1 = my + mh > sh ? sh : my + mh;
            int w = x1 - x0, h = y1 - y0;
            if (w > 16 && h > 100) {
                int crow[11], prow[5], nc = 0, np = 0;
                for (int y = 6; y <= 86 && y < h; y += 8)
                    crow[nc++] = y0 + y;
                static const int pct[5] = {30, 45, 60, 75, 90};
                for (int i = 0; i < 5; i++)
                    prow[np++] = y0 + h * pct[i] / 100;
                struct band c, p;
                if (sample_band(dpy, root, x0, w, crow, nc, &c) == 0 &&
                    sample_band(dpy, root, x0, w, prow, np, &p) == 0) {
                    if (!have_last || c.hash != last_c.hash || p.hash != last_p.hash) {
                        double t = now();
                        cg_suffix(cg, sizeof cg);
                        printf("%.6f SAMPLE chrome_colors=%u content_colors=%u chrome_hash=%016llx content_hash=%016llx%s\n",
                               t, c.ncol, p.ncol, (unsigned long long)c.hash,
                               (unsigned long long)p.hash, cg);
                        last_c = c; last_p = p; have_last = 1;
                    }
                }
            }
        }
        poll(&pfd, 1, poll_ms);
    }
    printf("%.6f TIMEOUT\n", now());
    return 0;
}
