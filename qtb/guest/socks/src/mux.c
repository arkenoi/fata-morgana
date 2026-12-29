/*
 * qtb-socks: mode mux. All client connections share one long-lived qrexec
 * call to the service qtb.SocksMux in the tor qube; each connection is a
 * stream of the mux protocol (DESIGN.md section 7, and ../README.md for the
 * points this implementation had to settle).
 *
 * This is the client side. The peer is more trusted than the browser, but
 * every frame from it is still checked: a wrong frame ends the session, it
 * must never corrupt this process.
 */
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <unistd.h>

#include "qtb-socks.h"

#define MAGIC "QTBMUX1\n"
#define MAGIC_LEN 8
#define HDR_LEN 8
#define MAX_PAYLOAD 16384u
#define WINDOW 262144u

enum { T_OPEN = 1, T_DATA = 2, T_EOF = 3, T_RESET = 4, T_WINDOW = 5 };

/* Credit is returned once this much has been delivered, not per frame, so
 * that a bulk transfer costs one WINDOW frame per four DATA frames at most.
 * It must not exceed WINDOW, or a sender could wait for credit that is
 * never sent. */
#define CREDIT_STEP (WINDOW / 4)

/*
 * The server allows 256 streams. It can still be flushing the last bytes of
 * a stream to tor when this side already regards it as finished and opens
 * the next one, so this side stays a little below the server's limit.
 */
#define MUX_MAX_STREAMS 240

/*
 * The queue of frames waiting to be written to qrexec-client-vm has a fixed
 * size. No client data is read while more than OUTQ_DATA_LIMIT is queued,
 * which is what bounds it in normal operation and gives all streams a fair
 * share of a slow channel. No new client is accepted above
 * OUTQ_ACCEPT_LIMIT. The rest is headroom for the few control frames that
 * each stream can still produce; if even that fills up, the peer has stopped
 * reading and the session is ended.
 */
#define OUTQ_CAP (1024u * 1024u)
#define OUTQ_DATA_LIMIT (256u * 1024u)
#define OUTQ_ACCEPT_LIMIT (512u * 1024u)

#define IN_CAP 65536u

/* Reads from the channel, and chunks per stream, in one pass of the loop. */
#define ROUNDS 4

/* Delay before a broken session is replaced: doubled after each session
 * that did not last, so that an unreachable tor qube costs dom0 one policy
 * evaluation per MUX_BACKOFF_MAX_MS. The sanitizer build of the test suite
 * overrides these to get through many sessions quickly. */
#ifndef MUX_BACKOFF_MIN_MS
#define MUX_BACKOFF_MIN_MS 200
#endif
#ifndef MUX_BACKOFF_MAX_MS
#define MUX_BACKOFF_MAX_MS 5000
#endif
/* A session that was up for this long counts as having worked. */
#ifndef MUX_STABLE_MS
#define MUX_STABLE_MS 5000
#endif

/*
 * While the session is being replaced after it broke for the first time,
 * new clients wait in the listen backlog: a tor qube that restarted while
 * this guest sat paused should cost the first page a moment, not an error.
 * After this many failures in a row the outage is real and clients are
 * turned away at once instead.
 */
#define HOLD_FAILURES 3

/* See chatty(). */
#define QUIET_AFTER_FAILURES 5

struct stream {
	struct io io; /* the client's socket */
	uint32_t id;
	uint32_t tx_out;    /* DATA sent and not yet credited by the server */
	uint32_t rx_credit; /* DATA delivered, credit not yet returned */
	uint8_t *rx;	    /* DATA received and not yet delivered */
	size_t rx_cap, rx_off, rx_len;
	bool eof_sent; /* client finished sending; EOF frame queued */
	bool eof_rcvd; /* server sent EOF */
	bool shut;     /* ...and it reached the client: shutdown(SHUT_WR) */
	unsigned long long up, down;
};

enum mux_state { MUX_DOWN, MUX_HANDSHAKE, MUX_UP };

