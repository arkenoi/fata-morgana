/*
 * init.c -- tiny static PID 1 used to boot-test the launcher kernel.
 *
 * What it does, in order:
 *   1. Mounts /proc and reads /proc/uptime as its very first action and prints
 *        QTB-INIT uptime=<s> idle=<s> mono=<s>
 *      That number is "time to init": kernel entry -> first userspace
 *      instruction (plus one mount() and one read()).
 *   2. Mounts /sys, /dev (devtmpfs, unless the kernel already did), /dev/pts.
 *   3. Depending on words found in /proc/cmdline:
 *        qtb.probe   run the kernel feature self-check: the exact probes the
 *                    Firefox sandbox performs, the syscalls GTK/Firefox need,
 *                    the hardening "must be absent" list, and a listing of
 *                    the Xen/Qubes device nodes. One "QTB-PROBE ok|FAIL|info"
 *                    line each, and a final QTB-PROBE-SUMMARY line.
 *        qtb.ovl     run the overlay self-check: tmpfs upper layers over an
 *                    erofs lower layer, as the launcher mounts them, once per
 *                    set of overlay mount options. "QTB-OVL ok|FAIL|info"
 *                    lines and a final QTB-OVL-SUMMARY line.
 *        qtb.dmesg   dump the kernel log (with timestamps) from /dev/kmsg, so
 *                    the boot itself can run with "quiet" (no console cost)
 *                    and still be inspected afterwards.
 *        qtb.hold=N  sleep N seconds before powering off.
 *        qtb.reboot  force a reboot instead of power off.
 *   4. Prints QTB-DONE uptime=<s>, then powers off (Xen) or resets (anything
 *      else; run QEMU with -no-reboot so the reset ends the run).
 *
 * Build: see Makefile (static, no dependencies beyond libc). All Linux
 * constants that are not in every libc's headers are defined locally so the
 * file builds unchanged with glibc or musl.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <grp.h>
#include <sched.h>
#include <signal.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <dirent.h>
#include <sys/epoll.h>
#include <sys/eventfd.h>
#include <sys/inotify.h>
#include <sys/ioctl.h>
#include <sys/ipc.h>
#include <sys/mman.h>
#include <sys/mount.h>
#include <sys/prctl.h>
#include <sys/reboot.h>
#include <sys/shm.h>
#include <sys/signalfd.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/statfs.h>
#include <sys/syscall.h>
#include <sys/timerfd.h>
#include <sys/types.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <sys/xattr.h>
#include <netinet/in.h>

/* ---- constants not guaranteed by every libc --------------------------------- */
#ifndef SECCOMP_MODE_FILTER
#define SECCOMP_MODE_FILTER 2
#endif
#define QTB_SECCOMP_SET_MODE_FILTER 1
#define QTB_SECCOMP_FILTER_FLAG_TSYNC 1UL
#define QTB_SECCOMP_RET_ALLOW 0x7fff0000U
#define QTB_SECCOMP_RET_ERRNO 0x00050000U
#ifndef PR_SET_NO_NEW_PRIVS
#define PR_SET_NO_NEW_PRIVS 38
#endif
#ifndef MFD_CLOEXEC
#define MFD_CLOEXEC 1U
#endif
#ifndef MFD_ALLOW_SEALING
#define MFD_ALLOW_SEALING 2U
#endif
#ifndef F_ADD_SEALS
#define F_ADD_SEALS 1033
#define F_SEAL_SHRINK 0x0002
#endif
#ifndef GRND_NONBLOCK
#define GRND_NONBLOCK 1
#endif
struct qtb_sock_filter { uint16_t code; uint8_t jt, jf; uint32_t k; };
struct qtb_sock_fprog { unsigned short len; struct qtb_sock_filter *filter; };

/* x86-64 syscall numbers (the kernel under test is x86-64 only) */
#define NR_modify_ldt 154
#define NR_iopl 172
#define NR_init_module 175
#define NR_io_setup 206
#define NR_kexec_load 246
#define NR_seccomp 317
#define NR_getrandom 318
#define NR_memfd_create 319
#define NR_bpf 321
#define NR_userfaultfd 323
#define NR_membarrier 324
#define NR_io_uring_setup 425
#define NR_kcmp 312
#define NR_perf_event_open 298
#define NR_uname 63

static int n_ok, n_fail;
/* Prefix of the result lines: each self-check has its own, and its own counts. */
static const char *tag = "QTB-PROBE";

static void out(const char *fmt, ...)
{
    char buf[1024];
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(buf, sizeof buf, fmt, ap);
    va_end(ap);
    if (n > (int)sizeof buf) n = sizeof buf;
    if (write(1, buf, n) < 0) { /* nothing sensible to do */ }
}

static int slurp(const char *path, char *buf, size_t len)
{
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return -1;
    ssize_t n = read(fd, buf, len - 1);
    close(fd);
    if (n < 0) return -1;
    buf[n] = 0;
    while (n > 0 && (buf[n - 1] == '\n' || buf[n - 1] == ' ')) buf[--n] = 0;
    return (int)n;
}

static double mono(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec + ts.tv_nsec / 1e9;
}

static void check(int cond, const char *what, const char *detail)
{
    if (cond) n_ok++; else n_fail++;
    out("%s %s %s%s%s\n", tag, cond ? "ok  " : "FAIL", what,
        detail && *detail ? " -- " : "", detail ? detail : "");
}

static void info(const char *what, const char *val)
{
    out("%s info %s: %s\n", tag, what, val);
}

static const char *errstr(void) { return strerror(errno); }

/* expect syscall to fail with ENOSYS (feature compiled out) */
static void expect_enosys(const char *name, long nr)
{
    char d[96];
    errno = 0;
    long r = syscall(nr, 0, 0, 0, 0, 0, 0);
    snprintf(d, sizeof d, "ret=%ld errno=%d (%s)", r, errno, strerror(errno));
    check(r == -1 && errno == ENOSYS, name, d);
    if (r >= 0) close((int)r);
}

static void expect_absent(const char *path)
{
    char w[128];
    struct stat st;
    snprintf(w, sizeof w, "absent: %s", path);
    check(lstat(path, &st) != 0 && errno == ENOENT, w, "");
}

static void expect_present(const char *path)
{
    char w[128];
    struct stat st;
    snprintf(w, sizeof w, "present: %s", path);
    check(stat(path, &st) == 0, w, "");
}

static void expect_file(const char *path, const char *want)
{
    char b[256], w[200];
    int n = slurp(path, b, sizeof b);
    snprintf(w, sizeof w, "%s == %s", path, want);
    check(n >= 0 && strcmp(b, want) == 0, w, n < 0 ? "unreadable" : b);
}

static int write_str(const char *path, const char *s)
{
    int fd = open(path, O_WRONLY | O_CLOEXEC);
    if (fd < 0) return -1;
    ssize_t n = write(fd, s, strlen(s));
    int e = errno;
    close(fd);
    errno = e;
    return n == (ssize_t)strlen(s) ? 0 : -1;
}

