/*
 * logger -- stand-in for util-linux logger(1), installed as /usr/bin/logger.
 *
 * qrexec-agent forks "logger -t <service>-<source domain>" for every service
 * call and feeds it the service's stderr (libqrexec/open_logger.c). There is
 * no syslog in this guest. In debug mode (/run/qtb/debug exists) the lines go
 * to the kernel log, readable with dmesg from the debug shell; otherwise
 * they are read and dropped. The input is always consumed to the end, so
 * that the writer never sees a closed pipe.
 */
#include "common.h"

#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

/* One record of /dev/kmsg holds about 1000 bytes; stay well below. */
#define LINE_MAX_LEN 800

static void emit(int fd, const char *tag, const char *line, size_t len)
{
    char record[LINE_MAX_LEN + 128];
    int n;

    if (fd < 0 || len == 0)
        return;
    /* "<6>": level info. One write is one record. */
    n = snprintf(record, sizeof(record), "<6>qtb-log %s: %.*s\n", tag, (int)len, line);
    if (n < 0)
        return;
    if ((size_t)n >= sizeof(record))
        n = sizeof(record) - 1;
    /* Debug output: if the kernel refuses a record there is no better
     * place to report that. */
    if (write(fd, record, (size_t)n) < 0)
        return;
}

int main(int argc, char **argv)
{
    char tag[64] = "service", buf[4096], line[LINE_MAX_LEN];
    size_t line_len = 0;
    int kmsg = -1, i;

    for (i = 1; i + 1 < argc; i++)
        if (strcmp(argv[i], "-t") == 0)
            sanitize(tag, sizeof(tag), argv[i + 1]);
    if (path_exists(QTB_DEBUG_FILE))
        kmsg = open("/dev/kmsg", O_WRONLY | O_CLOEXEC);

    for (;;) {
        ssize_t n = read(STDIN_FILENO, buf, sizeof(buf));
        ssize_t j;

        if (n < 0 && errno == EINTR)
            continue;
        if (n <= 0)
            break;
        for (j = 0; j < n; j++) {
            unsigned char c = (unsigned char)buf[j];

            if (c == '\n' || line_len == sizeof(line)) {
                emit(kmsg, tag, line, line_len);
                line_len = 0;
                if (c == '\n')
                    continue;
            }
            /* The text comes from service code, possibly relaying what
             * another qube sent: keep it printable. */
            line[line_len++] = (c >= 0x20 && c < 0x7f) ? (char)c : '?';
        }
    }
    emit(kmsg, tag, line, line_len);
    return 0;
}