static struct {
	enum mux_state state;
	struct io io; /* socket pair to qrexec-client-vm */
	pid_t pid;    /* 0 once reaped */
	/* Set where a fault is found; the session is torn down at one safe
	 * place (mux_run) instead of under the feet of the caller. */
	const char *fail;
	uint8_t *out;
	size_t out_off, out_len;
	uint8_t in[IN_CAP];
	size_t in_len;
	uint32_t next_id;
	int64_t up_since;
	int64_t restart_at;
	unsigned backoff_ms;
	unsigned failures;
	unsigned long long sessions, total_streams;
} mux = { .io = { .fd = -1 }, .backoff_ms = MUX_BACKOFF_MIN_MS };

static struct stream *streams[MUX_MAX_STREAMS];
static unsigned nstreams;

static void put32(uint8_t *p, uint32_t v)
{
	p[0] = (uint8_t)v;
	p[1] = (uint8_t)(v >> 8);
	p[2] = (uint8_t)(v >> 16);
	p[3] = (uint8_t)(v >> 24);
}

static uint32_t get32(const uint8_t *p)
{
	return (uint32_t)p[0] | (uint32_t)p[1] << 8 | (uint32_t)p[2] << 16 |
	       (uint32_t)p[3] << 24;
}

static void put_header(uint8_t *p, uint32_t id, uint8_t type, size_t len)
{
	put32(p, id);
	p[4] = type;
	p[5] = 0;
	p[6] = (uint8_t)len;
	p[7] = (uint8_t)(len >> 8);
}

/* Returns room for n contiguous bytes at the end of the queue, or NULL. */
static uint8_t *q_reserve(size_t n)
{
	if (mux.out_len + n > OUTQ_CAP)
		return NULL;
	if (mux.out_off + mux.out_len + n > OUTQ_CAP) {
		memmove(mux.out, mux.out + mux.out_off, mux.out_len);
		mux.out_off = 0;
	}
	return mux.out + mux.out_off + mux.out_len;
}

static void q_frame(uint32_t id, uint8_t type, const uint8_t *payload,
		    size_t len)
{
	uint8_t *p;

	if (mux.fail != NULL)
		return;
	p = q_reserve(HDR_LEN + len);
	if (p == NULL) {
		mux.fail = "peer-not-reading";
		return;
	}
	put_header(p, id, type, len);
	if (len > 0)
		memcpy(p + HDR_LEN, payload, len);
	mux.out_len += HDR_LEN + len;
}

static void stream_close(unsigned slot, const char *why, bool send_reset)
{
	struct stream *st = streams[slot];

	if (send_reset)
		q_frame(st->id, T_RESET, NULL, 0);
	if (cfg.verbose)
		logev("conn-close", "id=%u why=%s up=%llu down=%llu", st->id,
		      why, st->up, st->down);
	io_close(&st->io);
	free(st->rx);
	free(st);
	streams[slot] = NULL;
	nstreams--;
}

static int stream_find(uint32_t id)
{
	unsigned slot;

	for (slot = 0; slot < MUX_MAX_STREAMS; slot++)
		if (streams[slot] != NULL && streams[slot]->id == id)
			return (int)slot;
	return -1;
}

/* n bytes reached the client: account for them and return credit. */
static void delivered(struct stream *st, size_t n)
{
	st->down += n;
	st->rx_credit += (uint32_t)n;
	/* After EOF the server sends no more DATA and needs no credit. */
	if (!st->eof_rcvd && st->rx_credit >= CREDIT_STEP) {
		uint8_t credit[4];

		put32(credit, st->rx_credit);
		q_frame(st->id, T_WINDOW, credit, sizeof(credit));
		st->rx_credit = 0;
	}
}

/* Keeps n bytes for a client that is not reading fast enough. The window
 * check in handle_frame() is what bounds this buffer to WINDOW bytes. */
