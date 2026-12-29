#!/bin/bash
# bench-compress.sh - what compressing the image costs and what it buys.
#
# The uncompressed image of this variant ($QTB_BUILD/out/qtb-root*.img) is
# mounted and its tree written again with mkfs.erofs, once per algorithm of
# QTB_COMPRESS_ALGOS (default "lz4hc zstd") and once uncompressed, with the
# options mkimage.sh uses.  The uncompressed copy must be the image itself,
# bit for bit: then the compressed copies differ from it in nothing but the
# compression.  The image in out/ is not touched.
#
# Then the browser is started natively from each image, the images taking
# turns within every round (the speed of the build machine drifts):
#
#   warm       the image file is in the page cache: no disk, only the cost
#              of decompressing
#   cold       image file evicted, fresh mount: every byte comes from this
#              machine's disk
#   cold@R     the same with reads from the image's loop device throttled to
#              R MB/s, for each R of QTB_COMPRESS_MBPS (default "500 150"):
#              a slower disk, as far as its transfer rate goes
#
# No prefetch in any of them.  Reported per configuration: time to the
# window and to the first paint, CPU time of the browser's processes up to
# the first paint and in the 10 s of the run, and the bytes read from the
# image file.  Decompression that the kernel does in its own worker threads
# is not in the browser's CPU time; the time to the window shows it.
#
# Finally, per image: the read of the prefetch list alone, cold and warm
# (the warm one is the decompression speed of one core), and the read speed
# of this machine's disk for the image file.
#
#   bench-compress.sh [RUNS]     default 5 runs per configuration
#
# QTB_KEEP_IMAGES=1 keeps the compressed copies in
# $QTB_BUILD/rootfs/<variant>/bench-compress/img/ (about 0.8 GB).
set -euo pipefail
# shellcheck source-path=SCRIPTDIR source=../lib/common.sh
. "$(dirname "$0")/../lib/common.sh"
need_root
need_tools python3 sha256sum
[ -f "$IMAGE" ] || die "missing $IMAGE (run mkimage.sh)"
grep -qx 'compression none' "$IMAGE.manifest" || die "$IMAGE is not an uncompressed image"

RUNS=${1:-5}
read -r -a ALGOS <<<"${QTB_COMPRESS_ALGOS:-lz4hc zstd}"
read -r -a RATES <<<"${QTB_COMPRESS_MBPS:-500 150}"
B=$RB/$VARIANT/bench-compress
rm -rf "$B"
mkdir -p "$B/img"

# ---- the images ---------------------------------------------------------------------
# One private mount namespace for all mkfs runs: the image stays mounted and
# in_pool binds the mount point into the pool.
export -f in_pool mkfs_erofs erofs_compression die
export POOL QTB_EPOCH QTB_IMAGE_UUID
# shellcheck disable=SC2016  # expanded by the inner shell
unshare --mount --propagation private -- /bin/bash -euo pipefail -c '
    img=$1 dir=$2
    shift 2
    mount -t tmpfs tmpfs /mnt
    mkdir /mnt/img
    mount -t erofs -o ro,loop "$img" /mnt/img
    for algo in "$@"; do
        mkfs_erofs /mnt/img "$dir/$algo.img" "$algo" "$dir/$algo.mkfs.log"
    done
' sh "$IMAGE" "$B/img" none "${ALGOS[@]}"
[ "$(sha256sum "$B/img/none.img" | cut -d' ' -f1)" = "$(sed -n 's/^sha256 //p' "$IMAGE.manifest")" ] ||
    die "the uncompressed copy differs from $IMAGE: the copies are not comparable with it"
rm "$B/img/none.img"
ln -s "$IMAGE" "$B/img/none.img"
{
    echo "image sizes, bytes ($VARIANT):"
    for algo in none "${ALGOS[@]}"; do
        printf '  %-8s %s\n' "$algo" "$(stat -L -c %s "$B/img/$algo.img")"
    done
} | tee "$B/summary.txt"

# ---- the starts -----------------------------------------------------------------------
states=(warm cold)
for rate in "${RATES[@]}"; do
    states+=("cold@$rate")
done
for n in $(seq 1 "$RUNS"); do
    for state in "${states[@]}"; do
        for algo in none "${ALGOS[@]}"; do
            img=$(readlink -f "$B/img/$algo.img")
            opts=()
            case $state in
                warm) cat "$img" > /dev/null ;;
                cold) opts+=(--evict "$img") ;;
                cold@*) opts+=(--evict "$img" --read-mbps "${state#cold@}") ;;
            esac
            tbrun "compress-$algo-$state-$n" "$B/$state/$algo/$n" --image "$img" --idle 10 "${opts[@]}" >/dev/null
        done
    done
done
for state in "${states[@]}"; do
    args=()
    for algo in none "${ALGOS[@]}"; do
        args+=("$algo=$B/$state/$algo")
    done
    echo "== $state"
    python3 "$ROOTFS_SRC/tools/summarize.py" --metrics \
        t_window_mapped,t_first_chrome_paint,cpu_at_first_chrome_paint,cpu_total_at_snapshot,read_from_disk_bytes,other_load_cores \
        "${args[@]}"
done | tee -a "$B/summary.txt"

# ---- the warmer's read and the disk ------------------------------------------------
for algo in none "${ALGOS[@]}"; do
    img=$(readlink -f "$B/img/$algo.img")
    for n in 1 2 3; do
        # shellcheck disable=SC2016  # expanded by the inner shell
        unshare --mount --propagation private -- /bin/sh -eu -c '
            mount -t tmpfs tmpfs /mnt
            mkdir /mnt/img
            mount -t erofs -o ro,loop "$1" /mnt/img
            echo "prefetch list, $3, image evicted:  $(python3 "$2" --evict "$1" /mnt/img /mnt/img/etc/qtb/prefetch.list)"
            umount /mnt/img
            mount -t erofs -o ro,loop "$1" /mnt/img
            echo "prefetch list, $3, image in cache: $(python3 "$2" /mnt/img /mnt/img/etc/qtb/prefetch.list)"
        ' sh "$img" "$ROOTFS_SRC/tools/readlist.py" "$algo"
    done
done | tee -a "$B/summary.txt"
python3 - "$IMAGE" <<'PY' | tee -a "$B/summary.txt"
import os
import sys
import time

path = sys.argv[1]
for n in range(3):
    fd = os.open(path, os.O_RDONLY)
    os.posix_fadvise(fd, 0, 0, os.POSIX_FADV_DONTNEED)
    start = time.monotonic()
    total = 0
    while True:
        data = os.read(fd, 1 << 20)
        if not data:
            break
        total += len(data)
    took = time.monotonic() - start
    os.close(fd)
    print("disk: %d MiB of the image file read in %.2f s after eviction: %.0f MiB/s"
          % (total >> 20, took, total / 1048576 / took))
PY

if [ -z "${QTB_KEEP_IMAGES:-}" ]; then
    rm -rf "$B/img"
fi
