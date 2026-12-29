/*
 * qtb-ready [timeout_s] -- block until the session reports readiness
 * (DESIGN.md section 4).
 *
 *   exit 0   /run/qtb/session/ready exists
 *   exit 1   /run/qtb/session/failed exists
 *   timeout  exit 0 if the GUI agent is ready for X clients
 *            (/run/qtb/gui-started exists), else 1
 *
 * The timeout is, in this order: the argument; the qubesdb entry
 * /vm-config/qtb-ready-timeout (seconds, 1 to 86400) as qtb-init wrote it
 * to /run/qtb/qdb; 45 seconds.
 *
 * This is the preload checkpoint: dom0 pauses a preloaded disposable when
 * the qrexec service qubes.WaitForRunningSystem returns. Installed a second
 * and third time (symlinks) as that service and as qubes.WaitForSession;
 * under those names the argument, which then comes from the caller of the
 * service, is ignored.
 */
#include "common.h"
#include "qdb.h"

#include <errno.h>
#include <poll.h>
#include <string.h>
#include <sys/inotify.h>
#include <unistd.h>

#define DEFAULT_TIMEOUT_S 45
/* Re-check interval when inotify is not available. */
#define FALLBACK_POLL_MS  50

/*
 * The configured timeout. dom0 can call this service as soon as the qrexec
 * agent runs, which is before qtb-init has asked qubesdb; so the question
 * "is there a snapshot yet" is asked again on every wake-up until there is
 * one. Returns false while there is none. A value outside the bounds is
 * ignored (qtb-init has said so in the log).
 */
static bool configured_timeout(long *timeout_s)
{
    static char text[65536];
    static struct qdb db;

    if (read_small_file(QTB_QDB_FILE, text, sizeof(text)) < 0)
        return false;
    qdb_parse_file(&db, text);
    if (!parse_decimal(qdb_get(&db, QDB_READY_TIMEOUT), QDB_READY_TIMEOUT_MIN,
                       QDB_READY_TIMEOUT_MAX, timeout_s))
        *timeout_s = DEFAULT_TIMEOUT_S;
    return true;
}

int main(int argc, char **argv)
{
    const char *name = argc > 0 ? strrchr(argv[0], '/') : NULL;
    uint64_t start = mono_ns();
    long timeout_s = DEFAULT_TIMEOUT_S;
    bool settled = false, watching;
    int ifd;

    name = name ? name + 1 : (argc > 0 ? argv[0] : "");
    if (strcmp(name, "qtb-ready") == 0 && argc > 1) {
        if (argc > 2 || !parse_decimal(argv[1], 0, QDB_READY_TIMEOUT_MAX, &timeout_s)) {
            static const char usage[] = "usage: qtb-ready [timeout_s]\n";

            /* Nothing more can be done if stderr is gone as well. */
            if (write(STDERR_FILENO, usage, sizeof(usage) - 1) < 0)
                return 2;
            return 2;
        }
        settled = true;
    }

    /* The watches are set before the first look, so a file created in
     * between still produces an event. qtb-init creates the directories
     * before it starts the qrexec agent; without them we fall back to
     * polling. The second watch is for the snapshot, which is moved into
     * place. */
    ifd = inotify_init1(IN_CLOEXEC | IN_NONBLOCK);
    watching = ifd >= 0 &&
               inotify_add_watch(ifd, QTB_SESSION_DIR, IN_CREATE | IN_MOVED_TO) >= 0 &&
               inotify_add_watch(ifd, QTB_RUN_DIR, IN_MOVED_TO) >= 0;

    for (;;) {
        struct pollfd p = { .fd = watching ? ifd : -1, .events = POLLIN };
        char events[1024];
        uint64_t now, deadline;
        int wait_ms;

        if (path_exists(QTB_READY_FILE))
            return 0;
        if (path_exists(QTB_FAILED_FILE))
            return 1;
        if (!settled)
            settled = configured_timeout(&timeout_s);
        /* Counted from the start whenever the value becomes known: a
         * shorter configured timeout may already be over. */
        deadline = start + (uint64_t)timeout_s * NSEC_PER_SEC;
        now = mono_ns();
        if (now >= deadline)
            break;
        wait_ms = (int)((deadline - now) / NSEC_PER_MSEC) + 1;
        if (!watching && wait_ms > FALLBACK_POLL_MS)
            wait_ms = FALLBACK_POLL_MS;
        if (poll(&p, 1, wait_ms) > 0) {
            /* Only the wake-up matters; the files are checked by name. */
            while (read(ifd, events, sizeof(events)) > 0)
                continue;
        }
    }
    /* No verdict from the session in time: a qube whose GUI agent is ready
     * for clients counts as started (the browser may be slow), one without
     * does not. */
    return path_exists(QTB_GUI_STARTED_FILE) ? 0 : 1;
}
