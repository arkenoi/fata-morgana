#!/bin/bash
# run-qemu.sh -- boot the kernel under QEMU (TCG, no KVM) through the PVH entry
# point with the static test init, and report time-to-init.
#
#   ./run-qemu.sh [options] [-- extra kernel cmdline words]
#
#   -k FILE     kernel image [$BUILD_DIR/out-qemu/vmlinux]
#               An ELF vmlinux is booted via its PVH note (same entry point Xen
#               uses: pvh_start_xen). A bzImage is booted via the Linux boot
#               protocol, i.e. THROUGH the decompressor (and with KASLR).
#   -i FILE     initramfs [$BUILD_DIR/test-init/test-initramfs.cpio]
#   -c N        vCPUs [2]
#   -m SIZE     memory [1G]
#   -C MODEL    QEMU cpu model [max]
#   -I          deterministic mode: -icount shift=0 (1 guest instruction = 1 ns
#               of guest time, single TCG thread). Guest timestamps then count
#               executed instructions (+ real sleeps), independent of host load.
#   -t SECONDS  wall-clock timeout [600]
#   -o FILE     save the complete serial log here [$BUILD_DIR/logs/qemu-last.log]
#   -q          only print the QTB-* summary lines
#
# Words after "--" go to the kernel command line; the test init understands
# qtb.probe (Firefox sandbox and device probes), qtb.ovl (overlay with a
# tmpfs upper layer over an erofs image in a RAM disk), qtb.dmesg (dump the
# kernel log) and qtb.hold=N. See test-init/init.c.
#
# Environment: QTB_BUILD or BUILD_DIR, as build.sh.
#
# The test kernel variant ("build.sh qemu") is required: the production image
# has no UART driver and would boot silently under plain QEMU, and no RAM disk
# for qtb.ovl.
#
# What this does and does not exercise: PVH entry, the whole generic kernel
# init, SMP bring-up, every initcall. It does NOT run on Xen, so hvc_xen,
# xenbus, blkfront/netfront and the grant/evtchn devices only run their
# "not a Xen domain -> return" paths here.

set -euo pipefail
# The kernel is built next to the project's build directory; that is where
# the other components look for it.
BUILD_DIR="${BUILD_DIR:-${QTB_BUILD:+$(dirname "$QTB_BUILD")/kernel}}"
[ -n "$BUILD_DIR" ] || { echo "$0: set QTB_BUILD (the project's build directory) or BUILD_DIR" >&2; exit 2; }

KERNEL="$BUILD_DIR/out-qemu/vmlinux"
INITRD="$BUILD_DIR/test-init/test-initramfs.cpio"
SMP=2; MEM=1G; CPU=max; ICOUNT=0; TMO=600; QUIET=0
LOG="$BUILD_DIR/logs/qemu-last.log"

while getopts "k:i:c:m:C:It:o:q" opt; do
    case "$opt" in
        k) KERNEL="$OPTARG" ;; i) INITRD="$OPTARG" ;; c) SMP="$OPTARG" ;;
        m) MEM="$OPTARG" ;;    C) CPU="$OPTARG" ;;    I) ICOUNT=1 ;;
        t) TMO="$OPTARG" ;;    o) LOG="$OPTARG" ;;    q) QUIET=1 ;;
        *) sed -n '2,30p' "$0"; exit 2 ;;
    esac
done
shift $((OPTIND - 1))
[ "${1:-}" = "--" ] && shift
EXTRA="$*"

# Baseline test command line. "quiet" keeps console output out of the
# measurement; init dumps the log afterwards when qtb.dmesg is given.
#
# lpj=: QEMU-artifact removal. TCG has no invariant TSC, so every secondary CPU
# would run the ~100 ms delay-loop calibration. On Xen the guest sees
# constant_tsc and skips it. The value only affects udelay() and is taken from
# what the boot CPU computes from the TSC (4 ms worth of loops).
if [ "$ICOUNT" = 1 ]; then LPJ=4000000; else LPJ=8000000; fi
CMDLINE="console=ttyS0 quiet panic=-1 lpj=$LPJ apic=verbose $EXTRA"

ARGS=(-machine "q35,accel=tcg" -cpu "$CPU" -smp "$SMP" -m "$MEM"
      -nodefaults -no-user-config -display none -monitor none
      -serial stdio -no-reboot
      -kernel "$KERNEL" -initrd "$INITRD" -append "$CMDLINE")
[ "$ICOUNT" = 1 ] && ARGS+=(-icount "shift=0,align=off,sleep=off")

mkdir -p "$(dirname "$LOG")"
: > "$LOG"
t0=$(date +%s.%N)
qemu-system-x86_64 "${ARGS[@]}" < /dev/null > "$LOG" 2>&1 &
qpid=$!
# Wait for QEMU to exit by itself (guest reset + -no-reboot). Safety nets: the
# overall timeout, and a 5 s grace period once the guest has printed QTB-DONE.
deadline=$(( $(date +%s) + TMO )); done_at=0; rc=0
while kill -0 "$qpid" 2>/dev/null; do
    now=$(date +%s)
    if [ "$done_at" = 0 ] && grep -a -q '^QTB-DONE' "$LOG"; then done_at=$now; fi
    if [ "$done_at" != 0 ] && [ $((now - done_at)) -ge 5 ]; then kill "$qpid" 2>/dev/null; rc=125; break; fi
    if [ "$now" -ge "$deadline" ]; then kill "$qpid" 2>/dev/null; rc=124; break; fi
    sleep 0.2
done
set +e; wait "$qpid" 2>/dev/null; wrc=$?; set -e
[ "$rc" = 0 ] && rc=$wrc
t1=$(date +%s.%N)

if [ "$QUIET" = 1 ]; then
    grep -a -E '^QTB-(INIT|DONE|PROBE-SUMMARY|OVL-SUMMARY)|QTB-(PROBE|OVL) FAIL' "$LOG" || true
else
    grep -a -v -E '^\[ *[0-9]+\.[0-9]+\] (calling|initcall) ' "$LOG" || true
fi
# qemu_rc: 0 = guest reset itself, 125 = killed 5 s after QTB-DONE, 124 = timeout
printf 'RUN kernel=%s smp=%s mem=%s cpu=%s icount=%s qemu_rc=%s host_wall=%.1fs log=%s\n' \
    "$(basename "$(dirname "$KERNEL")")/$(basename "$KERNEL")" "$SMP" "$MEM" "$CPU" "$ICOUNT" "$rc" \
    "$(echo "$t1 - $t0" | bc -l)" "$LOG"
grep -a -q '^QTB-DONE' "$LOG" || { echo "RUN did not reach QTB-DONE (rc=$rc)" >&2; exit 1; }
