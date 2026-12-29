#!/bin/bash
# run-xen.sh -- qtb-init as PID 1 of a real Xen PVH guest, with the REAL
# qrexec-agent and qubesdb (built by test/xen-harness from the Qubes sources)
# and dom0's real qrexec-daemon and qubesdb-daemon on the other side.
# The GUI agent, qtb-socks and the browser are still stand-ins.
#
#   ./run-xen.sh [shutdown] [exit] [tcp]    default: all three, one bench run each
#     shutdown   the guest is ended by "xl shutdown" (kernel runs /sbin/poweroff);
#                dom0 changes /keyboard-layout before the GUI daemon "connects"
#     exit       the guest ends by itself when the "browser" exits; the browser
#                takes 70 s to show its window and /vm-config/qtb-ready-timeout
#                is 600, so the checkpoint has to wait longer than its default;
#                before it is closed the browser restarts itself once
#     tcp        network mode tcp with a real netfront/netback interface:
#                configuration at boot, then detach, hot attach and
#                qubes.WaitForNetworkUplink as dom0 does after a gateway restart
#
# The bench is Xen 4.17 inside QEMU without hardware virtualisation: it shows
# that things work and in which order; its times are emulated (see
# test/xen-harness/README.md, "What the timings mean").
#
# Only one QEMU may run at a time: the script runs itself under
# "flock $QTB_BENCH_LOCK".
#
# Results: $QTB_BUILD/init/test/out/xen-<variant>/ (the bench's result
# directory) and $QTB_BUILD/init/test/out/xen-summary.txt.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
: "${QTB_BUILD:=$HOME/.cache/qtb-build}"
: "${QTB_BENCH_LOCK:=$(dirname "$QTB_BUILD")/bench.lock}"
: "${QTB_KERNEL:=$(dirname "$QTB_BUILD")/kernel/out/vmlinux.pvh}"
: "${QTB_XEN_HARNESS:=$HERE/../../../test/xen-harness}"
: "${HARNESS:=$(dirname "$QTB_BUILD")/harness}"
if [ "${QTB_LOCK_HELD:-}" != 1 ]; then
    exec env QTB_LOCK_HELD=1 flock "$QTB_BENCH_LOCK" "$0" "$@"
fi
OUT="$QTB_BUILD/init/test/out"
ROOT="$QTB_BUILD/init/test/root"
WORK="$QTB_BUILD/init/test/xen"
XROOT="$WORK/root"
AGENTS="$HARNESS/stage/guest"
CMDLINE="root=/dev/xvda ro rootfstype=erofs console=hvc0 quiet xen_privcmd.unrestricted xen_gntalloc.limit=1073741824 page_alloc.shuffle=1 clocksource=tsc swiotlb=noforce"

[ "$(id -u)" = 0 ] || { echo "run-xen.sh: must be run as root" >&2; exit 1; }
[ -r "$QTB_KERNEL" ] || { echo "run-xen.sh: no kernel at $QTB_KERNEL (kernel/build.sh)" >&2; exit 1; }
[ -x "$AGENTS/usr/lib/qubes/qrexec-agent" ] ||
    { echo "run-xen.sh: no Qubes guest binaries in $AGENTS ($QTB_XEN_HARNESS/run.sh build)" >&2; exit 1; }
"$HERE/../build.sh" > /dev/null
"$HERE/mkroot.sh" > /dev/null
mkdir -p "$OUT" "$WORK"

