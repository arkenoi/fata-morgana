# shellcheck shell=dash
# Sourced in the bench's dom0 (busybox sh) by xen-harness/run.sh --test after
# the guest was started. For runs in which the guest's test init finishes by
# itself: waits for its last line and then for the domain to disappear (the
# init powers the guest off, so this also covers the power-off path).
guest_wait_console 'QTB-DONE' 300 || { say "QTB-XEN FAIL guest never printed QTB-DONE"; return 1; }
mark_save qtb-guest-done
i=0
while xl domid "$GUEST_NAME" >/dev/null 2>&1; do
    i=$((i + 1))
    if [ $i -gt 600 ]; then
        say "QTB-XEN FAIL guest still present 60 s after QTB-DONE"; xl list 2>&1 | sed 's/^/dom0:   /'
        return 1
    fi
    usleep 100000
done
mark_save qtb-guest-gone
say "QTB-XEN ok guest gone $(t_between qtb-guest-done qtb-guest-gone) s (dom0 clock) after QTB-DONE"
