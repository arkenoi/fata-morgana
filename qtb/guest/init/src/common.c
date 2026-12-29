/* common.c -- see common.h. */
#include "common.h"

#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

static const char *log_component = "?";
static int log_fd = -1;
static bool log_debug_on;

uint64_t mono_ns(void)
{
    struct timespec ts;

    /* Cannot fail for CLOCK_MONOTONIC with a valid pointer. */
    (void)clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * NSEC_PER_SEC + (uint64_t)ts.tv_nsec;
}

void log_init(const char *component, int fd)
{
    log_component = component;
    log_fd = fd;
}

void log_set_debug(bool on)
{
    log_debug_on = on;
}

bool log_debug_enabled(void)
{
    return log_debug_on;
}

static void log_write(const char *event, const char *fmt, va_list ap)
{
    char line[512];
    uint64_t now = mono_ns();
    int n, m = 0;

    if (log_fd < 0)
        return;
    n = snprintf(line, sizeof(line), "qtb %llu.%06llu %s %s",
                 (unsigned long long)(now / NSEC_PER_SEC),
                 (unsigned long long)(now % NSEC_PER_SEC / 1000),
                 log_component, event);
    if (n < 0 || (size_t)n >= sizeof(line) - 2)
        return;
    if (fmt && fmt[0]) {
        line[n++] = ' ';
        m = vsnprintf(line + n, sizeof(line) - (size_t)n - 1, fmt, ap);
        if (m < 0)
            m = 0;
        /* An over-long line is cut, never split over two writes. */
        if ((size_t)m > sizeof(line) - (size_t)n - 2)
            m = (int)(sizeof(line) - (size_t)n - 2);
    }
    n += m;
    line[n++] = '\n';
    /* A lost log line must never stop the caller: the result is ignored on
     * purpose (the console may be gone while powering off). */
    if (write(log_fd, line, (size_t)n) < 0)
        return;
}

void log_event(const char *event, const char *fmt, ...)
{
    va_list ap;

    va_start(ap, fmt);
    log_write(event, fmt, ap);
    va_end(ap);
}

void log_debug(const char *event, const char *fmt, ...)
{
    va_list ap;

    if (!log_debug_on)
        return;
    va_start(ap, fmt);
    log_write(event, fmt, ap);
    va_end(ap);
}

void sanitize(char *dst, size_t dstsz, const char *src)
{
    size_t i;

    if (dstsz == 0)
        return;
    for (i = 0; i + 1 < dstsz && src[i]; i++) {
        unsigned char c = (unsigned char)src[i];

        dst[i] = (c > 0x20 && c < 0x7f) ? (char)c : '_';
    }
    dst[i] = '\0';
}

bool path_exists(const char *path)
{
    struct stat st;

    return lstat(path, &st) == 0;
}

bool parse_decimal(const char *text, long min, long max, long *value)
{
    char *end;

    if (!text || text[0] < '0' || text[0] > '9')
        return false;
    errno = 0;
    *value = strtol(text, &end, 10);
    return !errno && *end == '\0' && *value >= min && *value <= max;
}

ssize_t read_small_file(const char *path, char *buf, size_t bufsz)
{
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    size_t used = 0;
    int saved;

    if (fd < 0)
        return -1;
    for (;;) {
        ssize_t n = read(fd, buf + used, bufsz - used);

        if (n < 0) {
            if (errno == EINTR)
                continue;
            goto fail;
        }
        if (n == 0)
            break;
        used += (size_t)n;
        if (used == bufsz) {
            errno = EFBIG;
            goto fail;
        }
    }
    if (close(fd) < 0)
        return -1;
    buf[used] = '\0';
    return (ssize_t)used;
fail:
    saved = errno;
    (void)close(fd);
    errno = saved;
    return -1;
}

int write_small_file(const char *path, const char *data, size_t len, mode_t mode)
{
    int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC | O_NOFOLLOW, mode);
    size_t done = 0;
    int saved;

    if (fd < 0)
        return -1;
    while (done < len) {
        ssize_t n = write(fd, data + done, len - done);

        if (n < 0) {
            if (errno == EINTR)
                continue;
            saved = errno;
            (void)close(fd);
            errno = saved;
            return -1;
        }
        done += (size_t)n;
    }
    /* The mode argument of open() is filtered by the umask; the caller
     * asked for an exact mode. */
    if (fchmod(fd, mode) < 0) {
        saved = errno;
        (void)close(fd);
        errno = saved;
        return -1;
    }
    return close(fd);
}

int replace_small_file(const char *path, const char *data, size_t len, mode_t mode)
{
    char tmp[128];
    int saved;

    if (snprintf(tmp, sizeof(tmp), "%s.new", path) >= (int)sizeof(tmp)) {
        errno = ENAMETOOLONG;
        return -1;
    }
    if (write_small_file(tmp, data, len, mode) < 0 || rename(tmp, path) < 0) {
        saved = errno;
        (void)unlink(tmp);
        errno = saved;
        return -1;
    }
    return 0;
}

ssize_t run_capture(const char *const argv[], char *const envp[], char *buf,
                    size_t bufsz, int timeout_ms, pid_t *pid)
{
    uint64_t deadline = mono_ns() + (uint64_t)timeout_ms * NSEC_PER_MSEC;
    size_t used = 0;
    int pfd[2];
    ssize_t ret;

    *pid = -1;
    if (bufsz == 0 || pipe2(pfd, O_CLOEXEC) < 0)
        return -1;
    *pid = fork();
    if (*pid < 0) {
        (void)close(pfd[0]);
        (void)close(pfd[1]);
        return -1;
    }
    if (*pid == 0) {
        sigset_t none;
        int nullfd;

        (void)sigemptyset(&none);
        nullfd = open("/dev/null", O_RDONLY);
        if (sigprocmask(SIG_SETMASK, &none, NULL) < 0 || nullfd < 0 ||
            dup2(nullfd, STDIN_FILENO) < 0 || dup2(pfd[1], STDOUT_FILENO) < 0)
            _exit(126);
        /* The pipe ends are close-on-exec; this one is not. */
        if (nullfd > STDERR_FILENO)
            (void)close(nullfd);
        /* execve() wants "char *const argv[]" for historical reasons; it
         * does not modify the strings. */
        execve(argv[0], (char *const *)(uintptr_t)argv, envp);
        _exit(127);
    }
    (void)close(pfd[1]);

    for (;;) {
        struct pollfd p = { .fd = pfd[0], .events = POLLIN };
        uint64_t now = mono_ns();
        ssize_t n;
        int pr;

        if (now >= deadline) {
            (void)kill(*pid, SIGKILL);
            ret = -2;
            break;
        }
        pr = poll(&p, 1, (int)((deadline - now) / NSEC_PER_MSEC) + 1);
        if (pr < 0 && errno != EINTR) {
            ret = -1;
            break;
        }
        if (pr <= 0)
            continue;
        n = read(pfd[0], buf + used, bufsz - 1 - used);
        if (n < 0) {
            if (errno == EINTR)
                continue;
            ret = -1;
            break;
        }
        if (n == 0) {
            ret = (ssize_t)used;
            break;
        }
        used += (size_t)n;
        if (used == bufsz - 1) {
            /* More output than the caller can take is an error, not a
             * reason to act on half of it. */
            (void)kill(*pid, SIGKILL);
            errno = EFBIG;
            ret = -1;
            break;
        }
    }
    (void)close(pfd[0]);
    buf[used] = '\0';
    return ret;
}
