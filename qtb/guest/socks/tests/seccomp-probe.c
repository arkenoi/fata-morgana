/*
 * Checks the seccomp filter of qtb-socks from the inside.
 *
 *     seccomp-probe <inet: 0|1> <exec: 0|1>
 *
 * Linked with src/seccomp.c. Installs the filter exactly as the given mode
 * of qtb-socks does, then tries what the filter is meant to stop and what
 * it must leave alone, and prints one line per attempt. Exit status 0 only
 * if every attempt ended as expected.
 */
#include <errno.h>
#include <sched.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/prctl.h>
#include <sys/ptrace.h>
#include <sys/socket.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <unistd.h>

#include "../src/qtb-socks.h"

static int failures;

/* seccomp.c reports through the program's log functions. */
void logev(const char *event, const char *fmt, ...)
{
	va_list ap;

	printf("     filter says: %s ", event);
	va_start(ap, fmt);
	vprintf(fmt, ap);
	va_end(ap);
	printf("\n");
}

void die(const char *fmt, ...)
{
	va_list ap;

	va_start(ap, fmt);
	vfprintf(stderr, fmt, ap);
	va_end(ap);
	fputc('\n', stderr);
	exit(2);
}

/* want: 0 for success, else the errno the filter must produce. */
static void expect(const char *what, long ret, int want)
{
	int got = ret < 0 ? errno : 0;
	bool good = got == want;

	printf("%s %-28s %s", good ? "ok  " : "FAIL", what,
	       got ? strerror(got) : "allowed");
	if (!good)
		printf(" (expected %s)", want ? strerror(want) : "allowed");
	printf("\n");
	if (!good)
		failures++;
}

static long try_socket(int family, int type)
{
	int fd = socket(family, type, 0);

	if (fd >= 0 && close(fd) != 0)
		return -1;
	return fd < 0 ? -1 : 0;
}

/* execve() in a child, so that the probe itself goes on. */
static long try_exec(void)
{
	char *const argv[] = { (char *)"/bin/true", NULL };
	char *const envp[] = { NULL };
	int status;
	pid_t pid = fork();

	if (pid < 0)
		return -1;
	if (pid == 0) {
		execve(argv[0], argv, envp);
		_exit(errno == EPERM ? 77 : 78);
	}
	if (waitpid(pid, &status, 0) != pid)
		return -1;
	if (WIFEXITED(status) && WEXITSTATUS(status) == 0)
		return 0;
	errno = WIFEXITED(status) && WEXITSTATUS(status) == 77 ? EPERM : EIO;
	return -1;
}

int main(int argc, char **argv)
{
	bool inet, exec, have_inet6;

	if (argc != 3) {
		fprintf(stderr, "usage: seccomp-probe <inet 0|1> <exec 0|1>\n");
		return 2;
	}
	inet = atoi(argv[1]) != 0;
	exec = atoi(argv[2]) != 0;
	if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0) {
		perror("PR_SET_NO_NEW_PRIVS");
		return 2;
	}
	/* A kernel without IPv6 answers like the filter does; then the
	 * filter's own decision about AF_INET6 cannot be observed. */
	have_inet6 = try_socket(AF_INET6, SOCK_STREAM) == 0;
	sandbox_enter(inet, exec);

	expect("socket(AF_UNIX)", try_socket(AF_UNIX, SOCK_STREAM), 0);
	expect("socket(AF_INET)", try_socket(AF_INET, SOCK_STREAM),
	       inet ? 0 : EAFNOSUPPORT);
	if (inet && !have_inet6)
		printf("skip socket(AF_INET6): this kernel has no IPv6\n");
	else
		expect("socket(AF_INET6)", try_socket(AF_INET6, SOCK_STREAM),
		       inet ? 0 : EAFNOSUPPORT);
	expect("socket(AF_NETLINK)", try_socket(AF_NETLINK, SOCK_RAW),
	       EAFNOSUPPORT);
	expect("socket(AF_PACKET)", try_socket(AF_PACKET, SOCK_RAW),
	       EAFNOSUPPORT);
	expect("unshare(CLONE_NEWUSER)", unshare(CLONE_NEWUSER), EPERM);
	expect("unshare(CLONE_NEWNET)", unshare(CLONE_NEWNET), EPERM);
	expect("clone(CLONE_NEWUSER)",
	       syscall(SYS_clone, CLONE_NEWUSER | SIGCHLD, 0, 0, 0, 0), EPERM);
	expect("clone3()", syscall(SYS_clone3, NULL, 0), ENOSYS);
	expect("ptrace(PTRACE_TRACEME)", ptrace(PTRACE_TRACEME, 0, 0, 0),
	       EPERM);
	expect("bpf()", syscall(SYS_bpf, 0, NULL, 0), EPERM);
	expect("io_uring_setup()", syscall(SYS_io_uring_setup, 0, NULL), EPERM);
	expect("mount()", syscall(SYS_mount, NULL, NULL, NULL, 0, NULL), EPERM);
	expect("keyctl()", syscall(SYS_keyctl, 0, 0, 0, 0, 0), EPERM);
	expect("x32 system call", syscall(0x40000000 + SYS_getpid), ENOSYS);
	expect("fork() and execve()", try_exec(), exec ? 0 : EPERM);
	expect("getpid()", getpid() > 0 ? 0 : -1, 0);

	printf("%d failed\n", failures);
	return failures ? 1 : 0;
}
