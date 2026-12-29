/*
 * vchan-trace.so - LD_PRELOAD shim that shows the start of every Qubes vchan
 * conversation of a process.
 *
 * Neither the GUI agent nor the GUI daemon logs which protocol version they
 * settled on.  The handshake is the first thing on the wire (agent sends its
 * version as a little-endian uint32, daemon answers with the version to
 * use), so logging the first few transfers after each connection set-up
 * shows it without touching either program:
 *
 *     vchan-trace <CLOCK_MONOTONIC> init server domain=0 port=6000
 *     vchan-trace <CLOCK_MONOTONIC> write 4 bytes: 09 00 01 00
 *     vchan-trace <CLOCK_MONOTONIC> read 4 bytes: 08 00 01 00
 *
 * Only the first reads and writes of a connection are logged (to stderr):
 * TRACE_CALLS of each, or the number in the environment variable
 * VCHAN_TRACE_CALLS (used to follow a conversation further, e.g. to the
 * grant references of a window dump).  Everything is passed on unchanged.
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <libvchan.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>

#define TRACE_CALLS 4
#define TRACE_BYTES 32

static int reads_left, writes_left;

/* Number of transfers to log per direction and connection. */
static int trace_calls(void)
{
    const char *env = getenv("VCHAN_TRACE_CALLS");
    int n = env ? atoi(env) : 0;

    return n > 0 ? n : TRACE_CALLS;
}

static void *next_sym(const char *name)
{
    void *sym = dlsym(RTLD_NEXT, name);

    if (!sym) {
        fprintf(stderr, "vchan-trace: no %s behind this shim\n", name);
        abort();
    }
    return sym;
}

static void stamp(void)
{
    struct timespec ts = { 0, 0 };

    /* A failing clock only costs the timestamp, not the trace line. */
    (void)clock_gettime(CLOCK_MONOTONIC, &ts);
    fprintf(stderr, "vchan-trace %lld.%06ld ", (long long)ts.tv_sec, ts.tv_nsec / 1000);
}

static void dump(const char *what, const void *data, int len)
{
    const unsigned char *p = data;

    stamp();
    fprintf(stderr, "%s %d bytes:", what, len);
    for (int i = 0; i < len && i < TRACE_BYTES; i++)
        fprintf(stderr, " %02x", p[i]);
    fprintf(stderr, "%s\n", len > TRACE_BYTES ? " ..." : "");
}

static void new_connection(const char *role, int domain, int port)
{
    reads_left = writes_left = trace_calls();
    stamp();
    fprintf(stderr, "init %s domain=%d port=%d\n", role, domain, port);
}

libvchan_t *libvchan_server_init(int domain, int port, size_t read_min, size_t write_min)
{
    static libvchan_t *(*next)(int, int, size_t, size_t);

    if (!next)
        next = next_sym("libvchan_server_init");
    new_connection("server", domain, port);
    return next(domain, port, read_min, write_min);
}

libvchan_t *libvchan_client_init(int domain, int port)
{
    static libvchan_t *(*next)(int, int);

    if (!next)
        next = next_sym("libvchan_client_init");
    new_connection("client", domain, port);
    return next(domain, port);
}

int libvchan_write(libvchan_t *ctrl, const void *data, size_t size)
{
    static int (*next)(libvchan_t *, const void *, size_t);
    int ret;

    if (!next)
        next = next_sym("libvchan_write");
    ret = next(ctrl, data, size);
    if (writes_left > 0 && ret > 0) {
        writes_left--;
        dump("write", data, ret);
    }
    return ret;
}

int libvchan_read(libvchan_t *ctrl, void *data, size_t size)
{
    static int (*next)(libvchan_t *, void *, size_t);
    int ret;

    if (!next)
        next = next_sym("libvchan_read");
    ret = next(ctrl, data, size);
    if (reads_left > 0 && ret > 0) {
        reads_left--;
        dump("read", data, ret);
    }
    return ret;
}
