/*
 * qtb-socks: options, listener, activation gate, signals and the event loop.
 */
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/epoll.h>
#include <sys/inotify.h>
#include <sys/prctl.h>
#include <sys/signalfd.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#include "qtb-socks.h"

#define DEFAULT_LISTEN "/run/qtb/socks/socks.sock"
#define DEFAULT_GATE "/run/qtb/activated"
#define DEFAULT_QREXEC "/usr/bin/qrexec-client-vm"
#define DEFAULT_TCP_PORT "9150"

/* Clients accepted per pass of the loop, so that a client that reconnects in
 * a tight loop (as a browser may do while the gate is closed) cannot starve
 * the connections that carry data. */
#define ACCEPT_BURST 64

/* After the process ran out of descriptors or memory in accept(), leave the
 * backlog alone for this long instead of spinning on the same error. */
#define ACCEPT_RETRY_MS 1000

struct config cfg = {
	.listen_path = DEFAULT_LISTEN,
	.gate_path = DEFAULT_GATE,
	.qrexec_path = DEFAULT_QREXEC,
	.port = DEFAULT_TCP_PORT,
};

static const struct mode_ops *ops;
static int epfd = -1;
static struct io listener = { .fd = -1 };
static struct io gate = { .fd = -1 };
static struct io sigs = { .fd = -1 };
static bool gate_open;
static int64_t accept_retry_at;
static uint64_t gated_count;

int64_t now_ms(void)
{
	struct timespec ts;

	if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0)
		abort();
	return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

/* One line in the project's log format, written with a single write() so
 * that lines from different processes on the console never interleave. */
static void vlogev(const char *event, const char *fmt, va_list ap)
{
	char line[512];
	struct timespec ts;
	int n, m;

	if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0)
		abort();
	n = snprintf(line, sizeof(line), "qtb %lld.%06ld socks %s",
		     (long long)ts.tv_sec, ts.tv_nsec / 1000, event);
	if (n < 0 || (size_t)n >= sizeof(line) - 2)
		return;
	if (fmt[0] != '\0') {
		line[n++] = ' ';
		m = vsnprintf(line + n, sizeof(line) - (size_t)n - 1, fmt, ap);
		if (m < 0)
			return;
		n += m;
		if ((size_t)n > sizeof(line) - 2)
			n = (int)sizeof(line) - 2;
	}
	line[n++] = '\n';
	/* Nothing useful can be done if the log itself cannot be written. */
	if (write(STDERR_FILENO, line, (size_t)n) < 0)
		return;
}

void logev(const char *event, const char *fmt, ...)
{
	va_list ap;

	va_start(ap, fmt);
	vlogev(event, fmt, ap);
	va_end(ap);
}

void die(const char *fmt, ...)
{
	va_list ap;

	va_start(ap, fmt);
	vlogev("fatal", fmt, ap);
	va_end(ap);
	exit(1);
}

void io_add(struct io *io, int fd)
{
	struct epoll_event ev = {
		.events = EPOLLIN | EPOLLOUT | EPOLLRDHUP | EPOLLET,
		.data.ptr = io,
	};

	io->fd = fd;
	/* Assume ready: the first read or write corrects it, and a new
	 * connection does not have to wait for a round through epoll. */
	io->rd = true;
	io->wr = true;
	io->hup = false;
	if (epoll_ctl(epfd, EPOLL_CTL_ADD, fd, &ev) != 0)
		die("epoll_ctl: %s", strerror(errno));
}

/*
 * close() that leaves a trace when it fails. EINTR and ECONNRESET are not
 * failures: Linux has released the descriptor in both cases, and the second
 * only says that the peer was gone first.
 */
void fd_close(int fd)
{
	if (close(fd) != 0 && errno != EINTR && errno != ECONNRESET)
		logev("warn", "what=close errno=%d", errno);
}

void io_close(struct io *io)
{
	if (io->fd < 0)
		return;
	/* Closing the last reference removes the descriptor from the epoll
	 * set; no descriptor registered here is ever duplicated. */
	fd_close(io->fd);
	io->fd = -1;
	io->rd = io->wr = io->hup = false;
}

