/*
 * poweroff -- /sbin/poweroff, the target of the kernel's static usermode
 * helper (CONFIG_STATIC_USERMODEHELPER_PATH="/sbin/poweroff").
 *
 * "qvm-shutdown" / "xl shutdown" write control/shutdown to xenstore; the
 * kernel (drivers/xen/manage.c -> orderly_poweroff) then executes this
 * program and does nothing else if that fails. With the static helper path
 * the kernel runs this binary for EVERY usermode helper it would ever start,
 * with argv[0] set to the program it meant to run. So argv[0] decides:
 * power off for poweroff, halt and reboot (Qubes destroys a qube that
 * reboots, and a disposable has nothing to come back to); anything else is
 * refused.
 *
 * The helper does not go through PID 1: it must work even if PID 1 is stuck.
 * It writes the same "init poweroff reason=..." line qtb-init writes, so
 * that there is one marker for every way the guest ends.
 */
#include "common.h"

#include <errno.h>
#include <fcntl.h>
#include <string.h>
#include <sys/reboot.h>
#include <unistd.h>

int main(int argc, char **argv)
{
    const char *path = argc > 0 ? argv[0] : "";
    const char *name = strrchr(path, '/');
    char shown[32];

    name = name ? name + 1 : path;
    /* A usermode helper starts without any open file descriptor. O_APPEND
     * only matters where the console is a file (tests). */
    log_init("init", open("/dev/console", O_WRONLY | O_NOCTTY | O_CLOEXEC | O_APPEND));
    sanitize(shown, sizeof(shown), name);
    if (strcmp(name, "poweroff") != 0 && strcmp(name, "halt") != 0 &&
        strcmp(name, "reboot") != 0) {
        log_event("warn", "what=usermode-helper-refused name=%s", shown);
        return 1;
    }
    log_event("poweroff", "reason=helper-%s", shown);
    sync();
    /* Does not return on success. Without CAP_SYS_BOOT (run by hand as an
     * ordinary user) it fails and nothing happens. */
    if (reboot(RB_POWER_OFF) < 0)
        log_event("error", "what=reboot-failed errno=%d", errno);
    return 1;
}
