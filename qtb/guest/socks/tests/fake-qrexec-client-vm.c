/*
 * Stand-in for qrexec-client-vm in the native tests.
 *
 * It accepts the command line qtb-socks uses,
 *
 *     fake-qrexec-client-vm --use-stdin-socket @default <service>
 *
 * and connects descriptor 0 to the "service" without any Xen:
 *
 *   qtb.Socks     relays to the unix socket named by QTB_FAKE_SOCKS, the way
 *                 the real pair of qrexec-client-vm and a socket-backed
 *                 service with exit-on-service-eof=true does: end of input
 *                 from the client becomes shutdown(SHUT_WR) on the service
 *                 socket, end of input from the service ends the call.
 *   qtb.SocksMux  if QTB_FAKE_MUX_SOCK is set, relays to that unix socket
 *                 (a test server that plays a mux server); otherwise
 *                 executes the command in QTB_FAKE_MUX_CMD (words separated
 *                 by single spaces) with the socket as stdin and stdout,
 *                 which is how the qrexec agent runs qtb-muxd.
 *
 * If QTB_FAKE_LOG is set, one line "<pid> <service>" is appended to it per
 * invocation, so a test can prove that no call was made.
 * If the file named by QTB_FAKE_REFUSE_FILE exists, the call is refused the
 * way a denied policy or a tor qube that is shut down looks to the caller
 * (exit status 126) without touching anything. A file, so that a test can
 * switch it on and off while qtb-socks is running.
 */
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

#define BUF 65536

struct pipe_half {
	char buf[BUF];
	size_t off, len;
	bool eof;  /* source finished */
	bool shut; /* ...and that was passed on */
};

static void fail(const char *what)
{
	fprintf(stderr, "fake-qrexec-client-vm: %s: %s\n", what,
		strerror(errno));
	exit(1);
}

static void set_nonblock(int fd)
{
	int fl = fcntl(fd, F_GETFL);

	if (fl < 0 || fcntl(fd, F_SETFL, fl | O_NONBLOCK) != 0)
		fail("fcntl");
}

static int connect_unix(const char *path)
{
	struct sockaddr_un sa = { .sun_family = AF_UNIX };
	int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);

	if (fd < 0)
		fail("socket");
	if (strlen(path) >= sizeof(sa.sun_path)) {
		errno = ENAMETOOLONG;
		fail(path);
	}
	strcpy(sa.sun_path, path);
	if (connect(fd, (struct sockaddr *)&sa, sizeof(sa)) != 0) {
		/* What a caller of a missing or dead service sees. */
		fprintf(stderr, "fake-qrexec-client-vm: service socket %s: %s\n",
			path, strerror(errno));
		exit(127);
	}
	return fd;
}

/*
 * Moves what it can one way; both descriptors are non-blocking and poll()
 * in relay() does the waiting. Returns false when either end is gone.
 */
static bool half_io(int src, int dst, struct pipe_half *h)
{
	ssize_t n;

	if (h->len == 0 && !h->eof) {
		n = read(src, h->buf, sizeof(h->buf));
		if (n < 0 && errno != EAGAIN && errno != EINTR)
			return false;
		if (n == 0)
			h->eof = true;
		if (n > 0) {
			h->off = 0;
			h->len = (size_t)n;
		}
	}
	if (h->len > 0) {
		n = write(dst, h->buf + h->off, h->len);
		if (n < 0 && errno != EAGAIN && errno != EINTR)
			return false;
		if (n > 0) {
			h->off += (size_t)n;
			h->len -= (size_t)n;
		}
	}
	if (h->eof && h->len == 0 && !h->shut) {
		if (shutdown(dst, SHUT_WR) != 0 && errno != ENOTCONN)
			return false;
		h->shut = true;
	}
	return true;
}

/* Relays between the client socket (descriptor 0) and the service socket. */
static int relay(int svc, bool exit_on_service_eof)
{
	static struct pipe_half up, down;
	struct pollfd p[2];

	set_nonblock(0);
	set_nonblock(svc);
	for (;;) {
		p[0].fd = 0;
		p[0].events = 0;
		p[1].fd = svc;
		p[1].events = 0;
		if (up.len == 0 && !up.eof)
			p[0].events |= POLLIN;
		if (up.len > 0)
			p[1].events |= POLLOUT;
		if (down.len == 0 && !down.eof)
			p[1].events |= POLLIN;
		if (down.len > 0)
			p[0].events |= POLLOUT;
		if (poll(p, 2, -1) < 0) {
			if (errno == EINTR)
				continue;
			fail("poll");
		}
		if (!half_io(0, svc, &up) || !half_io(svc, 0, &down))
			return 0;
		if (down.shut && (exit_on_service_eof || up.shut))
			return 0;
	}
}

static void log_call(const char *service)
{
	const char *path = getenv("QTB_FAKE_LOG");
	char line[128];
	int fd, n;

	if (path == NULL)
		return;
	fd = open(path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0644);
	if (fd < 0)
		fail(path);
	n = snprintf(line, sizeof(line), "%d %s\n", (int)getpid(), service);
	if (n < 0 || write(fd, line, (size_t)n) != n)
		fail("write log");
	if (close(fd) != 0)
		fail("close log");
}

static void exec_words(const char *cmd)
{
	char *copy = strdup(cmd);
	char *argv[32];
	int argc = 0;
	char *word;

	if (copy == NULL)
		fail("strdup");
	for (word = strtok(copy, " "); word != NULL && argc < 31;
	     word = strtok(NULL, " "))
		argv[argc++] = word;
	argv[argc] = NULL;
	if (argc == 0) {
		errno = EINVAL;
		fail("QTB_FAKE_MUX_CMD");
	}
	if (dup2(0, 1) != 1)
		fail("dup2");
	execv(argv[0], argv);
	fail(argv[0]);
}

int main(int argc, char **argv)
{
	const char *service, *path;
	int type;
	socklen_t len = sizeof(type);

	if (argc != 4 || strcmp(argv[1], "--use-stdin-socket") != 0 ||
	    strcmp(argv[2], "@default") != 0) {
		fprintf(stderr, "fake-qrexec-client-vm: unexpected arguments\n");
		return 2;
	}
	service = argv[3];
	/* The real program refuses --use-stdin-socket on anything else. */
	if (getsockopt(0, SOL_SOCKET, SO_TYPE, &type, &len) != 0 ||
	    type != SOCK_STREAM) {
		fprintf(stderr, "fake-qrexec-client-vm: stdin is not a stream socket\n");
		return 2;
	}
	log_call(service);
	path = getenv("QTB_FAKE_REFUSE_FILE");
	if (path != NULL && access(path, F_OK) == 0) {
		fprintf(stderr, "Request refused\n");
		return 126;
	}
	if (strcmp(service, "qtb.Socks") == 0) {
		path = getenv("QTB_FAKE_SOCKS");
		if (path == NULL)
			return 127;
		return relay(connect_unix(path), true);
	}
	if (strcmp(service, "qtb.SocksMux") == 0) {
		path = getenv("QTB_FAKE_MUX_SOCK");
		if (path != NULL)
			return relay(connect_unix(path), true);
		path = getenv("QTB_FAKE_MUX_CMD");
		if (path == NULL)
			return 127;
		exec_words(path);
	}
	fprintf(stderr, "fake-qrexec-client-vm: unknown service %s\n", service);
	return 127;
}