static void usage(void)
{
	static const char text[] =
		"usage: qtb-socks -m <mux|qrexec|tcp> [-H <host> -P <port>]"
		" [-l <listen path>] [-g <gate path>]"
		" [-q <qrexec-client-vm path>] [-v]\n";

	ssize_t ignored = write(STDERR_FILENO, text, sizeof(text) - 1);

	/* The exit status reports the error even if stderr is closed. */
	(void)ignored;
	exit(2);
}

static void parse_args(int argc, char **argv)
{
	bool have_mode = false;
	int c;

	while ((c = getopt(argc, argv, "m:H:P:l:g:q:v")) != -1) {
		switch (c) {
		case 'm':
			if (strcmp(optarg, "mux") == 0)
				cfg.mode = MODE_MUX;
			else if (strcmp(optarg, "qrexec") == 0)
				cfg.mode = MODE_QREXEC;
			else if (strcmp(optarg, "tcp") == 0)
				cfg.mode = MODE_TCP;
			else
				usage();
			have_mode = true;
			break;
		case 'H':
			cfg.host = optarg;
			break;
		case 'P':
			cfg.port = optarg;
			break;
		case 'l':
			cfg.listen_path = optarg;
			break;
		case 'g':
			cfg.gate_path = optarg;
			break;
		case 'q':
			cfg.qrexec_path = optarg;
			break;
		case 'v':
			cfg.verbose = true;
			break;
		default:
			usage();
		}
	}
	if (!have_mode || optind != argc)
		usage();
	if (cfg.mode == MODE_TCP && cfg.host == NULL)
		usage();
}

/*
 * Descriptors 0 to 2 must be taken: a client socket that landed on one of
 * them would be mistaken for standard input or output by the code that
 * hands sockets to qrexec-client-vm, and log lines would go to a client.
 */
static void stdio_setup(void)
{
	int fd;

	for (fd = 0; fd <= 2; fd++) {
		if (fcntl(fd, F_GETFD) != -1 || errno != EBADF)
			continue;
		if (open("/dev/null", O_RDWR) != fd)
			exit(1);
	}
}

