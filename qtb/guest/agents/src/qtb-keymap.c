/*
 * qtb-keymap: installed as /usr/lib/qtb/on-x-ready and, through a link, as
 * /usr/lib/qtb/on-activated.
 *
 * Both hooks run as "user" with DISPLAY=:0.  qtb-session runs the first as
 * soon as it has its X connection.  qtb-init runs the second when a GUI
 * daemon has connected, after bringing /keyboard-layout in /run/qtb/qdb up
 * to date: a preloaded disposable is used long after it booted, possibly
 * under another layout in dom0.  Both do the same thing: make the X
 * server's keyboard layout the one in the snapshot, the way the stock
 * qubes-keymap.sh does with setxkbmap, unless it is that already.
 *
 * What the server has is known from /run/qtb/session/keymap, where the
 * layout is recorded after it was applied; no record means the layout the
 * server starts with (us).  When the snapshot asks for what is there, the
 * program reads two small files and exits: no X connection, no child, no
 * keymap compiler.  That is the usual case at both moments, and nothing on
 * the way to the browser window waits for it.
 *
 * Usage: on-x-ready | on-activated   apply the layout in /run/qtb/qdb
 *        on-x-ready -n               print what that would do: "unchanged"
 *                                    or the setxkbmap command
 *        on-x-ready -n VALUE         print the setxkbmap command for VALUE
 *
 * Not done here: following a layout change in dom0 while the GUI daemon
 * stays connected (the stock script keeps a qubesdb watch open for that).
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/wait.h>
#include <unistd.h>

#define QDB_SNAPSHOT  "/run/qtb/qdb"
#define QDB_KEY       "keyboard-layout"
/* qtb-init gives this directory to the browser user; qtb-session keeps its
 * own markers there. */
#define STATE_FILE    "/run/qtb/session/keymap"
#define SETXKBMAP     "/usr/bin/setxkbmap"
#define MAX_VALUE     255

extern char **environ;

/* A layout as setxkbmap takes it.  The second group ("L,us") needs up to
 * three more bytes than dom0's value. */
struct layout {
    char layout[MAX_VALUE + 4];
    char variant[MAX_VALUE + 4];
    char options[MAX_VALUE + 1];
};
/* The record of a layout: "layout|variant|options\n" ('|' is in none of the
 * fields).  This one is what the X server starts with. */
#define RECORD_SIZE     (3 * (MAX_VALUE + 4))
#define DEFAULT_RECORD  "us||\n"

/*
 * Find QDB_KEY in the snapshot.  qtb-init writes "key=value" lines with
 * the key as qubesdb-multiread prints it (DESIGN.md section 11); a leading
 * slash and that program's " = " separator are accepted as well.
 * Returns 1 and the value, 0 if the key is absent, -1 on error.
 */
static int snapshot_value(char *out, size_t size)
{
    FILE *f = fopen(QDB_SNAPSHOT, "re");
    char *line = NULL;
    size_t cap = 0;
    int found = 0;

    if (!f)
        return errno == ENOENT ? 0 : -1;
    while (!found && getline(&line, &cap, f) > 0) {
        char *p = line, *eq, *end;

        if (*p == '/')
            p++;
        eq = strchr(p, '=');
        if (!eq)
            continue;
        end = eq;
        while (end > p && end[-1] == ' ')
            end--;
        if ((size_t)(end - p) != strlen(QDB_KEY) || strncmp(p, QDB_KEY, strlen(QDB_KEY)) != 0)
            continue;
        p = eq + 1;
        while (*p == ' ')
            p++;
        p[strcspn(p, "\r\n")] = '\0';
        if (strlen(p) >= size) {
            found = -1;
            break;
        }
        strcpy(out, p);
        found = 1;
    }
    free(line);
    if (fclose(f) != 0 && found >= 0)
        found = -1;
    return found;
}

/* Names of layouts, variants and options as xkeyboard-config spells them,
 * comma separated.  Anything else is refused rather than passed on. */