/* fork a child that drops to uid/gid 1000 and runs fn(); returns child's exit code */
static int as_user(int (*fn)(void))
{
    pid_t p = fork();
    if (p < 0) return 250;
    if (p == 0) {
        if (setgroups(0, NULL) || setresgid(1000, 1000, 1000) || setresuid(1000, 1000, 1000))
            _exit(251);
        /* A uid change clears the dumpable flag, which makes the files under
         * /proc/self root-owned (uid_map would be unwritable). A real Firefox
         * never changed uid, so it is dumpable; restore that state to mirror it. */
        if (prctl(PR_SET_DUMPABLE, 1, 0, 0, 0))
            _exit(254);
        _exit(fn());
    }
    int st;
    if (waitpid(p, &st, 0) != p) return 252;
    if (!WIFEXITED(st)) return 253;
    return WEXITSTATUS(st);
}

/* --- Firefox SandboxInfo.cpp: CanCreateUserNamespace() ---------------------- */
static int ff_can_create_userns(void)
{
    pid_t pid = (pid_t)syscall(SYS_clone, SIGCHLD | CLONE_NEWUSER, NULL, NULL, NULL, NULL);
    if (pid == 0)
        _exit(unshare(CLONE_NEWPID) == 0 ? 0 : 1);
    if (pid < 0) return 10;
    int st;
    if (waitpid(pid, &st, 0) != pid) return 11;
    return (WIFEXITED(st) && WEXITSTATUS(st) == 0) ? 0 : 12;
}

/*
 * --- Firefox SandboxLaunch.cpp: the content-process launch sequence ----------
 * clone(NEWUSER|NEWPID|NEWNET|NEWIPC) -> write uid_map / setgroups / gid_map ->
 * CLONE_FS helper chroot()s the pair into /proc/self/fdinfo -> NO_NEW_PRIVS ->
 * seccomp-bpf filter with TSYNC. Exit code says how far it got.
 */
static int ff_launch_sequence(void)
{
    uid_t uid = getuid();
    gid_t gid = getgid();
    int flags = SIGCHLD | CLONE_NEWUSER | CLONE_NEWPID | CLONE_NEWNET | CLONE_NEWIPC;
    pid_t pid = (pid_t)syscall(SYS_clone, flags, NULL, NULL, NULL, NULL);
    if (pid < 0) return 20;
    if (pid == 0) {
        char buf[64];
        snprintf(buf, sizeof buf, "%u %u 1", uid, uid);
        if (write_str("/proc/self/uid_map", buf)) _exit(21);
        (void)write_str("/proc/self/setgroups", "deny");
        snprintf(buf, sizeof buf, "%u %u 1", gid, gid);
        if (write_str("/proc/self/gid_map", buf)) _exit(22);
        if (getpid() != 1) _exit(23);              /* we are init of the new pid ns */

        /* chroot helper: shares fs_struct with us, chroots both, exits */
        pid_t h = (pid_t)syscall(SYS_clone, SIGCHLD | CLONE_FS, NULL, NULL, NULL, NULL);
        if (h < 0) _exit(24);
        if (h == 0) {
            if (chroot("/proc/self/fdinfo")) _exit(1);
            if (chdir("/")) _exit(2);
            _exit(0);
        }
        int st;
        if (waitpid(h, &st, 0) != h || !WIFEXITED(st) || WEXITSTATUS(st) != 0) _exit(25);
        /* after the helper is gone its /proc/<pid>/fdinfo is an empty, dead dir */
        if (access("/proc", F_OK) == 0) _exit(26);  /* must NOT see the old root */

        if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0)) _exit(27);
        /* filter: uname -> EPERM, everything else -> ALLOW (arch check omitted: test only) */
        struct qtb_sock_filter f[] = {
            { 0x20, 0, 0, 0 },                                /* LD  W ABS nr */
            { 0x15, 0, 1, NR_uname },                         /* JEQ uname ? next : +1 */
            { 0x06, 0, 0, QTB_SECCOMP_RET_ERRNO | EPERM },    /* RET ERRNO(EPERM) */
            { 0x06, 0, 0, QTB_SECCOMP_RET_ALLOW },            /* RET ALLOW */
        };
        struct qtb_sock_fprog prog = { 4, f };
        if (syscall(NR_seccomp, QTB_SECCOMP_SET_MODE_FILTER, QTB_SECCOMP_FILTER_FLAG_TSYNC, &prog))
            _exit(28);
        char un[512];
        errno = 0;
        if (syscall(NR_uname, un) != -1 || errno != EPERM) _exit(29);
        _exit(0);
    }
    int st;
    if (waitpid(pid, &st, 0) != pid) return 30;
    if (!WIFEXITED(st)) return 31;
    return WEXITSTATUS(st);
}

static void list_dir(const char *what, const char *path)
{
    char line[900] = "";
    DIR *d = opendir(path);
    if (!d) { info(what, "(directory missing)"); return; }
    struct dirent *e;
    while ((e = readdir(d))) {
        if (e->d_name[0] == '.') continue;
        if (strlen(line) + strlen(e->d_name) + 2 >= sizeof line) break;
        strcat(line, e->d_name);
        strcat(line, " ");
    }
    closedir(d);
    info(what, *line ? line : "(empty)");
}

/*
 * Functional checks of the four interfaces libvchan/qrexec/gui-agent use.
 * ioctl numbers and structs are from include/uapi/xen/{privcmd,evtchn,gntalloc}.h
 * and include/xen/interface/io/xs_wire.h (written out here so that the test
 * needs no kernel headers).
 */
struct q_privcmd_hypercall { uint64_t op; uint64_t arg[5]; };
struct q_gntalloc_alloc { uint16_t domid; uint16_t flags; uint32_t count; uint64_t index; uint32_t gref_ids[1]; };
struct q_xsd_sockmsg { uint32_t type, req_id, tx_id, len; };
#define Q_IOC_NONE(type, nr, size) (((unsigned long)(type) << 8) | (nr) | ((unsigned long)(size) << 16))

