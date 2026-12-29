/*
 * crash-trace.so - LD_PRELOAD shim: print a backtrace when the process dies
 * of SIGSEGV, SIGBUS or SIGABRT.
 *
 * The bench images have no debugger.  The lines go to stderr in the form
 * "binary(+0xOFFSET) [address]"; resolve the offsets on the build host with
 *     addr2line -f -e <unstripped binary> 0xOFFSET
 */
#define _GNU_SOURCE
#include <execinfo.h>
#include <signal.h>
#include <string.h>
#include <unistd.h>

#define MAX_FRAMES 48

static void on_crash(int sig)
{
    static const char head[] = "crash-trace: fatal signal, backtrace follows\n";
    void *frames[MAX_FRAMES];
    int n;

    /* Nothing sensible can be done if these writes fail; the process dies anyway. */
    if (write(STDERR_FILENO, head, sizeof(head) - 1) < 0)
        _exit(128 + sig);
    n = backtrace(frames, MAX_FRAMES);
    backtrace_symbols_fd(frames, n, STDERR_FILENO);
    /* Die of the original signal so that the exit status stays truthful. */
    signal(sig, SIG_DFL);
    raise(sig);
}

__attribute__((constructor)) static void install(void)
{
    static const int sigs[] = { SIGSEGV, SIGBUS, SIGABRT };
    struct sigaction sa;
    void *warm_up[1];

    /* backtrace() loads libgcc on first use; do that now, not in the handler. */
    (void)backtrace(warm_up, 1);
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = on_crash;
    sa.sa_flags = SA_NODEFER;
    for (size_t i = 0; i < sizeof(sigs) / sizeof(sigs[0]); i++)
        (void)sigaction(sigs[i], &sa, NULL);
}
