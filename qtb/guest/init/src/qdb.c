/* qdb.c -- see qdb.h. */
#include "qdb.h"

#include <stdio.h>
#include <string.h>

/* qubesdb paths start with a slash; "qubesdb-multiread /" and the snapshot
 * file name the keys without it. Everything here compares the bare form. */
static const char *bare(const char *key)
{
    return key[0] == '/' ? key + 1 : key;
}

bool qdb_key_is(const char *entry_key, const char *key)
{
    return strcmp(bare(entry_key), bare(key)) == 0;
}

static bool wanted(const char *key)
{
    static const char *const fixed[] = {
        QDB_GUI_DOMID, QDB_RANDOM_SEED, QDB_IP, QDB_GATEWAY, QDB_KEYBOARD,
    };
    const char *prefix = bare(QDB_VMCONFIG);
    size_t i;

    for (i = 0; i < sizeof(fixed) / sizeof(fixed[0]); i++)
        if (qdb_key_is(key, fixed[i]))
            return true;
    return strncmp(key, prefix, strlen(prefix)) == 0 && key[strlen(prefix)] != '\0';
}

/* `key` is bare. */
static void add(struct qdb *db, const char *key, const char *value)
{
    size_t i;

    if (!wanted(key))
        return;
    /* The database has unique paths; if a line shows up twice anyway the
     * first one wins, so that later text cannot override it. */
    for (i = 0; i < db->count; i++)
        if (strcmp(db->entry[i].key, key) == 0)
            return;
    if (db->count == QDB_MAX_ENTRIES) {
        db->overflow = true;
        return;
    }
    db->entry[db->count].key = key;
    db->entry[db->count].value = value;
    db->count++;
}

/* Call fn for every line of text, with the newline replaced by NUL. */
static void for_each_line(struct qdb *db, char *text,
                          void (*fn)(struct qdb *, char *))
{
    char *line = text;

    while (*line) {
        char *nl = strchr(line, '\n');

        if (nl)
            *nl = '\0';
        fn(db, line);
        if (!nl)
            break;
        line = nl + 1;
    }
}

static void multiread_line(struct qdb *db, char *line)
{
    char *sep = strstr(line, " = ");

    if (!sep || sep == line)
        return;
    *sep = '\0';
    add(db, bare(line), sep + 3);
}

static void file_line(struct qdb *db, char *line)
{
    char *sep = strchr(line, '=');

    if (!sep || sep == line)
        return;
    *sep = '\0';
    add(db, bare(line), sep + 1);
}

void qdb_parse(struct qdb *db, char *text)
{
    db->count = 0;
    db->overflow = false;
    for_each_line(db, text, multiread_line);
}

void qdb_parse_file(struct qdb *db, char *text)
{
    db->count = 0;
    db->overflow = false;
    for_each_line(db, text, file_line);
}

const char *qdb_get(const struct qdb *db, const char *key)
{
    size_t i;

    for (i = 0; i < db->count; i++)
        if (qdb_key_is(db->entry[i].key, key))
            return db->entry[i].value;
    return NULL;
}

bool qdb_set(struct qdb *db, const char *key, const char *value)
{
    size_t i;

    for (i = 0; i < db->count; i++)
        if (qdb_key_is(db->entry[i].key, key))
            break;
    if (!value) {
        if (i < db->count) {
            memmove(&db->entry[i], &db->entry[i + 1], (db->count - i - 1) * sizeof(db->entry[0]));
            db->count--;
        }
        return true;
    }
    if (i == db->count) {
        if (db->count == QDB_MAX_ENTRIES)
            return false;
        db->entry[db->count++].key = bare(key);
    }
    db->entry[i].value = value;
    return true;
}

ssize_t qdb_format(const struct qdb *db, const char *except, char *out, size_t outsz)
{
    size_t used = 0, i;

    for (i = 0; i < db->count; i++) {
        int n;

        if (except && qdb_key_is(db->entry[i].key, except))
            continue;
        n = snprintf(out + used, outsz - used, "%s=%s\n", db->entry[i].key, db->entry[i].value);
        if (n < 0 || (size_t)n >= outsz - used)
            return -1;
        used += (size_t)n;
    }
    return (ssize_t)used;
}

static int b64_value(char c)
{
    if (c >= 'A' && c <= 'Z')
        return c - 'A';
    if (c >= 'a' && c <= 'z')
        return c - 'a' + 26;
    if (c >= '0' && c <= '9')
        return c - '0' + 52;
    if (c == '+')
        return 62;
    if (c == '/')
        return 63;
    return -1;
}

ssize_t base64_decode(const char *in, unsigned char *out, size_t outsz)
{
    size_t len = strlen(in), o = 0, i;

    if (len % 4 != 0)
        return -1;
    for (i = 0; i < len; i += 4) {
        int v[4], pad = 0, j;
        unsigned int word;

        for (j = 0; j < 4; j++) {
            if (in[i + j] == '=') {
                /* Padding only in the last one or two positions of the
                 * last group. */
                if (i + 4 != len || j < 2)
                    return -1;
                v[j] = 0;
                pad++;
            } else {
                if (pad)
                    return -1;
                v[j] = b64_value(in[i + j]);
                if (v[j] < 0)
                    return -1;
            }
        }
        if (o + 3 - (size_t)pad > outsz)
            return -1;
        word = (unsigned int)v[0] << 18 | (unsigned int)v[1] << 12 |
               (unsigned int)v[2] << 6 | (unsigned int)v[3];
        out[o++] = (unsigned char)(word >> 16);
        if (pad < 2)
            out[o++] = (unsigned char)(word >> 8);
        if (pad < 1)
            out[o++] = (unsigned char)word;
    }
    return (ssize_t)o;
}