static void xen_functional(void)
{
    char d[160];
    int fd, r;

    /* privcmd: HYPERVISOR_xen_version(XENVER_version). In a domU 6.18 returns
     * EPERM for every hypercall unless booted with xen_privcmd.unrestricted;
     * libvchan_is_open() (-> xc_evtchn_status) then reports "disconnected". */
    fd = open("/dev/xen/privcmd", O_RDWR | O_CLOEXEC);
    if (fd >= 0) {
        struct q_privcmd_hypercall h; memset(&h, 0, sizeof h);
        h.op = 17 /* __HYPERVISOR_xen_version */; h.arg[0] = 0 /* XENVER_version */;
        r = ioctl(fd, Q_IOC_NONE('P', 0, sizeof h), &h);
        if (r >= 0) snprintf(d, sizeof d, "Xen %d.%d", r >> 16, r & 0xffff); else snprintf(d, sizeof d, "%s", errstr());
        check(r >= 0, "privcmd hypercall (xen_version) allowed -- needs xen_privcmd.unrestricted", d);
        close(fd);
    } else check(0, "open /dev/xen/privcmd", errstr());

    /* evtchn: allocate an unbound port for dom0 (what a vchan server does) */
    fd = open("/dev/xen/evtchn", O_RDWR | O_CLOEXEC);
    if (fd >= 0) {
        unsigned int remote = 0;
        r = ioctl(fd, Q_IOC_NONE('E', 2, sizeof remote), &remote);
        if (r >= 0) snprintf(d, sizeof d, "port %d", r); else snprintf(d, sizeof d, "%s", errstr());
        check(r >= 0, "evtchn IOCTL_EVTCHN_BIND_UNBOUND_PORT(dom0)", d);
        close(fd);
    } else check(0, "open /dev/xen/evtchn", errstr());

    /* gntalloc: share one page with dom0 and map it (vchan server ring) */
    fd = open("/dev/xen/gntalloc", O_RDWR | O_CLOEXEC);
    if (fd >= 0) {
        struct q_gntalloc_alloc a; memset(&a, 0, sizeof a);
        a.domid = 0; a.flags = 1 /* GNTALLOC_FLAG_WRITABLE */; a.count = 1;
        r = ioctl(fd, Q_IOC_NONE('G', 5, sizeof a), &a);
        if (r == 0) {
            void *m = mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_SHARED, fd, (off_t)a.index);
            snprintf(d, sizeof d, "gref %u, mmap %s", a.gref_ids[0], m == MAP_FAILED ? errstr() : "ok");
            check(m != MAP_FAILED, "gntalloc IOCTL_GNTALLOC_ALLOC_GREF + mmap", d);
        } else check(0, "gntalloc IOCTL_GNTALLOC_ALLOC_GREF", errstr());
        close(fd);
    } else check(0, "open /dev/xen/gntalloc", errstr());

    fd = open("/dev/xen/gntdev", O_RDWR | O_CLOEXEC);
    check(fd >= 0, "open /dev/xen/gntdev", fd < 0 ? errstr() : ""); if (fd >= 0) close(fd);

    /* xenstore through /dev/xen/xenbus: XS_READ "domid" */
    fd = open("/dev/xen/xenbus", O_RDWR | O_CLOEXEC);
    if (fd >= 0) {
        struct { struct q_xsd_sockmsg h; char body[64]; } m; memset(&m, 0, sizeof m);
        m.h.type = 2 /* XS_READ */; m.h.len = 6; memcpy(m.body, "domid", 6);
        r = (int)write(fd, &m, sizeof m.h + 6);
        if (r == (int)(sizeof m.h + 6)) {
            memset(&m, 0, sizeof m);
            r = (int)read(fd, &m, sizeof m - 1);
            snprintf(d, sizeof d, "reply type %u len %u value '%.20s'", m.h.type, m.h.len, m.body);
            check(r >= (int)sizeof m.h && m.h.type == 2, "xenstore read of 'domid' via /dev/xen/xenbus", d);
        } else check(0, "xenstore write to /dev/xen/xenbus", errstr());
        close(fd);
    } else check(0, "open /dev/xen/xenbus", errstr());

    /* blkfront: read the first sector of every xvd* disk */
    {
        static const char *disks[] = { "xvda", "xvdb", "xvdc", "xvdd" };
        for (unsigned i = 0; i < sizeof disks / sizeof *disks; i++) {
            char path[64], sec[512];
            snprintf(path, sizeof path, "/dev/%s", disks[i]);
            fd = open(path, O_RDONLY | O_CLOEXEC);
            if (fd < 0) continue;
            r = (int)read(fd, sec, sizeof sec);
            snprintf(d, sizeof d, "%s at uptime %.3f s", r == 512 ? "512 bytes" : errstr(), mono());
            snprintf(path, sizeof path, "blkfront: read sector 0 of /dev/%s", disks[i]);
            check(r == 512, path, d);
            close(fd);
        }
    }
}