# ---- the guest's root file system ----------------------------------------------
rm -rf "${XROOT:?}"
cp -a "$ROOT" "$XROOT"
# The real agent and qubesdb replace their stand-ins; their Xen and C
# libraries come from the build machine, as in the bench's own guest.
rm -f "$XROOT/usr/lib/qubes/qrexec-agent" "$XROOT"/usr/bin/qubesdb-*
cp -a "$AGENTS"/usr/bin/qubesdb-* "$AGENTS/usr/bin/qrexec-client-vm" "$XROOT/usr/bin/"
cp -a "$AGENTS/usr/lib/qubes/qrexec-agent" "$XROOT/usr/lib/qubes/"
cp -a "$AGENTS"/usr/lib/lib*.so* "$XROOT/usr/lib/"
for bin in usr/bin/qubesdb-cmd usr/bin/qubesdb-daemon usr/lib/qubes/qrexec-agent usr/bin/qrexec-client-vm; do
    while read -r lib; do
        case "$lib" in "$AGENTS"/*) continue ;; esac
        [ -e "$XROOT$lib" ] || install -D -m 0755 "$(readlink -f "$lib")" "$XROOT$lib"
    done < <(LD_LIBRARY_PATH="$AGENTS/usr/lib" ldd "$AGENTS/$bin" |
             awk '$2 == "=>" && $3 ~ /^\// {print $3} $1 ~ /^\// {print $1}')
done
# glibc loads this at run time for pthread_cancel (the vchan library uses threads).
install -D -m 0755 /lib/x86_64-linux-gnu/libgcc_s.so.1 "$XROOT/lib/x86_64-linux-gnu/libgcc_s.so.1"
# qubesdb-daemon exits unless it can append to /var/log/qubes/qubesdb.dom0.log;
# the image solves that with this link (stage 20-agents ships it).
mkdir -p "$XROOT/var/log"
ln -s /run/qubes "$XROOT/var/log/qubes"
# The agent runs commands through "sh -l".
echo 'export PATH=/usr/sbin:/usr/bin:/sbin:/bin' > "$XROOT/etc/profile"
# No inspector here: dom0 looks at the guest through qrexec. The browser
# maps its window 8 s after it was started, so that dom0's first call of the
# checkpoint service comes before readiness and can be seen waiting.
printf 'INSPECT=0\n' > "$XROOT/etc/qtb-test/scenario"
# make_image FILE DELAY_MS: the root image with a browser that maps its
# window DELAY_MS after it was started.
make_image() {
    printf '%s\n' /opt/tor-browser/Browser /usr/lib/qtb-test/tprobe xwin -W 1000 -H 700 -d "$2" -b 300 \
        -o /run/qtb/session/browser-id > "$XROOT/etc/qtb/browser.cmd"
    rm -f "$1"
    mkfs.erofs -zlz4hc --quiet "$1" "$XROOT"
    truncate -s %4096 "$1"
}
make_image "$WORK/root.erofs" 8000
# Longer than qtb-ready's default limit of 45 s. This browser restarts itself
# when it is told to end, and the next one ends.
echo 'QTB_TEST_NEXT=-W 1000 -H 700 -o /run/qtb/session/browser-id' > "$XROOT/etc/qtb/browser.env"
make_image "$WORK/root-slow.erofs" 70000

PASSED=0; FAILED=0
# dom0 monotonic time of the first console line matching $2, from the bench's
# guest-console.log ("[wall +rel dom0=T] line"); of an event from events.txt.
console_t() { grep -a -m1 -E "$2" "$1/guest-console.log" | sed 's/.* dom0=\([0-9.]*\)\].*/\1/'; }
event_t() { awk -v n="$2" '$1 == n { print $4; exit }' "$1/events.txt"; }
delta() { awk -v a="$1" -v b="$2" 'BEGIN { if (a == "" || b == "") print "n/a"; else printf "%.2f", b - a }'; }

