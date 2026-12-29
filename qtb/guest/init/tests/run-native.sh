#!/bin/bash
# run-native.sh -- tests of guest/init that run on the build machine, in
# namespaces (root needed; no QEMU, no bench lock).
#
#   ./run-native.sh               everything below
#   ./run-native.sh programs      (a) qtb-session, qtb-ready, logger, RPC
#                                 services and the poweroff helper against Xvfb
#   ./run-native.sh pid1 [NAME..] qtb-init as PID 1 of a PID namespace with
#                                 stand-ins for every other program; scenarios
#                                 are listed in lib.sh (SCENARIOS_ALL)
#   ./run-native.sh timing [N]    time qtb-init needs from its first line to
#                                 the exec of the session, with stand-ins that
#                                 return at once (N runs, default 20)
#
# Results: $QTB_BUILD/init/test/out/native-*/ (console.log per run) and
# $QTB_BUILD/init/test/out/native-summary.txt. Exit status 1 if a check failed.
#
# What these runs cannot show: anything that depends on the guest kernel or on
# Xen (run-qemu.sh, run-xen.sh). The clock offset and the hardening sysctls
# are not applied here on purpose: the build machine has them too. The last
# check of a run is that its sysctls are what they were.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
: "${QTB_BUILD:=$HOME/.cache/qtb-build}"
OUT="$QTB_BUILD/init/test/out"
ROOT="$QTB_BUILD/init/test/root"
# shellcheck source-path=SCRIPTDIR source=lib.sh
. "$HERE/lib.sh"

[ "$(id -u)" = 0 ] || { echo "run-native.sh: must be run as root (namespaces, chroot)" >&2; exit 1; }
"$HERE/../build.sh" > /dev/null
"$HERE/mkroot.sh" > /dev/null
mkdir -p "$OUT"

# enter LOG TIMEOUT ARGS...: native-enter.sh as PID 1 of new namespaces, with an
# empty environment. Prints nothing; returns the exit status.
enter() {
    local log="$1" tmo="$2"; shift 2
    : > "$log"
    env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin timeout -k 5 "$tmo" \
        unshare -m -n -p -f --kill-child -- /bin/bash "$HERE/native-enter.sh" "$@"
}

# The build machine's own values of what qtb-init would set. (The last one
# exists only where that machine's kernel has the BPF JIT.)
host_sysctls() {
    sysctl fs.protected_symlinks fs.protected_hardlinks fs.protected_regular fs.protected_fifos \
        kernel.kptr_restrict kernel.dmesg_restrict
    sysctl net.core.bpf_jit_harden 2>&1 || true
}
SYSCTLS_BEFORE="$(host_sysctls)"

run_programs() {
    local dir="$OUT/native-programs" rc=0
    mkdir -p "$dir"
    enter "$dir/console.log" 300 "$ROOT" "$dir/console.log" run /usr/lib/qtb-test/inroot-tests.sh \
        > "$dir/result.txt" 2>&1 || rc=$?
    grep -E '^(FAIL|==|SUMMARY)' "$dir/result.txt" || true
    SC=programs
    is "in-root tests: exit status" "$rc" 0
    PASSED=$((PASSED + $(grep -c '^PASS' "$dir/result.txt")))
    FAILED=$((FAILED + $(grep -c '^FAIL' "$dir/result.txt" || true)))
}

run_pid1() {
    local name="$1" dir="$OUT/native-$1" rc=0 veth=""
    mkdir -p "$dir"
    scenario_files "$name" "$ROOT"
    case "$name" in tcp | tcpnocarrier) veth=veth ;; esac
    enter "$dir/console.log" 120 "$ROOT" "$dir/console.log" pid1 ${veth:+"$veth"} > "$dir/stdout.txt" 2>&1 || rc=$?
    LOG="$dir/console.log"
    scenario_check "$name" native
    # reboot(RB_POWER_OFF) in a PID namespace kills its PID 1 with SIGINT.
    is "ended by reboot(RB_POWER_OFF) (namespace init killed by SIGINT)" "$rc" 130
}

run_timing() {
    local n="${1:-20}" dir="$OUT/native-timing" troot="$QTB_BUILD/init/test/root-timing" i rc
    mkdir -p "$dir"
    rm -rf "${troot:?}"
    mkdir -p "$troot"/{proc,sys,dev,run,tmp,sbin,usr/bin,usr/lib/qubes,usr/lib/qtb,usr/lib/qtb-test,etc/qtb-test,home/user} \
        "$troot/opt/tor-browser/Browser/TorBrowser/Data"
    install -m 0755 "$ROOT/sbin/init" "$troot/sbin/init"
    # Every other program is the helper under the name of the program it
    # stands for: it does the minimum and costs one exec.
    for p in usr/lib/qubes/qrexec-agent usr/bin/qubesdb-daemon usr/bin/qubesdb-multiread \
             usr/bin/qubes-gui usr/lib/qtb/qtb-socks usr/lib/qtb/qtb-session usr/lib/qtb-test/tprobe; do
        install -m 0755 "$OUT/../tprobe" "$troot/$p"
    done
    scenario_files normal "$troot"
    : > "$dir/samples.txt"
    for i in $(seq 1 "$n"); do
        rc=0
        enter "$dir/console.log" 30 "$troot" "$dir/console.log" pid1 > /dev/null 2>&1 || rc=$?
        [ "$rc" = 130 ] || { echo "timing run $i: unexpected exit status $rc" >&2; cat "$dir/console.log" >&2; return 1; }
        awk '/ init start$/ { a = $2 } /^T session-exec/ { sub("monotonic=", "", $3); b = $3 }
             END { printf "%.0f\n", (b - a) * 1000000 }' "$dir/console.log" >> "$dir/samples.txt"
    done
    sort -n "$dir/samples.txt" | awk -v n="$n" '{ v[NR] = $1 } END {
        printf "TIMING native: qtb-init, first log line to exec of the session, stand-ins returning at once: n=%d min=%d median=%d max=%d microseconds\n",
               NR, v[1], v[int((NR + 1) / 2)], v[NR] }' | tee "$dir/result.txt"
    echo "TIMING load average: $(cut -d' ' -f1-3 /proc/loadavg), $(nproc) CPUs" | tee -a "$dir/result.txt"
}

mode="${1:-all}"; [ $# -gt 0 ] && shift
{
    case "$mode" in
        programs) run_programs ;;
        pid1)
            [ $# -gt 0 ] || set -- "${SCENARIOS_ALL[@]}"
            for s in "$@"; do run_pid1 "$s"; done ;;
        timing) run_timing "${1:-20}" ;;
        all)
            run_programs
            for s in "${SCENARIOS_ALL[@]}"; do run_pid1 "$s"; done
            run_timing 20 ;;
        *) sed -n '2,20p' "$0"; exit 2 ;;
    esac
    SC=native
    is "the build machine's own sysctls are as before" "$(host_sysctls)" "$SYSCTLS_BEFORE"
    summary
} 2>&1 | tee "$OUT/native-summary.txt" | grep -Ev '^PASS'
exit "${PIPESTATUS[0]}"
