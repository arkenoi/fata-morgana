/*
 * xflood.c -- an ordinary X client that makes the GUI agent do the same thing
 * many times, to see whether its log or its memory grows. TEST ONLY: it is
 * never part of an image.
 *
 *   xflood WHAT COUNT        (DISPLAY selects the server)
 *
 *   selection     SelectionRequest events for a target the agent does not
 *                 know, an atom with a name of 60000 bytes
 *   toggle        _NET_WM_STATE messages about an own window that ask for
 *                 the same atom to be toggled, which the agent refuses
 *   net-wm-name   _NET_WM_NAME set on an own window with the wrong type
 *   wm-name       WM_NAME set to nothing
 *   xembed-info   _XEMBED_INFO set to nothing
 *   notify        SelectionNotify events for a selection the agent has not
 *                 asked for, with an empty property as the "answer"
 *
 * After every BATCH events the client asks the agent something it answers
 * (the list of targets it supports) and waits for that: otherwise events
 * would pile up in the agent's Xlib, which keeps the memory of the longest
 * queue it ever had. Prints one line and exits 0, or says what went wrong and
 * exits 1; an X error ends it through Xlib's default handler.
 */
#include <X11/Xatom.h>
#include <X11/Xlib.h>
#include <X11/Xutil.h>
#include <poll.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#define NAME_LEN 60000
#define BATCH    50
#define ANSWER_S 60     /* emulated machines are slow */

static Display *dpy;
static Window own, agent;
static Atom targets, ping;

__attribute__((noreturn)) static void die(const char *what)
{
    fprintf(stderr, "xflood: %s\n", what);
    exit(1);
}

static long long now_ms(void)
{
    struct timespec ts;

    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0)
        die("clock_gettime");
    return ts.tv_sec * 1000LL + ts.tv_nsec / 1000000;
}

static void request_selection(Window to, Atom selection, Atom target)
{
    XEvent e = { 0 };

    e.xselectionrequest.type = SelectionRequest;
    e.xselectionrequest.owner = to;
    e.xselectionrequest.requestor = own;
    e.xselectionrequest.selection = selection;
    e.xselectionrequest.target = target;
    e.xselectionrequest.property = ping;
    if (!XSendEvent(dpy, to, False, NoEventMask, &e))
        die("XSendEvent");
}

/* Wait for the answer to a request for the targets; returns the selection
 * it was made for. Answers to anything else are dropped. */
static Atom answer(void)
{
    long long deadline = now_ms() + ANSWER_S * 1000LL;
    struct pollfd p = { .fd = ConnectionNumber(dpy), .events = POLLIN };
    XEvent e;

    XFlush(dpy);
    for (;;) {
        while (XPending(dpy)) {
            XNextEvent(dpy, &e);
            if (e.type == SelectionNotify && e.xselection.target == targets)
                return e.xselection.selection;
        }
        if (now_ms() > deadline || poll(&p, 1, 1000) < 0)
            die("the agent does not answer");
    }
}

/* The agent's own window is the child of the root that answers. The atom
 * number in the question says which one that was: the agent repeats it. */
static void find_agent(void)
{
    Window root, parent, *children;
    unsigned count, i;
    Atom which;

    if (!XQueryTree(dpy, DefaultRootWindow(dpy), &root, &parent, &children, &count))
        die("XQueryTree");
    if (count > XA_LAST_PREDEFINED)
        die("too many windows");
    for (i = 0; i < count; i++)
        if (children[i] != own)
            request_selection(children[i], i + 1, targets);
    which = answer();
    if (which < 1 || which > count)
        die("strange answer");
    agent = children[which - 1];
    XFree(children);
}

static void send_toggle(Atom state, Atom name)
{
    XEvent e = { 0 };

    e.xclient.type = ClientMessage;
    e.xclient.window = own;
    e.xclient.message_type = state;
    e.xclient.format = 32;
    e.xclient.data.l[0] = 2;            /* _NET_WM_STATE_TOGGLE */
    e.xclient.data.l[1] = (long)name;
    if (!XSendEvent(dpy, DefaultRootWindow(dpy), False,
                    SubstructureNotifyMask | SubstructureRedirectMask, &e))
        die("XSendEvent");
}

static void send_notify(Atom property)
{
    XEvent e = { 0 };

    e.xselection.type = SelectionNotify;
    e.xselection.requestor = agent;
    e.xselection.selection = XA_PRIMARY;
    e.xselection.target = XA_STRING;
    e.xselection.property = property;
    if (!XSendEvent(dpy, agent, False, NoEventMask, &e))
        die("XSendEvent");
}

/* Properties of no length are allowed, but not a NULL pointer to them. */
static void set_property(Window w, Atom name, Atom type, int format, int len)
{
    static const unsigned char data[] = "name";

    XChangeProperty(dpy, w, name, type, format, PropModeReplace, data, len);
}

static bool known(const char *what)
{
    static const char *const names[] = {
        "selection", "toggle", "net-wm-name", "wm-name", "xembed-info", "notify"
    };

    for (size_t i = 0; i < sizeof(names) / sizeof(names[0]); i++)
        if (strcmp(what, names[i]) == 0)
            return true;
    return false;
}

int main(int argc, char **argv)
{
    static char name[NAME_LEN + 1];
    const char *what = argc == 3 ? argv[1] : "";
    long count = argc == 3 ? atol(argv[2]) : 0, i;
    Atom big, net_wm_state, net_wm_name, xembed_info, qubes_selection;
    long long start;

    if (count < 1 || !known(what))
        die("usage: xflood selection|toggle|net-wm-name|wm-name|xembed-info|notify COUNT");
    dpy = XOpenDisplay(NULL);
    if (!dpy)
        die("no X server");
    memset(name, 'A', NAME_LEN);
    big = XInternAtom(dpy, name, False);
    targets = XInternAtom(dpy, "TARGETS", False);
    ping = XInternAtom(dpy, "XFLOOD_PING", False);
    net_wm_state = XInternAtom(dpy, "_NET_WM_STATE", False);
    net_wm_name = XInternAtom(dpy, "_NET_WM_NAME", False);
    xembed_info = XInternAtom(dpy, "_XEMBED_INFO", False);
    qubes_selection = XInternAtom(dpy, "QUBES_SELECTION", False);
    own = XCreateSimpleWindow(dpy, DefaultRootWindow(dpy), 0, 0, 100, 100, 0, 0, 0);
    XMapWindow(dpy, own);
    find_agent();
    if (strcmp(what, "notify") == 0)
        set_property(agent, qubes_selection, XA_STRING, 8, 0);

    start = now_ms();
    for (i = 1; i <= count; i++) {
        if (strcmp(what, "selection") == 0)
            request_selection(agent, XA_PRIMARY, big);
        else if (strcmp(what, "toggle") == 0)
            send_toggle(net_wm_state, big);
        else if (strcmp(what, "net-wm-name") == 0)
            set_property(own, net_wm_name, XA_STRING, 8, 4);
        else if (strcmp(what, "wm-name") == 0)
            set_property(own, XA_WM_NAME, XA_STRING, 8, 0);
        else if (strcmp(what, "xembed-info") == 0)
            set_property(own, xembed_info, xembed_info, 32, 0);
        else
            send_notify(qubes_selection);
        if (i % BATCH == 0 || i == count) {
            request_selection(agent, XA_PRIMARY, targets);
            (void)answer();
        }
    }
    printf("xflood %s count=%ld agent-window=0x%lx ms=%lld\n", what, count, agent, now_ms() - start);
    if (XCloseDisplay(dpy) != 0)
        return 1;
    return 0;
}
