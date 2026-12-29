/*
 * mmap-trace.so - LD_PRELOAD shim that reports failing mmap() calls.
 *
 * When dom0's X server cannot map the pages of a guest window, the client
 * (the GUI daemon) only gets BadAccess and nothing says why.  Preloaded
 * into the X server AFTER shmoverride.so (which calls the next mmap64 in
 * the chain), this prints the errno of every mmap that fails:
 *
 *     mmap-trace <CLOCK_MONOTONIC> len=1921024 prot=1 flags=1 fd=17 off=0 failed: errno=4 (Interrupted system call)
 *
 * Successful calls are passed through silently.
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>

static void *(*next_mmap)(void *, size_t, int, int, int, off_t);

static void report(size_t len, int prot, int flags, int fd, off_t off, int err)
{
    struct timespec ts = { 0, 0 };

    /* A failing clock only costs the timestamp, not the line. */
    (void)clock_gettime(CLOCK_MONOTONIC, &ts);
    fprintf(stderr, "mmap-trace %lld.%06ld len=%zu prot=%d flags=%d fd=%d off=%lld failed: errno=%d (%s)\n",
            (long long)ts.tv_sec, ts.tv_nsec / 1000, len, prot, flags, fd, (long long)off, err,
            strerror(err));
}

void *mmap(void *addr, size_t len, int prot, int flags, int fd, off_t off)
{
    void *ret;

    if (!next_mmap) {
        next_mmap = dlsym(RTLD_NEXT, "mmap");
        if (!next_mmap) {
            fprintf(stderr, "mmap-trace: no mmap behind this shim\n");
            abort();
        }
    }
    ret = next_mmap(addr, len, prot, flags, fd, off);
    if (ret == MAP_FAILED) {
        int err = errno;

        report(len, prot, flags, fd, off, err);
        errno = err;
    }
    return ret;
}

/* On x86-64 off_t is 64 bits wide and mmap64 is the same function. */
void *mmap64(void *addr, size_t len, int prot, int flags, int fd, off_t off) __attribute__((alias("mmap")));
