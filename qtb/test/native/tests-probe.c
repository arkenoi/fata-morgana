/*
 * Executed by tests.sh in place of the image's init: prints what a process
 * that nsrun starts finds, one "key value" per line, and exits with status 7.
 * TEST ONLY.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <linux/capability.h>
#include <sched.h>
#include <stdio.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/prctl.h>
#include <sys/sysinfo.h>
#include <unistd.h>

/* Opens a sysctl for writing and writes nothing: the value is this machine's. */
static const char *sysctl(int flags)
{
    int fd = open("/proc/sys/fs/protected_symlinks", O_WRONLY | O_CLOEXEC | flags);

    return fd < 0 ? strerror(errno) : close(fd) == 0 ? "possible" : "close failed";
}

int main(void)
{
    struct sysinfo si;
    cpu_set_t set;
    int fd, extra = 0;

    if (sysinfo(&si) != 0 || sched_getaffinity(0, sizeof(set), &set) != 0)
        return 1;
    for (fd = 3; fd < 1024; fd++)
        extra += fcntl(fd, F_GETFD) >= 0;
    printf("pid %d\n", (int)getpid());
    printf("ram-mib %llu\n", (unsigned long long)si.totalram * si.mem_unit >> 20);
    printf("swap %llu\n", (unsigned long long)si.totalswap * si.mem_unit);
    printf("cpus %d\n", CPU_COUNT(&set));
    printf("open-fds %d\n", extra);
    printf("cap-sys-time %d\n", prctl(PR_CAPBSET_READ, CAP_SYS_TIME, 0, 0, 0));
    fd = open("/written", O_CREAT | O_WRONLY, 0600);
    printf("write-root %s\n", fd < 0 ? strerror(errno) : "possible");
    printf("shared %s\n", access("/dev/qtb-native/marker", R_OK) == 0 ? "there" : "missing");
    printf("real-image %s\n", access("/opt/tor-browser", X_OK) == 0 ? "there" : "missing");
    if (mount("proc", "/proc", "proc", MS_NOSUID | MS_NODEV | MS_NOEXEC, NULL) != 0)
        return 1;
    /* with the flags of qtb-init, and as a control with others */
    printf("sysctl-as-init %s\n", sysctl(O_NOFOLLOW | O_NOCTTY));
    printf("sysctl-otherwise %s\n", sysctl(0));
    return fflush(stdout) == 0 ? 7 : 1;
}
