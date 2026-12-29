/*
 * bt - bench timing helper (static binary, used in dom0 and in bench guests)
 *
 *   bt now                 print CLOCK_MONOTONIC as seconds.microseconds
 *   bt mark NAME [TEXT..]  print "@@EVENT NAME mono=<s.us> wall=<s.us> TEXT"
 *   bt follow PREFIX FILE [FILE...]
 *                          wait for each FILE to appear, then follow it like
 *                          "tail -f" and print every complete line as
 *                          "PREFIX[<basename>] <mono s.us> | <line>".
 *                          The first line seen per file also produces
 *                          "@@EVENT first-output:<basename> mono=..".
 *                          Uses a 2 ms poll loop; never exits.
 *
 * If $BT_EVENT_FILE is set, every @@EVENT line is also appended to it.
 * All timestamps come from the clock of the domain bt runs in.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

static double clk(clockid_t id)
{
    struct timespec ts;
    clock_gettime(id, &ts);
    return ts.tv_sec + ts.tv_nsec / 1e9;
}

static void event(const char *name, const char *extra)
{
    double m = clk(CLOCK_MONOTONIC), w = clk(CLOCK_REALTIME);
    const char *ef = getenv("BT_EVENT_FILE");

    printf("@@EVENT %s mono=%.6f wall=%.6f%s%s\n", name, m, w, extra[0] ? " " : "", extra);
    fflush(stdout);
    if (ef) {
        FILE *f = fopen(ef, "a");
        if (f) {
            fprintf(f, "@@EVENT %s mono=%.6f wall=%.6f%s%s\n", name, m, w, extra[0] ? " " : "", extra);
            fclose(f);
        }
    }
}

struct follow {
    const char *path;
    const char *base;
    int fd;
    int seen;
    char buf[8192];
    size_t len;
};

static void emit(const char *prefix, struct follow *f, const char *line, size_t n)
{
    double t = clk(CLOCK_MONOTONIC);
    if (!f->seen) {
        char name[300];
        f->seen = 1;
        snprintf(name, sizeof(name), "first-output:%s", f->base);
        event(name, "");
    }
    printf("%s[%s] %.6f | %.*s\n", prefix, f->base, t, (int)n, line);
}

static int do_follow(const char *prefix, int n, char **paths)
{
    struct follow *fs = calloc(n, sizeof(*fs));
    struct timespec nap = { 0, 2 * 1000 * 1000 };
    int i;

    if (!fs)
        return 1;
    for (i = 0; i < n; i++) {
        const char *b = strrchr(paths[i], '/');
        fs[i].path = paths[i];
        fs[i].base = b ? b + 1 : paths[i];
        fs[i].fd = -1;
    }
    setvbuf(stdout, NULL, _IOLBF, 0);
    for (;;) {
        int progress = 0;
        for (i = 0; i < n; i++) {
            struct follow *f = &fs[i];
            ssize_t r;
            if (f->fd < 0) {
                f->fd = open(f->path, O_RDONLY | O_CLOEXEC);
                if (f->fd < 0)
                    continue;
            }
            r = read(f->fd, f->buf + f->len, sizeof(f->buf) - f->len);
            if (r <= 0)
                continue;
            progress = 1;
            f->len += r;
            for (;;) {
                char *nl = memchr(f->buf, '\n', f->len);
                size_t l;
                if (!nl) {
                    if (f->len == sizeof(f->buf)) {     /* over-long line: flush */
                        emit(prefix, f, f->buf, f->len);
                        f->len = 0;
                    }
                    break;
                }
                l = nl - f->buf;
                emit(prefix, f, f->buf, l && f->buf[l - 1] == '\r' ? l - 1 : l);
                f->len -= l + 1;
                memmove(f->buf, nl + 1, f->len);
            }
        }
        if (!progress)
            nanosleep(&nap, NULL);
    }
}

int main(int argc, char **argv)
{
    if (argc >= 2 && !strcmp(argv[1], "now")) {
        printf("%.6f\n", clk(CLOCK_MONOTONIC));
        return 0;
    }
    if (argc >= 3 && !strcmp(argv[1], "mark")) {
        char extra[1024] = "";
        int i;
        for (i = 3; i < argc; i++) {
            if (i > 3)
                strncat(extra, " ", sizeof(extra) - strlen(extra) - 1);
            strncat(extra, argv[i], sizeof(extra) - strlen(extra) - 1);
        }
        event(argv[2], extra);
        return 0;
    }
    if (argc >= 4 && !strcmp(argv[1], "follow"))
        return do_follow(argv[2], argc - 3, argv + 3);
    fprintf(stderr, "usage: bt now | bt mark NAME [TEXT] | bt follow PREFIX FILE...\n");
    return 2;
}
