/*
 * qtb-xkbcomp: installed as /usr/bin/xkbcomp in the qtb image.
 *
 * Xorg compiles its keymap at every start: it runs, through /bin/sh,
 *
 *   "/usr/bin/xkbcomp" -w 1 "-R/usr/share/X11/xkb" -xkm "-" -em1 MSG \
 *       -emp PREFIX -eml MSG OUTPUT.xkm
 *
 * writes a five-line description of the wanted keymap to its stdin, and
 * reads OUTPUT.xkm afterwards (xorg-server xkb/ddxLoad.c).  For the server's
 * default layout the description and therefore the compiled result are
 * always the same, so the image carries both (default.xkb, default.xkm,
 * produced by the real compiler when the image is built).
 *
 * This program reads the request.  If the options have exactly the shape
 * above and the description equals default.xkb byte for byte, it writes
 * default.xkm to OUTPUT.  In every other case, including any doubt or
 * error before OUTPUT was touched, it executes the real compiler with the
 * same arguments and the same input, so behaviour never differs from
 * xkbcomp's except in time.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#define REAL_XKBCOMP   "/usr/lib/qtb/xkbcomp.real"
#define PREBUILT_TEXT  "/usr/share/qtb/xkb/default.xkb"
#define PREBUILT_XKM   "/usr/share/qtb/xkb/default.xkm"
/* The base directory the prebuilt map was compiled against. */
#define BASEDIR_OPTION "-R/usr/share/X11/xkb"

/* Larger than any keymap description or compiled keymap worth caching;
 * bigger input simply goes to the real compiler. */
#define MAX_CACHED 65536

static char request[MAX_CACHED + 1];
static char expected[MAX_CACHED + 1];
static char compiled[MAX_CACHED + 1];

/* Read up to cap bytes; returns the count, or -1 on a read error. */
static ssize_t read_upto(int fd, char *buf, size_t cap)
{
    size_t have = 0;

    while (have < cap) {
        ssize_t n = read(fd, buf + have, cap - have);

        if (n < 0) {
            if (errno == EINTR)
                continue;
            return -1;
        }
        if (n == 0)
            break;
        have += (size_t)n;
    }
    return (ssize_t)have;
}

static int write_all(int fd, const char *buf, size_t len)
{
    while (len > 0) {
        ssize_t n = write(fd, buf, len);

        if (n < 0) {
            if (errno == EINTR)
                continue;
            return -1;
        }
        buf += n;
        len -= (size_t)n;
    }
    return 0;
}

/* Whole file into buf; -1 unless it exists, is non-empty and fits. */
static ssize_t read_file(const char *path, char *buf, size_t cap)
{
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    ssize_t n;

    if (fd < 0)
        return -1;
    n = read_upto(fd, buf, cap + 1);
    close(fd);
    if (n <= 0 || (size_t)n > cap)
        return -1;
    return n;
}

/*
 * The server's command line, and nothing else.  The message options do not
 * influence the output but are part of the shape; a different warning
 * level, base directory, output format or input source means a caller this
 * shortcut was not made for.
 */
static const char *prebuilt_output_path(int argc, char **argv)
{
    /* xkbcomp -w 1 -R<dir> -xkm - -em1 MSG -emp PREFIX -eml MSG OUTPUT */
    if (argc != 13 ||
        strcmp(argv[1], "-w") != 0 || strcmp(argv[2], "1") != 0 ||
        strcmp(argv[3], BASEDIR_OPTION) != 0 ||
        strcmp(argv[4], "-xkm") != 0 || strcmp(argv[5], "-") != 0 ||
        strcmp(argv[6], "-em1") != 0 || strcmp(argv[8], "-emp") != 0 ||
        strcmp(argv[10], "-eml") != 0 ||
        argv[12][0] == '-' || argv[12][0] == '\0')
        return NULL;
    return argv[12];
}

/*
 * Create the output the way xkbcomp does (remove what is there, then create
 * exclusively), so that a file or symbolic link planted in the output
 * directory, which may be /tmp, is never written through.
 * Returns 0 when the complete keymap is in place; 1 when nothing was
 * created and the real compiler can still take over; -1 when a partial file
 * may exist.
 */
static int install_prebuilt(const char *out, const char *xkm, size_t len)
{
    int fd;

    if (unlink(out) != 0 && errno != ENOENT)
        return 1;
    fd = open(out, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0666);
    if (fd < 0)
        return 1;
    if (write_all(fd, xkm, len) != 0 || close(fd) != 0) {
        unlink(out);
        return -1;
    }
    return 0;
}

/*
 * Hand the request to the real compiler.  The part of stdin already read is
 * put in front of whatever is still unread by way of an in-memory file.
 */
__attribute__((noreturn))
static void run_real(char **argv, const char *consumed, size_t len, int more_on_stdin)
{
    int fd = memfd_create("xkb-request", 0);

    if (fd < 0 || write_all(fd, consumed, len) != 0)
        goto fail;
    while (more_on_stdin) {
        char buf[4096];
        ssize_t n = read_upto(STDIN_FILENO, buf, sizeof(buf));

        if (n < 0 || write_all(fd, buf, (size_t)n) != 0)
            goto fail;
        if ((size_t)n < sizeof(buf))
            break;
    }
    if (lseek(fd, 0, SEEK_SET) != 0 || dup2(fd, STDIN_FILENO) != STDIN_FILENO)
        goto fail;
    close(fd);
    argv[0] = REAL_XKBCOMP;
    execv(REAL_XKBCOMP, argv);
fail:
    perror("qtb-xkbcomp: cannot run " REAL_XKBCOMP);
    exit(1);
}

int main(int argc, char **argv)
{
    const char *out = prebuilt_output_path(argc, argv);
    ssize_t got, want, xkm_len;

    if (!out) {
        /* Not the server's request (somebody compiling a file, for
         * instance): stdin was not touched, the real compiler gets it. */
        argv[0] = REAL_XKBCOMP;
        execv(REAL_XKBCOMP, argv);
        perror("qtb-xkbcomp: cannot run " REAL_XKBCOMP);
        return 1;
    }

    got = read_upto(STDIN_FILENO, request, sizeof(request));
    if (got < 0) {
        perror("qtb-xkbcomp: stdin");
        return 1;
    }
    want = read_file(PREBUILT_TEXT, expected, MAX_CACHED);
    if (want > 0 && got == want && memcmp(request, expected, (size_t)got) == 0) {
        xkm_len = read_file(PREBUILT_XKM, compiled, MAX_CACHED);
        if (xkm_len > 0) {
            int r = install_prebuilt(out, compiled, (size_t)xkm_len);

            if (r == 0)
                return 0;
            if (r < 0) {
                fprintf(stderr, "qtb-xkbcomp: cannot write %s\n", out);
                return 1;
            }
        }
    }
    run_real(argv, request, (size_t)got, (size_t)got == sizeof(request));
}
