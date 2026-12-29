#!/bin/bash
# GUI smoke test on the Xen bench: does a window that was mapped and painted
# before any GUI daemon existed show up, with its content, when an R4.3
# qubes-guid connects to the (paused and resumed) guest?
#
#   gui-smoke.sh [options]
#     --runs N           independent bench boots (default 1)
#     --variant main|r43 GUI agent in the guest (default main; r43 = contrast:
#                        the release4.3 agent starts Xorg only when guid connects)
#     --pause S          seconds the guest stays paused (default 10)
#     --dom0 r43|bench   dom0's vchan/qubesdb/qrexec: release4.3 builds
#                        (default) or the bench's own main-branch builds
#     --trace            log the protocol handshake on both sides (vchan-trace.so);
#                        do not use the times of such a run
#     --xorg-user NAME   run the guest's Xorg as NAME (default qtbx)
#     --label TEXT       name of the result directory under $E2E_RUNS
#     --test NAME        dom0 half to run: dom0/NAME.test.sh (default gui-smoke;
#                        attach-stats = how often the X server fails to map a
#                        window dump, see that file)
#     --window-wait S    how long to wait for the window and its content
#                        after guid's start (default 120)
#     --keep-going       do not stop at the first failing run
#
# Each run is one "run.sh guest" of ../xen-harness under the bench lock
# ($BENCH_LOCK, default $QTB_BUILD/../bench.lock): Xen boots in QEMU (TCG),
# dom0 gets the layers of mk-dom0-layers.sh, the guest is the image of
# mk-bench-guest.sh on the qtb kernel.  dom0/gui-smoke.test.sh does the work
# inside; this script checks the exported screenshots again pixel by pixel,
# analyses the guest's clock samples and prints a summary with median and
# range over the runs.  ALL TIMES ARE EMULATED (see README.md).
#
# Exit status: 0 if every check of every run passed.
set -euo pipefail
. "$(dirname "$0")/env.sh"

RUNS=1 VARIANT=main PAUSE=10 DOM0=r43 TRACE=0 XORG_USER="" LABEL="" KEEP_GOING=0 TEST=gui-smoke WINDOW_S=120
while [ $# -gt 0 ]; do
    case "$1" in
        --runs) RUNS="$2"; shift 2 ;;
        --variant) VARIANT="$2"; shift 2 ;;
        --pause) PAUSE="$2"; shift 2 ;;
        --dom0) DOM0="$2"; shift 2 ;;
        --trace) TRACE=1; shift ;;
        --xorg-user) XORG_USER="$2"; shift 2 ;;
        --label) LABEL="$2"; shift 2 ;;
        --test) TEST="$2"; shift 2 ;;
        --window-wait) WINDOW_S="$2"; shift 2 ;;
        --keep-going) KEEP_GOING=1; shift ;;
        *) die "unknown option $1 (see the head of $0)" ;;
    esac
done
case "$VARIANT" in main|r43) ;; *) die "--variant main|r43" ;; esac
case "$DOM0" in r43|bench) ;; *) die "--dom0 r43|bench" ;; esac
[ -f "$HERE_E2E/dom0/$TEST.test.sh" ] || die "no dom0/$TEST.test.sh"

: "${BENCH_LOCK:=$QTB_BUILD/../bench.lock}"
: "${E2E_KERNEL:=$QTB_BUILD/../kernel/out/vmlinux.pvh}"
: "${E2E_SCREEN:=1920x1080}"
GUEST_IMG="$E2E_IMG/guest-gui-$VARIANT.erofs"
[ -f "$E2E_KERNEL" ] || die "no guest kernel $E2E_KERNEL (set E2E_KERNEL)"
[ -f "$GUEST_IMG" ] || "$HERE_E2E/mk-bench-guest.sh" "$VARIANT"
[ -f "$E2E_IMG/dom0-gui.cpio.gz" ] || "$HERE_E2E/mk-dom0-layers.sh"

