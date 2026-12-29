/*
 * nsrun: run the /sbin/init of a qtb root image as PID 1 of new namespaces.
 * TEST ONLY, part of test/native (README.md says what it is good for).
 *
 *   nsrun --dev BLOCKDEV --root DIR --console FIFO --shared DIR
 *         [--bind SRC:DST]... [--cgroup DIR] [--cpus LIST] [--ram-mib N]
 *
 * The child gets its own PID, mount, network, IPC and UTS namespace, mounts
 * the erofs image read-only on DIR, puts a small /dev in place and the
 * stand-ins over the files they replace (--bind, DST is a path of the image),
 * enters the image with pivot_root() and executes /sbin/init. The image is
 * not written to: everything is a mount of the child's namespace and gone
 * with it.
 *
 *   --console   a FIFO; it becomes /dev/console, so the caller sees each
 *               line at the moment it is written
 *   --shared    a host directory that appears as /dev/qtb-native: the
 *               sockets and files the stand-ins use
 *   --cgroup    cgroup (version 2) the child enters before it does anything
 *   --cpus      the child and all it starts may run on these CPUs only
 *   --ram-mib   what the guest is told about the size of its memory; 0 or
 *               absent: this machine's. qtb-init sizes the tmpfs mounts by
 *               sysinfo(), and the browser asks it too; a seccomp filter
 *               hands that one system call to this program, which answers
 *               with N MiB and no swap. This limits nothing, it only informs.
 *
 * Prints "pid <n>" (the child's pid here) once the child is about to execute
 * init, then serves sysinfo() until the child ends, and exits with the
 * child's status, or 128 + the signal that ended it.
 *
 * Two things of qtb-init would reach out of the namespaces, always prevented:
 * CAP_SYS_TIME is removed from the bounding set, or it would shift this
 * machine's clock; and its hardening sysctls "do not exist", or it would set
 * this machine's (guest/init/tests/nosysctl.h says how).
 */
#define _GNU_SOURCE
#include "../../guest/init/tests/nosysctl.h"
#include <errno.h>
#include <fcntl.h>
#include <linux/audit.h>
#include <linux/capability.h>
#include <linux/filter.h>
#include <linux/seccomp.h>
#include <poll.h>
#include <sched.h>
#include <signal.h>
#include <stdarg.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mount.h>
#include <sys/prctl.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/sysinfo.h>
#include <sys/sysmacros.h>
#include <sys/wait.h>
#include <unistd.h>

#define MAX_BINDS 32
#define SHARED_DIR "/dev/qtb-native"

struct options {
    const char *dev, *root, *console, *shared, *cgroup, *cpus;
    char *binds[MAX_BINDS];
    int nbinds;
    unsigned long ram_mib;
};

__attribute__((noreturn, format(printf, 1, 2)))
static void die(const char *fmt, ...)
{
    int saved = errno;
    va_list ap;

    fprintf(stderr, "nsrun: ");
    va_start(ap, fmt);
    vfprintf(stderr, fmt, ap);
    va_end(ap);
    fprintf(stderr, ": %s\n", strerror(saved));
    exit(125);
}

/* ROOT + PATH; the result is only valid until the next call. */
static const char *in_root(const struct options *o, const char *path)
{
    static char buf[4096];
    int n = snprintf(buf, sizeof(buf), "%s%s", o->root, path);

    if (n < 0 || (size_t)n >= sizeof(buf)) {
        errno = ENAMETOOLONG;
        die("%s", path);
    }
    return buf;
}

static void make_node(const struct options *o, const char *path, mode_t mode, dev_t dev)
{
    /* The umask is 0 here. */
    if (mknod(in_root(o, path), mode, dev) != 0)
        die("mknod %s", path);
}

static void bind_over(const char *src, const char *dst)
{
    if (mount(src, dst, NULL, MS_BIND, NULL) != 0)
        die("bind %s on %s", src, dst);
}

/* What the guest kernel's devtmpfs holds, as far as somebody looks at it. The
 * nodes in /dev/xen are plain files: qtb-init sets owners and modes on
 * them, and the only two programs that would open them natively have
 * stand-ins for the libraries that do it. */