run_variant() {
    local v="$1" dir="$OUT/xen-$1" rc=0 un extra=() disk="$WORK/root.erofs"
    rm -rf "${dir:?}"
    if [ "$v" = exit ]; then
        disk="$WORK/root-slow.erofs"
        extra=(--qdb "/vm-config/qtb-ready-timeout 600")
    fi
    if [ "$v" = tcp ]; then
        extra=(--qdb "/vm-config/qtb-net tcp" --qdb "/qubes-ip 10.137.0.50" --qdb "/qubes-gateway 10.137.0.9"
               --cfg-extra "vif = [ 'script=/etc/xen/scripts/vif-qtb,ip=10.137.0.50,backend=0' ]"
               --file "$HERE/xen-vif-script:/etc/xen/scripts/vif-qtb")
    fi
    { echo "VARIANT=$v"; cat "$HERE/xen-dom0-test.sh"; } > "$WORK/test-$v.sh"
    "$QTB_XEN_HARNESS/run.sh" guest --kernel "$QTB_KERNEL" --disk "$disk" \
        --mem 1024 --vcpus 2 --cmdline "$CMDLINE" --name qtb-init-test \
        --qdb "/vm-config/qtb-screen 1280x800" --qdb "/keyboard-layout us++" \
        "${extra[@]}" --file "$QTB_BUILD/init/test/tprobe:/usr/bin/tprobe" --test "$WORK/test-$v.sh" \
        --timeout 900 --out "$dir" --quiet > "$dir.run.log" 2>&1 || rc=$?
    echo "== xen/$v: bench exit status $rc (0 = dom0 test passed; 96 = passed but Xen reported a guest crash)"
    grep -a -o 'XT \(PASS\|FAIL\|INFO\) .*' "$dir/serial.log" | sed "s|^XT \([A-Z]*\) |\1 xen/$v: |" || true
    PASSED=$((PASSED + $(grep -a -c 'XT PASS ' "$dir/serial.log" || true)))
    FAILED=$((FAILED + $(grep -a -c 'XT FAIL ' "$dir/serial.log" || true)))
    [ "$rc" = 0 ] || FAILED=$((FAILED + 1))
    un=$(event_t "$dir" guest-unpaused)
    echo "TIMING xen/$v (emulated; dom0 clock): unpause -> 'init start' on the console: $(delta "$un" "$(console_t "$dir" ' init start$')") s"
    echo "TIMING xen/$v: unpause -> 'init qrexec-agent-started': $(delta "$un" "$(console_t "$dir" ' init qrexec-agent-started ')") s"
    echo "TIMING xen/$v: unpause -> dom0 sees qrexec connected: $(delta "$un" "$(event_t "$dir" qrexec-connected)") s"
    echo "TIMING xen/$v: unpause -> 'session ready': $(delta "$un" "$(console_t "$dir" ' session ready ')") s"
    echo "TIMING xen/$v: checkpoint service called -> returned: $(delta "$(event_t "$dir" wfrs-called)" "$(event_t "$dir" wfrs-returned)") s"
    echo "TIMING xen/$v: 'session ready' on the console -> checkpoint service returned: $(delta "$(console_t "$dir" ' session ready ')" "$(event_t "$dir" wfrs-returned)") s"
    case "$v" in
        shutdown) echo "TIMING xen/$v: xl shutdown -> domain gone: $(delta "$(event_t "$dir" shutdown-issued)" "$(event_t "$dir" domain-gone)") s" ;;
        exit | tcp) echo "TIMING xen/$v: browser closed -> domain gone: $(delta "$(event_t "$dir" browser-closed)" "$(event_t "$dir" domain-gone)") s" ;;
    esac
    grep -a -o 'qtb [0-9.]* \(init\|session\|rpc\) .*' "$dir/guest-console.log" | sed "s|^|CONSOLE xen/$v: |" || true
    [ -r "$dir/conditions.txt" ] && sed "s|^|CONDITIONS xen/$v: |" "$dir/conditions.txt"
}

[ $# -gt 0 ] || set -- shutdown exit tcp
{
    echo "kernel: $QTB_KERNEL sha256=$(sha256sum "$QTB_KERNEL" | cut -d' ' -f1)"
    echo "root image: $(du -h "$WORK/root.erofs" | cut -f1) erofs (lz4hc), real qrexec-agent/qubesdb from $AGENTS"
    for v in "$@"; do run_variant "$v"; done
    echo "SUMMARY passed=$PASSED failed=$FAILED"
    [ "$FAILED" = 0 ]
} 2>&1 | tee "$OUT/xen-summary.txt" | grep -a -Ev '^(PASS|CONDITIONS)'
exit "${PIPESTATUS[0]}"