# The command line of DESIGN.md section 3 (kernel/cmdline.txt), plus test switches.
CMDLINE="root=/dev/xvda ro rootfstype=erofs console=hvc0 quiet xen_privcmd.unrestricted"
CMDLINE+=" xen_gntalloc.limit=1073741824 page_alloc.shuffle=1 clocksource=tsc swiotlb=noforce"
[ "$TRACE" = 0 ] || CMDLINE+=" qtb.trace-vchan"
[ -z "$XORG_USER" ] || CMDLINE+=" qtb.xorg-user=$XORG_USER"

LAYERS=()
[ "$DOM0" = bench ] || LAYERS+=(--dom0-layer "$E2E_IMG/dom0-r43.cpio.gz")
LAYERS+=(--dom0-layer "$E2E_IMG/dom0-gui.cpio.gz")

SET="$E2E_RUNS/${LABEL:-$TEST-$VARIANT-$(date +%Y%m%d-%H%M%S)}"
mkdir -p "$SET"
{
    echo "E2E_VARIANT=$VARIANT"
    echo "E2E_PAUSE_S=$PAUSE"
    echo "E2E_SCREEN=$E2E_SCREEN"
    echo "E2E_SETTLE_S=60"
    echo "E2E_WINDOW_S=$WINDOW_S"
    echo "E2E_GUID_TRACE=$TRACE"
    # Parameters of dom0/attach-stats.test.sh, if the caller set any.
    env | grep '^E2E_STATS_' || true
} > "$SET/e2e.env"

