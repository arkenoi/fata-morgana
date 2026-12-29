/*
 * qtb-clock - print the clocks that matter for a paused VM (static binary).
 *
 *   qtb-clock
 *       One line: realtime=<s.ns> monotonic=<s.ns> boottime=<s.ns>
 *
 *   qtb-clock tick MILLISECONDS FILE
 *       Append such a line to FILE every MILLISECONDS, forever.  Run inside
 *       a guest across "xl pause"/"xl unpause", the largest step between two
 *       consecutive lines shows what each clock did while the domain did not
 *       run: a clock that advanced by the pause length kept counting, one
 *       that advanced by the tick interval stood still.
 *
 * The three clocks are read back to back; on an idle machine they are a few
 * hundred nanoseconds apart.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static int sample(FILE *out)
{
    static const clockid_t ids[3] = { CLOCK_REALTIME, CLOCK_MONOTONIC, CLOCK_BOOTTIME };
    static const char *const names[3] = { "realtime", "monotonic", "boottime" };
    struct timespec ts[3];

    for (int i = 0; i < 3; i++) {
        if (clock_gettime(ids[i], &ts[i]) != 0) {
            perror("qtb-clock: clock_gettime");
            return -1;
        }
    }
    for (int i = 0; i < 3; i++) {
        if (fprintf(out, "%s%s=%lld.%09ld", i ? " " : "", names[i],
                    (long long)ts[i].tv_sec, ts[i].tv_nsec) < 0)
            return -1;
    }
    if (fputc('\n', out) == EOF || fflush(out) != 0)
        return -1;
    return 0;
}

int main(int argc, char **argv)
{
    if (argc == 1)
        return sample(stdout) == 0 ? 0 : 1;

    if (argc == 4 && !strcmp(argv[1], "tick")) {
        char *end;
        long ms = strtol(argv[2], &end, 10);
        FILE *f;

        if (*end || ms < 1 || ms > 60000) {
            fprintf(stderr, "qtb-clock: interval must be 1..60000 ms\n");
            return 2;
        }
        f = fopen(argv[3], "a");
        if (!f) {
            perror("qtb-clock: open");
            return 1;
        }
        for (;;) {
            struct timespec nap = { ms / 1000, (ms % 1000) * 1000000L };

            if (sample(f) != 0)
                return 1;
            /* A signal only makes one interval shorter. */
            while (nanosleep(&nap, &nap) != 0 && errno == EINTR)
                ;
        }
    }
    fprintf(stderr, "usage: qtb-clock | qtb-clock tick MILLISECONDS FILE\n");
    return 2;
}