static void probe(void)
{
    char b[4096], d[200];
    int fd, r;

    out("QTB-PROBE ---- Firefox sandbox (security/sandbox/linux) ----\n");
    errno = 0;
    r = prctl(PR_SET_SECCOMP, SECCOMP_MODE_FILTER, NULL);
    snprintf(d, sizeof d, "ret=%d errno=%s", r, errstr());
    check(r == -1 && errno == EFAULT, "HasSeccompBPF: prctl(PR_SET_SECCOMP, FILTER, NULL) -> EFAULT", d);
    errno = 0;
    r = (int)syscall(NR_seccomp, QTB_SECCOMP_SET_MODE_FILTER, QTB_SECCOMP_FILTER_FLAG_TSYNC, NULL);
    snprintf(d, sizeof d, "ret=%d errno=%s", r, errstr());
    check(r == -1 && errno == EFAULT, "HasSeccompTSync: seccomp(SET_MODE_FILTER, TSYNC, NULL) -> EFAULT", d);
    expect_present("/proc/self/ns/user");
    expect_present("/proc/self/ns/pid");
    expect_present("/proc/self/ns/net");
    expect_present("/proc/self/ns/ipc");
    r = as_user(ff_can_create_userns);
    snprintf(d, sizeof d, "child exit=%d", r);
    check(r == 0, "CanCreateUserNamespace as uid 1000: clone(NEWUSER)+unshare(NEWPID)", d);
    r = as_user(ff_launch_sequence);
    snprintf(d, sizeof d, "child exit=%d (0=all steps passed)", r);
    check(r == 0, "content launch as uid 1000: clone(NEWUSER|NEWPID|NEWNET|NEWIPC), uid/gid_map, "
                  "chroot(/proc/self/fdinfo), NO_NEW_PRIVS, seccomp filter+TSYNC", d);
    if (slurp("/proc/sys/net/core/bpf_jit_enable", b, sizeof b) >= 0) info("net.core.bpf_jit_enable", b);
    else info("net.core.bpf_jit_enable", "(absent)");

    out("QTB-PROBE ---- syscalls GTK/Firefox/Qubes agents rely on ----\n");
    fd = (int)syscall(NR_memfd_create, "qtb", MFD_CLOEXEC | MFD_ALLOW_SEALING);
    check(fd >= 0, "memfd_create(MFD_ALLOW_SEALING)", fd < 0 ? errstr() : "");
    if (fd >= 0) { check(fcntl(fd, F_ADD_SEALS, F_SEAL_SHRINK) == 0, "fcntl(F_ADD_SEALS)", ""); close(fd); }
    fd = epoll_create1(EPOLL_CLOEXEC);   check(fd >= 0, "epoll_create1", fd < 0 ? errstr() : ""); if (fd >= 0) close(fd);
    fd = eventfd(0, EFD_CLOEXEC);        check(fd >= 0, "eventfd", fd < 0 ? errstr() : "");       if (fd >= 0) close(fd);
    { sigset_t m; sigemptyset(&m); sigaddset(&m, SIGUSR1);
      fd = signalfd(-1, &m, SFD_CLOEXEC); check(fd >= 0, "signalfd", fd < 0 ? errstr() : "");     if (fd >= 0) close(fd); }
    fd = timerfd_create(CLOCK_MONOTONIC, TFD_CLOEXEC); check(fd >= 0, "timerfd_create", fd < 0 ? errstr() : ""); if (fd >= 0) close(fd);
    fd = inotify_init1(IN_CLOEXEC);      check(fd >= 0, "inotify_init1", fd < 0 ? errstr() : ""); if (fd >= 0) close(fd);
    { timer_t t; struct sigevent se; memset(&se, 0, sizeof se); se.sigev_notify = SIGEV_SIGNAL; se.sigev_signo = SIGALRM;
      r = (int)syscall(SYS_timer_create, CLOCK_MONOTONIC, &se, &t);
      check(r == 0, "timer_create (POSIX timers)", r ? errstr() : ""); }
    { struct timespec res; r = clock_getres(CLOCK_MONOTONIC, &res);
      snprintf(d, sizeof d, "%ld ns", (long)res.tv_nsec);
      /* hrtimers need a clocksource flagged VALID_FOR_HRES. On a platform
       * without a known TSC frequency (plain QEMU) that is "tsc", registered
       * about 1 s after boot once the TSC is refined; until then the kernel
       * runs on "tsc-early" in low-res mode. Xen supplies the TSC frequency,
       * so there this must hold from the first instruction of init. */
      { char cs[64];
        if (!(r == 0 && res.tv_nsec == 1) &&
            slurp("/sys/devices/system/clocksource/clocksource0/current_clocksource", cs, sizeof cs) >= 0 &&
            strcmp(cs, "tsc-early") == 0)
            info("high-resolution timers not active yet (clocksource still tsc-early; QEMU-only, see init.c)", d);
        else
            check(r == 0 && res.tv_sec == 0 && res.tv_nsec == 1, "high-resolution timers: clock_getres(MONOTONIC) == 1 ns", d); } }
    r = shmget(IPC_PRIVATE, 4096, IPC_CREAT | 0600);
    check(r >= 0, "shmget (SysV shm, X11 MIT-SHM)", r < 0 ? errstr() : ""); if (r >= 0) shmctl(r, IPC_RMID, NULL);
    { void *p = mmap(NULL, 1 << 20, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
      check(p != MAP_FAILED && madvise(p, 1 << 20, MADV_DONTNEED) == 0, "madvise(MADV_DONTNEED)", "");
      check(p != MAP_FAILED && madvise(p, 1 << 20, 8 /* MADV_FREE */) == 0, "madvise(MADV_FREE)", ""); }
    r = (int)syscall(NR_membarrier, 0 /* QUERY */, 0, 0);
    check(r >= 0, "membarrier(QUERY)", r < 0 ? errstr() : "");
    { int sv[2]; r = socketpair(AF_UNIX, SOCK_SEQPACKET | SOCK_CLOEXEC, 0, sv);
      check(r == 0, "socketpair(AF_UNIX, SOCK_SEQPACKET)", r ? errstr() : ""); if (!r) { close(sv[0]); close(sv[1]); } }
    fd = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0); check(fd >= 0, "socket(AF_INET, SOCK_STREAM)", fd < 0 ? errstr() : ""); if (fd >= 0) close(fd);
    fd = socket(AF_NETLINK, SOCK_RAW | SOCK_CLOEXEC, 0 /* NETLINK_ROUTE */); check(fd >= 0, "socket(AF_NETLINK, NETLINK_ROUTE) (ip addr/route)", fd < 0 ? errstr() : ""); if (fd >= 0) close(fd);
    fd = open("/dev/ptmx", O_RDWR | O_NOCTTY | O_CLOEXEC); check(fd >= 0, "open(/dev/ptmx) (Unix98 pty)", fd < 0 ? errstr() : ""); if (fd >= 0) close(fd);
    { char rnd[16]; errno = 0; r = (int)syscall(NR_getrandom, rnd, sizeof rnd, GRND_NONBLOCK);
      snprintf(d, sizeof d, "ret=%d errno=%s at uptime %.3f", r, r < 0 ? errstr() : "-", mono());
      check(r == (int)sizeof rnd, "getrandom(GRND_NONBLOCK): CRNG already initialised when init runs", d); }
    { struct flock fl = { .l_type = F_WRLCK, .l_whence = SEEK_SET };
      fd = open("/qtb-lock", O_RDWR | O_CREAT | O_CLOEXEC, 0600);
      if (fd < 0) fd = open("/dev/shm-qtb-lock", O_RDWR | O_CREAT | O_CLOEXEC, 0600);
      if (fd < 0) { (void)mkdir("/tmp", 0777); (void)mount("tmpfs", "/tmp", "tmpfs", 0, NULL); fd = open("/tmp/qtb-lock", O_RDWR | O_CREAT | O_CLOEXEC, 0600); }
      check(fd >= 0 && fcntl(fd, F_SETLK, &fl) == 0, "fcntl(F_SETLK) POSIX file lock (profile lock, SQLite)", fd < 0 ? errstr() : ""); if (fd >= 0) close(fd); }
    expect_present("/dev/tty0");
    expect_present("/dev/tty7");

    out("QTB-PROBE ---- hardening: things that must NOT be there ----\n");
    expect_enosys("io_uring_setup -> ENOSYS", NR_io_uring_setup);
    expect_enosys("io_setup (kernel AIO) -> ENOSYS", NR_io_setup);
    expect_enosys("bpf -> ENOSYS", NR_bpf);
    expect_enosys("userfaultfd -> ENOSYS", NR_userfaultfd);
    expect_enosys("modify_ldt -> ENOSYS", NR_modify_ldt);
    expect_enosys("iopl -> ENOSYS", NR_iopl);
    expect_enosys("init_module -> ENOSYS", NR_init_module);
    expect_enosys("kexec_load -> ENOSYS", NR_kexec_load);
    expect_enosys("kcmp -> ENOSYS", NR_kcmp);
    expect_absent("/dev/mem");
    expect_absent("/dev/port");
    expect_absent("/proc/kallsyms");
    expect_absent("/proc/kcore");
    expect_absent("/proc/modules");
    expect_absent("/proc/sys/kernel/modprobe");
    expect_absent("/sys/kernel/debug");
    expect_file("/proc/sys/kernel/dmesg_restrict", "1");
    expect_file("/proc/sys/kernel/yama/ptrace_scope", "1");
    expect_file("/proc/sys/kernel/randomize_va_space", "2");
    expect_file("/proc/sys/vm/mmap_rnd_bits", "32");
    expect_file("/proc/sys/vm/mmap_min_addr", "65536");
    r = slurp("/proc/self/maps", b, sizeof b);
    check(r >= 0 && !strstr(b, "[vsyscall]"), "no [vsyscall] page in /proc/self/maps", "");
    r = slurp("/proc/sys/kernel/perf_event_paranoid", b, sizeof b);
    info("kernel.perf_event_paranoid (PERF_EVENTS is forced on x86)", r >= 0 ? b : "(absent)");

    out("QTB-PROBE ---- filesystems / platform ----\n");
    r = slurp("/proc/filesystems", b, sizeof b);
    if (r >= 0) {
        static const char *want[] = { "erofs", "squashfs", "ext4", "overlay", "tmpfs", "devtmpfs", "devpts", "proc", "sysfs" };
        for (unsigned i = 0; i < sizeof want / sizeof *want; i++) {
            char w[64], needle[32];
            snprintf(needle, sizeof needle, "\t%s\n", want[i]);
            snprintf(w, sizeof w, "filesystem registered: %s", want[i]);
            /* slurp() strips the trailing newline of the last line */
            size_t wl = strlen(want[i]), bl = strlen(b);
            int last = bl >= wl && strcmp(b + bl - wl, want[i]) == 0;
            check(strstr(b, needle) != NULL || last, w, "");
        }
    }
    if (slurp("/proc/cmdline", b, sizeof b) >= 0) info("cmdline", b);
    if (slurp("/proc/version", b, sizeof b) >= 0) info("version", b);
    if (slurp("/sys/devices/system/cpu/online", b, sizeof b) >= 0) info("cpus online", b);
    if (slurp("/sys/devices/system/clocksource/clocksource0/current_clocksource", b, sizeof b) >= 0) info("clocksource current", b);
    if (slurp("/sys/devices/system/clocksource/clocksource0/available_clocksource", b, sizeof b) >= 0) info("clocksource available", b);
    if (slurp("/proc/meminfo", b, 200) >= 0) { char *nl = strchr(b, '\n'); if (nl) { nl = strchr(nl + 1, '\n'); if (nl) *nl = 0; }
        for (char *p = b; *p; p++) { if (*p == '\n') *p = ';'; }
        info("meminfo", b); }
    {
        DIR *dd = opendir("/sys/devices/system/cpu/vulnerabilities");
        struct dirent *e;
        while (dd && (e = readdir(dd))) {
            char p[300], w[300];
            if (e->d_name[0] == '.') continue;
            snprintf(p, sizeof p, "/sys/devices/system/cpu/vulnerabilities/%s", e->d_name);
            if (slurp(p, b, 200) < 0) continue;
            snprintf(w, sizeof w, "vuln %s", e->d_name);
            info(w, b);
        }
        if (dd) closedir(dd);
    }

    out("QTB-PROBE ---- Xen / Qubes interfaces (only meaningful under Xen) ----\n");
    if (slurp("/sys/hypervisor/type", b, sizeof b) >= 0 && strcmp(b, "xen") == 0) {
        info("/sys/hypervisor/type", b);
        if (slurp("/sys/hypervisor/guest_type", b, sizeof b) >= 0) info("/sys/hypervisor/guest_type", b);
        (void)mount("xenfs", "/proc/xen", "xenfs", 0, NULL);
        expect_present("/dev/xen/evtchn");
        expect_present("/dev/xen/gntdev");
        expect_present("/dev/xen/gntalloc");
        expect_present("/dev/xen/privcmd");
        expect_present("/dev/xen/xenbus");
        expect_present("/dev/xen/hypercall");
        expect_present("/proc/xen/xenbus");
        expect_present("/proc/xen/privcmd");
        expect_present("/dev/hvc0");
        expect_present("/sys/module/xen_gntalloc/parameters/limit");
        expect_present("/sys/devices/system/xen_memory/xen_memory0/target_kb");
        expect_present("/sys/devices/system/xen_memory/xen_memory0/scrub_pages");
        if (slurp("/sys/devices/system/xen_memory/xen_memory0/scrub_pages", b, sizeof b) >= 0) info("balloon scrub_pages", b);
        if (slurp("/sys/module/xen_gntalloc/parameters/limit", b, sizeof b) >= 0) info("xen_gntalloc.limit", b);
        if (slurp("/proc/xen/capabilities", b, sizeof b) >= 0) info("/proc/xen/capabilities", *b ? b : "(empty = unprivileged domU)");
        list_dir("/dev/xen", "/dev/xen");
        list_dir("/sys/bus/xen/devices", "/sys/bus/xen/devices");
        list_dir("/sys/class/net", "/sys/class/net");
        list_dir("/sys/block", "/sys/block");
        if (slurp("/sys/hypervisor/guest_type", b, sizeof b) >= 0) info("/sys/hypervisor/guest_type", b);
        if (slurp("/sys/devices/system/cpu/online", b, sizeof b) >= 0) info("cpus online", b);
        xen_functional();
    } else {
        info("/sys/hypervisor/type", "not xen (expected under plain QEMU): Xen checks skipped");
        list_dir("/sys/class/net", "/sys/class/net");
        list_dir("/sys/block", "/sys/block");
    }
    out("QTB-PROBE-SUMMARY ok=%d fail=%d\n", n_ok, n_fail);
}

