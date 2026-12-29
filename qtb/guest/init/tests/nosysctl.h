/*
 * nosysctl.h -- keep qtb-init's hardening sysctls off the build machine.
 * TEST ONLY.
 *
 * /proc/sys is not namespaced for the values qtb-init sets (set_sysctls()
 * in ../src/qtb-init.c): wherever it runs in namespaces of the build machine,
 * it would change that machine. nosysctl_install() puts a seccomp filter on
 * the calling process and everything it starts that answers the open() of
 * such a file with ENOENT, which qtb-init takes for a kernel without it.
 *
 * A filter cannot look at a path, so it goes by the open flags: qtb-init uses
 * this combination for the sysctl files and for nothing else, and no program
 * of the guest was seen to. Should that change, the callers notice that the
 * machine's values moved: they compare them before and after.
 *
 * Users: tprobe.c ("tprobe nosysctl", run-native.sh and run-qemu.sh) and
 * test/native/nsrun.c.
 */
#ifndef QTB_TEST_NOSYSCTL_H
#define QTB_TEST_NOSYSCTL_H

#include <errno.h>
#include <fcntl.h>
#include <linux/audit.h>
#include <linux/filter.h>
#include <linux/seccomp.h>
#include <stddef.h>
#include <sys/prctl.h>
#include <sys/syscall.h>

#define NOSYSCTL_OPEN_FLAGS (O_WRONLY | O_CLOEXEC | O_NOFOLLOW | O_NOCTTY)
/* O_LARGEFILE as the x86-64 kernel sees it. musl adds it to every open();
 * glibc does not and defines the name as 0. */
#define NOSYSCTL_LARGEFILE 0100000U

/* Returns 0, or -1 with errno set. Needs root or no_new_privs; it does not
 * set the latter, because that is qtb-init's job and the tests check it. */
static inline int nosysctl_install(void)
{
    struct sock_filter code[] = {
        BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, arch)),
        BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, AUDIT_ARCH_X86_64, 0, 8),
        BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, nr)),
        BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, SYS_openat, 3, 0),
        BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, SYS_open, 0, 5),
        BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, args[1])),
        BPF_STMT(BPF_JMP | BPF_JA, 1),
        BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, args[2])),
        BPF_STMT(BPF_ALU | BPF_AND | BPF_K, ~NOSYSCTL_LARGEFILE),
        BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, NOSYSCTL_OPEN_FLAGS, 1, 0),
        BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ALLOW),
        BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | ENOENT),
    };
    struct sock_fprog prog = { .len = sizeof(code) / sizeof(code[0]), .filter = code };

    return prctl(PR_SET_SECCOMP, SECCOMP_MODE_FILTER, &prog, 0, 0);
}

#endif
