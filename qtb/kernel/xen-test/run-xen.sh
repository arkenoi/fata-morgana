#!/bin/bash
# Boot the kernel built by ../build.sh as a real Xen PVH domU, using the Xen
# test bench of this project (QEMU TCG -> Xen 4.17 -> PV dom0 -> PVH guest).
# Everything is emulated: results are functional proof plus RELATIVE timings.
#
#   run-xen.sh probe      test init from an initramfs + a data disk (xvda);
#                         frontends, /dev/xen ioctls, then "xl shutdown"
#   run-xen.sh initcall   same boot with initcall_debug; the guest powers
#                         itself off (tests the no-ACPI power-off path)
#   run-xen.sh root       no initramfs: root=/dev/xvda (erofs) mounted by the
#                         kernel through blkfront, init from the disk
#   run-xen.sh qubes      the bench's own Qubes guest userland (qubesdb-daemon,
#                         qrexec-agent) on this kernel + the bench's selftest
#   run-xen.sh ovl        the overlay self-check of the test init (qtb.ovl) the
#                         way production mounts its overlays: uncompressed
#                         erofs root on /dev/xvda, no initramfs, the production
#                         command line, tmpfs upper layers. Exit status 1
#                         unless every check passed.
#
# The bench runs one QEMU at a time: call this under the project's bench lock
# (flock <lock file> run-xen.sh ...).
#
# Environment: QTB_BUILD or BUILD_DIR (kernel/out, kernel/test-init; as
# build.sh), HARNESS (the built bench; default next to BUILD_DIR), HARNESS_SRC
# (the xen-harness directory), KERNEL (default $BUILD_DIR/out/vmlinux.pvh),
# RUN_NAME, EXTRA_CMDLINE, GUEST_MEM (MiB), GUEST_VCPUS, QUIET (default
# "quiet"; set empty to let the kernel log to hvc0), XL_EXTRA (one extra xl.cfg
# line, e.g. 'maxmem = 2000' for a populate-on-demand guest).
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# The kernel is built next to the project's build directory; that is where
# the other components look for it.
: "${BUILD_DIR:=${QTB_BUILD:+$(dirname "$QTB_BUILD")/kernel}}"
[ -n "$BUILD_DIR" ] || { echo "$0: set QTB_BUILD (the project's build directory) or BUILD_DIR" >&2; exit 2; }
: "${HARNESS_SRC:=$HERE/../../test/xen-harness}"
: "${HARNESS:=$(dirname "$BUILD_DIR")/harness}"
: "${KERNEL:=$BUILD_DIR/out/vmlinux.pvh}"
: "${EXTRA_CMDLINE:=}"
: "${GUEST_MEM:=400}"
: "${GUEST_VCPUS:=2}"
QUIET="${QUIET-quiet}"
: "${XL_EXTRA:=}"
MODE="${1:-probe}"
: "${RUN_NAME:=qtb-$MODE}"
OUT="$BUILD_DIR/xen-runs/$RUN_NAME"
INITRD="$BUILD_DIR/test-init/test-initramfs.cpio"
WORK="$BUILD_DIR/xen-test"; mkdir -p "$WORK" "$BUILD_DIR/xen-runs"
[ -f "$HARNESS/READY" ] || { echo "Xen bench not ready ($HARNESS/READY missing)" >&2; exit 2; }
[ -f "$KERNEL" ] || { echo "no kernel at $KERNEL (run ../build.sh prod)" >&2; exit 2; }
BASE="console=hvc0 xen_privcmd.unrestricted"
COMMON=(--kernel "$KERNEL" --mem "$GUEST_MEM" --vcpus "$GUEST_VCPUS" --out "$OUT" --quiet)
[ -z "$XL_EXTRA" ] || COMMON+=(--cfg-extra "$XL_EXTRA")

