#!/bin/bash
# End-to-end test of the real image on the Xen bench: the image and kernel
# that go into the dist bundle, with the real Qubes daemons on both sides,
# a real qubes-guid in dom0, and dom0 playing the tor qube.
#
#   qtb-e2e.sh [options]      one configuration, --runs times
#   qtb-e2e.sh --suite        the standard set, one after the other (below)
#
#     --scenario hit|miss|everyday
#                             hit (default): a preloaded disposable. The browser
#                             starts while no GUI daemon exists, the guest is
#                             paused, resumed, and then the daemon starts.
#                             miss: a cold start, the daemon starts as soon as
#                             qrexec works.
#                             everyday: a hit with a window manager in dom0, and
#                             then what people do with a browser: menus, a
#                             second window, the Qubes clipboard, the security
#                             level with its restart (dom0/everyday.sh).
#     --runs N                independent bench boots (default 1)
#     --pause S               hit: how long the guest stays paused (default 10)
#     --at-once               hit: pause the moment the checkpoint has returned, as
#                             qubesd does. The default looks at the guest first
#                             (about 30 s), so the checks of the closed gate and
#                             of the unchanged picture are only made without this.
#     --net mux|qrexec        /vm-config/qtb-net (default mux)
#     --layout L              hit: keyboard layout set in dom0 during the pause,
#                             in the form of /keyboard-layout, e.g. "de++"
#     --end close|quit|shutdown
#                             how the session ends: the window manager's close
#                             button (default), Ctrl+Q, or xl shutdown
#     --image default|lean|FILE
#     --debug                 /vm-config/qtb-debug 1 (more console lines; do not
#                             use the times of such a run)
#     --label TEXT            name of the result directory (default from the
#                             options), below $E2E_OUT/runs
#     --keep-going            do not stop at the first failing run
#
# The guest gets the command line of its kernel directory, 2000 MiB, 2 vCPUs
# and the qubesdb entries dom0 writes, plus one that only the bench needs:
# /vm-config/qtb-ready-timeout, because everything here is emulated and slow.
# Nothing in the image is changed for the test. Two small programs are copied
# into the running guest over qrexec, to look at the window and at the gate.
#
# What is checked is in dom0/qtb-e2e.test.sh and README.md. Per run:
#   runN/results/bench/e2e-results.txt   check.*, t.* and hostcheck.* lines
#   runN/timeline.txt                    dom0's and the guest's events, merged
#   runN/*.png                           screenshots of dom0's screen
#   runN/results/bench/                  logs of all daemons, the SOCKS stub, ...
# and summary.txt for all runs of a configuration.
#
# When the guest's kernel panics the run ends within seconds, as failed.
#
# Every run takes the bench lock ($BENCH_LOCK, default bench.lock next to
# $QTB_BUILD). $E2E_PREFIX (words) is put in front of the bench, e.g.
# "taskset -c 0,1". Exit status 0 only if every check of every run passed.
set -euo pipefail
. "$(dirname "$0")/env.sh"

: "${BENCH_LOCK:=$QTB_BUILD/../bench.lock}"
: "${E2E_OUT:=$QTB_BUILD/e2e}"
: "${E2E_KERNEL_DIR:=}"            # default: the only one in $QTB_BUILD/out/qubes-vm-kernel
: "${E2E_SCREEN:=1920x1080}"
: "${E2E_MEM:=2000}"
: "${E2E_READY_S:=1500}"           # limit for the browser to get ready, emulated
: "${E2E_WINDOW_S:=300}"           # limit for a window or a page to show up
: "${E2E_PREFIX:=}"

SCENARIO=hit RUNS=1 PAUSE=10 NET=mux LAYOUT="" END=close IMAGE=default AT_ONCE=0 DEBUG=0 LABEL="" KEEP_GOING=0 SUITE=0
while [ $# -gt 0 ]; do
    case "$1" in
        --scenario) SCENARIO="$2"; shift 2 ;;
        --runs) RUNS="$2"; shift 2 ;;
        --pause) PAUSE="$2"; shift 2 ;;
        --at-once) AT_ONCE=1; shift ;;
        --net) NET="$2"; shift 2 ;;
        --layout) LAYOUT="$2"; shift 2 ;;
        --end) END="$2"; shift 2 ;;
        --image) IMAGE="$2"; shift 2 ;;
        --debug) DEBUG=1; shift ;;
        --label) LABEL="$2"; shift 2 ;;
        --keep-going) KEEP_GOING=1; shift ;;
        --suite) SUITE=1; shift ;;
        -h | --help) sed -n '2,/^set -euo/{/^set -euo/d;s/^# \{0,1\}//;p}' "$0"; exit 0 ;;
        *) die "unknown option $1 (see --help)" ;;
    esac
done

