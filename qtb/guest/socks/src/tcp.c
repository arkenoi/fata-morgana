/*
 * qtb-socks: mode tcp. Each client connection gets its own TCP connection to
 * the SOCKS port of the tor qube, which is also this guest's gateway.
 */
#include <errno.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

#include "qtb-socks.h"

/* Tor Browser keeps up to 256 connections to its proxy
 * (network.http.max-persistent-connections-per-proxy). */
#define TCP_MAX_CONNS 256

/* Size of one read. What cannot be written on at once is kept per
 * direction, so a connection holds at most this much in each direction. */
#define CHUNK 65536

/* Chunks moved per direction and pass, so that one fast connection cannot
 * keep the loop away from the others. */
#define ROUNDS 4

struct half {
	uint8_t *pend; /* read from the source, not yet written */
	size_t off, len;
	bool eof;  /* the source reported end of stream */
	bool shut; /* ...and it was passed on with shutdown(SHUT_WR) */
};

struct tconn {
	struct io c, u; /* client, upstream */
	bool connecting;
	bool dead;
	struct half c2u, u2c;
	unsigned long long id, up, down;
};

static struct tconn *conns[TCP_MAX_CONNS];
static unsigned nconns;
static unsigned long long total_conns;
static struct sockaddr_storage upstream;
static socklen_t upstream_len;
static uint8_t scratch[CHUNK];

static void tconn_close(struct tconn *t, unsigned slot, const char *why)
{
	if (cfg.verbose)
		logev("conn-close", "id=%llu why=%s up=%llu down=%llu", t->id,
		      why, t->up, t->down);
	io_close(&t->c);
	io_close(&t->u);
	free(t->c2u.pend);
	free(t->u2c.pend);
	free(t);
	conns[slot] = NULL;
	nconns--;
}

/* Makes the close that follows send a TCP reset rather than an orderly FIN,
 * so that tor sees an aborted client as aborted. */
static void abortive(int fd)
{
	struct linger lg = { .l_onoff = 1, .l_linger = 0 };

	if (setsockopt(fd, SOL_SOCKET, SO_LINGER, &lg, sizeof(lg)) != 0)
		logev("warn", "what=SO_LINGER errno=%d", errno);
}

static void tcp_start(void)
{
	struct addrinfo hints = {
		.ai_family = AF_UNSPEC,
		.ai_socktype = SOCK_STREAM,
		/* Numeric only: this guest has no resolver, and a name
		 * lookup is the last thing that should happen here. */
		.ai_flags = AI_NUMERICHOST | AI_NUMERICSERV,
	};
	struct addrinfo *res;
	int err = getaddrinfo(cfg.host, cfg.port, &hints, &res);

	if (err != 0)
		die("bad -H/-P %s %s: %s", cfg.host, cfg.port,
		    gai_strerror(err));
	memcpy(&upstream, res->ai_addr, res->ai_addrlen);
	upstream_len = res->ai_addrlen;
	freeaddrinfo(res);
	sandbox_enter(true, false);
}

static bool tcp_can_accept(void)
{
	return nconns < TCP_MAX_CONNS;
}

static void tcp_accept(int fd)
{
	struct tconn *t = calloc(1, sizeof(*t));
	unsigned slot;
	int one = 1;
	int ufd;

	if (t == NULL) {
		fd_close(fd);
		return;
	}
	ufd = socket(upstream.ss_family,
		     SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
	if (ufd < 0) {
		logev("upstream-failed", "what=socket errno=%d", errno);
		fd_close(fd);
		free(t);
		return;
	}
	/* The browser sets TCP_NODELAY on its own sockets; without it here
	 * small writes of a handshake would wait for the peer's ACK. */
	if (setsockopt(ufd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one)) != 0)
		logev("warn", "what=TCP_NODELAY errno=%d", errno);
	if (connect(ufd, (struct sockaddr *)&upstream, upstream_len) != 0 &&
	    errno != EINPROGRESS) {
		if (cfg.verbose)
			logev("upstream-failed", "what=connect errno=%d", errno);
		fd_close(ufd);
		fd_close(fd);
		free(t);
		return;
	}
	for (slot = 0; conns[slot] != NULL; slot++)
		;
	conns[slot] = t;
	nconns++;
	t->id = ++total_conns;
	t->connecting = true;
	io_add(&t->c, fd);
	io_add(&t->u, ufd);
	/* Not writable before the handshake has finished. */
	t->u.wr = false;
	t->u.rd = false;
	if (cfg.verbose)
		logev("conn-open", "id=%llu active=%u", t->id, nconns);
}

/* Returns false if the connection is to be closed. */
static bool finish_connect(struct tconn *t)
{
	int err = 0;
	socklen_t len = sizeof(err);

	if (getsockopt(t->u.fd, SOL_SOCKET, SO_ERROR, &err, &len) != 0)
		err = errno;
	if (err != 0) {
		if (cfg.verbose)
			logev("upstream-failed", "id=%llu errno=%d", t->id, err);
		return false;
	}
	t->connecting = false;
	t->u.rd = true;
	return true;
}

