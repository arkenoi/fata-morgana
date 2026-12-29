/*
 * qtb-socks: seccomp filter.
 *
 * What it is: a deny list. A filter is inherited across execve(), so in the
 * modes that start qrexec-client-vm the same filter also governs that
 * program, which is dynamically linked, talks to the Xen devices and is not ours
 * to audit call by call. An allow list tight enough to mean something for
 * the relay would risk breaking the child, and with it the only way to tor.
 * So the filter removes what neither program has any use for and what makes
 * up most of the kernel's local attack surface: namespaces, mounts, tracing
 * other processes, bpf, io_uring, keyrings, module and time functions, and
 * every socket family except the ones the selected mode needs.
 *
 * What it is not: a sandbox. open(), ioctl() and execve() stay available in
 * the qrexec modes, so code running in this process could still use
 * the devices under /dev/xen like qrexec-client-vm does.
 */
#include <errno.h>
#include <stddef.h>
#include <string.h>
#include <sys/prctl.h>
#include <sys/socket.h>
#include <sys/syscall.h>

#include "qtb-socks.h"

#if defined(__x86_64__)

#include <linux/audit.h>
#include <linux/filter.h>
#include <linux/seccomp.h>

/* Flags of clone() that create a namespace. */
#define NS_FLAGS 0x7e020000u

static const int denied[] = {
#ifndef QTB_SANITIZE
	/* LeakSanitizer stops its own process with ptrace at exit, so the
	 * sanitizer build of the test suite keeps this one call. */
	SYS_ptrace,
#endif
	SYS_process_vm_readv, SYS_process_vm_writev, SYS_kcmp,
	SYS_pidfd_getfd, SYS_process_madvise,
	SYS_unshare, SYS_setns,
	SYS_mount, SYS_umount2, SYS_pivot_root, SYS_chroot,
	SYS_open_tree, SYS_move_mount, SYS_fsopen, SYS_fsconfig, SYS_fsmount,
	SYS_fspick, SYS_mount_setattr,
	SYS_open_by_handle_at, SYS_name_to_handle_at, SYS_fanotify_init,
	SYS_bpf, SYS_perf_event_open, SYS_userfaultfd,
	SYS_io_uring_setup, SYS_io_uring_enter, SYS_io_uring_register,
	SYS_add_key, SYS_request_key, SYS_keyctl,
	SYS_init_module, SYS_finit_module, SYS_delete_module,
	SYS_kexec_load, SYS_kexec_file_load, SYS_reboot,
	SYS_swapon, SYS_swapoff, SYS_acct, SYS_quotactl, SYS_syslog,
	SYS_settimeofday, SYS_clock_settime, SYS_clock_adjtime, SYS_adjtimex,
	SYS_sethostname, SYS_setdomainname,
	SYS_iopl, SYS_ioperm, SYS_personality, SYS_vhangup,
	SYS_lookup_dcookie,
};

/* Only for a mode that never starts another program. */
static const int denied_exec[] = { SYS_execve, SYS_execveat };

/* The calls that carry the data: answered first, before the long list. */
static const int hot[] = {
	SYS_read, SYS_write, SYS_epoll_wait, SYS_epoll_pwait, SYS_close,
	SYS_accept4, SYS_shutdown,
};

#define MAX_INSNS 192

static struct sock_filter prog[MAX_INSNS];
static unsigned short nprog;

static void emit(unsigned short code, unsigned char jt, unsigned char jf,
		 unsigned int k)
{
	if (nprog >= MAX_INSNS)
		die("seccomp program too long");
	prog[nprog++] = (struct sock_filter){ code, jt, jf, k };
}

static void ret(unsigned int action)
{
	emit(BPF_RET | BPF_K, 0, 0, action);
}

/* "If the system call number is nr, return action." */
static void on_nr(int nr, unsigned int action)
{
	emit(BPF_JMP | BPF_JEQ | BPF_K, 0, 1, (unsigned int)nr);
	ret(action);
}