static int valid_field(const char *s)
{
    /* setxkbmap would read a leading dash as one of its own options. */
    if (*s == '-')
        return 0;
    for (; *s; s++) {
        char c = *s;

        if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') ||
              c == '_' || c == '-' || c == ':' || c == ',' || c == '.' || c == '(' || c == ')'))
            return 0;
    }
    return 1;
}

/*
 * Turn dom0's "layout+variant+options" into what setxkbmap is given,
 * following qubes-keymap.sh (qubes-gui-agent-linux, set_keyboard_layout):
 * fields after the third are ignored, an empty value means "us", and every
 * layout except "us" and "si" gets "us" as a second group.
 * `value` is modified.  Returns 0, or -1 if the value is not acceptable.
 */
static int parse_value(char *value, struct layout *l)
{
    const char *field[3] = { "", "", "" };
    char *p = value;
    int i;

    for (i = 0; i < 3 && p; i++) {
        field[i] = p;
        p = strchr(p, '+');
        if (p)
            *p++ = '\0';
    }
    if (field[0][0] == '\0')
        field[0] = "us";
    for (i = 0; i < 3; i++)
        if (!valid_field(field[i]) || strlen(field[i]) > MAX_VALUE)
            return -1;

    /* The lengths were checked above: everything fits. */
    if (strcmp(field[0], "us") != 0 && strcmp(field[0], "si") != 0) {
        strcat(strcpy(l->layout, field[0]), ",us");
        strcat(strcpy(l->variant, field[1]), ",");
    } else {
        strcpy(l->layout, field[0]);
        strcpy(l->variant, field[1]);
    }
    strcpy(l->options, field[2]);
    return 0;
}

/*
 * The command that sets exactly this layout, whatever the server has now:
 * setxkbmap takes every component it is not given from the server's
 * current settings, so variant and options are always passed.  An empty
 * argument to "-option" clears the options; a second one adds ours.
 */
#define COMMAND_MAX 12
static void build_command(struct layout *l, char *display, char **argv)
{
    int n = 0;

    argv[n++] = SETXKBMAP;
    argv[n++] = "-display";
    argv[n++] = display;
    argv[n++] = "-layout";
    argv[n++] = l->layout;
    argv[n++] = "-variant";
    argv[n++] = l->variant;
    argv[n++] = "-option";
    argv[n++] = "";
    if (l->options[0] != '\0') {
        argv[n++] = "-option";
        argv[n++] = l->options;
    }
    argv[n] = NULL;
}

static void print_command(char **argv)
{
    int i;

    for (i = 0; argv[i]; i++)
        printf("%s%s", i ? " " : "", argv[i][0] ? argv[i] : "''");
    putchar('\n');
}

/* Run setxkbmap and wait for it.  Returns its exit status, -1 if it could
 * not be run or was killed. */
static int run_command(char **argv)
{
    int status;
    pid_t pid = fork();

    if (pid < 0) {
        perror("qtb-keymap: fork");
        return -1;
    }
    if (pid == 0) {
        execve(argv[0], argv, environ);
        perror("qtb-keymap: " SETXKBMAP);
        _exit(127);
    }
    while (waitpid(pid, &status, 0) < 0) {
        if (errno != EINTR) {
            perror("qtb-keymap: waitpid");
            return -1;
        }
    }
    return WIFEXITED(status) ? WEXITSTATUS(status) : -1;
}

/* The record in an open state file; an empty file is one that was created
 * and never written, which says the same as no file.  Returns 0 or -1. */
static int read_record(int fd, char *record, size_t size)
{
    ssize_t n = pread(fd, record, size - 1, 0);

    if (n < 0)
        return -1;
    record[n] = '\0';
    if (n == 0)
        strcpy(record, DEFAULT_RECORD);
    return 0;
}

/* The new text first, the old length last: whatever is left by a writer
 * that died in between matches no layout, and the next run applies again. */