static void listener_setup(void)
{
	struct sockaddr_un sa = { .sun_family = AF_UNIX };
	struct epoll_event ev = { .events = EPOLLIN | EPOLLET };
	struct stat st;
	size_t len = strlen(cfg.listen_path);
	int fd;

	if (len == 0 || len >= sizeof(sa.sun_path))
		die("listen path too long or empty");
	memcpy(sa.sun_path, cfg.listen_path, len + 1);

	/* A socket left by an earlier instance would make bind() fail. Only a
	 * socket is removed: anything else at that path is a mistake. */
	if (lstat(cfg.listen_path, &st) == 0) {
		if (!S_ISSOCK(st.st_mode))
			die("%s exists and is not a socket", cfg.listen_path);
		if (unlink(cfg.listen_path) != 0)
			die("unlink %s: %s", cfg.listen_path, strerror(errno));
	} else if (errno != ENOENT) {
		die("lstat %s: %s", cfg.listen_path, strerror(errno));
	}

	fd = socket(AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
	if (fd < 0)
		die("socket: %s", strerror(errno));
	if (bind(fd, (struct sockaddr *)&sa, sizeof(sa)) != 0)
		die("bind %s: %s", cfg.listen_path, strerror(errno));
	/* The browser runs as another user; the directory above, owned by
	 * this user, is what decides who can reach the socket. */
	if (chmod(cfg.listen_path, 0666) != 0)
		die("chmod %s: %s", cfg.listen_path, strerror(errno));
	if (listen(fd, SOMAXCONN) != 0)
		die("listen: %s", strerror(errno));

	listener.fd = fd;
	ev.data.ptr = &listener;
	if (epoll_ctl(epfd, EPOLL_CTL_ADD, fd, &ev) != 0)
		die("epoll_ctl: %s", strerror(errno));
}

static bool gate_exists(void)
{
	struct stat st;

	return stat(cfg.gate_path, &st) == 0;
}

static void gate_opened(void)
{
	gate_open = true;
	io_close(&gate);
	logev("gate-open", "refused_before=%llu",
	      (unsigned long long)gated_count);
}

/*
 * The gate file does not exist yet, and inotify cannot watch a name that is
 * not there, so the directory is watched for a new entry instead. The check
 * after the watch is added closes the window in which the file could appear
 * unseen.
 */
static void gate_setup(void)
{
	struct epoll_event ev = { .events = EPOLLIN | EPOLLET };
	char dir[PATH_MAX];
	char *slash;
	int fd;

	if (gate_exists()) {
		gate_open = true;
		logev("gate-open", "refused_before=0");
		return;
	}
	if (strlen(cfg.gate_path) >= sizeof(dir))
		die("gate path too long");
	strcpy(dir, cfg.gate_path);
	slash = strrchr(dir, '/');
	if (slash == NULL)
		strcpy(dir, ".");
	else if (slash == dir)
		dir[1] = '\0';
	else
		*slash = '\0';

	fd = inotify_init1(IN_NONBLOCK | IN_CLOEXEC);
	if (fd < 0)
		die("inotify_init1: %s", strerror(errno));
	if (inotify_add_watch(fd, dir, IN_CREATE | IN_MOVED_TO | IN_ONLYDIR) < 0)
		die("cannot watch %s for the gate: %s", dir, strerror(errno));
	gate.fd = fd;
	ev.data.ptr = &gate;
	if (epoll_ctl(epfd, EPOLL_CTL_ADD, fd, &ev) != 0)
		die("epoll_ctl: %s", strerror(errno));
	if (gate_exists())
		gate_opened();
}

static void gate_event(void)
{
	char buf[4096];
	ssize_t n;

	/* The events themselves are not parsed: whatever happened in the
	 * directory (including a queue overflow), the answer is whether the
	 * file exists now. */
	for (;;) {
		n = read(gate.fd, buf, sizeof(buf));
		if (n > 0)
			continue;
		if (n < 0 && errno == EINTR)
			continue;
		if (n < 0 && errno != EAGAIN)
			die("read inotify: %s", strerror(errno));
		break;
	}
	gate.rd = false;
	if (gate_exists())
		gate_opened();
}

static void signals_setup(void)
{
	struct epoll_event ev = { .events = EPOLLIN | EPOLLET };
	struct sigaction ign = { .sa_handler = SIG_IGN };
	sigset_t set;
	int fd;

	/* A client or child that goes away must surface as EPIPE from
	 * write(), not as the death of the relay. */
	if (sigaction(SIGPIPE, &ign, NULL) != 0)
		die("sigaction: %s", strerror(errno));

	if (sigemptyset(&set) != 0 || sigaddset(&set, SIGCHLD) != 0 ||
	    sigaddset(&set, SIGTERM) != 0 || sigaddset(&set, SIGINT) != 0)
		die("sigset");
	if (sigprocmask(SIG_BLOCK, &set, NULL) != 0)
		die("sigprocmask: %s", strerror(errno));
	fd = signalfd(-1, &set, SFD_NONBLOCK | SFD_CLOEXEC);
	if (fd < 0)
		die("signalfd: %s", strerror(errno));
	sigs.fd = fd;
	ev.data.ptr = &sigs;
	if (epoll_ctl(epfd, EPOLL_CTL_ADD, fd, &ev) != 0)
		die("epoll_ctl: %s", strerror(errno));
}

static void reap_children(void)
{
	pid_t pid;
	int status;

	for (;;) {
		pid = waitpid(-1, &status, WNOHANG);
		if (pid > 0) {
			ops->child_exit(pid, status);
			continue;
		}
		if (pid < 0 && errno == EINTR)
			continue;
		break;
	}
}

static void terminate(int signo)
{
	ops->stop();
	/* Best effort: a stale socket is also removed at the next start. */
	if (unlink(cfg.listen_path) != 0 && errno != ENOENT)
		logev("warn", "what=unlink errno=%d", errno);
	logev("exit", "signal=%d", signo);
	exit(0);
}

static void signal_event(void)
{
	struct signalfd_siginfo si;
	ssize_t n;

	for (;;) {
		n = read(sigs.fd, &si, sizeof(si));
		if (n == (ssize_t)sizeof(si)) {
			if (si.ssi_signo == SIGCHLD)
				reap_children();
			else
				terminate((int)si.ssi_signo);
			continue;
		}
		if (n < 0 && errno == EINTR)
			continue;
		if (n < 0 && errno != EAGAIN)
			die("read signalfd: %s", strerror(errno));
		break;
	}
	sigs.rd = false;
}

/* True if accept() should be called now. */
static bool accept_wanted(void)
{
	if (!listener.rd || now_ms() < accept_retry_at)
		return false;
	/* While the gate is closed every client is taken and dropped at
	 * once, whatever the state of the transport. */
	return !gate_open || ops->can_accept();
}

static void listener_run(void)
{
	int burst, fd;

	for (burst = 0; burst < ACCEPT_BURST && accept_wanted(); burst++) {
		fd = accept4(listener.fd, NULL, NULL,
			     SOCK_NONBLOCK | SOCK_CLOEXEC);
		if (fd < 0) {
			if (errno == EAGAIN) {
				listener.rd = false;
				return;
			}
			if (errno == EINTR || errno == ECONNABORTED)
				continue;
			if (errno == EMFILE || errno == ENFILE ||
			    errno == ENOBUFS || errno == ENOMEM) {
				logev("accept-paused", "errno=%d", errno);
				accept_retry_at = now_ms() + ACCEPT_RETRY_MS;
				return;
			}
			die("accept: %s", strerror(errno));
		}
		if (!gate_open) {
			/* Not one byte is read from or written to a client
			 * that connects before a human asked for a browser. */
			fd_close(fd);
			gated_count++;
			if (cfg.verbose)
				logev("conn-gated", "n=%llu",
				      (unsigned long long)gated_count);
			continue;
		}
		ops->accept(fd);
	}
}

static int loop_timeout(bool busy)
{
	int t = busy ? 0 : ops->timeout_ms();
	int64_t wait;

	/* A pause after a failed accept() ends without any event. */
	if (t != 0 && listener.rd) {
		wait = accept_retry_at - now_ms();
		if (wait > 0 && (t < 0 || wait < t))
			t = (int)wait;
	}
	return t;
}

int main(int argc, char **argv)
{
	struct epoll_event evs[64];
	bool busy = false;
	int i, n;

	parse_args(argc, argv);
	stdio_setup();

	/* This program never needs to gain a privilege, and neither does
	 * qrexec-client-vm; the flag is also what allows an unprivileged
	 * process to install a seccomp filter. */
	if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0)
		die("PR_SET_NO_NEW_PRIVS: %s", strerror(errno));

	switch (cfg.mode) {
	case MODE_MUX:
		ops = &mux_ops;
		break;
	case MODE_QREXEC:
		ops = &qrexec_ops;
		break;
	case MODE_TCP:
		ops = &tcp_ops;
		break;
	}

	epfd = epoll_create1(EPOLL_CLOEXEC);
	if (epfd < 0)
		die("epoll_create1: %s", strerror(errno));
	signals_setup();
	listener_setup();
	gate_setup();
	logev("start", "mode=%s listen=%s gate=%s",
	      cfg.mode == MODE_MUX ? "mux" :
	      cfg.mode == MODE_QREXEC ? "qrexec" : "tcp",
	      cfg.listen_path, gate_open ? "open" : "closed");
	ops->start();

	for (;;) {
		n = epoll_wait(epfd, evs, 64, loop_timeout(busy));
		if (n < 0) {
			if (errno == EINTR)
				continue;
			die("epoll_wait: %s", strerror(errno));
		}
		for (i = 0; i < n; i++) {
			struct io *io = evs[i].data.ptr;
			uint32_t e = evs[i].events;

			if (e & (EPOLLIN | EPOLLRDHUP))
				io->rd = true;
			if (e & EPOLLOUT)
				io->wr = true;
			if (e & (EPOLLHUP | EPOLLERR)) {
				/* Let the next read and write see the
				 * condition themselves. */
				io->rd = io->wr = true;
				io->hup = true;
			}
		}
		if (sigs.rd)
			signal_event();
		if (gate.fd >= 0 && gate.rd)
			gate_event();
		listener_run();
		busy = ops->run();
		/* The transport may just have made room for a client that
		 * is waiting in the backlog; no event will announce that. */
		if (accept_wanted())
			busy = true;
	}
}
