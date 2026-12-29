/*
 * qtb-rpc -- the small qrexec services of DESIGN.md section 4, in one static
 * program. /etc/qubes-rpc/<service> are symlinks to it; the name it is
 * called by selects the behaviour:
 *
 *   qubes.SuspendPre, qubes.SuspendPost,
 *   qubes.SuspendPreAll, qubes.SuspendPostAll   nothing to prepare: exit 0
 *   qubes.VMShell, qubes.VMRootShell            debug mode: exec /bin/sh;
 *                                               otherwise exit 126
 *   qubes.WaitForNetworkUplink                  network mode "tcp": configure
 *                                               eth0 and wait for its carrier;
 *                                               other modes: exit 0
 *
 * dom0 calls qubes.WaitForNetworkUplink (as root, 10 s timeout) after it has
 * attached a network interface to a running qube, e.g. when the tor qube was
 * restarted: the old eth0 and everything configured on it are gone and a new
 * eth0 appears. Exit status: 0 done, 1 configuration error, 3 no interface
 * or no carrier in time (3 is what the stock service uses).
 */
#include "common.h"
#include "net.h"
#include "qdb.h"

#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <string.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

/* dom0 gives up after 10 s (qubes/vm/mix/net.py); answer before that. */
#define UPLINK_DEADLINE_MS   8000
#define UPLINK_POLL_MS       20
#define MULTIREAD_TIMEOUT_MS 2000

static void pause_ms(int ms)
{
    struct timespec ts = { .tv_sec = ms / 1000, .tv_nsec = (ms % 1000) * 1000000L };

    /* A short sleep only delays the next look. */
    (void)nanosleep(&ts, NULL);
}

/* The address and gateway as dom0 has them now: it writes the keys before
 * it calls this service. Falls back to what qtb-init saw at boot. */
static void current_addresses(const struct qdb *boot, const char **ip, const char **gw)
{
    static const char *const argv[] = { QUBESDB_MULTIREAD, "/", NULL };
    static char *const envp[] = { NULL };
    static char text[262144];
    static struct qdb now;
    pid_t pid;
    ssize_t n = run_capture(argv, envp, text, sizeof(text), MULTIREAD_TIMEOUT_MS, &pid);

    /* Its output is complete (or it is too late): the command is no longer
     * needed, and waiting for it must not be able to outlast our deadline. */
    if (pid > 0 && (kill(pid, SIGKILL) < 0 || waitpid(pid, NULL, 0) < 0))
        log_event("warn", "what=qubesdb-read-cleanup errno=%d", errno);
    *ip = qdb_get(boot, QDB_IP);
    *gw = qdb_get(boot, QDB_GATEWAY);
    if (n <= 0) {
        log_event("warn", "what=qubesdb-read-failed using=boot-values");
        return;
    }
    qdb_parse(&now, text);
    if (qdb_get(&now, QDB_IP) && qdb_get(&now, QDB_GATEWAY)) {
        *ip = qdb_get(&now, QDB_IP);
        *gw = qdb_get(&now, QDB_GATEWAY);
    }
}

static int wait_for_network_uplink(void)
{
    static char boot_text[65536];
    static struct qdb boot;
    uint64_t start = mono_ns(), deadline = start + UPLINK_DEADLINE_MS * NSEC_PER_MSEC;
    const char *mode, *ip, *gw, *boot_gw, *step;
    char shown[64];

    if (read_small_file(QTB_QDB_FILE, boot_text, sizeof(boot_text)) < 0) {
        log_event("net-uplink", "result=error what=no-boot-config errno=%d", errno);
        return 1;
    }
    qdb_parse_file(&boot, boot_text);
    mode = qdb_get(&boot, QDB_NET);
    if (!mode || strcmp(mode, "tcp") != 0)
        return 0;

    current_addresses(&boot, &ip, &gw);
    if (!ip || !gw) {
        log_event("net-uplink", "result=error what=no-address");
        return 1;
    }
    /* qtb-socks was started with the gateway address of boot time and is
     * not restarted here. */
    boot_gw = qdb_get(&boot, QDB_GATEWAY);
    if (!boot_gw || strcmp(boot_gw, gw) != 0) {
        sanitize(shown, sizeof(shown), gw);
        log_event("warn", "what=gateway-changed-since-boot now=%s", shown);
    }

    /* The new interface is probed by the kernel asynchronously. */
    while (net_ifindex(QTB_UPLINK_IF) == 0) {
        if (mono_ns() >= deadline) {
            log_event("net-uplink", "result=timeout what=no-interface");
            return 3;
        }
        pause_ms(UPLINK_POLL_MS);
    }
    if (net_configure(QTB_UPLINK_IF, ip, gw, &step) < 0) {
        log_event("net-uplink", "result=error what=%s errno=%d", step, errno);
        return 1;
    }
    while (!net_carrier(QTB_UPLINK_IF)) {
        if (mono_ns() >= deadline) {
            log_event("net-uplink", "result=timeout what=no-carrier");
            return 3;
        }
        pause_ms(UPLINK_POLL_MS);
    }
    log_event("net-uplink", "result=ok ms=%llu",
              (unsigned long long)((mono_ns() - start) / NSEC_PER_MSEC));
    return 0;
}

int main(int argc, char **argv)
{
    static char shell[] = "/bin/sh";
    char *shell_argv[] = { shell, NULL };
    const char *path = argc > 0 ? argv[0] : "";
    const char *name = strrchr(path, '/');

    name = name ? name + 1 : path;
    /* Root services report to the console; for the others the open fails
     * and logging is off, which is fine: they have nothing to say. */
    log_init("rpc", open("/dev/console", O_WRONLY | O_NOCTTY | O_CLOEXEC | O_APPEND));

    if (strcmp(name, "qubes.SuspendPre") == 0 || strcmp(name, "qubes.SuspendPost") == 0 ||
        strcmp(name, "qubes.SuspendPreAll") == 0 || strcmp(name, "qubes.SuspendPostAll") == 0)
        return 0;
    if (strcmp(name, "qubes.VMShell") == 0 || strcmp(name, "qubes.VMRootShell") == 0) {
        if (!path_exists(QTB_DEBUG_FILE))
            return 126;
        execv(shell, shell_argv);
        return 127;
    }
    if (strcmp(name, "qubes.WaitForNetworkUplink") == 0)
        return wait_for_network_uplink();
    return 64;
}