# check_shots RUNDIR: re-verify the exported screenshots on the host and
# convert them to PNG.  Appends "hostcheck.<name>=..." lines to the results.
check_shots() {
    local run="$1" shots="$1/results/bench/shots" res="$1/results/bench/e2e-results.txt" f name verdict
    [ -d "$shots" ] || return 0
    for f in "$shots"/*.ppm.gz; do
        [ -e "$f" ] || continue
        name="$(basename "$f" .ppm.gz)"
        python3 -I "$HERE_E2E/tools/shot-check.py" png "$f" "$run/$name.png"
        case "$name" in
            a-screen-before-guid|e-screen-after-kill) verdict="$(python3 -I "$HERE_E2E/tools/shot-check.py" blank "$f" || true)" ;;
            c-pattern) verdict="$(python3 -I "$HERE_E2E/tools/shot-check.py" pattern "$f" 0,0 || true)" ;;
            c-screen) verdict="$(python3 -I "$HERE_E2E/tools/shot-check.py" pattern "$f" 0,0 100,80,800,600 || true)" ;;
            d-pattern-after-input) verdict="$(python3 -I "$HERE_E2E/tools/shot-check.py" pattern "$f" 1,1 || true)" ;;
            e-screen-after-restart) verdict="$(python3 -I "$HERE_E2E/tools/shot-check.py" pattern "$f" 1,1 100,80,800,600 || true)" ;;
            *) continue ;;
        esac
        echo "hostcheck.$name=$verdict" >> "$res"
    done
}

# clock_report RUNDIR: the largest step between two consecutive samples of
# the guest's clock log is the pause; what each clock did across it.
clock_report() {
    local log="$1/results/bench/guest-clock.log" res="$1/results/bench/e2e-results.txt"
    [ -s "$log" ] || return 0
    awk -F'[ =]' '
        NR > 1 { dr = $2 - pr; dm = $4 - pm; db = $6 - pb
                 if (dr > maxr) { maxr = dr; at = NR; mono = dm; boot = db } }
        { pr = $2; pm = $4; pb = $6 }
        END { printf "clock.samples=%d\nclock.largest_realtime_step=%.3f\n", NR, maxr
              printf "clock.monotonic_step_at_that_sample=%.3f\nclock.boottime_step_at_that_sample=%.3f\n", mono, boot }
    ' "$log" >> "$res"
}

rc=0
for i in $(seq 1 "$RUNS"); do
    OUT="$SET/run$i"
    log "run $i/$RUNS: test=$TEST variant=$VARIANT pause=${PAUSE}s dom0=$DOM0 trace=$TRACE -> $OUT"
    # 300 s for Xen, dom0 and the guest to boot, 600 s for the test, plus the pause.
    flock "$BENCH_LOCK" "$XH/run.sh" guest \
        --kernel "$E2E_KERNEL" --disk "$GUEST_IMG" --cmdline "$CMDLINE" --mem 512 --vcpus 2 \
        "${LAYERS[@]}" \
        --test "$HERE_E2E/dom0/$TEST.test.sh" \
        --file "$HERE_E2E/lib-e2e.sh:/bench/lib-e2e.sh" --file "$SET/e2e.env:/bench/e2e.env" \
        --qdb "/vm-config/qtb-screen $E2E_SCREEN" \
        --out "$OUT" --timeout $(( 900 + PAUSE )) --quiet > "$OUT.host.log" 2>&1 || true
    RES="$OUT/results/bench/e2e-results.txt"
    if [ ! -s "$RES" ]; then
        log "run $i: no results (see $OUT.host.log and $OUT/serial.log)"
        rc=1
        [ "$KEEP_GOING" = 1 ] || break
        continue
    fi
    check_shots "$OUT"
    clock_report "$OUT"
    if grep -q -E '=FAIL|=MISMATCH|=NOT blank' "$RES" || ! grep -q '^fails=0$' "$RES"; then
        log "run $i: FAILED checks:"; grep -E '=FAIL|=MISMATCH|=NOT blank|^fails=' "$RES" >&2 || true
        rc=1
        [ "$KEEP_GOING" = 1 ] || break
    else
        log "run $i: all checks passed"
    fi
done

# ---- summary --------------------------------------------------------------------------------
{
    echo "$TEST summary: $SET"
    echo "variant=$VARIANT pause=${PAUSE}s dom0-daemons=$DOM0 trace=$TRACE screen=$E2E_SCREEN runs=$RUNS"
    echo "conditions: Xen 4.17 PVH guest under QEMU TCG (no KVM); all times are emulated, dom0 CLOCK_MONOTONIC"
    echo
    printf '%-28s %8s %8s %8s  %s\n' "interval (seconds)" median min max "values"
    cat "$SET"/run*/results/bench/e2e-results.txt 2>/dev/null | sed -n 's/^\(t\.[a-z_]*\)=.*/\1/p' |
            awk '!seen[$0]++' | while read -r key; do
        vals=$(sed -n "s/^$key=\([0-9.]*\)$/\1/p" "$SET"/run*/results/bench/e2e-results.txt | sort -g | tr '\n' ' ')
        [ -n "$vals" ] || continue
        # shellcheck disable=SC2086
        set -- $vals
        n=$#
        median=$(echo "$vals" | awk -v n="$n" '{ if (n % 2) print $((n + 1) / 2); else printf "%.3f", ($(n / 2) + $(n / 2 + 1)) / 2 }')
        printf '%-28s %8s %8s %8s  %s\n' "$key" "$median" "$1" "${!n}" "$vals"
    done
    echo
    echo "checks (ok/total per run):"
    for r in "$SET"/run*/results/bench/e2e-results.txt; do
        [ -e "$r" ] || continue
        echo "  $(basename "$(dirname "$(dirname "$(dirname "$r")")")"): $(grep -c -E '^(check|hostcheck)\..*=ok' "$r")/$(grep -c -E '^(check|hostcheck)\.' "$r") ok; $(grep -E '=FAIL|=MISMATCH|=NOT blank' "$r" | tr '\n' ';')"
    done
    echo
    echo "per run: pause, the guest's clock steps across it (250 ms sampling), mapping failures, statistics:"
    for r in "$SET"/run*/results/bench/e2e-results.txt; do
        [ -e "$r" ] || continue
        echo "  $(basename "$(dirname "$(dirname "$(dirname "$r")")")"): $(grep -E '^(t\.pause_length|clock\.[a-z_]*step[a-z_]*|[ce]\.attach-errors|stats\..*)=' "$r" | tr '\n' ' ')"
    done
} | tee "$SET/summary.txt"
exit $rc