static void make_dev(const struct options *o)
{
    static const struct { const char *path; unsigned major, minor; } nodes[] = {
        { "/dev/null", 1, 3 }, { "/dev/zero", 1, 5 }, { "/dev/full", 1, 7 },
        { "/dev/random", 1, 8 }, { "/dev/urandom", 1, 9 },
        { "/dev/tty", 5, 0 }, { "/dev/ptmx", 5, 2 },
    };
    static const char *const xen[] = {
        "/dev/xen/evtchn", "/dev/xen/gntalloc", "/dev/xen/gntdev",
        "/dev/xen/hypercall", "/dev/xen/privcmd", "/dev/xen/xenbus",
    };
    size_t i;

    if (mount("dev", in_root(o, "/dev"), "tmpfs", MS_NOSUID, "mode=0755") != 0)
        die("tmpfs on /dev");
    for (i = 0; i < sizeof(nodes) / sizeof(nodes[0]); i++)
        make_node(o, nodes[i].path, S_IFCHR | 0666, makedev(nodes[i].major, nodes[i].minor));
    make_node(o, "/dev/kmsg", S_IFREG | 0600, 0);
    make_node(o, "/dev/console", S_IFREG | 0600, 0);
    bind_over(o->console, in_root(o, "/dev/console"));
    if (mkdir(in_root(o, "/dev/xen"), 0755) != 0)
        die("mkdir /dev/xen");
    for (i = 0; i < sizeof(xen) / sizeof(xen[0]); i++)
        make_node(o, xen[i], S_IFREG | 0600, 0);
    if (mkdir(in_root(o, SHARED_DIR), 0755) != 0)
        die("mkdir " SHARED_DIR);
    bind_over(o->shared, in_root(o, SHARED_DIR));
}

static void join_cgroup(const char *dir)
{
    char path[4096];
    int n = snprintf(path, sizeof(path), "%s/cgroup.procs", dir), fd;

    if (n < 0 || (size_t)n >= sizeof(path)) {
        errno = ENAMETOOLONG;
        die("%s", dir);
    }
    fd = open(path, O_WRONLY | O_CLOEXEC);
    if (fd < 0 || write(fd, "0", 1) != 1 || close(fd) != 0)
        die("%s", path);
}

static void set_cpus(const char *list)
{
    cpu_set_t set;
    const char *p = list;

    CPU_ZERO(&set);
    while (*p) {
        char *end;
        unsigned long cpu = strtoul(p, &end, 10);

        if (end == p || cpu >= CPU_SETSIZE || (*end && *end != ',')) {
            errno = EINVAL;
            die("--cpus %s", list);
        }
        CPU_SET(cpu, &set);
        p = *end ? end + 1 : end;
    }
    if (sched_setaffinity(0, sizeof(set), &set) != 0)
        die("--cpus %s", list);
}

/* Returns the descriptor on which this process's sysinfo() calls, and those
 * of everything it will ever start, can be answered. */
static int filter_sysinfo(void)
{
    struct sock_filter code[] = {
        BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, arch)),
        BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, AUDIT_ARCH_X86_64, 0, 2),
        BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, nr)),
        BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, SYS_sysinfo, 1, 0),
        BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ALLOW),
        BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_USER_NOTIF),
    };
    struct sock_fprog prog = { .len = sizeof(code) / sizeof(code[0]), .filter = code };
    long fd = syscall(SYS_seccomp, SECCOMP_SET_MODE_FILTER,
                      (unsigned long)SECCOMP_FILTER_FLAG_NEW_LISTENER, &prog);

    if (fd < 0)
        die("seccomp");
    return (int)fd;
}

static void send_fd(int sock, int fd)
{
    char byte = 'x';
    struct iovec iov = { .iov_base = &byte, .iov_len = 1 };
    union { struct cmsghdr align; char buf[CMSG_SPACE(sizeof(int))]; } u;
    struct msghdr msg = { .msg_iov = &iov, .msg_iovlen = 1 };
    struct cmsghdr *c;

    memset(&u, 0, sizeof(u));
    if (fd >= 0) {
        msg.msg_control = u.buf;
        msg.msg_controllen = sizeof(u.buf);
        c = CMSG_FIRSTHDR(&msg);
        c->cmsg_level = SOL_SOCKET;
        c->cmsg_type = SCM_RIGHTS;
        c->cmsg_len = CMSG_LEN(sizeof(int));
        memcpy(CMSG_DATA(c), &fd, sizeof(int));
    }
    if (sendmsg(sock, &msg, MSG_NOSIGNAL) != 1)
        die("sendmsg");
}

/* Returns the descriptor the child sent, -1 if it sent the byte without one;
 * ends the program if the child died before that. */
