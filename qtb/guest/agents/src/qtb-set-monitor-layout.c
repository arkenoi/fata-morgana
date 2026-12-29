/*
 * qtb-set-monitor-layout: the qubes.SetMonitorLayout service.
 *
 * dom0 calls the service right after it started the GUI daemon for a qube
 * and again whenever its monitors change.  stdin carries one line per
 * monitor:
 *
 *     width height x y [width_mm height_mm]
 *
 * The stock tool (qubes-gui-agent-linux, qubes-set-monitor-layout) is a
 * bash script that runs xrandr about six times and cvt once per monitor.
 * This is the same procedure with one X connection:
 *
 *   - monitor i goes to the driver's virtual output DUMMY<i>;
 *   - its mode is called QB<width>x<height>; if the server has no mode of
 *     that name it is created with the timings "cvt width height" prints
 *     (libxcvt, 60 Hz) and added to the output;
 *   - the physical size, when given, is stored in the output's WIDTH_MM and
 *     HEIGHT_MM properties (the driver reports it to clients, which is how
 *     HiDPI scaling reaches the applications);
 *   - then everything is applied the way "xrandr --output ... --mode ...
 *     --pos ... --output ... --off" applies it: under a server grab, CRTCs
 *     that are switched off or would not fit are disabled, the screen is
 *     resized to the bounding box, and each CRTC is configured;
 *   - a final full RandR query makes the server re-detect its outputs: the
 *     driver reports an output as connected only after its first mode set,
 *     and clients learn about it from that probe.
 *
 * Exit status: 0 applied, 1 refused or failed (nothing or not everything
 * was changed; the reason is on stderr).
 */
#define _GNU_SOURCE
#include <errno.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#include <X11/Xatom.h>
#include <X11/Xlib.h>
#include <X11/extensions/Xrandr.h>
#include <libxcvt/libxcvt.h>

/* The service has no DISPLAY of its own; the stock tool also fixes it. */
#define DISPLAY_NAME  ":0"
#define OUTPUT_PREFIX "DUMMY"
/* DUMMY_MAX_SCREENS in the driver. */
#define MAX_MONITORS  16
#define MAX_INPUT     4096
/* The driver's limits (xf86CrtcSetSizeRange in dummy_driver.c). */
#define MIN_DIM       64
#define MAX_DIM       32767

struct monitor {
    unsigned w, h, x, y;
    unsigned w_mm, h_mm;      /* 0: not given */
    RROutput output;
    RRCrtc crtc;
    RRMode mode;
};

static int x_error_seen;

static int on_x_error(Display *dpy, XErrorEvent *ev)
{
    char text[128];

    XGetErrorText(dpy, ev->error_code, text, sizeof(text));
    fprintf(stderr, "qubes.SetMonitorLayout: X error: %s (request %d.%d)\n",
            text, ev->request_code, ev->minor_code);
    x_error_seen = 1;
    return 0;
}

/* Parse stdin; returns the number of monitors or -1. */
static int read_layout(struct monitor *mon)
{
    static char buf[MAX_INPUT + 1];
    size_t have = 0;
    char *line, *save = NULL;
    int count = 0;

    for (;;) {
        ssize_t n = read(STDIN_FILENO, buf + have, sizeof(buf) - have);

        if (n < 0) {
            if (errno == EINTR)
                continue;
            perror("qubes.SetMonitorLayout: stdin");
            return -1;
        }
        if (n == 0)
            break;
        have += (size_t)n;
        if (have == sizeof(buf)) {
            fprintf(stderr, "qubes.SetMonitorLayout: input too long\n");
            return -1;
        }
    }
    buf[have] = '\0';
    if (strlen(buf) != have) {
        fprintf(stderr, "qubes.SetMonitorLayout: NUL byte in input\n");
        return -1;
    }

    for (line = strtok_r(buf, "\n", &save); line; line = strtok_r(NULL, "\n", &save)) {
        struct monitor *m;
        int fields;

        if (line[strspn(line, " \t\r")] == '\0')
            continue;
        if (count == MAX_MONITORS) {
            fprintf(stderr, "qubes.SetMonitorLayout: more than %d monitors\n", MAX_MONITORS);
            return -1;
        }
        m = &mon[count];
        memset(m, 0, sizeof(*m));
        /* Further fields are ignored, as the stock tool's "read" does. */
        fields = sscanf(line, "%u %u %u %u %u %u", &m->w, &m->h, &m->x, &m->y, &m->w_mm, &m->h_mm);
        if (fields < 4 ||
            m->w < MIN_DIM || m->w > MAX_DIM || m->h < MIN_DIM || m->h > MAX_DIM ||
            m->x > MAX_DIM - m->w || m->y > MAX_DIM - m->h ||
            m->w_mm > 65535 || m->h_mm > 65535) {
            fprintf(stderr, "qubes.SetMonitorLayout: bad line \"%s\"\n", line);
            return -1;
        }
        if (fields < 6)
            m->w_mm = m->h_mm = 0;
        count++;
    }
    if (count == 0)
        fprintf(stderr, "qubes.SetMonitorLayout: empty layout\n");
    return count > 0 ? count : -1;
}

