#!/bin/bash
# 70-prefetch.sh - measure which files a start reads and write prefetch.list.
#
# Needs the image (mkimage.sh must have run once).  The browser is started
# from the image itself, mounted read-only through a loop device, with the
# writable overlays on tmpfs as in the guest.  The image file's page cache is
# dropped first and the mount is fresh, so whatever is in the page cache when
# the browser sits idle was read by this start.  tools/mkprefetch.py turns
# that, with the order of first access from the system call trace, into
# $QTB_BUILD/rootfs/<variant>/prefetch.list; then stage 50-tb is rebuilt with
# it.  Run mkimage.sh again afterwards.  What was measured is in
# <variant>/prefetch-run/prefetch-detail.txt, not in the list: a repeated
# measurement that finds the same files leaves the list, and with it the
# image, as it was.
set -euo pipefail
# shellcheck source-path=SCRIPTDIR source=../lib/common.sh
. "$(dirname "$0")/../lib/common.sh"
need_root
need_tools python3 strace Xvfb

V=$RB/$VARIANT
IMG=$IMAGE
[ -f "$IMG" ] || die "missing $IMG (run mkimage.sh)"

P=$V/prefetch-run
rm -rf "$P"
log "traced cold start from $IMG"
tbrun "prefetch-$VARIANT" "$P" --image "$IMG" --evict "$IMG" --idle 15 \
    --strace "$P/strace.txt" --resident "$P/resident.txt"
python3 "$ROOTFS_SRC/tools/closure.py" parse "$P/strace.txt" --out "$P/access.json"
keep=()
if [ -f "$V/prefetch.list" ]; then
    keep=(--keep-order "$V/prefetch.list")
fi
python3 "$ROOTFS_SRC/tools/mkprefetch.py" "$P/access.json" "$P/resident.txt" "${keep[@]}" \
    > "$P/prefetch.list" 2> "$P/prefetch-detail.txt"
if cmp -s "$P/prefetch.list" "$V/prefetch.list"; then
    log "the list is unchanged"
else
    cp "$P/prefetch.list" "$V/prefetch.list"
    log "the list is new or has changed"
fi
head -1 "$P/prefetch-detail.txt" >&2

"$(dirname "$0")/60-stage-tb.sh"
