#!/bin/bash
# run-qemu.sh -- qtb-init as the real PID 1 of a virtual machine: plain QEMU
# (TCG, no KVM, no Xen) booting the production kernel configuration plus a
# UART (kernel/build.sh qemu), with the test root as initramfs and stand-ins
# for every program qtb-init starts.
#
#   ./run-qemu.sh [SCENARIO...]     default: every scenario that needs no
#                                   network device (see lib.sh)
#
# What this shows that run-native.sh cannot: the mounts, overlays and device
# setup on the guest kernel itself, start without any open descriptor,
# devtmpfs mounted by init, the clock offset, RNDADDENTROPY, the descriptor
# limit, the hardening sysctls, the switches on the kernel command line, and
# that the guest really stops through reboot(RB_POWER_OFF).
# What it cannot show: anything Xen (run-xen.sh); the uplink (this kernel has
# no network device outside Xen). The machine has no way to power off under
# plain QEMU: the kernel halts, and this script then stops QEMU.
#
# Only one QEMU may run on the build machine at a time: the script runs
# itself under "flock $QTB_BENCH_LOCK".
#
# Results: $QTB_BUILD/init/test/out/qemu-<scenario>/console.log (as printed),
# console.stamped (with host time), and $QTB_BUILD/init/test/out/qemu-summary.txt.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
: "${QTB_BUILD:=$HOME/.cache/qtb-build}"
: "${QTB_BENCH_LOCK:=$(dirname "$QTB_BUILD")/bench.lock}"
: "${QTB_KERNEL_QEMU:=$(dirname "$QTB_BUILD")/kernel/out-qemu/vmlinux}"
if [ "${QTB_LOCK_HELD:-}" != 1 ]; then
    exec env QTB_LOCK_HELD=1 flock "$QTB_BENCH_LOCK" "$0" "$@"
fi
OUT="$QTB_BUILD/init/test/out"
ROOT="$QTB_BUILD/init/test/root"
WORK="$QTB_BUILD/init/test/qemu"
TIMEOUT_S=420
# shellcheck source-path=SCRIPTDIR source=lib.sh
. "$HERE/lib.sh"

[ "$(id -u)" = 0 ] || { echo "run-qemu.sh: must be run as root (file ownership in the initramfs)" >&2; exit 1; }
[ -r "$QTB_KERNEL_QEMU" ] || { echo "run-qemu.sh: no kernel at $QTB_KERNEL_QEMU (kernel/build.sh qemu)" >&2; exit 1; }
"$HERE/../build.sh" > /dev/null
"$HERE/mkroot.sh" > /dev/null
mkdir -p "$OUT" "$WORK"

# The kernel has no decompressor for initramfs images: plain newc archives.
# It unpacks concatenated archives in order, later files replace earlier ones.
pack() { (cd "$1" && find . -print0 | cpio --null -o -H newc --quiet); }
pack "$ROOT" > "$WORK/base.cpio"

OFFSETS="$WORK/clock-offsets.txt"
: > "$OFFSETS"

