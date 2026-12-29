#!/bin/bash
# Boot-cost matrix for the choices documented in README.md, on the QEMU test
# variant (out-qemu/), one QEMU at a time, deterministic instruction-counting
# mode (-icount shift=0: 1 guest instruction = 1 ns of guest time).
#
# What the numbers mean: "adjusted" = guest time until the kernel execs init,
# minus two windows that exist only on QEMU's PC platform (LAPIC timer
# calibration, IO-APIC timer check; see analyze-boot.py). It is an instruction
# count, not a wall-clock prediction: real CPUs run several instructions per
# ns, and time spent waiting is not counted the same way. Use it to compare
# rows, not to predict milliseconds on hardware.
#
#   ./experiments.sh [output.tsv]
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# The kernel is built next to the project's build directory; that is where
# the other components look for it.
: "${BUILD_DIR:=${QTB_BUILD:+$(dirname "$QTB_BUILD")/kernel}}"
[ -n "$BUILD_DIR" ] || { echo "$0: set QTB_BUILD (the project's build directory) or BUILD_DIR" >&2; exit 2; }
OUT="${1:-$BUILD_DIR/logs/experiments.tsv}"
LOGS="$BUILD_DIR/logs/exp"; mkdir -p "$LOGS"

# name | run-qemu.sh options | extra kernel command line
MATRIX='
baseline||
baseline-repeat||
init_on_free=1||init_on_free=1
init_on_alloc=0||init_on_alloc=0
mitigations=off||mitigations=off
hardened_usercopy=off||hardened_usercopy=off
page_alloc.shuffle=0||page_alloc.shuffle=0
pnpacpi=off||pnpacpi=off
mem-512M|-m 512M|
mem-2G|-m 2G|
mem-4G|-m 4G|
mem-4G-init_on_free=1|-m 4G|init_on_free=1
smp-1|-c 1|
smp-4|-c 4|
bzImage-lz4-kaslr|-k '"$BUILD_DIR"'/out-qemu/bzImage|
bzImage-lz4-nokaslr|-k '"$BUILD_DIR"'/out-qemu/bzImage|nokaslr
'
# One QEMU at a time on a shared machine: with BENCH_LOCK each boot is run
# under "flock" on that file, so that others get a turn between two boots.
LOCK=()
[ -z "${BENCH_LOCK:-}" ] || LOCK=(flock "$BENCH_LOCK")

# field KEY LINE: the value of the word KEY=value in LINE
field() { local v="${2#*"$1"=}"; printf '%s\n' "${v%% *}"; }

printf 'name\trun_init_raw_ms\tqemu_only_ms\trun_init_adjusted_ms\tQTB-INIT_uptime_s\thost_wall_s\n' > "$OUT"
while IFS='|' read -r name opts extra; do
    [ -n "$name" ] || continue
    log="$LOGS/$name.log"
    # shellcheck disable=SC2086
    run=$("${LOCK[@]}" "$HERE/run-qemu.sh" -I -q -t 300 -o "$log" $opts -- qtb.dmesg $extra 2>&1 | tail -1)
    line=$("$HERE/analyze-boot.py" "$log" --oneline 2>/dev/null || echo "run_init_raw_ms=NA qemu_only_ms=NA run_init_adjusted_ms=NA")
    up=$(grep -a -o 'QTB-INIT uptime=[0-9.]*' "$log" | head -1 | cut -d= -f2)
    wall=$(echo "$run" | grep -o 'host_wall=[0-9.]*' | cut -d= -f2)
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$name" \
        "$(field run_init_raw_ms "$line")" "$(field qemu_only_ms "$line")" \
        "$(field run_init_adjusted_ms "$line")" \
        "${up:-NA}" "${wall:-NA}" >> "$OUT"
done <<< "$MATRIX"
column -t -s$'\t' "$OUT"
