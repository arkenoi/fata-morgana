/*
 * standin: takes the place of the guest programs that need Xen. TEST ONLY,
 * bind-mounted by test/native over files of the image; one static program,
 * selected by the name it is called under.
 *
 *   qrexec-agent       never talks to anybody. It uses its place in the boot
 *                      sequence (root, first program, before the browser) to
 *                      make /sys report the number of CPUs the guest would
 *                      have: glibc's get_nprocs() reads
 *                      /sys/devices/system/cpu/online and does not look at
 *                      the affinity mask.
 *   qubesdb-daemon     returns at once, as if synchronised in no time
 *   qubesdb-multiread  prints /dev/qtb-native/qdb.txt
 *   qubesdb-read KEY   prints KEY's value from that file; 2 if there is none
 *   qubesdb-rm         does nothing
 */
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <sys/mount.h>
#include <unistd.h>

#define SHARED "/dev/qtb-native"
#define QDB    SHARED "/qdb.txt"

static int complain(const char *what)
{
    /* Goes to the daemon's log or, for the agent, to the console line that
     * qtb-init prints when a daemon ends. */
    fprintf(stderr, "standin: %s: %s\n", what, strerror(errno));
    return 1;
}

static int agent(void)
{
    static const char *const files[] = { "online", "possible", "present" };
    size_t i;

    for (i = 0; i < sizeof(files) / sizeof(files[0]); i++) {
        char src[96], dst[96];

        if (snprintf(src, sizeof(src), SHARED "/cpu-%s", files[i]) >= (int)sizeof(src) ||
            snprintf(dst, sizeof(dst), "/sys/devices/system/cpu/%s", files[i]) >= (int)sizeof(dst))
            return complain("path");
        if (access(src, F_OK) != 0)
            continue;           /* the run wants this machine's own number */
        if (mount(src, dst, NULL, MS_BIND, NULL) != 0)
            return complain(dst);
    }
    for (;;)
        (void)pause();
}

static int print_db(const char *key)
{
    FILE *f = fopen(QDB, "re");
    char line[1024];
    size_t len = key ? strlen(key) : 0;
    int found = 0;

    if (!f)
        return complain(QDB);
    while (fgets(line, sizeof(line), f)) {
        if (!key)
            found = fputs(line, stdout) >= 0;
        else if (strncmp(line, key, len) == 0 && strncmp(line + len, " = ", 3) == 0)
            found = fputs(line + len + 3, stdout) >= 0;
    }
    if (fclose(f) != 0 || fflush(stdout) != 0)
        return complain("output");
    return found ? 0 : 2;
}

int main(int argc, char **argv)
{
    const char *name = strrchr(argv[0], '/');

    name = name ? name + 1 : argv[0];
    if (strcmp(name, "qrexec-agent") == 0)
        return agent();
    if (strcmp(name, "qubesdb-daemon") == 0 || strcmp(name, "qubesdb-rm") == 0)
        return 0;
    if (strcmp(name, "qubesdb-multiread") == 0)
        return print_db(NULL);
    if (strcmp(name, "qubesdb-read") == 0 && argc == 2 && argv[1][0] == '/')
        return print_db(argv[1] + 1);
    fprintf(stderr, "standin: nothing known about '%s'\n", name);
    return 1;
}
