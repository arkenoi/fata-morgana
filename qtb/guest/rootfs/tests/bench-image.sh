#!/bin/bash
# bench-image.sh - start times from the real image, warm and cold.
#
# Runs the browser natively from the erofs image (loop device, read-only),
# with tmpfs overlays over Data and /home/user as in the guest, in four
# configurations, interleaved:
#
#   warm            the image file is in the page cache of this machine
#   warm+prefetch   same, with the image's prefetch list being read in the
#                   background from the moment the browser is started
#   cold            the image file's page cache is dropped before the start
#                   (posix_fadvise DONTNEED on that one file; nothing else on
#                   the machine is touched) and the mount is fresh
#   cold+prefetch   same, with the background read of the prefetch list
# and finally times the read of the prefetch list alone, cold and warm.
#
# "Cold" here means: every byte comes from this machine's disk through the
# loop device.  It says how much I/O a start needs and what reading ahead
# buys; the absolute times depend on the disk and are not those of a Qubes
# block device.
#
#   bench-image.sh [RUNS]     default 5 runs per configuration
set -euo pipefail
# shellcheck source-path=SCRIPTDIR source=../lib/common.sh
. "$(dirname "$0")/../lib/common.sh"
need_root
[ -f "$IMAGE" ] || die "missing $IMAGE (run mkimage.sh)"

RUNS=${1:-5}
B=$RB/$VARIANT/bench-image
rm -rf "$B"
mkdir -p "$B"
names=(warm warm+prefetch cold cold+prefetch)
for n in $(seq 1 "$RUNS"); do
    for name in "${names[@]}"; do
        opts=()
        case $name in cold*) opts+=(--evict "$IMAGE") ;; esac
        case $name in *prefetch) opts+=(--prefetch /etc/qtb/prefetch.list) ;; esac
        # a warm run needs the file cached whatever ran before it
        case $name in warm*) cat "$IMAGE" > /dev/null ;; esac
        tbrun "image-$name-$n" "$B/$name/$n" --image "$IMAGE" --idle 10 "${opts[@]}" >/dev/null
    done
done
args=()
for name in "${names[@]}"; do
    args+=("$name=$B/$name")
done
python3 "$ROOTFS_SRC/tools/summarize.py" "${args[@]}" | tee "$B/summary.txt"

# The warmer's own work on this machine: the listed files read from start to
# end from a fresh mount, first with the image file evicted, then again.
# shellcheck disable=SC2016  # expanded by the inner shell
unshare --mount --propagation private -- /bin/sh -eu -c '
    mount -t tmpfs tmpfs /mnt
    mkdir /mnt/img
    mount -t erofs -o ro,loop "$1" /mnt/img
    echo "warmer cold: $(python3 "$2" --evict "$1" /mnt/img /mnt/img/etc/qtb/prefetch.list)"
    echo "warmer warm: $(python3 "$2" /mnt/img /mnt/img/etc/qtb/prefetch.list)"
' sh "$IMAGE" "$ROOTFS_SRC/tools/readlist.py" | tee -a "$B/summary.txt"