run_qemu() {
    local name="$1" dir="$OUT/qemu-$1" init=/sbin/init extra="" qpid deadline seen=0 now
    mkdir -p "$dir"
    rm -rf "${WORK:?}/ov"
    scenario_files "$name" "$WORK/ov"
    { cat "$WORK/base.cpio"; pack "$WORK/ov"; } > "$WORK/initrd.cpio"
    case "$name" in
        debug) extra="qtb.debug qtb.prefetch=00 qtb.prefetch=0,1 noqtb.prefetch=0" ;;
        reduced) extra="qtb.debug qtb.prefetch=0"; init=/usr/lib/qtb-test/init-nosysctl ;;
    esac
    # The loop below reads this file at once; what an earlier run left there
    # would tell it that the machine has already halted.
    : > "$dir/console.stamped"
    # lpj=: skips the delay-loop calibration, as kernel/run-qemu.sh does.
    qemu-system-x86_64 -machine q35,accel=tcg -cpu max -smp 2 -m 1G \
        -nodefaults -no-user-config -display none -monitor none -serial stdio -no-reboot \
        -kernel "$QTB_KERNEL_QEMU" -initrd "$WORK/initrd.cpio" \
        -append "console=ttyS0 quiet panic=-1 lpj=8000000 rdinit=$init $extra" \
        < /dev/null > >(python3 "$HERE/stamp.py" > "$dir/console.stamped") 2>&1 &
    qpid=$!
    deadline=$(($(date +%s) + TIMEOUT_S))
    while kill -0 "$qpid" 2> /dev/null; do
        now=$(date +%s)
        # The guest is done when the kernel says it has halted; allow 5 s
        # after the power-off line for that.
        if grep -aqE 'System halted|Power down|Kernel panic' "$dir/console.stamped"; then break; fi
        if [ "$seen" = 0 ] && grep -aq ' init poweroff reason=' "$dir/console.stamped"; then seen=$now; fi
        if [ "$seen" != 0 ] && [ $((now - seen)) -ge 5 ]; then break; fi
        if [ "$now" -ge "$deadline" ]; then echo "qemu-$name: timeout after $TIMEOUT_S s"; break; fi
        sleep 0.5
    done
    kill "$qpid" 2> /dev/null || true
    wait "$qpid" 2> /dev/null || true
    sleep 0.3   # let the stamping process drain the pipe
    cut -d' ' -f2- "$dir/console.stamped" | tr -d '\r' > "$dir/console.log"

    LOG="$dir/console.log"
    scenario_check "$name" qemu
    hasnt "no kernel panic" "Kernel panic"
    order "the kernel was told to power off: reboot(RB_POWER_OFF) reached it" " init poweroff reason=" \
        "System halted|Power down"
    clock_offset_us | grep -v none >> "$OFFSETS" || true
    grep -aE '^T try ovl-(rmdir-mkdir|rename-dir|chmod-upper) |overlayfs|what=tmpfs-without-xattr' "$LOG" |
        sed "s|^|OBSERVE qemu/$name: |" || true
    grep -aE '^T mount overlay ' "$LOG" | sed -E "s|^T mount overlay ([^ ]+) .*workdir=[^, ]*,?([^ ]*) .*|OBSERVE qemu/$name: overlay \\1 options after workdir: \\2|" || true
    grep -aE "$TS (init start|session ready|init poweroff)" "$LOG" | sed "s|^|OBSERVE qemu/$name: |" || true
}

[ $# -gt 0 ] || set -- normal debug guilate layouthang layoutgone qdbfail guidies xdies restarts relaunch browserfails tcplate qdbhang reduced
{
    echo "kernel: $QTB_KERNEL_QEMU sha256=$(sha256sum "$QTB_KERNEL_QEMU" | cut -d' ' -f1)"
    echo "qemu: $(qemu-system-x86_64 --version | head -1), TCG, -cpu max -smp 2 -m 1G; load average $(cut -d' ' -f1-3 /proc/loadavg)"
    for s in "$@"; do run_qemu "$s"; done
    SC=qemu
    if [ "$(wc -l < "$OFFSETS")" -ge 3 ]; then
        # Each boot draws its own offset. That three or more lie within 1 ms
        # of each other happens by chance once in a million runs.
        if sort -n "$OFFSETS" | awk 'NR == 1 { min = $1 } END { exit !($1 - min > 1000) }'; then
            ok "clock offsets differ from each other (microseconds: $(tr '\n' ' ' < "$OFFSETS"))"
        else
            bad "clock offsets differ from each other" "microseconds: $(tr '\n' ' ' < "$OFFSETS")"
        fi
    fi
    summary
} 2>&1 | tee "$OUT/qemu-summary.txt" | grep -Ev '^PASS'
exit "${PIPESTATUS[0]}"
