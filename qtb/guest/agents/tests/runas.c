/*
 * runas: run a program under an exact identity, for the test scripts.
 *
 *   runas UID GID GROUPS PROGRAM [ARG...]
 *
 * GROUPS is a comma-separated list of supplementary group ids, or "-" for
 * none.  Unlike su, nothing is taken from /etc/group: qtb-init and
 * qubes-run-xorg give the programs they start their groups by number, and
 * the tests ask what exactly those identities can and cannot do.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <grp.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define MAX_GROUPS 16

/* A decimal id; anything else ends the program. */
static unsigned parse_id(const char *text)
{
    char *end;
    unsigned long v;

    errno = 0;
    v = strtoul(text, &end, 10);
    if (errno || end == text || *end || v > 65535) {
        fprintf(stderr, "runas: bad id '%s'\n", text);
        exit(2);
    }
    return (unsigned)v;
}

int main(int argc, char **argv)
{
    gid_t groups[MAX_GROUPS];
    size_t count = 0;
    char *tok, *save;
    uid_t uid;
    gid_t gid;

    if (argc < 5) {
        fprintf(stderr, "usage: runas UID GID GROUPS PROGRAM [ARG...]\n");
        return 2;
    }
    uid = parse_id(argv[1]);
    gid = parse_id(argv[2]);
    if (strcmp(argv[3], "-") != 0) {
        for (tok = strtok_r(argv[3], ",", &save); tok; tok = strtok_r(NULL, ",", &save)) {
            if (count == MAX_GROUPS) {
                fprintf(stderr, "runas: too many groups\n");
                return 2;
            }
            groups[count++] = parse_id(tok);
        }
    }
    /* Groups first: they can only be changed while still root. */
    if (setgroups(count, groups) != 0 || setresgid(gid, gid, gid) != 0 ||
        setresuid(uid, uid, uid) != 0) {
        perror("runas: changing identity");
        return 111;
    }
    execvp(argv[4], argv + 4);
    perror(argv[4]);
    return 111;
}
