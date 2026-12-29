#!/bin/bash
# Bench test: the agents in a Xen PVH guest (Xen 4.17 inside QEMU, see
# test/xen-harness), with the production kernel and a root file system made
# of $QTB_BUILD/agents/runtime-root.
#
# What it shows: qubesdb and qrexec against a real dom0 (commands and
# services as root and as "user"), the socket restriction, qubes-gui
# starting Xorg as qtbx with the requested screen, an X client of uid 1000,
# qubes.SetMonitorLayout over qrexec, the keyboard hook; and how long each
# start step takes in that machine.
#
# Conditions: everything runs under QEMU's TCG emulation with Xen on top, so
# times are several times longer than on hardware and vary between runs.
#
# Usage: bench-test.sh [--tag NAME] [--screen WxH] [--layout VALUE] [--real-xkbcomp] [--strace]
#   --tag NAME        result directory $QTB_BUILD/agents/test-bench/NAME (default "run")
#   --screen WxH      /vm-config/qtb-screen (default 1600x900)
#   --layout VALUE    /keyboard-layout in dom0's format (default "us++")
#   --real-xkbcomp    boot with the real keymap compiler instead of the wrapper
#   --strace          trace qubes-gui and the X server from their start and
#                     check which Xen devices the server opens (the times
#                     of such a run mean nothing)
# Environment: QTB_KERNEL (PVH kernel), QTB_HARNESS (test/xen-harness),
#   QTB_BENCH_LOCK (only one bench may run at a time on a machine).
set -euo pipefail
# shellcheck source-path=SCRIPTDIR source=../lib.sh
. "$(dirname "$0")/../lib.sh"

: "${QTB_HARNESS:=$AG_SRC/../../test/xen-harness}"
: "${QTB_KERNEL:=$(dirname "$QTB_BUILD")/kernel/out/vmlinux.pvh}"
: "${QTB_BENCH_LOCK:=$(dirname "$QTB_BUILD")/bench.lock}"
# DESIGN.md section 3.
CMDLINE='root=/dev/xvda ro rootfstype=erofs console=hvc0 quiet xen_privcmd.unrestricted xen_gntalloc.limit=1073741824 page_alloc.shuffle=1 clocksource=tsc swiotlb=noforce'

TAG=run SCREEN=1600x900 LAYOUT='us++' STRACE=0
while [ $# -gt 0 ]; do
    case "$1" in
        --tag) TAG="$2"; shift 2 ;;
        --screen) SCREEN="$2"; shift 2 ;;
        --layout) LAYOUT="$2"; shift 2 ;;
        --real-xkbcomp) CMDLINE="$CMDLINE qtbtest.realxkbcomp"; shift ;;
        --strace) CMDLINE="$CMDLINE qtbtest.strace"; STRACE=1; shift ;;
        *) die "unknown option $1" ;;
    esac
done
[ -x "$AG_RUNTIME/usr/sbin/init" ] || die "no runtime root (run build.sh)"
[ -r "$QTB_KERNEL" ] || die "no kernel at $QTB_KERNEL"
command -v mkfs.erofs >/dev/null || die "mkfs.erofs is not installed (erofs-utils)"

OUT="$AG_BUILD/test-bench/$TAG"
rm -rf "$OUT"
mkdir -p "$OUT"

# What the layout must look like in the server (see tests/xprobe.c).
case "$LAYOUT" in
    us++|us|'') expect_layout='us\|' expect_key=y ;;
    de+*) expect_layout='de,us\|' expect_key=z ;;
    *) die "no expectation known for layout $LAYOUT (use us++ or de+...)" ;;
esac
{
    printf 'EXPECT_SCREEN=%s\nEXPECT_LAYOUT=%s\nEXPECT_KEY29=%s\nBOOT_LAYOUT=%s\nSTRACE=%s\n' \
        "'$SCREEN'" "'$expect_layout'" "'$expect_key'" "'$LAYOUT'" "$STRACE"
    cat "$AG_SRC/tests/bench-dom0.sh"
} > "$OUT/dom0-test.sh"

# The kernel has no erofs xattr support; the image needs none.
mkfs.erofs -x-1 "$OUT/agents-test.erofs" "$AG_RUNTIME" > "$OUT/mkfs.log" 2>&1 || { cat "$OUT/mkfs.log" >&2; die "mkfs.erofs failed"; }
log "image: $(du -h "$OUT/agents-test.erofs" | cut -f1), waiting for the bench lock"

rc=0
flock "$QTB_BENCH_LOCK" "$QTB_HARNESS/run.sh" guest \
    --kernel "$QTB_KERNEL" --disk "$OUT/agents-test.erofs" --cmdline "$CMDLINE" \
    --user user --mem 400 --vcpus 2 \
    --qdb "/vm-config/qtb-screen $SCREEN" --qdb "/keyboard-layout $LAYOUT" \
    --test "$OUT/dom0-test.sh" --out "$OUT/run" --timeout 2400 --quiet \
    > "$OUT/harness.log" 2>&1 || rc=$?
