/*
 * Test stand-in for libxengnttab.so.1.
 *
 * The dummyqbs video driver backs every pixmap with pages it shares through
 * Xen's grant-allocation device.  On a machine without Xen that device does
 * not exist and the X server cannot initialise its screen.  This library
 * offers the four functions the driver uses, backed by anonymous memory and
 * made-up grant references, so that the X server side can be tested
 * natively (tests/native-test.sh puts it in place of the real library
 * inside a private mount namespace).  It is never part of the image.
 */
#define _GNU_SOURCE
#include <stdint.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <unistd.h>

/* Opaque for callers; they only pass the pointer back. */
struct xengntshr_handle {
    uint32_t next_ref;
};
struct xentoollog_logger;

struct xengntshr_handle *xengntshr_open(struct xentoollog_logger *logger, unsigned open_flags);
int xengntshr_close(struct xengntshr_handle *xgs);
void *xengntshr_share_pages(struct xengntshr_handle *xgs, uint32_t domid, int count,
                            uint32_t *refs, int writable);
int xengntshr_unshare(struct xengntshr_handle *xgs, void *start_address, uint32_t count);

struct xengntshr_handle *xengntshr_open(struct xentoollog_logger *logger, unsigned open_flags)
{
    struct xengntshr_handle *xgs = calloc(1, sizeof(*xgs));

    (void)logger;
    (void)open_flags;
    if (xgs)
        xgs->next_ref = 8;
    return xgs;
}

int xengntshr_close(struct xengntshr_handle *xgs)
{
    free(xgs);
    return 0;
}

void *xengntshr_share_pages(struct xengntshr_handle *xgs, uint32_t domid, int count,
                            uint32_t *refs, int writable)
{
    size_t page = (size_t)sysconf(_SC_PAGESIZE);
    void *mem;
    int i;

    (void)domid;
    (void)writable;
    if (count <= 0)
        return NULL;
    mem = mmap(NULL, (size_t)count * page, PROT_READ | PROT_WRITE,
               MAP_SHARED | MAP_ANONYMOUS, -1, 0);
    if (mem == MAP_FAILED)
        return NULL;
    for (i = 0; i < count; i++)
        refs[i] = xgs->next_ref++;
    return mem;
}

int xengntshr_unshare(struct xengntshr_handle *xgs, void *start_address, uint32_t count)
{
    (void)xgs;
    return munmap(start_address, (size_t)count * (size_t)sysconf(_SC_PAGESIZE));
}
