#!/bin/bash
# bench-variants.sh - start times of the default and the lean image, side by
# side.
#
# The speed of the build machine drifts by 10 to 20 % within an hour, so runs
# of the two images made at different times cannot be compared.  Here they
# alternate: default warm, lean warm, default cold, lean cold, RUNS times
# (warm and cold as in bench-image.sh, without prefetch).
#
#   bench-variants.sh [RUNS]     default 5 runs per configuration
set -euo pipefail
# shellcheck source-path=SCRIPTDIR source=../lib/common.sh
. "$(dirname "$0")/../lib/common.sh"
need_root

RUNS=${1:-5}
DEFAULT_IMG=$OUT/qtb-root.img
LEAN_IMG=$OUT/qtb-root-lean.img
[ -f "$DEFAULT_IMG" ] || die "missing $DEFAULT_IMG (run mkimage.sh)"
[ -f "$LEAN_IMG" ] || die "missing $LEAN_IMG (run QTB_LEAN=1 mkimage.sh)"

B=$RB/bench-variants
rm -rf "$B"
mkdir -p "$B"
names=(default-warm lean-warm default-cold lean-cold)
for n in $(seq 1 "$RUNS"); do
    for name in "${names[@]}"; do
        img=$DEFAULT_IMG
        case $name in lean-*) img=$LEAN_IMG ;; esac
        opts=()
        case $name in
            *-cold) opts+=(--evict "$img") ;;
            *-warm) cat "$img" > /dev/null ;;
        esac
        tbrun "variants-$name-$n" "$B/$name/$n" --image "$img" --idle 10 "${opts[@]}" >/dev/null
    done
done
args=()
for name in "${names[@]}"; do
    args+=("$name=$B/$name")
done
python3 "$ROOTFS_SRC/tools/summarize.py" "${args[@]}" | tee "$B/summary.txt"