/* The server may still be starting when dom0 calls; the stock tool waits
 * for it without limit, this one for ten seconds. */
static Display *open_display(void)
{
    const struct timespec nap = { .tv_sec = 0, .tv_nsec = 100 * 1000 * 1000 };
    int attempt;

    for (attempt = 0; attempt < 100; attempt++) {
        Display *dpy = XOpenDisplay(DISPLAY_NAME);

        if (dpy)
            return dpy;
        nanosleep(&nap, NULL);
    }
    return NULL;
}

/* Find the mode by name or create it with CVT timings. */
static RRMode get_mode(Display *dpy, Window root, XRRScreenResources *res,
                       const struct monitor *m)
{
    struct libxcvt_mode_info *cvt;
    XRRModeInfo info;
    char name[32];
    RRMode id;
    int len, i, extra;

    len = snprintf(name, sizeof(name), "QB%ux%u", m->w, m->h);
    for (i = 0; i < res->nmode; i++)
        if (res->modes[i].nameLength == (unsigned)len &&
            memcmp(res->modes[i].name, name, (size_t)len) == 0)
            return res->modes[i].id;

    cvt = libxcvt_gen_mode_info((int)m->w, (int)m->h, 60.0, false, false);
    if (!cvt)
        return None;
    /* CVT works on widths that are multiples of 8 and rounds others down;
     * with the stock tool a 1366 pixel wide monitor therefore gets a 1360
     * pixel wide screen.  Here the mode has the size dom0 asked for: the
     * few pixels are added to the active part and to the total, blanking
     * and pixel clock stay as computed. */
    extra = (int)m->w - (int)cvt->hdisplay;
    memset(&info, 0, sizeof(info));
    info.width = m->w;
    info.height = cvt->vdisplay;
    info.dotClock = (unsigned long)cvt->dot_clock * 1000;
    info.hSyncStart = (unsigned)((int)cvt->hsync_start + extra);
    info.hSyncEnd = (unsigned)((int)cvt->hsync_end + extra);
    info.hTotal = (unsigned)((int)cvt->htotal + extra);
    info.vSyncStart = cvt->vsync_start;
    info.vSyncEnd = cvt->vsync_end;
    info.vTotal = cvt->vtotal;
    info.modeFlags = cvt->mode_flags;
    info.name = name;
    info.nameLength = (unsigned)len;
    free(cvt);
    id = XRRCreateMode(dpy, root, &info);
    XSync(dpy, False);
    return x_error_seen ? None : id;
}

static int mode_size(const XRRScreenResources *res, RRMode id, unsigned *w, unsigned *h)
{
    int i;

    for (i = 0; i < res->nmode; i++)
        if (res->modes[i].id == id) {
            *w = res->modes[i].width;
            *h = res->modes[i].height;
            return 0;
        }
    return -1;
}

/* Map DUMMY<n> names to outputs and their CRTCs. */
static int find_outputs(Display *dpy, XRRScreenResources *res,
                        RROutput *outputs, RRCrtc *crtcs)
{
    int i, found = 0;

    for (i = 0; i < MAX_MONITORS; i++) {
        outputs[i] = None;
        crtcs[i] = None;
    }
    for (i = 0; i < res->noutput; i++) {
        XRROutputInfo *oi = XRRGetOutputInfo(dpy, res, res->outputs[i]);
        size_t plen = strlen(OUTPUT_PREFIX);
        unsigned idx;
        char tail;

        if (!oi)
            continue;
        if (strncmp(oi->name, OUTPUT_PREFIX, plen) == 0 &&
            sscanf(oi->name + plen, "%u%c", &idx, &tail) == 1 &&
            idx < MAX_MONITORS && oi->ncrtc > 0) {
            outputs[idx] = res->outputs[i];
            /* Each virtual output can use exactly one CRTC. */
            crtcs[idx] = oi->crtcs[0];
            found++;
        }
        XRRFreeOutputInfo(oi);
    }
    return found;
}

static int disable_crtc(Display *dpy, XRRScreenResources *res, RRCrtc crtc)
{
    return XRRSetCrtcConfig(dpy, res, crtc, CurrentTime, 0, 0, None, RR_Rotate_0, NULL, 0)
           == RRSetConfigSuccess ? 0 : -1;
}

