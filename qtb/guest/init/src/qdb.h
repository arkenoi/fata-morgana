/*
 * qdb.h -- parser for the output of "qubesdb-multiread /".
 *
 * Format (qubes-core-qubesdb, client/qubesdb-cmd.c, cmd_multiread and
 * encode_and_print_value): one entry per line, "<path> = <value>\n". The
 * path is printed with the queried prefix removed, so for "/" it has no
 * leading slash ("qubes-gateway = 10.137.0.5"); with -f it keeps it. Paths
 * consist of [A-Za-z0-9_/.:@-] only. Bytes of the value below 0x20 or above
 * 0x7e are printed as "\xNN" (a literal backslash is not escaped), so a
 * value never contains a newline.
 */
#ifndef QTB_QDB_H
#define QTB_QDB_H

#include <stdbool.h>
#include <stddef.h>
#include <sys/types.h>

/* Keys the guest uses (DESIGN.md, "Interfaces between components"). */
#define QDB_GUI_DOMID   "/qubes-gui-domain-xid"
#define QDB_RANDOM_SEED "/qubes-random-seed"
#define QDB_IP          "/qubes-ip"
#define QDB_GATEWAY     "/qubes-gateway"
#define QDB_KEYBOARD    "/keyboard-layout"
#define QDB_VMCONFIG    "/vm-config/"
#define QDB_SCREEN      QDB_VMCONFIG "qtb-screen"
#define QDB_NET         QDB_VMCONFIG "qtb-net"
#define QDB_SOCKS_PORT  QDB_VMCONFIG "qtb-socks-port"
#define QDB_DEBUG       QDB_VMCONFIG "qtb-debug"
#define QDB_READY_TIMEOUT QDB_VMCONFIG "qtb-ready-timeout"

/* Bounds of /vm-config/qtb-ready-timeout, in seconds. Zero would make the
 * preload checkpoint return before anything is ready. */
#define QDB_READY_TIMEOUT_MIN 1
#define QDB_READY_TIMEOUT_MAX 86400

/* The fixed keys above plus room for further /vm-config/ entries. */
#define QDB_MAX_ENTRIES 64

struct qdb {
    size_t count;
    bool overflow;          /* wanted entries beyond QDB_MAX_ENTRIES were dropped */
    struct {
        const char *key;    /* without the leading slash, as multiread prints it */
        const char *value;  /* as printed: "\xNN" escapes are not decoded */
    } entry[QDB_MAX_ENTRIES];
};

/*
 * Parse the output of "qubesdb-multiread /" in place: `text` is modified and
 * must outlive `db`. Only the keys listed above and everything below
 * /vm-config/ are kept; the rest of the database is none of the guest's
 * business. Lines that are not "key = value" are skipped.
 */
void qdb_parse(struct qdb *db, char *text);

/* Same for a "key=value" file as written by qtb-init (QTB_QDB_FILE): keys
 * without the leading slash (DESIGN.md section 11); with it they are
 * accepted as well. */
void qdb_parse_file(struct qdb *db, char *text);

/* Value of an exact key, or NULL. The key may be given with or without the
 * leading slash (the QDB_* names above have it). */
const char *qdb_get(const struct qdb *db, const char *key);

/* Is this entry's key the given one (same rule for the slash)? */
bool qdb_key_is(const char *entry_key, const char *key);

/* Replace the value of a key, add the key at the end if it is not there, or
 * remove it (value NULL). `key` and `value` must outlive `db`. Returns false
 * if the entry does not fit. */
bool qdb_set(struct qdb *db, const char *key, const char *value);

/*
 * Write the entries as "key=value" lines, the format of QTB_QDB_FILE, leaving
 * out `except` (may be NULL). Returns the length, or -1 if `out` is too small.
 */
ssize_t qdb_format(const struct qdb *db, const char *except, char *out, size_t outsz);

/* Strict base64 (RFC 4648, with padding). Returns the decoded length, or
 * -1 for malformed input or an output buffer that is too small. */
ssize_t base64_decode(const char *in, unsigned char *out, size_t outsz);

#endif
