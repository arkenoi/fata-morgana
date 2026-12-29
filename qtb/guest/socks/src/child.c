/*
 * qtb-socks: starting qrexec-client-vm, and the per-connection qrexec mode.
 */
#include <errno.h>
#include <signal.h>
#include <spawn.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

#include "qtb-socks.h"

extern char **environ;

/* dom0 policy decides which qube this is; the guest never learns its name. */
#define QREXEC_TARGET "@default"

/*
 * Concurrent qrexec calls in mode qrexec. The qrexec daemon of the target
 * qube has 256 vchan ports, and only every second one can serve calls from
 * qubes started after it: 128 for all of them together (allocate_vchan_port
 * in qubes-core-qrexec daemon/qrexec-daemon.c). One browser must not be able
 * to use up what other qubes need, so it stays well below that.
 */
#define QREXEC_MAX_CALLS 100

/*
 * A spawn that fails (no qrexec-client-vm, no memory, no free pid) fails
 * again at the next attempt, and attempts never end: mode mux retries for
 * as long as the guest runs, mode qrexec tries once per connection of the
 * browser. The console log is kept by dom0, so after this many failures in
 * a row the lines stop (the last one says so) until a spawn works again.
 */
#define SPAWN_QUIET_AFTER 5

static unsigned ncalls;
static unsigned long long total_calls;
static unsigned spawn_failures;

static void log_spawn_failure(const char *service, int err)
{
	/* Counts to one past the threshold and stays there. */
	if (spawn_failures <= SPAWN_QUIET_AFTER)
		spawn_failures++;
	if (cfg.verbose || spawn_failures < SPAWN_QUIET_AFTER)
		logev("spawn-failed", "service=%s errno=%d", service, err);
	else if (spawn_failures == SPAWN_QUIET_AFTER)
		logev("spawn-failed", "service=%s errno=%d quiet=1", service,
		      err);
}

/*
 * Runs "qrexec-client-vm --use-stdin-socket @default <service>" with sock as
 * its stdin. Returns the pid, or -1.
 *
 * --use-stdin-socket makes qrexec-client-vm treat descriptor 0 as one
 * bidirectional socket and pass an end-of-stream from the remote side on
 * with shutdown(SHUT_WR). Without it, it would close its stdout while its
 * stdin still holds the same socket open, and the browser would never see
 * that the remote side has finished sending (libqrexec process_io.c).
 */
pid_t spawn_qrexec(const char *service, int sock)
{
	char *const argv[] = {
		(char *)cfg.qrexec_path, (char *)"--use-stdin-socket",
		(char *)QREXEC_TARGET, (char *)service, NULL,
	};
	posix_spawn_file_actions_t fa;
	posix_spawnattr_t at;
	sigset_t none, dfl;
	pid_t pid = -1;
	int err;

	if (posix_spawn_file_actions_init(&fa) != 0)
		return -1;
	if (posix_spawnattr_init(&at) != 0) {
		if (posix_spawn_file_actions_destroy(&fa) != 0)
			logev("warn", "what=spawn-cleanup");
		return -1;
	}
	/* The child must not inherit this program's blocked signals, nor its
	 * decision to ignore SIGPIPE. Every other descriptor is close-on-exec. */
	err = sigemptyset(&none) != 0 || sigemptyset(&dfl) != 0 ||
	      sigaddset(&dfl, SIGPIPE) != 0;
	if (!err)
		err = posix_spawnattr_setsigmask(&at, &none) != 0 ||
		      posix_spawnattr_setsigdefault(&at, &dfl) != 0 ||
		      posix_spawnattr_setflags(&at, POSIX_SPAWN_SETSIGMASK |
						    POSIX_SPAWN_SETSIGDEF) != 0 ||
		      posix_spawn_file_actions_adddup2(&fa, sock, 0) != 0 ||
		      posix_spawn_file_actions_adddup2(&fa, sock, 1) != 0;
	if (!err) {
		err = posix_spawn(&pid, cfg.qrexec_path, &fa, &at, argv, environ);
		if (err != 0) {
			log_spawn_failure(service, err);
			pid = -1;
		} else {
			spawn_failures = 0;
		}
	}
	if (posix_spawnattr_destroy(&at) != 0 ||
	    posix_spawn_file_actions_destroy(&fa) != 0)
		logev("warn", "what=spawn-cleanup");
	return pid;
}

/* ---- mode qrexec: one qrexec call per client connection ---- */

static void qrexec_start(void)
{
	sandbox_enter(false, true);
}

static bool qrexec_can_accept(void)
{
	return ncalls < QREXEC_MAX_CALLS;
}

static void qrexec_accept(int fd)
{
	pid_t pid = spawn_qrexec("qtb.Socks", fd);

	/* From here the connection belongs to the child alone; nothing of
	 * it passes through this process again. */
	fd_close(fd);
	if (pid < 0)
		return;
	ncalls++;
	total_calls++;
	if (cfg.verbose)
		logev("conn-open", "pid=%d active=%u", (int)pid, ncalls);
}

static bool qrexec_run(void)
{
	return false;
}

static int qrexec_timeout_ms(void)
{
	return -1;
}

static void qrexec_child_exit(pid_t pid, int status)
{
	if (ncalls > 0)
		ncalls--;
	if (cfg.verbose)
		logev("conn-close", "pid=%d status=%d active=%u", (int)pid,
		      WIFEXITED(status) ? WEXITSTATUS(status) :
					  128 + WTERMSIG(status),
		      ncalls);
}

static void qrexec_stop(void)
{
	/* Running calls are left alone: each ends with its connection. */
	logev("stats", "calls=%llu active=%u", total_calls, ncalls);
}

const struct mode_ops qrexec_ops = {
	.start = qrexec_start,
	.can_accept = qrexec_can_accept,
	.accept = qrexec_accept,
	.run = qrexec_run,
	.timeout_ms = qrexec_timeout_ms,
	.child_exit = qrexec_child_exit,
	.stop = qrexec_stop,
};