void sandbox_enter(bool allow_inet, bool allow_exec)
{
	struct sock_fprog fprog;
	size_t i;

	emit(BPF_LD | BPF_W | BPF_ABS, 0, 0,
	     offsetof(struct seccomp_data, arch));
	/* The 32-bit entry points number their calls differently and would
	 * walk past every test below. Nothing here uses them. */
	emit(BPF_JMP | BPF_JEQ | BPF_K, 1, 0, AUDIT_ARCH_X86_64);
	ret(SECCOMP_RET_KILL_PROCESS);
	emit(BPF_LD | BPF_W | BPF_ABS, 0, 0, offsetof(struct seccomp_data, nr));
	/* Same for the x32 numbers, which share the architecture value. */
	emit(BPF_JMP | BPF_JGE | BPF_K, 0, 1, 0x40000000u);
	ret(SECCOMP_RET_ERRNO | ENOSYS);

	for (i = 0; i < sizeof(hot) / sizeof(hot[0]); i++)
		on_nr(hot[i], SECCOMP_RET_ALLOW);
	for (i = 0; i < sizeof(denied) / sizeof(denied[0]); i++)
		on_nr(denied[i], SECCOMP_RET_ERRNO | EPERM);
	if (!allow_exec)
		for (i = 0; i < sizeof(denied_exec) / sizeof(denied_exec[0]); i++)
			on_nr(denied_exec[i], SECCOMP_RET_ERRNO | EPERM);

	/* clone3() hides its flags behind a pointer that a filter cannot
	 * follow; ENOSYS makes the C libraries fall back to clone(). */
	on_nr(SYS_clone3, SECCOMP_RET_ERRNO | ENOSYS);

	/* clone(): allowed unless it asks for a new namespace. */
	emit(BPF_JMP | BPF_JEQ | BPF_K, 0, 4, SYS_clone);
	emit(BPF_LD | BPF_W | BPF_ABS, 0, 0,
	     offsetof(struct seccomp_data, args[0]));
	emit(BPF_JMP | BPF_JSET | BPF_K, 0, 1, NS_FLAGS);
	ret(SECCOMP_RET_ERRNO | EPERM);
	ret(SECCOMP_RET_ALLOW);

	/* socket(): unix always, IP only in mode tcp, nothing else (no
	 * netlink, no packet sockets, no exotic protocol families). */
	if (allow_inet) {
		emit(BPF_JMP | BPF_JEQ | BPF_K, 0, 6, SYS_socket);
		emit(BPF_LD | BPF_W | BPF_ABS, 0, 0,
		     offsetof(struct seccomp_data, args[0]));
		emit(BPF_JMP | BPF_JEQ | BPF_K, 2, 0, AF_UNIX);
		emit(BPF_JMP | BPF_JEQ | BPF_K, 1, 0, AF_INET);
		emit(BPF_JMP | BPF_JEQ | BPF_K, 0, 1, AF_INET6);
	} else {
		emit(BPF_JMP | BPF_JEQ | BPF_K, 0, 4, SYS_socket);
		emit(BPF_LD | BPF_W | BPF_ABS, 0, 0,
		     offsetof(struct seccomp_data, args[0]));
		emit(BPF_JMP | BPF_JEQ | BPF_K, 0, 1, AF_UNIX);
	}
	ret(SECCOMP_RET_ALLOW);
	ret(SECCOMP_RET_ERRNO | EAFNOSUPPORT);

	ret(SECCOMP_RET_ALLOW);

	fprog.len = nprog;
	fprog.filter = prog;
	if (prctl(PR_SET_SECCOMP, SECCOMP_MODE_FILTER, &fprog, 0, 0) != 0) {
		/* A kernel without seccomp must not cost the user the
		 * browser's network; say so and go on. */
		logev("sandbox", "seccomp=off errno=%d", errno);
		return;
	}
	logev("sandbox", "seccomp=on rules=%u inet=%d exec=%d",
	      (unsigned)nprog, (int)allow_inet, (int)allow_exec);
}

#else /* another architecture: the tables above are x86-64 numbers */

void sandbox_enter(bool allow_inet, bool allow_exec)
{
	(void)allow_inet;
	(void)allow_exec;
	logev("sandbox", "seccomp=off reason=arch");
}

#endif