static bool rx_append(struct stream *st, const uint8_t *p, size_t n)
{
	if (st->rx_off + st->rx_len + n > st->rx_cap) {
		if (st->rx_len + n <= st->rx_cap) {
			memmove(st->rx, st->rx + st->rx_off, st->rx_len);
		} else {
			size_t cap = st->rx_cap ? st->rx_cap * 2 : MAX_PAYLOAD;
			uint8_t *buf;

			while (cap < st->rx_len + n)
				cap *= 2;
			buf = malloc(cap);
			if (buf == NULL)
				return false;
			if (st->rx_len > 0)
				memcpy(buf, st->rx + st->rx_off, st->rx_len);
			free(st->rx);
			st->rx = buf;
			st->rx_cap = cap;
		}
		st->rx_off = 0;
	}
	memcpy(st->rx + st->rx_off + st->rx_len, p, n);
	st->rx_len += n;
	return true;
}

/*
 * Writes to the client. Returns the number of bytes taken (possibly 0), or
 * -1 if the client is gone.
 */
static ssize_t client_write(struct stream *st, const uint8_t *p, size_t n)
{
	ssize_t w;

	for (;;) {
		w = write(st->io.fd, p, n);
		if (w >= 0)
			return w;
		if (errno == EINTR)
			continue;
		if (errno == EAGAIN) {
			st->io.wr = false;
			return 0;
		}
		return -1;
	}
}

static void handle_data(unsigned slot, const uint8_t *p, size_t len)
{
	struct stream *st = streams[slot];
	size_t done = 0;
	ssize_t w;

	if (st->eof_rcvd) {
		mux.fail = "data-after-eof";
		return;
	}
	/* Everything received and not yet credited counts against the
	 * window, whether it is still buffered or already delivered. */
	if (st->rx_len + st->rx_credit + len > WINDOW) {
		mux.fail = "window-exceeded";
		return;
	}
	if (st->rx_len == 0 && st->io.wr && len > 0) {
		w = client_write(st, p, len);
		if (w < 0) {
			stream_close(slot, "client-gone", true);
			return;
		}
		done = (size_t)w;
		delivered(st, done);
	}
	if (done < len && !rx_append(st, p + done, len - done))
		stream_close(slot, "no-memory", true);
}

static void handle_frame(uint32_t id, uint8_t type, const uint8_t *p,
			 size_t len)
{
	struct stream *st;
	uint32_t credit;
	int slot = stream_find(id);

	/* The id was valid once (the caller checked that) and the stream is
	 * closed on this side: the frame was on its way when that happened.
	 * This is the normal fate of DATA that crosses a RESET. */
	if (slot < 0)
		return;
	st = streams[slot];
	switch (type) {
	case T_DATA:
		handle_data((unsigned)slot, p, len);
		break;
	case T_EOF:
		if (st->eof_rcvd)
			mux.fail = "second-eof";
		st->eof_rcvd = true;
		break;
	case T_RESET:
		stream_close((unsigned)slot, "reset-by-peer", false);
		break;
	case T_WINDOW:
		credit = get32(p);
		if (credit > st->tx_out) {
			mux.fail = "credit-exceeds-sent";
			break;
		}
		st->tx_out -= credit;
		break;
	}
}

/* Consumes all complete frames in mux.in. */
static void parse(void)
{
	size_t pos = 0;

	if (mux.state == MUX_HANDSHAKE) {
		if (mux.in_len < MAGIC_LEN)
			return;
		if (memcmp(mux.in, MAGIC, MAGIC_LEN) != 0) {
			mux.fail = "bad-magic";
			return;
		}
		pos = MAGIC_LEN;
		mux.state = MUX_UP;
		mux.up_since = now_ms();
		logev("mux-up", "pid=%d after_failures=%u", (int)mux.pid,
		      mux.failures);
	}
	while (mux.fail == NULL && mux.in_len - pos >= HDR_LEN) {
		const uint8_t *h = mux.in + pos;
		uint32_t id = get32(h);
		uint8_t type = h[4];
		size_t len = (size_t)h[6] | (size_t)h[7] << 8;
		bool ok;

		/* Only ids this side has handed out can appear. */
		ok = h[5] == 0 && len <= MAX_PAYLOAD && id != 0 &&
		     id < mux.next_id;
		switch (type) {
		case T_DATA:
			break;
		case T_EOF:
		case T_RESET:
			ok = ok && len == 0;
			break;
		case T_WINDOW:
			ok = ok && len == 4;
			break;
		default: /* includes OPEN, which only a client may send */
			ok = false;
		}
		if (!ok) {
			mux.fail = "bad-frame";
			break;
		}
		if (mux.in_len - pos < HDR_LEN + len)
			break;
		handle_frame(id, type, h + HDR_LEN, len);
		pos += HDR_LEN + len;
	}
	if (pos > 0) {
		memmove(mux.in, mux.in + pos, mux.in_len - pos);
		mux.in_len -= pos;
	}
}

