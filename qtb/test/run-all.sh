#!/bin/bash
# run-all.sh -- every component's quick checks, one after the other, one line
# of output per suite.
#
#   sudo test/run-all.sh                  all native suites, no QEMU
#   sudo test/run-all.sh SUITE...         only these
#   sudo test/run-all.sh --bench          the native suites, then the ones that
#                                         boot something in QEMU
#        test/run-all.sh --list           the suites and what they are
#
# The native suites test the finished build (run ../build.sh first) on the
# build machine: no Xen, no guest kernel. Together they take about 40 minutes.
# "native", "image", "contract" and "bundle" look at the default image and, if
# there is one, the lean one; closure, seed, audio, session and parity test the
# variant that QTB_LEAN selects:
#
#   sudo QTB_LEAN=1 test/run-all.sh closure seed audio session parity
#
# The bench suites boot the guest kernel in QEMU, most of them under Xen,
# without hardware virtualisation; they take the bench lock ($QTB_BENCH_LOCK,
# default bench.lock next to $QTB_BUILD), or are run under it here, so they
# wait for other users of the bench. Their preparations are described in
# test/xen-harness/README.md, test/e2e/README.md and kernel/README.md.
#
# The tests need more than the build does; the READMEs of the components say
# what. Above all: the test kernel ("kernel/build.sh qemu"; suites kernel,
# bench-kernel and bench-init), more clones in $QTB_REFS (dom0, torvm), a tor
# program (torvm), PulseAudio and an Xvfb with GLX (parity), busybox-static
# (e2e-runner).
#
# Longer tests exist and are not run here: browser update requests, memory and
# start-time measurements (guest/rootfs/README.md), the timed series of
# test/native (test/native/run.sh), full fuzzing (guest/socks/README.md,
# torvm/README.md), two builds of the kernel (kernel/repro-check.sh), the other
# configurations of the end-to-end test (test/e2e/qtb-e2e.sh --suite).
#
# Every line says whether the suite passed, how many checks it counted, how
# many tests it skipped, and its time. The complete output is in
# $QTB_BUILD/logs/test/SUITE.log (SUITE-lean.log with QTB_LEAN=1). Exit status 0
# only if all suites passed; a suite that cannot run has failed.
#
# Environment: QTB_BUILD, QTB_DL, QTB_REFS, QTB_CGROUP2, QTB_LEAN as for
# build.sh.
set -euo pipefail

SRC=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
QTB_BUILD=${QTB_BUILD:-$HOME/.cache/qtb-build}
QTB_DL=${QTB_DL:-$QTB_BUILD/dl}
QTB_REFS=${QTB_REFS:-$QTB_BUILD/refs}
QTB_BENCH_LOCK=${QTB_BENCH_LOCK:-$(dirname "$QTB_BUILD")/bench.lock}
# As in build.sh.
if [ -z "${QTB_CGROUP2:-}" ]; then
    QTB_CGROUP2=/sys/fs/cgroup/unified
    [ -e "$QTB_CGROUP2/cgroup.controllers" ] || QTB_CGROUP2=/sys/fs/cgroup
fi
export QTB_BUILD QTB_DL QTB_REFS QTB_BENCH_LOCK QTB_CGROUP2
LOGS=$QTB_BUILD/logs/test
case ${QTB_LEAN:-0} in
0) SUFFIX= ;;
*) SUFFIX=-lean ;;
esac