/* ---- qtb.ovl: writable overlays as the launcher mounts them ------------------
 *
 * DESIGN.md section 5 makes directories of the read-only erofs image writable
 * by mounting an overlay over each of them whose upper layer is on a tmpfs.
 * This builds exactly that and performs what a browser does to its profile:
 * remove and rename files, empty, remove and re-create directories, rename
 * directories, change the mode and then the data of a large file. It does so
 * once per set of overlay mount options, each time with a fresh upper layer.
 *
 * The lower layer is /ovl/seed of an erofs file system (mk-ovl-seed.sh): the
 * root file system itself when the kernel mounted an erofs root (on Xen, as
 * in production), otherwise the image /ovl-lower.erofs of the initramfs,
 * copied into /dev/ram0 (plain QEMU: the test variant of the kernel has that
 * one RAM disk for this purpose, see qemu-test.config).
 *
 * overlayfs does not refuse a mount when the upper layer cannot hold its
 * trusted.overlay.* attributes: it drops redirect_dir and metacopy and fails
 * later, in the middle of an operation. So "the mount succeeded" proves
 * nothing; the options are read back from /proc/self/mountinfo and their
 * effect is checked in the upper layer.
 */
#define QTB_EROFS_MAGIC 0xE0F5E1E2L
#define OVL_BIG_SIZE 65536

static const char *ovl_label;   /* option set under test, prefixed to each result */

static void ocheck(int cond, const char *what, const char *detail)
{
    char w[300];
    snprintf(w, sizeof w, "[%s] %s", ovl_label, what);
    check(cond, w, detail);
}

/* "ok" or the error of the call that just returned r */
static const char *rcstr(int r)
{
    static char d[96];
    if (r == 0) return "";
    snprintf(d, sizeof d, "ret=%d errno=%d (%s)", r, errno, strerror(errno));
    return d;
}

static int file_is(const char *path, const char *want)
{
    char b[64];
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return 0;
    ssize_t n = read(fd, b, sizeof b - 1);
    close(fd);
    return n == (ssize_t)strlen(want) && memcmp(b, want, (size_t)n) == 0;
}

/* big.bin as shipped is OVL_BIG_SIZE times 'Q'; `first` is the expected byte 0 */
static int big_is(const char *path, char first)
{
    static char b[OVL_BIG_SIZE + 1];
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return 0;
    ssize_t n = read(fd, b, sizeof b);
    close(fd);
    if (n != OVL_BIG_SIZE || b[0] != first) return 0;
    for (int i = 1; i < OVL_BIG_SIZE; i++)
        if (b[i] != 'Q') return 0;
    return 1;
}

static int gone(const char *path)
{
    struct stat st;
    return lstat(path, &st) != 0 && errno == ENOENT;
}

/* number of entries besides "." and "..", -1 on error */
static int dir_entries(const char *path)
{
    DIR *d = opendir(path);
    struct dirent *e;
    int n = 0;
    if (!d) return -1;
    while ((e = readdir(d)))
        if (strcmp(e->d_name, ".") && strcmp(e->d_name, "..")) n++;
    closedir(d);
    return n;
}