static bool mux_input(void)
{
	bool progress = false;
	ssize_t n;
	int round;

	for (round = 0; round < ROUNDS && mux.io.rd && mux.fail == NULL;
	     round++) {
		/* parse() always leaves room: it consumes every complete
		 * frame, and an incomplete one is smaller than the buffer.
		 * The test states that invariant where the length is used. */
		if (mux.in_len >= IN_CAP)
			abort();
		n = read(mux.io.fd, mux.in + mux.in_len, IN_CAP - mux.in_len);
		if (n < 0) {
			if (errno == EINTR)
				continue;
			if (errno == EAGAIN)
				mux.io.rd = false;
			else
				mux.fail = "read-error";
			break;
		}
		if (n == 0) {
			mux.fail = "closed-by-peer";
			break;
		}
		mux.in_len += (size_t)n;
		progress = true;
		parse();
	}
	return progress;
}

static bool mux_flush(void)
{
	bool progress = false;
	ssize_t w;

	while (mux.out_len > 0 && mux.io.wr && mux.fail == NULL) {
		w = write(mux.io.fd, mux.out + mux.out_off, mux.out_len);
		if (w < 0) {
			if (errno == EINTR)
				continue;
			if (errno == EAGAIN)
				mux.io.wr = false;
			else
				mux.fail = "write-error";
			break;
		}
		mux.out_off += (size_t)w;
		mux.out_len -= (size_t)w;
		progress = true;
	}
	if (mux.out_len == 0)
		mux.out_off = 0;
	return progress;
}

/* Moves data for one stream in both directions. Returns true on progress. */
static bool stream_run(unsigned slot)
{
	struct stream *st = streams[slot];
	bool progress = false;
	ssize_t n;
	int round;

	/* Server to client: what the client did not take earlier. */
	while (st->rx_len > 0 && st->io.wr) {
		n = client_write(st, st->rx + st->rx_off, st->rx_len);
		if (n < 0) {
			stream_close(slot, "client-gone", true);
			return true;
		}
		if (n == 0)
			break;
		st->rx_off += (size_t)n;
		st->rx_len -= (size_t)n;
		delivered(st, (size_t)n);
		progress = true;
	}
	if (st->rx_len == 0 && st->rx != NULL) {
		free(st->rx);
		st->rx = NULL;
		st->rx_cap = st->rx_off = 0;
	}
	if (st->eof_rcvd && st->rx_len == 0 && !st->shut) {
		/* ENOTCONN: the client is already gone; harmless. */
		if (shutdown(st->io.fd, SHUT_WR) != 0 && errno != ENOTCONN) {
			stream_close(slot, "client-gone", true);
			return true;
		}
		st->shut = true;
		progress = true;
	}

	/* Client to server: read straight into the frame queue. */
	for (round = 0; round < ROUNDS; round++) {
		size_t want = WINDOW - st->tx_out;
		uint8_t *p;

		if (st->eof_sent || !st->io.rd || mux.fail != NULL)
			break;
		if (want == 0 || mux.out_len >= OUTQ_DATA_LIMIT)
			break; /* resumed by a WINDOW frame or by mux_flush */
		if (want > MAX_PAYLOAD)
			want = MAX_PAYLOAD;
		p = q_reserve(HDR_LEN + want);
		if (p == NULL) {
			mux.fail = "peer-not-reading";
			break;
		}
		n = read(st->io.fd, p + HDR_LEN, want);
		if (n < 0) {
			if (errno == EINTR)
				continue;
			if (errno == EAGAIN) {
				st->io.rd = false;
				break;
			}
			stream_close(slot, "client-reset", true);
			return true;
		}
		progress = true;
		if (n == 0) {
			st->eof_sent = true;
			q_frame(st->id, T_EOF, NULL, 0);
			break;
		}
		put_header(p, st->id, T_DATA, (size_t)n);
		mux.out_len += HDR_LEN + (size_t)n;
		st->tx_out += (uint32_t)n;
		st->up += (unsigned long long)n;
	}

	if (st->eof_sent && st->shut) {
		/* Both sides have sent EOF and all of it arrived. */
		stream_close(slot, "eof", false);
		return true;
	}
	return progress;
}