if [ "$SUITE" = 1 ]; then
    rc=0
    # label | options
    while IFS='|' read -r label options; do
        # shellcheck disable=SC2086  # the options are words
        "$0" --label "suite-$label" --keep-going $options < /dev/null || rc=1
    done <<'LIST'
hit|--runs 3
hit-at-once|--at-once
miss|--scenario miss
miss-shutdown|--scenario miss --end shutdown
hit-long-pause|--pause 180 --end quit
hit-layout|--layout de++
hit-qrexec|--net qrexec --end shutdown
hit-lean|--image lean
everyday|--scenario everyday
LIST
    exit $rc
fi

case "$SCENARIO" in hit|miss|everyday) ;; *) die "--scenario hit|miss|everyday" ;; esac
case "$NET" in mux|qrexec) ;; *) die "--net mux|qrexec" ;; esac
case "$END" in close|quit|shutdown) ;; *) die "--end close|quit|shutdown" ;; esac
[ -z "$LAYOUT" ] || [ "$SCENARIO" = hit ] || die "--layout belongs to --scenario hit"
PAGE=page.html
LAYERS=(--dom0-layer "$E2E_IMG/dom0-r43.cpio.gz" --dom0-layer "$E2E_IMG/dom0-gui.cpio.gz")
if [ "$SCENARIO" = everyday ]; then
    PAGE=everyday.html
    LAYERS+=(--dom0-layer "$E2E_IMG/dom0-wm.cpio.gz")
fi
case "$IMAGE" in
    default) DISK="$QTB_BUILD/out/qtb-root.img" ;;
    lean) DISK="$QTB_BUILD/out/qtb-root-lean.img" ;;
    *) DISK="$IMAGE" ;;
esac
[ -f "$DISK" ] || die "no image $DISK (../../build.sh)"
if [ -z "$E2E_KERNEL_DIR" ]; then
    set -- "$QTB_BUILD"/out/qubes-vm-kernel/qtb-*/
    [ $# = 1 ] && [ -f "$1/vmlinuz" ] || die "expected one kernel directory in $QTB_BUILD/out/qubes-vm-kernel (set E2E_KERNEL_DIR)"
    E2E_KERNEL_DIR="${1%/}"
fi
# As dom0/install.sh puts them together for the kernelopts property.
CMDLINE="$(cat "$E2E_KERNEL_DIR/default-kernelopts-common.txt" "$E2E_KERNEL_DIR/default-kernelopts-nopci.txt" |
           tr -s ' \n' '  ' | sed 's/^ //; s/ $//')"
"$HERE_E2E/mk-dom0-layers.sh"

SET="$E2E_OUT/runs/${LABEL:-$SCENARIO-$NET-$(date +%Y%m%d-%H%M%S)}"
rm -rf "${SET:?}"
mkdir -p "$SET"
{
    printf 'E2E_SCENARIO=%q\n' "$SCENARIO"
    printf 'E2E_PAUSE_S=%q\n' "$PAUSE"
    printf 'E2E_AT_ONCE=%q\n' "$AT_ONCE"
    printf 'E2E_NET=%q\n' "$NET"
    printf 'E2E_LAYOUT=%q\n' "$LAYOUT"
    printf 'E2E_END=%q\n' "$END"
    printf 'E2E_SCREEN=%q\n' "$E2E_SCREEN"
    printf 'E2E_READY_S=%q\n' "$E2E_READY_S"
    printf 'E2E_WINDOW_S=%q\n' "$E2E_WINDOW_S"
} > "$SET/e2e.env"
{
    echo "scenario=$SCENARIO at_once=$AT_ONCE net=$NET pause=${PAUSE}s layout=${LAYOUT:-us++ (unchanged)} end=$END debug=$DEBUG screen=$E2E_SCREEN memory=$E2E_MEM MiB vcpus=2"
    echo "image  $(sha256sum "$DISK")"
    echo "kernel $(sha256sum "$E2E_KERNEL_DIR/vmlinuz")"
    echo "cmdline $CMDLINE"
} > "$SET/conditions.txt"

QDB=(--qdb "/keyboard-layout us++" --qdb "/vm-config/qtb-screen $E2E_SCREEN" --qdb "/vm-config/qtb-net $NET"
     --qdb "/vm-config/qtb-ready-timeout $E2E_READY_S")
[ "$DEBUG" = 0 ] || QDB+=(--qdb "/vm-config/qtb-debug 1")
TOP="$HERE_E2E/../.."

