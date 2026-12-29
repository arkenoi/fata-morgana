#!/bin/bash
# memory-limit.sh - what a session with several tabs needs, and where it fails.
#
# One run: a cold start from the image (the image file is evicted first, so
# every file page the browser uses is read by it and charged to it), 12 s on
# about:tor, then QTB_MEM_TABS tabs (default 6), opened QTB_MEM_TAB_SECONDS
# apart (default 8), each loading the probe page of docs/tb-probe from
# another site, so that each gets a content process of its own.  A memory
# sample is taken before the first tab and after every tab.
#
# Configurations:
#   free   no limit: what the session uses when it may use anything
#   <M>    for every M of QTB_MEM_GUEST_MIB (default "2000 1000 800 700 600
#          500"): a guest with M MiB.  The tmpfs mounts get the sizes
#          qtb-init gives them in such a guest, and the browser's processes,
#          the tmpfs pages they write and the page cache they fill are held
#          to M minus QTB_MEM_OVERHEAD_MIB (default 100: what kernel, X
#          server and Qubes agents take in a guest; README.md, "Memory
#          sizing") by a memory cgroup.  Without swap, as in the guest: at
#          the limit the kernel first drops file pages, which then have to
#          be read from the image again, and in the end kills a process.
#
# Output: the per-step table of the unlimited runs and one line per
# configuration (tools/memreport.py).  A configuration is "ok" if in every
# run all tabs loaded and reported and no process was killed.
#
#   memory-limit.sh [RUNS]     default 3 runs per configuration
#
# Needs the version 1 "memory" cgroup controller (tools/tbrun.py).  Native
# run on this machine's kernel: it shows how the browser behaves at a given
# amount of memory, not how much a guest kernel leaves it.
set -euo pipefail
# shellcheck source-path=SCRIPTDIR source=../lib/common.sh
. "$(dirname "$0")/../lib/common.sh"
need_root
need_tools python3 xdotool
[ -f "$IMAGE" ] || die "missing $IMAGE (run mkimage.sh)"

RUNS=${1:-3}
TABS=${QTB_MEM_TABS:-6}
WAIT=${QTB_MEM_TAB_SECONDS:-8}
OVERHEAD=${QTB_MEM_OVERHEAD_MIB:-100}
read -r -a SIZES <<<"${QTB_MEM_GUEST_MIB:-2000 1000 800 700 600 500}"
B=$RB/$VARIANT/memory-limit
rm -rf "$B"
mkdir -p "$B"

mapfile -t urls < <(python3 "$ROOTFS_SRC/tools/probe-urls.py" "$TABS")
scenario=(--image "$IMAGE" --evict "$IMAGE" --socks canned --page "$MEMORY_PAGE" --idle 12
          --after "$ROOTFS_SRC/tools/open-tabs.sh $WAIT ${urls[*]}")

for n in $(seq 1 "$RUNS"); do
    # A browser that cannot even start at some size is a result, not an error.
    tbrun "memlimit-free-$n" "$B/free/$n" "${scenario[@]}" --memcg >/dev/null || true
    for size in "${SIZES[@]}"; do
        tbrun "memlimit-$size-$n" "$B/$size/$n" "${scenario[@]}" --guest-ram-mib "$size" \
            --mem-limit-mib $((size - OVERHEAD)) --no-window-ok >/dev/null || true
    done
done

{
    echo "== unlimited: memory after each step ($VARIANT, $TABS tabs)"
    python3 "$ROOTFS_SRC/tools/memreport.py" steps "$B/free"
    echo "== guests of M MiB: browser limited to M - $OVERHEAD MiB ($VARIANT, $TABS tabs, $WAIT s per tab)"
    args=("free=$B/free")
    for size in "${SIZES[@]}"; do
        args+=("$size=$B/$size")
    done
    python3 "$ROOTFS_SRC/tools/memreport.py" limits --tabs "$TABS" "${args[@]}"
} | tee "$B/summary.txt"