static int copy_file(const char *from, const char *to)
{
    static char b[65536];
    int in = open(from, O_RDONLY | O_CLOEXEC), o, rc = 0;
    ssize_t n;
    if (in < 0) return -1;
    o = open(to, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
    if (o < 0) { close(in); return -1; }
    while ((n = read(in, b, sizeof b)) > 0)
        if (write(o, b, (size_t)n) != n) { rc = -1; break; }
    if (n < 0) rc = -1;
    close(in);
    if (close(o) != 0) rc = -1;
    return rc;
}

/* Super-block options of the overlay mounted on `mnt`, as the kernel reports
 * them (they show redirect_dir/metacopy only when really in effect). */
static int mount_opts(const char *mnt, char *buf, size_t len)
{
    static char mi[16384];
    char *line, *save = NULL;
    int fd = open("/proc/self/mountinfo", O_RDONLY | O_CLOEXEC), found = -1;
    ssize_t n;
    if (fd < 0) return -1;
    n = read(fd, mi, sizeof mi - 1);
    close(fd);
    if (n < 0) return -1;
    mi[n] = 0;
    for (line = strtok_r(mi, "\n", &save); line; line = strtok_r(NULL, "\n", &save)) {
        /* "id parent maj:min root MOUNTPOINT opts ... - FSTYPE source SUPEROPTS" */
        char mp[256], fs[32], so[1024];
        char *sep = strstr(line, " - ");
        if (!sep || sscanf(line, "%*s %*s %*s %*s %255s", mp) != 1) continue;
        if (sscanf(sep + 3, "%31s %*s %1023s", fs, so) != 2) continue;
        if (strcmp(mp, mnt) || strcmp(fs, "overlay")) continue;
        snprintf(buf, len, "%s", so);
        found = 0;
    }
    return found;
}

/* Is `opt` one of the comma-separated options in `opts`? */
static int has_opt(const char *opts, const char *opt)
{
    size_t l = strlen(opt);
    for (const char *p = opts; (p = strstr(p, opt)); p += l)
        if ((p == opts || p[-1] == ',') && (p[l] == 0 || p[l] == ',')) return 1;
    return 0;
}

/* Print overlayfs' kernel messages; return how many are about xattrs (the
 * sign that the upper layer cannot hold them), -1 if the log is unreadable. */
static int ovl_kmsg(void)
{
    static char rec[8192];
    int fd = open("/dev/kmsg", O_RDONLY | O_NONBLOCK | O_CLOEXEC), bad = 0;
    if (fd < 0) return -1;
    for (;;) {
        ssize_t n = read(fd, rec, sizeof rec - 1);
        if (n < 0) {
            if (errno == EPIPE) continue;       /* record overwritten, skip */
            break;                              /* EAGAIN: end of log */
        }
        rec[n] = 0;
        char *text = strchr(rec, ';');
        if (!text || strncmp(++text, "overlayfs: ", 11)) continue;
        char *nl = strchr(text, '\n');
        if (nl) *nl = 0;
        info("kernel log", text);
        if (strstr(text, "xattr")) bad++;
    }
    close(fd);
    return bad;
}

/* Find or make the erofs file system; on success `base` is where it is mounted
 * ("" = it is the root file system). */
static int ovl_lower_fs(char *base, size_t len)
{
    static char b[65536];
    struct statfs sf;
    int in, o;
    ssize_t n;

    if (statfs("/", &sf) == 0 && (long)sf.f_type == (long)QTB_EROFS_MAGIC) {
        base[0] = 0;
        info("lower layer", "/ovl/seed of the erofs root file system");
        return 0;
    }
    in = open("/ovl-lower.erofs", O_RDONLY | O_CLOEXEC);
    if (in < 0) { info("lower layer", "root is not erofs and there is no /ovl-lower.erofs"); return -1; }
    o = open("/dev/ram0", O_WRONLY | O_CLOEXEC);
    if (o < 0) { info("lower layer", "no /dev/ram0 to put /ovl-lower.erofs on (not the qemu test kernel?)"); close(in); return -1; }
    while ((n = read(in, b, sizeof b)) > 0)
        if (write(o, b, (size_t)n) != n) { n = -1; break; }
    close(in);
    if (close(o) != 0 || n < 0) { info("lower layer", "copy to /dev/ram0 failed"); return -1; }
    snprintf(base, len, "/ovl-lowerfs");
    if (mkdir(base, 0755) != 0 && errno != EEXIST) return -1;
    if (mount("/dev/ram0", base, "erofs", MS_RDONLY, NULL) != 0) { info("lower layer: mount erofs from /dev/ram0", errstr()); return -1; }
    info("lower layer", "/ovl/seed of /ovl-lower.erofs, copied into /dev/ram0");
    return 0;
}

struct ovl_set {
    const char *name;       /* also the extra mount options, "" = none */
    int redirect, metacopy; /* what must then be in effect */
};

static void ovl_one(const struct ovl_set *s, int idx, const char *lower, const char *rw)
{
    char up[200], wk[200], o[700], eff[1024], a[260], b[260], d[200];
    struct stat st;
    int r, redirect, metacopy;

    ovl_label = *s->name ? s->name : "no options";
    snprintf(up, sizeof up, "%s/%d", rw, idx);
    snprintf(wk, sizeof wk, "%s/%d/work", rw, idx);
    if (mkdir(up, 0700) != 0 || mkdir(wk, 0700) != 0) { ocheck(0, "directories for the upper layer", errstr()); return; }
    snprintf(up, sizeof up, "%s/%d/upper", rw, idx);
    if (mkdir(up, 0755) != 0) { ocheck(0, "directories for the upper layer", errstr()); return; }
    snprintf(o, sizeof o, "lowerdir=%s,upperdir=%s,workdir=%s%s%s", lower, up, wk, *s->name ? "," : "", s->name);
    /* over the lower directory itself, nosuid,nodev: what qtb-init does */
    r = mount("overlay", lower, "overlay", MS_NOSUID | MS_NODEV, o);
    ocheck(r == 0, "mount is accepted", rcstr(r));
    if (r != 0) return;
    if (mount_opts(lower, eff, sizeof eff) != 0) snprintf(eff, sizeof eff, "(not found in mountinfo)");
    info("options in effect", eff);
    redirect = has_opt(eff, "redirect_dir=on");
    metacopy = has_opt(eff, "metacopy=on");
    if (s->redirect) ocheck(redirect, "redirect_dir=on is in effect, not dropped", "");
    if (s->metacopy) ocheck(metacopy, "metacopy=on is in effect, not dropped", "");

    /* files */
    snprintf(a, sizeof a, "%s/file-rm.txt", lower);
    r = unlink(a);
    ocheck(r == 0 && gone(a), "unlink of an image file", rcstr(r));
    snprintf(a, sizeof a, "%s/file-mv.txt", lower);
    snprintf(b, sizeof b, "%s/file-mv2.txt", lower);
    r = rename(a, b);
    ocheck(r == 0 && gone(a) && file_is(b, "file-mv\n"), "rename of an image file", rcstr(r));

    /* An untouched, empty image directory: removing it is a plain whiteout,
     * creating it again needs the "opaque" attribute. */
    snprintf(a, sizeof a, "%s/dir-empty", lower);
    r = rmdir(a);
    ocheck(r == 0 && gone(a), "rmdir of an empty image directory", rcstr(r));
    r = mkdir(a, 0755);
    ocheck(r == 0, "mkdir of the directory just removed", rcstr(r));

    /* An image directory with content: empty it, remove it, create it again.
     * The new directory must not show the old content. */
    snprintf(a, sizeof a, "%s/dir-rm/keep.txt", lower);
    r = unlink(a);
    ocheck(r == 0, "unlink of the file in an image directory", rcstr(r));
    snprintf(a, sizeof a, "%s/dir-rm", lower);
    r = rmdir(a);
    ocheck(r == 0 && gone(a), "rmdir of the emptied image directory", rcstr(r));
    r = mkdir(a, 0755);
    ocheck(r == 0, "mkdir of that directory again", rcstr(r));
    r = dir_entries(a);
    snprintf(d, sizeof d, "entries=%d", r);
    ocheck(r == 0, "the re-created directory is empty", d);

    /* Renaming an image directory. Only redirect_dir=on makes rename(2) work
     * on it; otherwise overlayfs answers EXDEV by design and the caller has to
     * copy and remove, as mv(1) does. */
    snprintf(a, sizeof a, "%s/dir-mv", lower);
    snprintf(b, sizeof b, "%s/dir-mv2", lower);
    r = rename(a, b);
    if (redirect) {
        ocheck(r == 0, "rename(2) of an image directory", rcstr(r));
    } else {
        ocheck(r == -1 && errno == EXDEV, "rename(2) of an image directory answers EXDEV without redirect_dir", rcstr(r));
        snprintf(a, sizeof a, "%s/dir-mv2/sub", lower);
        r = mkdir(b, 0755) == 0 && mkdir(a, 0755) == 0 ? 0 : -1;
        if (r == 0) {
            snprintf(a, sizeof a, "%s/dir-mv/a.txt", lower);
            snprintf(b, sizeof b, "%s/dir-mv2/a.txt", lower);
            r = copy_file(a, b);
        }
        if (r == 0) {
            snprintf(a, sizeof a, "%s/dir-mv/sub/b.txt", lower);
            snprintf(b, sizeof b, "%s/dir-mv2/sub/b.txt", lower);
            r = copy_file(a, b);
        }
        ocheck(r == 0, "... copy of the directory instead", rcstr(r));
        snprintf(a, sizeof a, "%s/dir-mv/a.txt", lower);
        snprintf(b, sizeof b, "%s/dir-mv/sub/b.txt", lower);
        r = unlink(a) == 0 && unlink(b) == 0 ? 0 : -1;
        ocheck(r == 0, "... unlink of the original files", rcstr(r));
        snprintf(a, sizeof a, "%s/dir-mv/sub", lower);
        r = rmdir(a);
        ocheck(r == 0, "... rmdir of the original subdirectory", rcstr(r));
        snprintf(a, sizeof a, "%s/dir-mv", lower);
        r = rmdir(a);
        ocheck(r == 0, "... rmdir of the original directory", rcstr(r));
    }
    snprintf(a, sizeof a, "%s/dir-mv2/a.txt", lower);
    snprintf(b, sizeof b, "%s/dir-mv2/sub/b.txt", lower);
    snprintf(d, sizeof d, "%s/dir-mv", lower);
    ocheck(file_is(a, "mv-a\n") && file_is(b, "mv-b\n") && gone(d),
           "the directory is at its new name with its content, the old name is gone", "");
    if (redirect) {
        snprintf(a, sizeof a, "%s/dir-mv2", up);
        ssize_t n = lgetxattr(a, "trusted.overlay.redirect", d, sizeof d - 1);
        if (n >= 0) d[n] = 0; else snprintf(d, sizeof d, "(none: %s)", errstr());
        ocheck(n > 0, "the upper layer records the rename as a redirect, not a copy", d);
    }

    /* A metadata change on a large image file, then a data change. With
     * metacopy=on the first must not copy the data into the tmpfs. */
    snprintf(a, sizeof a, "%s/big.bin", lower);
    snprintf(b, sizeof b, "%s/big.bin", up);
    r = chmod(a, 0600);
    ocheck(r == 0 && big_is(a, 'Q'), "chmod of a 64 KiB image file, content unchanged", rcstr(r));
    if (lstat(b, &st) != 0) {
        ocheck(0, "the file was copied up", errstr());
    } else {
        int mc = lgetxattr(b, "trusted.overlay.metacopy", NULL, 0) >= 0;
        snprintf(d, sizeof d, "upper copy: %lld bytes in 512-byte blocks=%lld, metacopy attribute %s",
                 (long long)st.st_size, (long long)st.st_blocks, mc ? "set" : "not set");
        if (metacopy) ocheck(mc && st.st_blocks == 0, "... copied up without its data", d);
        else info("chmod copied the data up", d);
    }
    {
        int fd = open(a, O_WRONLY | O_CLOEXEC);
        r = fd >= 0 && pwrite(fd, "X", 1, 0) == 1 ? 0 : -1;
        if (fd >= 0 && close(fd) != 0) r = -1;
        ocheck(r == 0 && big_is(a, 'X'), "write into that file: one byte changed, the rest intact", rcstr(r));
        r = lstat(b, &st) == 0 && st.st_blocks > 0 && lgetxattr(b, "trusted.overlay.metacopy", NULL, 0) < 0;
        ocheck(r, "... its data is in the upper layer now", "");
    }

    /* new content */
    snprintf(a, sizeof a, "%s/new.txt", lower);
    snprintf(b, sizeof b, "%s/new.txt", up);
    r = -1;
    {
        int fd = open(a, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0644);
        if (fd >= 0) { r = write(fd, "new\n", 4) == 4 ? 0 : -1; if (close(fd) != 0) r = -1; }
    }
    ocheck(r == 0 && file_is(a, "new\n") && file_is(b, "new\n"), "a new file lands in the upper layer", rcstr(r));

    r = umount(lower);
    ocheck(r == 0, "umount", rcstr(r));
}

static void ovl_probe(void)
{
    /* metacopy=on alone: overlayfs then turns redirect_dir on by itself. */
    static const struct ovl_set sets[] = {
        { "", 0, 0 },
        { "redirect_dir=on", 1, 0 },
        { "metacopy=on", 1, 1 },
        { "redirect_dir=on,metacopy=on", 1, 1 },
    };
    char base[64], lower[128], rw[128], d[160];
    int saved_ok = n_ok, saved_fail = n_fail, r;
    const char *saved_tag = tag;

    tag = "QTB-OVL";
    n_ok = n_fail = 0;
    ovl_label = "setup";
    r = ovl_lower_fs(base, sizeof base);
    ocheck(r == 0, "an erofs file system for the lower layer", "");
    if (r == 0) {
        snprintf(lower, sizeof lower, "%s/ovl/seed", base);
        snprintf(rw, sizeof rw, "%s/ovl/rw", base);
        r = mount("tmpfs", rw, "tmpfs", MS_NOSUID | MS_NODEV, "mode=0700,size=8m");
        ocheck(r == 0, "tmpfs for the upper layers", rcstr(r));
    }
    if (r == 0) {
        /* The namespaces overlayfs uses (trusted.*) and, for information,
         * the one an unprivileged user gets with the same option. */
        r = setxattr(rw, "trusted.qtb.probe", "1", 1, 0);
        ocheck(r == 0, "tmpfs stores trusted.* extended attributes (CONFIG_TMPFS_XATTR)", rcstr(r));
        r = setxattr(rw, "user.qtb.probe", "1", 1, 0);
        info("tmpfs user.* extended attributes", r == 0 ? "supported" : errstr());
        for (unsigned i = 0; i < sizeof sets / sizeof sets[0]; i++)
            ovl_one(&sets[i], (int)i, lower, rw);
        ovl_label = "all";
        r = ovl_kmsg();
        snprintf(d, sizeof d, "%d message(s)", r);
        ocheck(r == 0, "overlayfs logged no complaint about extended attributes", d);
    }
    out("QTB-OVL-SUMMARY ok=%d fail=%d\n", n_ok, n_fail);
    tag = saved_tag;
    n_ok = saved_ok;
    n_fail = saved_fail;
}

static void dump_kmsg(void)
{
    static char rec[8192];
    int fd = open("/dev/kmsg", O_RDONLY | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) { out("QTB-DMESG cannot open /dev/kmsg: %s\n", errstr()); return; }
    out("QTB-DMESG-BEGIN\n");
    for (;;) {
        ssize_t n = read(fd, rec, sizeof rec - 1);
        if (n < 0) {
            if (errno == EPIPE) continue;      /* record overwritten, skip */
            break;                             /* EAGAIN: end of log */
        }
        rec[n] = 0;
        /* "prio,seq,usec,flags[,..];text\n" possibly followed by " KEY=val\n" lines */
        char *semi = strchr(rec, ';');
        if (!semi) continue;
        unsigned long long usec = 0;
        char *c1 = strchr(rec, ',');
        char *c2 = c1 ? strchr(c1 + 1, ',') : NULL;
        if (c2) usec = strtoull(c2 + 1, NULL, 10);
        char *text = semi + 1;
        char *nl = strchr(text, '\n');
        if (nl) *nl = 0;
        out("[%5llu.%06llu] %s\n", usec / 1000000ULL, usec % 1000000ULL, text);
    }
    close(fd);
    out("QTB-DMESG-END\n");
}

int main(int argc, char **argv)
{
    char up[128], cmdline[2048];

    /* Installed a second time as /sbin/poweroff: the target of the kernel's
     * static usermode helper (what "xl shutdown" / qvm-shutdown ends up
     * running, see hardening.config). */
    if (getpid() != 1) {
        /* a usermode helper starts without stdio */
        int c = open("/dev/console", O_WRONLY | O_NOCTTY);
        if (c >= 0 && c != 1) { dup2(c, 1); close(c); }
        out("QTB-POWEROFF-HELPER argv0=%s uptime=%.3f\n", argc > 0 ? argv[0] : "?", mono());
        sync();
        reboot(RB_POWER_OFF);
        reboot(RB_HALT_SYSTEM);
        return 1;
    }

    /* 1. time-to-init: do this before anything else */
    (void)mkdir("/proc", 0555);
    (void)mount("proc", "/proc", "proc", MS_NOSUID | MS_NODEV | MS_NOEXEC, NULL);
    if (slurp("/proc/uptime", up, sizeof up) < 0) strcpy(up, "? ?");
    {
        char *sp = strchr(up, ' ');
        if (sp) *sp++ = 0;
        out("QTB-INIT uptime=%s idle=%s mono=%.6f pid=%d\n", up, sp ? sp : "?", mono(), (int)getpid());
    }

    /* 2. the usual mounts (ignore errors: the kernel may have mounted /dev) */
    (void)mkdir("/sys", 0555);
    (void)mount("sysfs", "/sys", "sysfs", MS_NOSUID | MS_NODEV | MS_NOEXEC, NULL);

    /* qtb.onlinecpus: for a "maxcpus=1" boot. Bring the remaining CPUs up from
     * user space (a real launcher would do this in the background while it
     * already starts the browser) and report how long each one takes. */
    if (slurp("/proc/cmdline", cmdline, sizeof cmdline) >= 0 && strstr(cmdline, "qtb.onlinecpus")) {
        for (int cpu = 1; cpu < 64; cpu++) {
            char path[96], st[8];
            snprintf(path, sizeof path, "/sys/devices/system/cpu/cpu%d/online", cpu);
            if (slurp(path, st, sizeof st) < 0) break;
            if (st[0] != '0') continue;
            double t0 = mono();
            int fd = open(path, O_WRONLY | O_CLOEXEC), ok = fd >= 0 && write(fd, "1", 1) == 1;
            if (fd >= 0) close(fd);
            out("QTB-CPU cpu%d online %s in %.3f ms (uptime now %.3f s)\n", cpu, ok ? "ok" : "FAILED", (mono() - t0) * 1e3, mono());
        }
    }
    (void)mkdir("/dev", 0755);
    (void)mount("devtmpfs", "/dev", "devtmpfs", MS_NOSUID, "mode=0755");
    (void)mkdir("/dev/pts", 0755);
    (void)mount("devpts", "/dev/pts", "devpts", MS_NOSUID | MS_NOEXEC, "mode=0620,ptmxmode=0666");

    if (slurp("/proc/cmdline", cmdline, sizeof cmdline) < 0) cmdline[0] = 0;

    if (strstr(cmdline, "qtb.probe")) probe();
    if (strstr(cmdline, "qtb.ovl")) ovl_probe();
    if (strstr(cmdline, "qtb.dmesg")) dump_kmsg();
    {
        char *h = strstr(cmdline, "qtb.hold=");
        if (h) {
            /* QTB-HOLD is the marker a dom0-side test waits for before it
             * asks for a shutdown ("xl shutdown" -> /sbin/poweroff helper). */
            out("QTB-HOLD %d uptime=%.3f\n", atoi(h + 9), mono());
            sleep((unsigned)atoi(h + 9));
        }
    }

    if (slurp("/proc/uptime", up, sizeof up) >= 0) {
        char *sp = strchr(up, ' ');
        if (sp) *sp = 0;
        out("QTB-DONE uptime=%s\n", up);
    }
    sync();
    /*
     * Power off. Under Xen this is a hypercall and always works. Under plain
     * QEMU this kernel has no working ACPI power-off (no ACPI interpreter
     * without PCI, see README), and RB_POWER_OFF would just halt -- so reset
     * instead and let "qemu -no-reboot" turn the reset into an exit.
     */
    {
        char hv[32];
        int xen = slurp("/sys/hypervisor/type", hv, sizeof hv) >= 0 && strcmp(hv, "xen") == 0;
        if (!xen || strstr(cmdline, "qtb.reboot"))
            reboot(RB_AUTOBOOT);
        reboot(RB_POWER_OFF);
        reboot(RB_AUTOBOOT);
    }
    for (;;) pause();
}