static int recv_fd(int sock)
{
    char byte;
    struct iovec iov = { .iov_base = &byte, .iov_len = 1 };
    union { struct cmsghdr align; char buf[CMSG_SPACE(sizeof(int))]; } u;
    struct msghdr msg = { .msg_iov = &iov, .msg_iovlen = 1,
                          .msg_control = u.buf, .msg_controllen = sizeof(u.buf) };
    struct cmsghdr *c;
    ssize_t n;
    int fd = -1;

    do {
        n = recvmsg(sock, &msg, MSG_CMSG_CLOEXEC);
    } while (n < 0 && errno == EINTR);
    if (n != 1)
        exit(125);      /* the child has said why */
    c = CMSG_FIRSTHDR(&msg);
    if (c && c->cmsg_level == SOL_SOCKET && c->cmsg_type == SCM_RIGHTS)
        memcpy(&fd, CMSG_DATA(c), sizeof(int));
    return fd;
}

__attribute__((noreturn))
static void child(const struct options *o, int sock)
{
    static char init[] = "/sbin/init", home[] = "HOME=/", term[] = "TERM=linux";
    char *const argv[] = { init, NULL };
    char *const envp[] = { home, term, NULL };  /* what a kernel gives PID 1 */
    struct rlimit files;
    int i, fd, listener = -1;

    /* This process is PID 1 of its namespace: the guest ends with nsrun. */
    if (prctl(PR_SET_PDEATHSIG, SIGKILL, 0, 0, 0) != 0)
        die("PR_SET_PDEATHSIG");
    if (o->cgroup)
        join_cgroup(o->cgroup);
    if (o->cpus)
        set_cpus(o->cpus);
    if (setsid() < 0)
        die("setsid");
    (void)umask(0);
    if (mount(NULL, "/", NULL, MS_REC | MS_PRIVATE, NULL) != 0)
        die("private mounts");
    if (mount(o->dev, o->root, "erofs", MS_RDONLY, NULL) != 0)
        die("mount %s on %s", o->dev, o->root);
    make_dev(o);
    for (i = 0; i < o->nbinds; i++) {
        char *colon = strchr(o->binds[i], ':');

        if (!colon || colon[1] != '/') {
            errno = EINVAL;
            die("--bind %s", o->binds[i]);
        }
        *colon = '\0';
        bind_over(o->binds[i], in_root(o, colon + 1));
    }
    (void)umask(022);
    if (chdir(o->root) != 0 || syscall(SYS_pivot_root, ".", ".") != 0 ||
        umount2(".", MNT_DETACH) != 0 || chdir("/") != 0)
        die("pivot_root");
    /* qtb-init asks for 1024/524288. Where this program's caller may not
     * raise the hard limit that fails as a whole, so set what is possible. */
    if (getrlimit(RLIMIT_NOFILE, &files) != 0)
        die("getrlimit");
    files.rlim_cur = files.rlim_max < 1024 ? files.rlim_max : 1024;
    if (setrlimit(RLIMIT_NOFILE, &files) != 0)
        die("setrlimit");
    if (prctl(PR_CAPBSET_DROP, CAP_SYS_TIME, 0, 0, 0) != 0)
        die("dropping CAP_SYS_TIME");
    if (nosysctl_install() != 0)
        die("seccomp filter for the sysctls");
    if (o->ram_mib)
        listener = filter_sysinfo();
    send_fd(sock, listener);

    /* A kernel starts PID 1 with the console as stdio and nothing else. */
    fd = open("/dev/console", O_RDWR | O_NOCTTY);
    if (fd < 0)
        die("/dev/console");
    if (dup2(fd, 0) < 0 || dup2(fd, 1) < 0 || dup2(fd, 2) < 0)
        die("dup2");
    if (close_range(3, ~0U, 0) != 0)
        die("close_range");
    execve(init, argv, envp);
    die("%s", init);
}