/*
 * With the tor qube down, a session fails every few seconds for as long as
 * this guest runs. The console log is kept by dom0, so after the first few
 * failures the per-session lines stop (one line says so) until a session
 * works again.
 */
static bool chatty(void)
{
	return cfg.verbose || mux.failures < QUIET_AFTER_FAILURES;
}

static void schedule_restart(bool was_stable)
{
	if (was_stable) {
		mux.backoff_ms = MUX_BACKOFF_MIN_MS;
		mux.failures = 0;
	} else {
		mux.failures++;
	}
	mux.restart_at = now_ms() + mux.backoff_ms;
	if (chatty())
		logev("mux-retry", "delay_ms=%u failures=%u", mux.backoff_ms,
		      mux.failures);
	else if (mux.failures == QUIET_AFTER_FAILURES)
		logev("mux-retry", "delay_ms=%u failures=%u quiet=1",
		      mux.backoff_ms, mux.failures);
	mux.backoff_ms *= 2;
	if (mux.backoff_ms > MUX_BACKOFF_MAX_MS)
		mux.backoff_ms = MUX_BACKOFF_MAX_MS;
}

static void mux_begin(void)
{
	int sv[2];
	int flags;
	pid_t pid;

	if (socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, sv) != 0) {
		logev("mux-start-failed", "what=socketpair errno=%d", errno);
		schedule_restart(false);
		return;
	}
	pid = spawn_qrexec("qtb.SocksMux", sv[1]);
	fd_close(sv[1]);
	/* Only this end becomes non-blocking; the flag is not shared with
	 * the other end, which belongs to the child. */
	flags = fcntl(sv[0], F_GETFL);
	if (pid < 0 || flags < 0 ||
	    fcntl(sv[0], F_SETFL, flags | O_NONBLOCK) != 0) {
		if (pid > 0)
			logev("mux-start-failed", "what=fcntl errno=%d", errno);
		fd_close(sv[0]);
		schedule_restart(false);
		return;
	}
	io_add(&mux.io, sv[0]);
	mux.state = MUX_HANDSHAKE;
	mux.pid = pid;
	mux.fail = NULL;
	mux.in_len = 0;
	mux.next_id = 1;
	mux.sessions++;
	memcpy(mux.out, MAGIC, MAGIC_LEN);
	mux.out_off = 0;
	mux.out_len = MAGIC_LEN;
	if (chatty())
		logev("mux-start", "pid=%d session=%llu", (int)pid,
		      mux.sessions);
}

static void mux_teardown(void)
{
	bool was_stable = mux.state == MUX_UP &&
			  now_ms() - mux.up_since >= MUX_STABLE_MS;
	unsigned slot;

	if (chatty() || mux.state == MUX_UP)
		logev("mux-down", "why=%s state=%s streams=%u", mux.fail,
		      mux.state == MUX_UP ? "up" : "handshake", nstreams);
	/* The streams of a dead session cannot be continued on the next
	 * one: tor has already lost their connections. */
	for (slot = 0; slot < MUX_MAX_STREAMS; slot++)
		if (streams[slot] != NULL)
			stream_close(slot, "mux-down", false);
	io_close(&mux.io);
	/* Make sure the old call is gone before the next one starts. The
	 * pid is cleared when the child is reaped, so this cannot hit an
	 * unrelated process. */
	if (mux.pid > 0 && kill(mux.pid, SIGTERM) != 0 && errno != ESRCH)
		logev("warn", "what=kill errno=%d", errno);
	mux.state = MUX_DOWN;
	mux.fail = NULL;
	mux.out_off = mux.out_len = 0;
	schedule_restart(was_stable);
}