/* Keeps the unwritten tail of scratch[0..n). */
static bool stash(struct half *h, size_t done, size_t n)
{
	h->pend = malloc(n - done);
	if (h->pend == NULL)
		return false;
	memcpy(h->pend, scratch + done, n - done);
	h->off = 0;
	h->len = n - done;
	return true;
}

/*
 * Moves data one way. Returns true if anything moved. Sets t->dead when the
 * connection broke.
 */
static bool half_run(struct tconn *t, struct io *src, struct io *dst,
		     struct half *h, unsigned long long *count)
{
	bool progress = false;
	ssize_t n, w;
	int round;

	for (round = 0; round < ROUNDS; round++) {
		if (h->len > 0) {
			if (!dst->wr)
				break;
			w = write(dst->fd, h->pend + h->off, h->len);
			if (w < 0) {
				if (errno == EINTR)
					continue;
				if (errno == EAGAIN) {
					dst->wr = false;
					break;
				}
				t->dead = true;
				return progress;
			}
			h->off += (size_t)w;
			h->len -= (size_t)w;
			progress = true;
			if (h->len > 0)
				continue;
			free(h->pend);
			h->pend = NULL;
		}
		if (h->eof || !src->rd)
			break;
		n = read(src->fd, scratch, sizeof(scratch));
		if (n < 0) {
			if (errno == EINTR)
				continue;
			if (errno == EAGAIN) {
				src->rd = false;
				break;
			}
			t->dead = true;
			return progress;
		}
		if (n == 0) {
			h->eof = true;
			break;
		}
		progress = true;
		*count += (unsigned long long)n;
		w = 0;
		if (dst->wr) {
			w = write(dst->fd, scratch, (size_t)n);
			if (w < 0 && (errno == EAGAIN || errno == EINTR)) {
				dst->wr = errno == EINTR;
				w = 0;
			} else if (w < 0) {
				t->dead = true;
				return progress;
			}
		}
		if (w < n && !stash(h, (size_t)w, (size_t)n)) {
			t->dead = true;
			return progress;
		}
	}
	/* Not while the upstream connection is still being set up: Linux
	 * turns shutdown() on a TCP socket in that state into an abort of the
	 * attempt, and the client would lose the answer it is waiting for. */
	if (h->eof && h->len == 0 && !h->shut &&
	    !(t->connecting && dst == &t->u)) {
		/* Half close: the other direction stays usable. A socket
		 * that is already gone answers ENOTCONN, which the next
		 * read or write on it reports properly. */
		if (shutdown(dst->fd, SHUT_WR) != 0 && errno != ENOTCONN)
			t->dead = true;
		h->shut = true;
		progress = true;
	}
	return progress;
}

static bool tcp_run(void)
{
	bool busy = false;
	unsigned slot;

	for (slot = 0; slot < TCP_MAX_CONNS; slot++) {
		struct tconn *t = conns[slot];
		bool moved;

		if (t == NULL)
			continue;
		if (t->connecting) {
			if (t->c.hup) {
				tconn_close(t, slot, "client-gone");
				continue;
			}
			if (t->u.wr && !finish_connect(t)) {
				tconn_close(t, slot, "upstream-refused");
				continue;
			}
		}
		moved = half_run(t, &t->c, &t->u, &t->c2u, &t->up);
		if (!t->dead && !t->connecting)
			moved |= half_run(t, &t->u, &t->c, &t->u2c, &t->down);
		if (t->dead) {
			abortive(t->u.fd);
			tconn_close(t, slot, "reset");
			continue;
		}
		if (t->c2u.shut && t->u2c.shut) {
			tconn_close(t, slot, "eof");
			continue;
		}
		/* A side that has closed both directions will never take
		 * the rest; once what it sent has been passed on, closing
		 * the other socket is what a direct connection would do. */
		if (t->c.hup && t->c2u.shut) {
			tconn_close(t, slot, "client-closed");
			continue;
		}
		if (t->u.hup && t->u2c.shut) {
			tconn_close(t, slot, "upstream-closed");
			continue;
		}
		busy |= moved;
	}
	return busy;
}

static int tcp_timeout_ms(void)
{
	return -1;
}

static void tcp_child_exit(pid_t pid, int status)
{
	(void)pid;
	(void)status;
}

static void tcp_stop(void)
{
	logev("stats", "conns=%llu active=%u", total_conns, nconns);
}

const struct mode_ops tcp_ops = {
	.start = tcp_start,
	.can_accept = tcp_can_accept,
	.accept = tcp_accept,
	.run = tcp_run,
	.timeout_ms = tcp_timeout_ms,
	.child_exit = tcp_child_exit,
	.stop = tcp_stop,
};