# Pictures: convert to PNG, and look at every pixel of those for which the
# dom0 script has said what they must show ("shot.NAME=..." in the results).
check_shots() {
    local run="$1" res="$1/results/bench/e2e-results.txt" f name want verdict
    for f in "$run"/results/bench/shots/*.ppm.gz; do
        [ -e "$f" ] || continue
        name="$(basename "$f" .ppm.gz)"
        python3 -I "$HERE_E2E/tools/shot-check.py" png "$f" "$run/$name.png"
        read -r -a want < <(grep -F "shot.$name=" "$res" | head -1 | cut -d= -f2-) || true
        [ "${#want[@]}" -gt 0 ] || continue
        verdict="$(python3 -I "$HERE_E2E/tools/shot-check.py" "${want[0]}" "$f" "${want[@]:1}" 2>&1 || true)"
        echo "hostcheck.$name=${verdict:-MISMATCH no verdict}" >> "$res"
    done
}

# Checks of all runs so far whose line has the given form.
counted_checks() {
    cat "$SET"/run*/results/bench/e2e-results.txt 2>/dev/null | grep -c -E "^(check|hostcheck)\.[^=]*$1" || true
}

rc=0
for i in $(seq 1 "$RUNS"); do
    OUT="$SET/run$i"
    log "run $i/$RUNS: scenario=$SCENARIO at_once=$AT_ONCE net=$NET pause=${PAUSE}s layout=${LAYOUT:--} end=$END image=$IMAGE -> $OUT"
    # shellcheck disable=SC2086  # the prefix is a list of words
    flock "$BENCH_LOCK" $E2E_PREFIX "$XH/run.sh" guest \
        --kernel "$E2E_KERNEL_DIR/vmlinuz" --disk "$DISK" --cmdline "$CMDLINE" --mem "$E2E_MEM" --vcpus 2 \
        --name qtb-disp "${LAYERS[@]}" \
        --pre "$HERE_E2E/dom0/qtb-e2e.pre.sh" --test "$HERE_E2E/dom0/qtb-e2e.test.sh" \
        --file "$HERE_E2E/lib-e2e.sh:/bench/lib-e2e.sh" --file "$SET/e2e.env:/bench/e2e.env" \
        --file "$HERE_E2E/dom0/$PAGE:/bench/page.html" --file "$HERE_E2E/dom0/everyday.sh:/bench/everyday.sh" \
        --file "$HERE_E2E/dom0/policy-stub.py:/bench/policy-stub.py" \
        --file "$TOP/docs/tb-probe/tools/socks5_logger.py:/bench/socks5_logger.py" \
        --file "$TOP/torvm/qtb-muxd:/usr/lib/qtb/qtb-muxd" \
        --file "$TOP/torvm/qubes-rpc/qtb.SocksMux:/etc/qubes-rpc/qtb.SocksMux" \
        --file "$TOP/torvm/rpc-config/qtb.Socks:/etc/qubes/rpc-config/qtb.Socks" \
        "${QDB[@]}" --out "$OUT" --timeout $(( E2E_READY_S + 4 * E2E_WINDOW_S + PAUSE + 600 )) \
        --quiet > "$OUT.host.log" 2>&1 || true
    RES="$OUT/results/bench/e2e-results.txt"
    # Normally the dom0 side has seen it and ended the test (e2e_stop_at_panic).
    panic="$(grep -h -o 'Kernel panic.*' "$OUT/guest-console.log" 2>/dev/null | tr -d '\r' | head -1 || true)"
    [ -z "$panic" ] || log "run $i: the guest's kernel panicked ($panic), see $OUT/guest-console.log and 'Known limits' in README.md"
    if [ ! -s "$RES" ]; then
        log "run $i: no results (see $OUT.host.log and $OUT/serial.log)"
        rc=1
        [ "$KEEP_GOING" = 1 ] || break
        continue
    fi
    check_shots "$OUT"
    python3 -I "$HERE_E2E/tools/e2e-timeline.py" run "$OUT"
    if grep -E '^(check|hostcheck)\.' "$RES" | grep -v -q '=ok' || ! grep -q '^fails=0$' "$RES"; then
        log "run $i: FAILED checks:"
        grep -E '^(check|hostcheck)\.' "$RES" | grep -v '=ok' >&2 || true
        grep -q '^fails=' "$RES" || echo "the test script did not reach its end" >&2
        rc=1
        [ "$KEEP_GOING" = 1 ] || break
    elif [ -n "$panic" ] || grep -q '^!! GUEST CRASH' "$OUT/summary.txt"; then
        [ -n "$panic" ] || log "run $i: Xen reported a guest crash (see $OUT/summary.txt)"
        rc=1
        [ "$KEEP_GOING" = 1 ] || break
    else
        log "run $i: all $(grep -c -E '^(check|hostcheck)\.' "$RES") checks passed"
    fi
done
{
    echo "$SET"
    cat "$SET/conditions.txt"
    echo "Xen 4.17 PVH guest in QEMU TCG with shadow paging, no KVM: ALL TIMES ARE EMULATED"
    echo
    python3 -I "$HERE_E2E/tools/e2e-timeline.py" summary "$SET"
    echo
    echo "$(counted_checks '=ok') passed, $(counted_checks '=[^o]') failed"
} | tee "$SET/summary.txt"
exit $rc
