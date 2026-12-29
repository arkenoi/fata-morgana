/*
 * qtb-socks: the browser's only way out of the guest.
 *
 * It listens on a unix socket and relays every accepted connection, byte for
 * byte, to tor in another qube. Three transports ("modes") exist; each one is
 * a struct mode_ops. See ../README.md for the design and DESIGN.md sections
 * 6 and 7 for the contract.
 *
 * The program is one thread and one epoll set. All descriptors are
 * registered edge-triggered and their readiness is remembered in struct io,
 * so a transport can leave data unread (flow control) without spinning and
 * without changing the epoll registration.
 */
#ifndef QTB_SOCKS_H
#define QTB_SOCKS_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/types.h>

enum mode { MODE_MUX, MODE_QREXEC, MODE_TCP };

struct config {
	enum mode mode;
	const char *listen_path;
	const char *gate_path;
	const char *qrexec_path;
	const char *host; /* mode tcp only */
	const char *port; /* mode tcp only */
	bool verbose;
};

extern struct config cfg;

/*
 * Readiness of one descriptor. The event loop only sets the flags; the code
 * that does the I/O clears a flag when the kernel answers EAGAIN. Nothing is
 * freed while events are being collected, so a pointer to a struct io that
 * epoll hands back is always valid.
 */
struct io {
	int fd;
	bool rd;  /* a read may succeed (or return EOF or an error) */
	bool wr;  /* a write may succeed (or return an error) */
	bool hup; /* the peer closed both directions */
};

/* What a transport provides to the event loop. */
struct mode_ops {
	/* Called once, after the listener exists and before the first event. */
	void (*start)(void);
	/* False while a new client must stay in the listen backlog. */
	bool (*can_accept)(void);
	/* Takes ownership of an accepted client socket. The gate is open. */
	void (*accept)(int fd);
	/* Moves data. Returns true if it stopped early and wants to run again
	 * without waiting for an event. */
	bool (*run)(void);
	/* Milliseconds until the transport needs a wake-up, or -1. */
	int (*timeout_ms)(void);
	/* A child was reaped. */
	void (*child_exit)(pid_t pid, int status);
	/* The program is about to exit. */
	void (*stop)(void);
};

extern const struct mode_ops mux_ops, qrexec_ops, tcp_ops;

/* main.c */
int64_t now_ms(void);
void logev(const char *event, const char *fmt, ...)
	__attribute__((format(printf, 2, 3)));
void die(const char *fmt, ...)
	__attribute__((format(printf, 1, 2), noreturn));
void io_add(struct io *io, int fd);
void io_close(struct io *io);
void fd_close(int fd);

/* child.c */
pid_t spawn_qrexec(const char *service, int sock);

/* seccomp.c */
void sandbox_enter(bool allow_inet, bool allow_exec);

#endif