/* Answer one sysinfo() call: the real values, but for a machine of ram_mib. */
static void answer(int listener, unsigned long ram_mib)
{
    struct seccomp_notif req;
    struct seccomp_notif_resp resp;
    struct sysinfo si;
    char path[64];
    unsigned long long freeram;
    int fd;

    memset(&req, 0, sizeof(req));
    if (ioctl(listener, SECCOMP_IOCTL_NOTIF_RECV, &req) != 0) {
        if (errno == ENOENT || errno == EINTR)
            return;     /* the caller was killed meanwhile */
        die("SECCOMP_IOCTL_NOTIF_RECV");
    }
    memset(&resp, 0, sizeof(resp));
    resp.id = req.id;
    resp.error = -EFAULT;
    if (sysinfo(&si) != 0)
        die("sysinfo");
    freeram = (unsigned long long)si.freeram * si.mem_unit;
    si.mem_unit = 1;
    si.totalram = ram_mib << 20;
    /* Free on this machine says nothing about the guest, which at the time
     * somebody asks has at least half of its memory left. */
    si.freeram = freeram < si.totalram / 2 ? (unsigned long)freeram : si.totalram / 2;
    si.sharedram = si.bufferram = 0;
    si.totalswap = si.freeswap = 0;
    si.totalhigh = si.freehigh = 0;
    (void)snprintf(path, sizeof(path), "/proc/%u/mem", req.pid);
    fd = open(path, O_RDWR | O_CLOEXEC);
    if (fd >= 0) {
        /* The call is still pending: the pid above is still the caller's. */
        if (ioctl(listener, SECCOMP_IOCTL_NOTIF_ID_VALID, &req.id) == 0 &&
            pwrite(fd, &si, sizeof(si), (off_t)req.data.args[0]) == (ssize_t)sizeof(si))
            resp.error = 0;
        if (close(fd) != 0)
            die("close %s", path);
    }
    if (ioctl(listener, SECCOMP_IOCTL_NOTIF_SEND, &resp) != 0 && errno != ENOENT)
        die("SECCOMP_IOCTL_NOTIF_SEND");
}

static void parse(struct options *o, int argc, char **argv)
{
    int i;

    for (i = 1; i + 1 < argc; i += 2) {
        const char *k = argv[i];
        char *v = argv[i + 1], *end;

        if (strcmp(k, "--dev") == 0) o->dev = v;
        else if (strcmp(k, "--root") == 0) o->root = v;
        else if (strcmp(k, "--console") == 0) o->console = v;
        else if (strcmp(k, "--shared") == 0) o->shared = v;
        else if (strcmp(k, "--cgroup") == 0) o->cgroup = v;
        else if (strcmp(k, "--cpus") == 0) o->cpus = v;
        else if (strcmp(k, "--bind") == 0 && o->nbinds < MAX_BINDS) o->binds[o->nbinds++] = v;
        else if (strcmp(k, "--ram-mib") == 0) {
            o->ram_mib = strtoul(v, &end, 10);
            if (end == v || *end || o->ram_mib > (1UL << 24))
                break;
        } else {
            break;
        }
    }
    if (i != argc || !o->dev || !o->root || !o->console || !o->shared) {
        fprintf(stderr, "usage: nsrun --dev BLOCKDEV --root DIR --console FIFO --shared DIR\n"
                        "             [--bind SRC:DST]... [--cgroup DIR] [--cpus LIST] [--ram-mib N]\n");
        exit(2);
    }
}

int main(int argc, char **argv)
{
    static struct options o;
    int sock[2], listener, pidfd, status;
    long pid;

    parse(&o, argc, argv);
    if (socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, sock) != 0)
        die("socketpair");
    /* Like fork(), but the child is PID 1 of a new PID namespace while this
     * process stays outside of all the new namespaces. */
    pid = syscall(SYS_clone, (unsigned long)(CLONE_NEWPID | CLONE_NEWNS | CLONE_NEWNET |
                                             CLONE_NEWIPC | CLONE_NEWUTS | SIGCHLD),
                  NULL, NULL, NULL, 0UL);
    if (pid < 0)
        die("clone");
    if (pid == 0) {
        if (close(sock[0]) != 0)
            die("close");
        child(&o, sock[1]);
    }
    if (close(sock[1]) != 0)
        die("close");
    pidfd = (int)syscall(SYS_pidfd_open, (pid_t)pid, 0U);
    if (pidfd < 0)
        die("pidfd_open");
    listener = recv_fd(sock[0]);
    printf("pid %ld\n", pid);
    if (fflush(stdout) != 0)
        die("stdout");

    for (;;) {
        struct pollfd p[2] = {
            { .fd = pidfd, .events = POLLIN },
            { .fd = listener, .events = POLLIN },
        };

        if (poll(p, 2, -1) < 0) {
            if (errno == EINTR)
                continue;
            die("poll");
        }
        if (p[1].revents & POLLIN)
            answer(listener, o.ram_mib);
        else if (p[1].revents)
            listener = -1;      /* nobody is left who could ask */
        if (p[0].revents)
            break;
    }
    if (waitpid((pid_t)pid, &status, 0) != (pid_t)pid)
        die("waitpid");
    return WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
}