# A root file system holding only the test init: erofs, like the real image.
# "mkroot ovl" adds the lower layer of the overlay probe and leaves the image
# uncompressed, as the production image is.
mkroot() {
    rm -rf "$WORK/root" && mkdir -p "$WORK/root"/{sbin,proc,sys,dev,tmp}
    cp "$BUILD_DIR/test-init/init" "$WORK/root/init"
    ln "$WORK/root/init" "$WORK/root/sbin/poweroff"
    rm -f "$WORK/root.erofs"
    if [ "${1:-}" = ovl ]; then
        "$HERE/../test-init/mk-ovl-seed.sh" tree "$WORK/root"
        mkfs.erofs --quiet "$WORK/root.erofs" "$WORK/root"
    else
        mkfs.erofs -zlz4hc --quiet "$WORK/root.erofs" "$WORK/root"
    fi
    truncate -s %4096 "$WORK/root.erofs"
}

rm -rf "$OUT"
case "$MODE" in
probe)
    mkroot
    "$HARNESS_SRC/run.sh" guest "${COMMON[@]}" --no-qubes --initrd "$INITRD" --disk "$WORK/root.erofs" \
        --cmdline "$BASE $QUIET qtb.probe qtb.dmesg qtb.hold=900 $EXTRA_CMDLINE" \
        --test "$HERE/dom0-shutdown-test.sh" ;;
initcall)
    mkroot
    "$HARNESS_SRC/run.sh" guest "${COMMON[@]}" --no-qubes --initrd "$INITRD" --disk "$WORK/root.erofs" \
        --cmdline "$BASE $QUIET qtb.dmesg initcall_debug log_buf_len=4M $EXTRA_CMDLINE" --linger 25 ;;
root)
    mkroot
    "$HARNESS_SRC/run.sh" guest "${COMMON[@]}" --no-qubes --initrd "" --disk "$WORK/root.erofs" \
        --cmdline "$BASE $QUIET root=/dev/xvda ro rootfstype=erofs init=/init qtb.dmesg qtb.hold=900 $EXTRA_CMDLINE" \
        --test "$HERE/dom0-shutdown-test.sh" ;;
qubes)
    # This kernel has no initramfs decompressors: hand the bench's guest
    # userland over as an uncompressed cpio.
    zcat "$HARNESS/img/guest-bench.cpio.gz" > "$WORK/guest-bench.cpio"
    "$HARNESS_SRC/run.sh" guest "${COMMON[@]}" --initrd "$WORK/guest-bench.cpio" --vchan-ping \
        --cmdline "$BASE rdinit=/init bench.vchanping $EXTRA_CMDLINE" \
        --test "$HARNESS_SRC/dom0/tests/selftest.sh" ;;
ovl)
    mkroot ovl
    # What Qubes passes with no-default-kernelopts: the two files of the
    # kernel directory joined by a space (DESIGN.md section 2).
    PROD="$(tr -d '\r\n' < "$HERE/../qubes-kernel-dir/default-kernelopts-common.txt")"
    PROD="$PROD $(tr -d '\r\n' < "$HERE/../qubes-kernel-dir/default-kernelopts-nopci.txt")"
    rc=0
    "$HARNESS_SRC/run.sh" guest "${COMMON[@]}" --no-qubes --initrd "" --disk "$WORK/root.erofs" \
        --cmdline "$PROD init=/init qtb.ovl qtb.dmesg $EXTRA_CMDLINE" \
        --test "$HERE/dom0-wait-done.sh" || rc=$?
    # The verdict is the guest's: show its lines. The bench stamps every
    # console line ("[host time +s dom0=s] text") and the console ends lines
    # in CR LF.
    tr -d '\r' < "$OUT/guest-console.log" | sed -n 's/^\[[^]]*\] \(QTB-[A-Z-]* .*\)$/\1/p' > "$OUT/qtb-lines.txt"
    grep -a -E '^QTB-(OVL|INIT|DONE)' "$OUT/qtb-lines.txt" || true
    if [ "$rc" != 0 ]; then echo "run-xen.sh ovl: bench exit status $rc" >&2; exit 1; fi
    grep -a -q -E '^QTB-OVL-SUMMARY ok=[1-9][0-9]* fail=0$' "$OUT/qtb-lines.txt" ||
        { echo "run-xen.sh ovl: the overlay probe did not pass" >&2; exit 1; } ;;
*) echo "usage: $0 probe|initcall|root|qubes|ovl" >&2; exit 2 ;;
esac
