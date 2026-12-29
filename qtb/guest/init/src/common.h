/*
 * common.h -- paths, identities and helpers shared by the qtb guest programs.
 *
 * Everything here is part of the contract in DESIGN.md (sections 3, 4, 6 and
 * "Interfaces between components"); other components rely on these values.
 */
#ifndef QTB_COMMON_H
#define QTB_COMMON_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/types.h>

/* Run-time state, all below the /run tmpfs (some on a mount of their own,
 * see mount_filesystems() in qtb-init.c). */
#define QTB_RUN_DIR        "/run/qtb"
#define QTB_SESSION_DIR    QTB_RUN_DIR "/session"
#define QTB_READY_FILE     QTB_SESSION_DIR "/ready"
#define QTB_FAILED_FILE    QTB_SESSION_DIR "/failed"
#define QTB_SOCKS_DIR      QTB_RUN_DIR "/socks"
#define QTB_SOCKS_SOCKET   QTB_SOCKS_DIR "/socks.sock"
#define QTB_OVL_DIR        QTB_RUN_DIR "/ovl"
#define QTB_LOG_DIR        QTB_RUN_DIR "/log"
#define QTB_XORG_DIR       QTB_RUN_DIR "/xorg"
#define QTB_QDB_FILE       QTB_RUN_DIR "/qdb"
#define QTB_DEBUG_FILE     QTB_RUN_DIR "/debug"
#define QTB_ACTIVATED_FILE QTB_RUN_DIR "/activated"
/* Created by qtb-init when the GUI agent is ready for X clients. */
#define QTB_GUI_STARTED_FILE QTB_RUN_DIR "/gui-started"
#define QUBES_RUN_DIR      "/run/qubes"
#define GUI_STATUS_NAME    "gui-agent.status"
#define GUI_STATUS_FILE    QUBES_RUN_DIR "/" GUI_STATUS_NAME
#define X_SOCKET_DIR       "/tmp/.X11-unix"
#define X_SOCKET           X_SOCKET_DIR "/X0"

/* External commands (shipped by guest/agents). */
#define QUBESDB_MULTIREAD  "/usr/bin/qubesdb-multiread"

/* Users of DESIGN.md section 3. Numeric on purpose: PID 1 must not depend on
 * a passwd parser, and the image builder owns /etc/passwd. */
#define UID_QTBX   990
#define GID_QTBX   990
#define UID_QTBNET 991
#define GID_QTBNET 991
#define UID_USER   1000
#define GID_USER   1000
#define GID_QUBES  98

#define NSEC_PER_SEC  1000000000ULL
#define NSEC_PER_MSEC 1000000ULL

uint64_t mono_ns(void);

/*
 * Milestone lines, the measurement interface of DESIGN.md section 3:
 *     qtb <CLOCK_MONOTONIC seconds, 6 decimals> <component> <event> [key=value ...]
 * Each line is one write(2), so lines from different processes never mix.
 */
void log_init(const char *component, int fd);
void log_event(const char *event, const char *fmt, ...)
    __attribute__((format(printf, 2, 3)));
/* Same, but only when debug mode is on. */
void log_debug(const char *event, const char *fmt, ...)
    __attribute__((format(printf, 2, 3)));
void log_set_debug(bool on);
bool log_debug_enabled(void);

/* Copy src to dst replacing every byte that is not printable, non-blank
 * ASCII, so that untrusted text cannot forge fields or lines in the log. */
void sanitize(char *dst, size_t dstsz, const char *src);

bool path_exists(const char *path);

/* Parse a decimal number in [min, max]; anything else (sign, blanks,
 * trailing text, out of range) is rejected. */
bool parse_decimal(const char *text, long min, long max, long *value);

/* Read a whole (small) file. Returns the length, or -1 with errno set; the
 * buffer is always NUL-terminated on success. A file that does not fit is
 * an error (EFBIG), never a silent truncation. */
ssize_t read_small_file(const char *path, char *buf, size_t bufsz);

/* Create or rewrite a file in place. For files whose readers only look
 * after the writer is done. Returns 0 or -1 with errno set. */
int write_small_file(const char *path, const char *data, size_t len, mode_t mode);

/* Create or replace a file that others may be reading at any moment: the
 * new content is written next to it ("<path>.new") and renamed over it, so
 * a reader sees the old file or the new one, never a part. */
int replace_small_file(const char *path, const char *data, size_t len, mode_t mode);

/*
 * Run a command with stdout on a pipe and collect its output until EOF or
 * until timeout_ms has passed. Returns the number of bytes collected (the
 * buffer is NUL-terminated), -1 on error, -2 on timeout (the child has then
 * been sent SIGKILL). The caller reaps *pid. stdin is /dev/null, stderr is
 * inherited, the signal mask of the child is empty.
 */
ssize_t run_capture(const char *const argv[], char *const envp[], char *buf,
                    size_t bufsz, int timeout_ms, pid_t *pid);

#endif
