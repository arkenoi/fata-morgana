/*
 * mono: timestamps and waits for the test scripts, in the project's log
 * format ("qtb <CLOCK_MONOTONIC seconds> <component> <event>").
 *
 *   mono mark TEXT...                      print one line now
 *   mono wait-path PATH MS TEXT...         ... when PATH exists
 *   mono wait-word PATH WORD MS TEXT...    ... when the file PATH starts
 *                                          with WORD
 *
 * The waits poll every 200 microseconds, so that a shell script on a slow
 * emulated machine can time an event far more precisely than its own loop
 * could.  Exit status 1 when MS milliseconds pass first.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

static long long now_ns(void)
{
    struct timespec ts;

    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) {
        perror("clock_gettime");
        exit(2);
    }
    return (long long)ts.tv_sec * 1000000000LL + ts.tv_nsec;
}

static void mark(char **words, long long waited_ns)
{
    long long t = now_ns();

    printf("qtb %lld.%06lld agents-test", t / 1000000000LL, t % 1000000000LL / 1000);
    for (; *words; words++)
        printf(" %s", *words);
    if (waited_ns >= 0)
        printf(" waited_ms=%lld", waited_ns / 1000000);
    putchar('\n');
    if (fflush(stdout) != 0)
        exit(2);
}

static int file_starts_with(const char *path, const char *word)
{
    char buf[64];
    size_t len = strlen(word);
    ssize_t n;
    int fd;

    if (len > sizeof(buf))
        return 0;
    fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0)
        return 0;
    n = read(fd, buf, sizeof(buf));
    close(fd);
    return n >= (ssize_t)len && memcmp(buf, word, len) == 0;
}

int main(int argc, char **argv)
{
    const struct timespec nap = { .tv_sec = 0, .tv_nsec = 200 * 1000 };
    const char *path, *word = NULL;
    long long start, limit_ns;
    char **text;

    if (argc >= 3 && strcmp(argv[1], "mark") == 0) {
        mark(argv + 2, -1);
        return 0;
    }
    if (argc >= 5 && strcmp(argv[1], "wait-path") == 0) {
        path = argv[2];
        limit_ns = atoll(argv[3]) * 1000000LL;
        text = argv + 4;
    } else if (argc >= 6 && strcmp(argv[1], "wait-word") == 0) {
        path = argv[2];
        word = argv[3];
        limit_ns = atoll(argv[4]) * 1000000LL;
        text = argv + 5;
    } else {
        fprintf(stderr, "usage: mono mark TEXT... | wait-path PATH MS TEXT... | wait-word PATH WORD MS TEXT...\n");
        return 2;
    }

    start = now_ns();
    for (;;) {
        struct stat st;

        if (word ? file_starts_with(path, word) : stat(path, &st) == 0) {
            mark(text, now_ns() - start);
            return 0;
        }
        if (now_ns() - start > limit_ns)
            return 1;
        nanosleep(&nap, NULL);
    }
}