static int write_record(int fd, const char *record)
{
    size_t len = strlen(record);

    if (pwrite(fd, record, len, 0) != (ssize_t)len || ftruncate(fd, (off_t)len) != 0)
        return -1;
    return 0;
}

static int apply(const char *wanted, char **command)
{
    char applied[RECORD_SIZE];
    int fd, rc;

    fd = open(STATE_FILE, O_RDWR | O_CLOEXEC | O_NOFOLLOW);
    if (fd < 0 && errno == ENOENT) {
        /* Nothing was ever applied.  If nothing but the server's own
         * layout is wanted either, leave no trace. */
        if (strcmp(wanted, DEFAULT_RECORD) == 0)
            return 0;
        fd = open(STATE_FILE, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0644);
    }
    /* The two hooks can run at the same time: the second one waits here
     * and then finds the first one's record. */
    if (fd < 0 || flock(fd, LOCK_EX) != 0 || read_record(fd, applied, sizeof(applied)) != 0) {
        /* Without a record the server is taken to have its own layout,
         * which is right at least when it has just started. */
        fprintf(stderr, "qtb-keymap: cannot use %s: %s\n", STATE_FILE, strerror(errno));
        if (fd >= 0)
            close(fd);
        fd = -1;
        strcpy(applied, DEFAULT_RECORD);
    }
    if (strcmp(applied, wanted) == 0)
        return 0;

    rc = run_command(command);
    if (rc != 0) {
        fprintf(stderr, "qtb-keymap: setxkbmap failed (%d)\n", rc);
        return 1;
    }
    if (fd >= 0 && write_record(fd, wanted) != 0) {
        perror("qtb-keymap: " STATE_FILE);
        return 1;
    }
    return 0;
}

/* For "-n": is the wanted layout the recorded one?  Changes nothing. */
static int is_applied(const char *wanted)
{
    char applied[RECORD_SIZE];
    int fd = open(STATE_FILE, O_RDONLY | O_CLOEXEC | O_NOFOLLOW);

    strcpy(applied, DEFAULT_RECORD);
    if (fd >= 0) {
        if (read_record(fd, applied, sizeof(applied)) != 0)
            applied[0] = '\0';
        close(fd);
    }
    return strcmp(applied, wanted) == 0;
}

int main(int argc, char **argv)
{
    char value[MAX_VALUE + 1], wanted[RECORD_SIZE];
    char *command[COMMAND_MAX];
    struct layout layout;
    char *display = getenv("DISPLAY");
    int dry_run = argc >= 2 && strcmp(argv[1], "-n") == 0;

    if ((argc != 1 && !dry_run) || argc > 3) {
        fprintf(stderr, "usage: %s [-n [layout+variant+options]]\n", argv[0]);
        return 2;
    }
    if (!display || !*display)
        display = ":0";

    if (argc == 3) {
        if (strlen(argv[2]) > MAX_VALUE) {
            fprintf(stderr, "qtb-keymap: value too long\n");
            return 1;
        }
        strcpy(value, argv[2]);
    } else {
        int r = snapshot_value(value, sizeof(value));

        if (r < 0) {
            fprintf(stderr, "qtb-keymap: cannot use %s\n", QDB_SNAPSHOT);
            return 1;
        }
        if (r == 0)
            value[0] = '\0';
    }

    if (parse_value(value, &layout) != 0) {
        fprintf(stderr, "qtb-keymap: refusing keyboard layout value\n");
        return 1;
    }
    /* RECORD_SIZE is the sum of the three fields' sizes. */
    strcat(strcat(strcat(strcat(strcpy(wanted, layout.layout), "|"), layout.variant), "|"),
           layout.options);
    strcat(wanted, "\n");
    build_command(&layout, display, command);

    if (dry_run) {
        if (argc == 2 && is_applied(wanted))
            puts("unchanged");
        else
            print_command(command);
        return 0;
    }
    return apply(wanted, command);
}
