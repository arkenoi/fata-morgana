#!/bin/bash
# bench-glx.sh - what the browser spends on an X server that offers GLX.
#
# The image ships neither the X server's GLX module nor the client libraries
# the browser loads when a server has GLX (README.md, "The X server's GLX
# module is not shipped"), so the comparison cannot be made with the image.
# It is made in the package pool, which has everything: the same browser and
# seed (stage 50-tb of this variant over the pool), started on a server with
# GLX and on one without, in turns, page cache warm.
#
#   bench-glx.sh [RUNS]     default 5 runs per configuration
#
# Reported: time to the window and the first paint, CPU time to the first
# paint and in the 15 s of the run, and the sum of Pss at the end.
set -euo pipefail
# shellcheck source-path=SCRIPTDIR source=../lib/common.sh
. "$(dirname "$0")/../lib/common.sh"
need_root

RUNS=${1:-5}
V=$RB/$VARIANT
[ -d "$V/50-tb" ] || die "missing $V/50-tb (run steps/60-stage-tb.sh)"
B=$V/bench-glx
rm -rf "$B"
mkdir -p "$B"
for n in $(seq 1 "$RUNS"); do
    tbrun "glx-with-$n" "$B/with/$n" --lower "$V/50-tb" --lower "$POOL" --idle 15 --server-glx >/dev/null
    tbrun "glx-without-$n" "$B/without/$n" --lower "$V/50-tb" --lower "$POOL" --idle 15 >/dev/null
done
python3 "$ROOTFS_SRC/tools/summarize.py" --metrics \
    t_window_mapped,t_first_chrome_paint,cpu_at_first_chrome_paint,cpu_total_at_snapshot,pss_kb,pss_anon_kb,pss_file_kb \
    "server-with-GLX=$B/with" "server-without-GLX=$B/without" | tee "$B/summary.txt"
