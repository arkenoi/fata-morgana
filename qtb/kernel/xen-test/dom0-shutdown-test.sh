# shellcheck shell=dash
# Sourced in the bench's dom0 (busybox sh) by xen-harness/run.sh --test after
# the guest was started. Checks what dom0 sees of the guest's frontends, then
# requests a clean shutdown the way "qvm-shutdown" does (libxl writes
# control/shutdown to xenstore) and waits for the domain to disappear.
guest_wait_console 'QTB-HOLD' 300 || { say "guest never printed QTB-HOLD"; return 1; }
mark_save qtb-guest-holding
domid=$(xl domid "$GUEST_NAME")
say "xl list:"; xl list 2>&1 | sed 's/^/dom0:   /'
for k in control/feature-poweroff control/feature-reboot control/platform-feature-xs_reset_watches \
         device/vbd/51712/state memory/target; do
    say "xenstore /local/domain/$domid/$k = $(xenstore-read "/local/domain/$domid/$k" 2>&1)"
done
say "vbd backend state = $(xenstore-read "/local/domain/0/backend/vbd/$domid/51712/state" 2>&1)"
mark_save qtb-xl-shutdown
xl shutdown "$GUEST_NAME" 2>&1 | sed 's/^/dom0:   /'
i=0
while xl domid "$GUEST_NAME" >/dev/null 2>&1; do
    i=$((i + 1))
    if [ $i -gt 900 ]; then
        say "QTB-XEN FAIL guest still present 90 s after xl shutdown"; xl list 2>&1 | sed 's/^/dom0:   /'
        mark_save qtb-guest-still-there; return 1
    fi
    usleep 100000
done
mark_save qtb-guest-gone
say "QTB-XEN ok guest gone $(t_between qtb-xl-shutdown qtb-guest-gone) s (dom0 clock) after xl shutdown"