int main(void)
{
    static struct monitor mon[MAX_MONITORS];
    RROutput outputs[MAX_MONITORS];
    RRCrtc crtcs[MAX_MONITORS];
    XRRScreenResources *res;
    Display *dpy;
    Window root;
    Atom width_mm, height_mm;
    unsigned fb_w = 0, fb_h = 0;
    int fb_w_mm, fb_h_mm, screen;
    int count, i, ev_base, err_base, failed = 0;
    double dpi;

    count = read_layout(mon);
    if (count < 0)
        return 1;

    dpy = open_display();
    if (!dpy) {
        fprintf(stderr, "qubes.SetMonitorLayout: cannot open display %s\n", DISPLAY_NAME);
        return 1;
    }
    XSetErrorHandler(on_x_error);
    screen = DefaultScreen(dpy);
    root = RootWindow(dpy, screen);
    if (!XRRQueryExtension(dpy, &ev_base, &err_base) || !(res = XRRGetScreenResources(dpy, root))) {
        fprintf(stderr, "qubes.SetMonitorLayout: no RandR\n");
        return 1;
    }
    if (find_outputs(dpy, res, outputs, crtcs) == 0) {
        fprintf(stderr, "qubes.SetMonitorLayout: no %s outputs\n", OUTPUT_PREFIX);
        return 1;
    }

    /* Phase 1: modes, physical sizes.  Nothing visible changes yet. */
    width_mm = XInternAtom(dpy, "WIDTH_MM", False);
    height_mm = XInternAtom(dpy, "HEIGHT_MM", False);
    for (i = 0; i < count; i++) {
        struct monitor *m = &mon[i];

        if (outputs[i] == None) {
            fprintf(stderr, "qubes.SetMonitorLayout: no output %s%d\n", OUTPUT_PREFIX, i);
            return 1;
        }
        m->output = outputs[i];
        m->crtc = crtcs[i];
        m->mode = get_mode(dpy, root, res, m);
        if (m->mode == None) {
            fprintf(stderr, "qubes.SetMonitorLayout: cannot create mode %ux%u\n", m->w, m->h);
            return 1;
        }
        XRRAddOutputMode(dpy, m->output, m->mode);
        if (m->w_mm && m->h_mm) {
            long value = (long)m->w_mm;

            XRRChangeOutputProperty(dpy, m->output, width_mm, XA_INTEGER, 32,
                                    PropModeReplace, (unsigned char *)&value, 1);
            value = (long)m->h_mm;
            XRRChangeOutputProperty(dpy, m->output, height_mm, XA_INTEGER, 32,
                                    PropModeReplace, (unsigned char *)&value, 1);
        }
        if (m->x + m->w > fb_w)
            fb_w = m->x + m->w;
        if (m->y + m->h > fb_h)
            fb_h = m->y + m->h;
    }
    XSync(dpy, False);
    if (x_error_seen)
        return 1;

    /* The new modes are only in a fresh copy of the resources. */
    XRRFreeScreenResources(res);
    res = XRRGetScreenResourcesCurrent(dpy, root);
    if (!res) {
        fprintf(stderr, "qubes.SetMonitorLayout: cannot re-read RandR resources\n");
        return 1;
    }

    /* Like xrandr: the screen keeps its resolution in dots per inch. */
    dpi = DisplayHeightMM(dpy, screen) > 0
          ? 25.4 * DisplayHeight(dpy, screen) / DisplayHeightMM(dpy, screen) : 96.0;
    fb_w_mm = (int)(25.4 * fb_w / dpi);
    fb_h_mm = (int)(25.4 * fb_h / dpi);

    /* Phase 2: apply.  The grab keeps clients from seeing the steps. */
    XGrabServer(dpy);
    for (i = 0; i < MAX_MONITORS; i++) {
        XRRCrtcInfo *ci;
        int off;

        if (crtcs[i] == None)
            continue;
        ci = XRRGetCrtcInfo(dpy, res, crtcs[i]);
        if (!ci)
            continue;
        /* Off: not part of the layout, or reaching outside the new screen
         * (the server refuses to shrink a screen under an active CRTC). */
        off = ci->mode != None &&
              (i >= count || ci->x + (int)ci->width > (int)fb_w || ci->y + (int)ci->height > (int)fb_h);
        XRRFreeCrtcInfo(ci);
        if (off && disable_crtc(dpy, res, crtcs[i]) != 0)
            failed = 1;
    }
    if ((int)fb_w != DisplayWidth(dpy, screen) || (int)fb_h != DisplayHeight(dpy, screen))
        XRRSetScreenSize(dpy, root, (int)fb_w, (int)fb_h, fb_w_mm, fb_h_mm);
    for (i = 0; i < count; i++) {
        struct monitor *m = &mon[i];
        unsigned mw, mh;

        if (mode_size(res, m->mode, &mw, &mh) != 0 || mw != m->w || mh != m->h) {
            fprintf(stderr, "qubes.SetMonitorLayout: mode for monitor %d is not %ux%u\n", i, m->w, m->h);
            failed = 1;
            continue;
        }
        if (XRRSetCrtcConfig(dpy, res, m->crtc, CurrentTime, (int)m->x, (int)m->y,
                             m->mode, RR_Rotate_0, &m->output, 1) != RRSetConfigSuccess) {
            fprintf(stderr, "qubes.SetMonitorLayout: cannot configure %s%d\n", OUTPUT_PREFIX, i);
            failed = 1;
        }
    }
    XUngrabServer(dpy);
    XSync(dpy, False);
    XRRFreeScreenResources(res);

    /* Full query: the server probes its outputs and announces newly
     * connected ones (the stock tool's last "xrandr --query"). */
    res = XRRGetScreenResources(dpy, root);
    if (res)
        XRRFreeScreenResources(res);
    XCloseDisplay(dpy);
    return failed || x_error_seen ? 1 : 0;
}
