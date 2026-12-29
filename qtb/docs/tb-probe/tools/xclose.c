/*
 * xclose.c - politely ask an X window to close (WM_DELETE_WINDOW), the way a
 * window manager's close button does.  There is no window manager in the probe
 * setup (nor inside a Qubes VM), so tbprobe.py uses this for a clean browser
 * shutdown: closing the last window makes Firefox quit and flush its profile.
 *
 * Build: gcc -O2 -o xclose xclose.c -lX11      Usage: xclose [-d :N] 0xWINDOW
 */
#include <X11/Xlib.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

int main(int argc, char **argv)
{
    const char *dname = NULL;
    int opt;
    while ((opt = getopt(argc, argv, "d:")) != -1)
        if (opt == 'd')
            dname = optarg;
    if (optind >= argc) {
        fprintf(stderr, "usage: xclose [-d display] window-id\n");
        return 2;
    }
    Display *dpy = XOpenDisplay(dname);
    if (!dpy) {
        fprintf(stderr, "xclose: cannot open display\n");
        return 1;
    }
    Window w = (Window)strtoul(argv[optind], NULL, 0);
    XEvent ev;
    memset(&ev, 0, sizeof ev);
    ev.xclient.type = ClientMessage;
    ev.xclient.window = w;
    ev.xclient.message_type = XInternAtom(dpy, "WM_PROTOCOLS", False);
    ev.xclient.format = 32;
    ev.xclient.data.l[0] = (long)XInternAtom(dpy, "WM_DELETE_WINDOW", False);
    ev.xclient.data.l[1] = CurrentTime;
    XSendEvent(dpy, w, False, NoEventMask, &ev);
    XSync(dpy, False);
    XCloseDisplay(dpy);
    return 0;
}
