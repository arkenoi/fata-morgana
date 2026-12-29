#!/bin/bash
# bench-seed.sh - what the profile seed is worth, and what the scrub costs.
#
# Starts the browser natively (this machine's kernel, host Xvfb, no
# virtualisation) in the pruned root with
#   empty      the profile as upstream ships it
#   full       the seed as the two seeding runs left it
#   scrubbed   the seed that goes into the image
# and, with QTB_BENCH_SCRUB_STEPS=1, with one scrub step left out at a time
# (shows which step costs what).  The configurations are interleaved, so that
# load from other work on the machine hits all of them alike.
#
#   bench-seed.sh [RUNS]            default 5 runs per configuration
#
# Output: a table (tools/summarize.py) on stdout; raw results under
# $QTB_BUILD/rootfs/<variant>/bench-seed/.
set -euo pipefail
# shellcheck source-path=SCRIPTDIR source=../lib/common.sh
. "$(dirname "$0")/../lib/common.sh"
need_root

RUNS=${1:-5}
V=$RB/$VARIANT
BASE=$V/10-base
B=$V/bench-seed
[ -d "$V/seed-scrubbed" ] || die "missing $V/seed-scrubbed (run steps/50-seed.sh)"

names=(empty full scrubbed)
trees=("$RB/tb-root" "$V/seed-full" "$V/seed-scrubbed")
if [ -n "${QTB_BENCH_SCRUB_STEPS:-}" ]; then
    X=$V/scrub-exp
    all=prefs,groups,extstorage,webextcache,addonstartup,extjson,places
    rm -rf "$X"
    mkdir -p "$X"
    for leave in places extjson extstorage webextcache addonstartup; do
        steps=$(tr ',' '\n' <<<"$all" | grep -vx "$leave" | paste -sd,)
        cp -a "$V/seed-full" "$X/no-$leave"
        python3 "$ROOTFS_SRC/tools/scrub.py" scrub "$X/no-$leave$TB_DATA" --steps "$steps"
        find "$X/no-$leave" -exec touch -h -d "@$QTB_EPOCH" {} +
        names+=("all-but-$leave")
        trees+=("$X/no-$leave")
    done
fi

rm -rf "$B"
mkdir -p "$B"
for n in $(seq 1 "$RUNS"); do
    for i in "${!names[@]}"; do
        tbrun "bench-${names[$i]}-$n" "$B/${names[$i]}/$n" \
            --lower "${trees[$i]}" --lower "$BASE" --idle 10 >/dev/null
    done
done

args=()
for name in "${names[@]}"; do
    args+=("$name=$B/$name")
done
python3 "$ROOTFS_SRC/tools/summarize.py" "${args[@]}" | tee "$B/summary.txt"
