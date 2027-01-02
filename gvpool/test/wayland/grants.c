/* qubes-guid thinks that it maps another qube's memory. The first number of a
   grant names a file in $GVP_SHM here, and that is what the X server gets. */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/ioctl.h>
#include <unistd.h>
typedef unsigned int grant_ref_t;
typedef unsigned short domid_t;
#include <xen/gntdev.h>

__attribute__((visibility("default"))) int ioctl(int fd, unsigned long request, ...)
{
    va_list args;
    va_start(args, request);
    void *arg = va_arg(args, void *);
    va_end(args);
    if (request == IOCTL_GNTDEV_MAP_GRANT_REF) {
        struct ioctl_gntdev_map_grant_ref *g = arg;
        char name[256];
        snprintf(name, sizeof name, "%s/%u", getenv("GVP_SHM"), g->refs[0].ref);
        int file = open(name, O_RDWR);
        if (file < 0) {
            perror(name);
            return -1;
        }
        dup3(file, fd, O_CLOEXEC);
        close(file);
        g->index = 0;
        return 0;
    }
    int (*next)(int, unsigned long, ...) = (int (*)(int, unsigned long, ...))dlsym(RTLD_NEXT, "ioctl");
    return next(fd, request, arg);
}
