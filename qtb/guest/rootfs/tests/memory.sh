#!/bin/bash
# memory.sh - memory of the browser when it sits idle.
#
# Runs the browser natively from the image and adds up the proportional set
# size (Pss of /proc/PID/smaps_rollup) of every process in the browser's
# cgroup:
#
#   about:tor   15 s after exec, on the start page
#   probe       about 25 s after exec: the probe page of docs/tb-probe is
#               opened through the address bar at 12 s and left for 12 s
#               (it exercises WebGL, canvas, audio and media capability
#               queries, so this is "one busy page", not a typical one)
#
#   memory.sh [RUNS]          default 3 runs per state
set -euo pipefail
# shellcheck source-path=SCRIPTDIR source=../lib/common.sh
. "$(dirname "$0")/../lib/common.sh"
need_root
[ -f "$IMAGE" ] || die "missing $IMAGE (run mkimage.sh)"

RUNS=${1:-3}
B=$RB/$VARIANT/memory
rm -rf "$B"
mkdir -p "$B"
for n in $(seq 1 "$RUNS"); do
    tbrun "mem-abouttor-$n" "$B/about-tor/$n" --image "$IMAGE" --idle 15 >/dev/null
    tbrun "mem-probe-$n" "$B/probe/$n" --image "$IMAGE" "${MEMORY_RUN[@]}" >/dev/null
    python3 "$ROOTFS_SRC/tools/probecmp.py" show "$B/probe/$n/socks.jsonl" >/dev/null
done
python3 "$ROOTFS_SRC/tools/summarize.py" --metrics pss_kb,nprocs,cpu_total_at_snapshot \
    "about-tor=$B/about-tor" "probe-page=$B/probe" | tee "$B/summary.txt"
