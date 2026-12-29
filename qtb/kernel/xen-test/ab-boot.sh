#!/bin/bash
# ab-boot.sh -- boot time of two kernels on the Xen bench, as an interleaved A/B.
#
#   ab-boot.sh LABEL_A=KERNEL_A LABEL_B=KERNEL_B [PAIRS]
#
# Boots the two kernels alternately (A B A B ...), PAIRS times each (default
# 5), through "run-xen.sh ovl": uncompressed erofs root on /dev/xvda, no
# initramfs, the production command line. Two figures are read per boot:
#
#   init_guest   the guest's clock at the first instruction of init
#                (the "mono=" of the test init's QTB-INIT line)
#   init_dom0    dom0's clock from "xl unpause" to the arrival of that line
#
# and all values plus the medians are printed. What the test init does after
# that line (the overlay probe) is outside both intervals, and its verdict is
# ignored here.
#
# Everything is emulated (Xen inside QEMU without hardware virtualisation):
# the numbers are not boot times of anything real. Alternating the kernels
# within one session is what makes the comparison of the two medians usable;
# single boots differ by 15 % and more.
#
# Environment: as run-xen.sh, plus BENCH_LOCK (a lock file: each boot is then
# run under "flock" on it, so that other users of the bench can run between
# two boots; without it the caller holds the lock for the whole series).
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# The kernel is built next to the project's build directory; that is where
# the other components look for it.
: "${BUILD_DIR:=${QTB_BUILD:+$(dirname "$QTB_BUILD")/kernel}}"
[ -n "$BUILD_DIR" ] || { echo "$0: set QTB_BUILD (the project's build directory) or BUILD_DIR" >&2; exit 2; }
[ $# -ge 2 ] || { sed -n '2,5p' "$0" >&2; exit 2; }
LA="${1%%=*}"; KA="${1#*=}"
LB="${2%%=*}"; KB="${2#*=}"
PAIRS="${3:-5}"
for k in "$KA" "$KB"; do
    [ -r "$k" ] || { echo "ab-boot.sh: cannot read $k" >&2; exit 2; }
done
RUNS="$BUILD_DIR/xen-runs"; mkdir -p "$RUNS"

one() {    # one LABEL KERNEL N -> "init_guest init_dom0" ("NA NA" if the boot gave no QTB-INIT line)
    local name="ab-$1-$3" log ev g d u
    if [ -n "${BENCH_LOCK:-}" ]; then
        KERNEL="$2" RUN_NAME="$name" flock "$BENCH_LOCK" "$HERE/run-xen.sh" ovl > "$RUNS/$name.out" 2>&1 || true
    else
        KERNEL="$2" RUN_NAME="$name" "$HERE/run-xen.sh" ovl > "$RUNS/$name.out" 2>&1 || true
    fi
    log="$RUNS/$name/guest-console.log"; ev="$RUNS/$name/events.txt"
    g="$(sed -n 's/.*\] QTB-INIT .* mono=\([0-9.]*\).*/\1/p' "$log" 2>/dev/null | head -n1)"
    d="$(sed -n 's/^\[[^]]* dom0=\([0-9.]*\)\] QTB-INIT .*/\1/p' "$log" 2>/dev/null | head -n1)"
    u="$(awk '$1 == "guest-unpaused" { print $4 }' "$ev" 2>/dev/null | head -n1)"
    if [ -n "$g" ] && [ -n "$d" ] && [ -n "$u" ]; then
        awk -v g="$g" -v d="$d" -v u="$u" 'BEGIN { printf "%.3f %.3f\n", g, d - u }'
    else
        echo "NA NA"
    fi
}

median() { grep -v NA | sort -n | awk '{ v[NR] = $1 } END { if (!NR) print "NA"; else if (NR % 2) printf "%.3f\n", v[(NR + 1) / 2]; else printf "%.3f\n", (v[NR / 2] + v[NR / 2 + 1]) / 2 }'; }

RES="$RUNS/ab-$LA-vs-$LB.tsv"
printf 'kernel\trun\tinit_guest_s\tinit_dom0_s\tloadavg\n' > "$RES"
for i in $(seq 1 "$PAIRS"); do
    for pair in "$LA=$KA" "$LB=$KB"; do
        l="${pair%%=*}"; k="${pair#*=}"
        read -r g d < <(one "$l" "$k" "$i")
        printf '%s\t%s\t%s\t%s\t%s\n' "$l" "$i" "$g" "$d" "$(cut -d' ' -f1 /proc/loadavg)" | tee -a "$RES"
    done
done
for l in "$LA" "$LB"; do
    printf 'median %-10s init_guest=%s s  init_dom0=%s s  (n=%s)\n' "$l" \
        "$(awk -F'\t' -v l="$l" '$1 == l { print $3 }' "$RES" | median)" \
        "$(awk -F'\t' -v l="$l" '$1 == l { print $4 }' "$RES" | median)" \
        "$(awk -F'\t' -v l="$l" '$1 == l && $3 != "NA"' "$RES" | wc -l)"
done
echo "values: $RES"