# name|what it is. The suites of the finished image come last: the suites of
# the guest components build their programs again, and an image must still
# match its stages after that.
NATIVE=(
    "lint|the source tree: shellcheck, Python, no machine paths, no binaries"
    "build-script|build.sh: order, selection, failures (with stand-ins)"
    "fetch|fetch.sh: verifies, continues, refuses (local server, small stand-ins)"
    "stage-swap|all builds replace their stage as a whole, under the lock"
    "e2e-runner|the bench's end-to-end test reports bad runs, and ends when the guest panics (stand-ins)"
    "kernel|kernel files and configuration are complete and consistent"
    "sources|only the pinned Qubes sources, signed by their developers, are built"
    "agents|X server side: Xorg, keymap, monitor layout, sockets"
    "init|qtb-init, qtb-session and services in namespaces, with stand-ins"
    "socks|qtb-socks: three modes, two sanitizers, short fuzzing"
    "torvm|qtb-muxd, installer, real tor with the snippet"
    "dom0|launcher, installer, policy, bench tool, against mocks"
    "mkimage|image assembly: lock, input hashes, compression"
    "closure|the pruned root has all that a browser start looks for"
    "seed|two starts from the seed share no identifier"
    "audio|a page finds sound that works, and only then is there a sound server"
    "native|each image started natively, to ready and to its end; the programs of test/native"
    "session|pointers and sound in the whole guest, natively"
    "parity|a page sees the same values as in a stock Tor Browser"
    "image|the images as file systems, and made of the current stages"
    "contract|what the components expect of each other is in the images"
    "bundle|the bundles for dom0 are whole and made of the current build"
)
BENCH=(
    "bench-kernel|probes of the test kernel in plain QEMU"
    "bench-kernel-xen|overlay probe of the production kernel under Xen"
    "bench-init|qtb-init as PID 1 of a machine, plain QEMU"
    "bench-init-xen|qtb-init with the real qrexec and qubesdb, under Xen"
    "bench-agents|agents and X server under Xen"
    "bench-agents-guid|the GUI agent and a flood of X events, with the real qubes-guid, under Xen"
    "bench-gui|a window mapped before the GUI daemon exists, under Xen"
    "bench-e2e|the real image: pool member, pause, hand-out, a page through qrexec"
)

# ---- the suites -----------------------------------------------------------------------------
# Each is one command or a chain of && : "set -e" is not in force in here,
# because the caller looks at the status.
run_suite() {
    local rootfs=$SRC/guest/rootfs/tests lean=$QTB_BUILD/out/qtb-root-lean.img
    case $1 in
    lint) "$SRC/test/lint.sh" ;;
    build-script) "$SRC/test/build-check.sh" ;;
    fetch) "$SRC/test/fetch-check.sh" ;;
    stage-swap) "$SRC/test/stage-swap-check.sh" ;;
    e2e-runner) "$SRC/test/e2e/tests/runner-check.sh" ;;
    kernel) "$SRC/kernel/check-out.sh" ;;
    # Without the one check that fetches a tag from the network.
    sources) "$SRC/guest/agents/tests/sources-test.sh" --offline ;;
    agents) "$SRC/guest/agents/tests/native-test.sh" ;;
    init) "$SRC/guest/init/tests/run-native.sh" all ;;
    socks) "$SRC/guest/socks/tests/run-tests.sh" quick ;;
    # The test of the real tor uses qtb-socks and its test programs.
    torvm) "$SRC/guest/socks/build.sh" all > /dev/null && "$SRC/torvm/tests/run-tests.sh" quick --tor ;;
    dom0) "$SRC/dom0/tests/run-tests.sh" ;;
    mkimage) "$rootfs/mkimage-check.sh" ;;
    closure) "$rootfs/closure-check.sh" ;;
    seed) "$rootfs/seed-check.sh" ;;
    audio) "$rootfs/audio-check.sh" ;;
    native) "$SRC/test/native/tests.sh" ;;
    session) "$rootfs/session-check.sh" ;;
    parity) "$rootfs/probe-parity.sh" ;;
    image)
        QTB_LEAN='' QTB_CHECK_FRESH=1 "$rootfs/image-check.sh" &&
            { [ ! -f "$lean" ] || QTB_LEAN=1 QTB_CHECK_FRESH=1 "$rootfs/image-check.sh"; }
        ;;
    contract) "$SRC/test/image-contract.sh" ;;
    bundle) "$SRC/test/bundle-check.sh" ;;
    # This one reports failed probes in its output only. Both groups must have
    # come to their end without a failure.
    bench-kernel)
        flock "$QTB_BENCH_LOCK" "$SRC/kernel/run-qemu.sh" -q -- qtb.probe qtb.ovl > "$LOGS/bench-kernel.out" &&
            cat "$LOGS/bench-kernel.out" &&
            grep -qE '^QTB-PROBE-SUMMARY ok=[1-9][0-9]* fail=0' "$LOGS/bench-kernel.out" &&
            grep -qE '^QTB-OVL-SUMMARY ok=[1-9][0-9]* fail=0' "$LOGS/bench-kernel.out"
        ;;
    bench-kernel-xen) flock "$QTB_BENCH_LOCK" "$SRC/kernel/xen-test/run-xen.sh" ovl ;;
    bench-init) "$SRC/guest/init/tests/run-qemu.sh" ;;
    bench-init-xen) "$SRC/guest/init/tests/run-xen.sh" ;;
    bench-agents) "$SRC/guest/agents/tests/bench-test.sh" ;;
    bench-agents-guid) "$SRC/guest/agents/tests/guid-test.sh" ;;
    bench-gui) BENCH_LOCK=$QTB_BENCH_LOCK "$SRC/test/e2e/gui-smoke.sh" ;;
    bench-e2e) BENCH_LOCK=$QTB_BENCH_LOCK "$SRC/test/e2e/qtb-e2e.sh" --label run-all ;;
    esac
}