log "bench finished, status $rc"

# ---------------------------------------------------------------------------
# Results
# ---------------------------------------------------------------------------
serial="$OUT/run/serial.log"
[ -r "$serial" ] || die "no serial log in $OUT/run (see $OUT/harness.log)"
for prefix in XLOG XCONF GUI QDB PERM PS MEM LIBS XKB QCV XTRACE GTRACE; do
    sed -n "s/^.*$prefix| //p" "$serial" | tr -d '\r' > "$OUT/guest-$prefix.txt"
done
sed -n 's/^.*AGT| //p' "$serial" | tr -d '\r' > "$OUT/checks.txt"
# Guest log lines in the project's format, wherever they were printed.
grep -o 'qtb [0-9]*\.[0-9]* [a-z-]* .*' "$OUT/run/guest-console.log" | tr -d '\r' > "$OUT/guest-marks.txt" || true

# us EVENT-ERE FILE: CLOCK_MONOTONIC of the first matching line, microseconds
us() { awk -v re="$1" '$0 ~ re { split($2, a, "."); printf "%.0f\n", a[1] * 1000000 + a[2]; exit }' "$2"; }
delta() {  # LABEL FROM-ERE TO-ERE
    local a b
    a=$(us "$2" "$OUT/guest-marks.txt"); b=$(us "$3" "$OUT/guest-marks.txt")
    if [ -n "$a" ] && [ -n "$b" ]; then
        printf '  %-58s %8.1f ms\n' "$1" "$(awk -v a="$a" -v b="$b" 'BEGIN { print (b - a) / 1000 }')"
    else
        printf '  %-58s %8s\n' "$1" "n/a"
    fi
}
{
    echo "bench run '$TAG': screen $SCREEN, layout $LAYOUT, $(grep -q realxkbcomp <<< "$CMDLINE" && echo 'real xkbcomp' || echo 'prebuilt keymap')$([ "$STRACE" = 1 ] && echo ', under strace (times not comparable)')"
    echo "kernel: $QTB_KERNEL sha256=$(sha256sum "$QTB_KERNEL" | cut -d' ' -f1)"
    echo "harness exit status: $rc"
    echo "checks: $(grep -c '^PASS' "$OUT/checks.txt" || true) passed, $(grep -c '^FAIL' "$OUT/checks.txt" || true) failed"
    grep -E '^(FAIL|INFO)' "$OUT/checks.txt" || true
    echo "guest times (CLOCK_MONOTONIC of the guest; Xen in QEMU TCG, emulated):"
    printf '  %-58s %8.1f ms\n' "kernel start -> init start" "$(awk -v a="$(us 'agents-test init-start' "$OUT/guest-marks.txt")" 'BEGIN { print a / 1000 }')"
    delta "init start -> qrexec-agent started" 'agents-test init-start' 'agents-test qrexec-agent-started'
    delta "init start -> qubesdb synchronised" 'agents-test init-start' 'agents-test qubesdb-synced'
    delta "init start -> qubes-gui executed" 'agents-test init-start' 'agents-test gui-agent-exec'
    delta "init start -> X socket exists" 'agents-test init-start' 'agents-test x-socket'
    delta "init start -> X server serves a client" 'agents-test init-start' 'agents-test x-accepting'
    delta "init start -> gui-agent status started" 'agents-test init-start' 'agents-test gui-agent-started'
    echo "  of which:"
    delta "qubes-gui executed -> qubes-run-xorg starts" 'agents-test gui-agent-exec' 'run-xorg start'
    delta "qubes-run-xorg (config, socket wait, privilege drop)" 'run-xorg start' 'run-xorg exec'
    delta "Xorg executed -> X socket exists" 'run-xorg exec' 'agents-test x-socket'
    delta "Xorg executed -> serves a client (includes keymap)" 'run-xorg exec' 'agents-test x-accepting'
    delta "serves a client -> agent status started" 'agents-test x-accepting' 'agents-test gui-agent-started'
    echo "  input socket wait: $(sed -n 's/.*input_socket_wait_us=\([0-9-]*\).*/\1/p' "$OUT/guest-marks.txt" | head -1) us"
    if [ -s "$OUT/guest-XKB.txt" ]; then
        a=$(us 'real-begin' "$OUT/guest-XKB.txt"); b=$(us 'real-end' "$OUT/guest-XKB.txt"); c=$(us 'installed-end' "$OUT/guest-XKB.txt")
        if [ -n "$a" ] && [ -n "$b" ] && [ -n "$c" ]; then
            awk -v a="$a" -v b="$b" -v c="$c" 'BEGIN { printf "  keymap compiler, per call (5 calls): real %.1f ms, installed /usr/bin/xkbcomp %.1f ms\n", (b - a) / 5000, (c - b) / 5000 }'
        fi
    fi
} | tee "$OUT/summary.txt"
exit "$rc"