static void mux_start(void)
{
	mux.out = malloc(OUTQ_CAP);
	if (mux.out == NULL)
		die("out of memory");
	sandbox_enter(false, true);
	/* Started now, not at the first client: the qrexec call is then
	 * already established when a human opens the gate. An idle session
	 * carries no traffic. */
	mux_begin();
}

static bool mux_can_accept(void)
{
	if (mux.state == MUX_DOWN)
		return mux.failures >= HOLD_FAILURES;
	return nstreams < MUX_MAX_STREAMS && mux.out_len < OUTQ_ACCEPT_LIMIT;
}

static void mux_accept(int fd)
{
	struct stream *st;
	unsigned slot;

	if (mux.state == MUX_DOWN || mux.fail != NULL) {
		if (cfg.verbose)
			logev("conn-refused", "why=mux-down");
		fd_close(fd);
		return;
	}
	st = calloc(1, sizeof(*st));
	if (st == NULL || mux.next_id == UINT32_MAX) {
		/* Ids are never reused within a session; when they run out
		 * (after four thousand million streams) it is replaced. */
		if (st != NULL)
			mux.fail = "ids-exhausted";
		free(st);
		fd_close(fd);
		return;
	}
	for (slot = 0; streams[slot] != NULL; slot++)
		;
	streams[slot] = st;
	nstreams++;
	mux.total_streams++;
	st->id = mux.next_id++;
	io_add(&st->io, fd);
	/* Sent even if the server has not answered the handshake yet: the
	 * frames wait in the queue and in the socket to the child. */
	q_frame(st->id, T_OPEN, NULL, 0);
	if (cfg.verbose)
		logev("conn-open", "id=%u active=%u", st->id, nstreams);
}

static bool mux_run(void)
{
	bool busy = false;
	unsigned slot;

	if (mux.state == MUX_DOWN) {
		if (now_ms() >= mux.restart_at)
			mux_begin();
		return false;
	}
	busy |= mux_input();
	for (slot = 0; slot < MUX_MAX_STREAMS && mux.fail == NULL; slot++)
		if (streams[slot] != NULL)
			busy |= stream_run(slot);
	busy |= mux_flush();
	if (mux.fail != NULL) {
		mux_teardown();
		return false;
	}
	return busy;
}

static int mux_timeout_ms(void)
{
	int64_t wait;

	if (mux.state != MUX_DOWN)
		return -1;
	wait = mux.restart_at - now_ms();
	return wait > 0 ? (int)wait : 0;
}

static void mux_child_exit(pid_t pid, int status)
{
	if (pid == mux.pid)
		mux.pid = 0;
	/* 126 is qrexec's "request refused": policy, or no such service. */
	if (chatty())
		logev("mux-child-exit", "pid=%d status=%d", (int)pid,
		      WIFEXITED(status) ? WEXITSTATUS(status) :
					  128 + WTERMSIG(status));
}

static void mux_stop(void)
{
	if (mux.pid > 0 && kill(mux.pid, SIGTERM) != 0 && errno != ESRCH)
		logev("warn", "what=kill errno=%d", errno);
	logev("stats", "sessions=%llu streams=%llu active=%u", mux.sessions,
	      mux.total_streams, nstreams);
}

const struct mode_ops mux_ops = {
	.start = mux_start,
	.can_accept = mux_can_accept,
	.accept = mux_accept,
	.run = mux_run,
	.timeout_ms = mux_timeout_ms,
	.child_exit = mux_child_exit,
	.stop = mux_stop,
};