# counted LOG: the number of checks, from the forms the suites report it in.
# The first form a log has any line of is taken, so that nothing is counted
# twice; "groups" are test programs that each make many checks.
counted() {
    awk '
        match($0, /^SUMMARY passed=[0-9]+/) { sum += substr($0, 16, RLENGTH - 15) }
        /^Ran [0-9]+ tests? in / { unit += $2 }
        match($0, /[0-9]+ passed, [0-9]+ failed/) { split(substr($0, RSTART, RLENGTH), part, " "); tally += part[1] }
        match($0, /^QTB-(PROBE|OVL)-SUMMARY ok=[0-9]+/) { sub(/.*ok=/, "", $2); tally += $2 }
        match($0, /^  run[0-9]+: [0-9]+\/[0-9]+ ok;/) { split($2, part, "/"); tally += part[1] }
        /^=== [^ ]+: passed$/ { groups++ }
        /^ok:? / { lines++ }
        /^PASS: / { programs++ }
        END {
            if (sum) print sum " checks"
            else if (unit) print unit " tests"
            else if (tally) print tally " checks"
            else if (groups) print groups " groups"
            else if (lines) print lines " checks"
            else if (programs) print programs (programs == 1 ? " program" : " programs")
            else print "-"
        }' "$1"
}
skipped() {
    awk '
        match($0, /[0-9]+ skipped$/) { split(substr($0, RSTART, RLENGTH), part, " "); n += part[1] }
        /^skipped: / { n++ }
        match($0, /skipped=[0-9]+/) { n += substr($0, RSTART + 8, RLENGTH - 8) }
        END { if (n) printf ", %d skipped", n }' "$1"
}

# ---- which ones -----------------------------------------------------------------------------
die() { printf 'run-all.sh: %s\n' "$*" >&2; exit 2; }
names() { printf '%s\n' "${@%%|*}"; }
bench=
suites=()
for arg in "$@"; do
    case $arg in
    -h | --help) sed -n '2,/^set -euo/{/^set -euo/d;s/^# \{0,1\}//;p}' "${BASH_SOURCE[0]}"; exit 0 ;;
    --list)
        for entry in "${NATIVE[@]}" "${BENCH[@]}"; do printf '%-17s %s\n' "${entry%%|*}" "${entry#*|}"; done
        exit 0
        ;;
    --bench) bench=1 ;;
    -*) die "unknown option $arg (see --help)" ;;
    *)
        names "${NATIVE[@]}" "${BENCH[@]}" | grep -qxF -- "$arg" || die "unknown suite $arg (see --list)"
        suites+=("$arg")
        ;;
    esac
done
if [ ${#suites[@]} = 0 ]; then
    mapfile -t suites < <(names "${NATIVE[@]}")
    if [ -n "$bench" ]; then
        mapfile -t -O "${#suites[@]}" suites < <(names "${BENCH[@]}")
    fi
elif [ -n "$bench" ]; then
    die "--bench and single suites exclude each other"
fi
[ "$(id -u)" = 0 ] || die "must be run as root (namespaces, chroots, loop devices)"

mkdir -p "$LOGS"
failed=()
for suite in "${suites[@]}"; do
    begin=$SECONDS
    log=$LOGS/$suite$SUFFIX.log
    if run_suite "$suite" > "$log" 2>&1 < /dev/null; then
        verdict=ok
    else
        verdict=FAIL
        failed+=("$suite")
    fi
    printf '%-4s %-17s %5d s  %s%s\n' "$verdict" "$suite" $((SECONDS - begin)) "$(counted "$log")" "$(skipped "$log")"
    if [ "$verdict" = FAIL ]; then
        # The first failures, or the last words of a suite that names none.
        { grep -E '^(FAIL|ERROR)|: FAILED|FATAL' "$log" || tail -n 2 "$log"; } | head -n 5 | sed 's/^/       /' || true
        echo "       log: $log"
    fi
done
if [ ${#failed[@]} -gt 0 ]; then
    echo "${#failed[@]} of ${#suites[@]} suites FAILED: ${failed[*]}"
    exit 1
fi
echo "all ${#suites[@]} suites passed"
