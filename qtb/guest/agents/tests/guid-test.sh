#!/bin/bash
# Bench test with a GUI daemon: the agents in a Xen PVH guest as in
# bench-test.sh, and in dom0 a real release4.3 qubes-guid that connects to
# qubes-gui. Only then does the agent handle X events at all.
#
# What it shows (tests/guid-dom0.sh is the dom0 half):
#   - an X client cannot make the agent's log or memory grow by repeating
#     what patches/gui-agent-client-strings.patch is about (tests/xflood.c);
#   - the X server is killed while the daemon is connected: the agent ends;
#   - the same before a daemon has connected: what the agent does then.
#
# Usage: guid-test.sh [--tag NAME] [--agent FILE] [--count N]
#   --tag NAME     result directory $QTB_BUILD/agents/test-guid/NAME (default "run")
#   --agent FILE   another build of qubes-gui instead of the one in the runtime
#                  root, for comparison (one without the patch fails 8 checks)
#   --count N      repetitions of the floods that leak a few bytes (default 10000)
#
# Needs the two dom0 layers of test/e2e (made here if they are missing).
# Environment: QTB_KERNEL, QTB_HARNESS, QTB_BENCH_LOCK as in bench-test.sh.
# Exit status: 0 if every check passed.
set -euo pipefail
# shellcheck source-path=SCRIPTDIR source=../lib.sh
. "$(dirname "$0")/../lib.sh"

: "${QTB_HARNESS:=$AG_SRC/../../test/xen-harness}"
: "${QTB_KERNEL:=$(dirname "$QTB_BUILD")/kernel/out/vmlinux.pvh}"
: "${QTB_BENCH_LOCK:=$(dirname "$QTB_BUILD")/bench.lock}"
E2E="$AG_SRC/../../test/e2e"
LAYERS="$QTB_BUILD/benchgui/img"
CMDLINE='root=/dev/xvda ro rootfstype=erofs console=hvc0 quiet xen_privcmd.unrestricted xen_gntalloc.limit=1073741824 page_alloc.shuffle=1 clocksource=tsc swiotlb=noforce'

TAG=run AGENT="" COUNT=10000
while [ $# -gt 0 ]; do
    case "$1" in
        --tag) TAG="$2"; shift 2 ;;
        --agent) AGENT="$2"; shift 2 ;;
        --count) COUNT="$2"; shift 2 ;;
        *) die "unknown option $1" ;;
    esac
done
[ -x "$AG_RUNTIME/usr/lib/qtb-test/xflood" ] || die "no runtime root, or an old one (run build.sh)"
[ -r "$QTB_KERNEL" ] || die "no kernel at $QTB_KERNEL"
if [ ! -f "$LAYERS/dom0-r43.cpio.gz" ] || [ ! -f "$LAYERS/dom0-gui.cpio.gz" ]; then "$E2E/mk-dom0-layers.sh"; fi

OUT="$AG_BUILD/test-guid/$TAG"
rm -rf "$OUT"
mkdir -p "$OUT"
root="$AG_RUNTIME"
if [ -n "$AGENT" ]; then
    root="$OUT/root"
    cp -a "$AG_RUNTIME" "$root"
    install -m 0755 "$AGENT" "$root/usr/bin/qubes-gui"
fi
agent_id="$(sha256sum "$root/usr/bin/qubes-gui" | cut -d' ' -f1)"
mkfs.erofs -x-1 "$OUT/agents-test.erofs" "$root" > "$OUT/mkfs.log" 2>&1 || { cat "$OUT/mkfs.log" >&2; die "mkfs.erofs failed"; }
[ -z "$AGENT" ] || rm -rf "${root:?}"
{ echo "FLOOD_COUNT=$COUNT"; cat "$AG_SRC/tests/guid-dom0.sh"; } > "$OUT/dom0-test.sh"

rc=0
flock "$QTB_BENCH_LOCK" "$QTB_HARNESS/run.sh" guest \
    --kernel "$QTB_KERNEL" --disk "$OUT/agents-test.erofs" --cmdline "$CMDLINE" \
    --user user --mem 512 --vcpus 2 \
    --dom0-layer "$LAYERS/dom0-r43.cpio.gz" --dom0-layer "$LAYERS/dom0-gui.cpio.gz" \
    --file "$E2E/lib-e2e.sh:/bench/lib-e2e.sh" \
    --qdb "/vm-config/qtb-screen 1920x1080" --qdb "/keyboard-layout us++" \
    --test "$OUT/dom0-test.sh" --out "$OUT/run" --timeout 2400 --quiet \
    > "$OUT/harness.log" 2>&1 || rc=$?
[ -r "$OUT/run/serial.log" ] || die "no serial log in $OUT/run (see $OUT/harness.log)"
sed -n 's/^.*AGT| //p' "$OUT/run/serial.log" | tr -d '\r' > "$OUT/checks.txt"
{
    echo "bench run '$TAG': qubes-gui sha256=$agent_id${AGENT:+ ($AGENT)}"
    echo "kernel: $QTB_KERNEL sha256=$(sha256sum "$QTB_KERNEL" | cut -d' ' -f1)"
    echo "harness exit status: $rc"
    echo "checks: $(grep -c '^PASS' "$OUT/checks.txt" || true) passed, $(grep -c '^FAIL' "$OUT/checks.txt" || true) failed"
    grep -E '^(FAIL|INFO)' "$OUT/checks.txt" || true
} | tee "$OUT/summary.txt"
grep -q '^RESULT ' "$OUT/checks.txt" || die "the dom0 script did not reach its end (see $OUT/run/serial.log)"
exit "$rc"
