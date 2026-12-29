#!/bin/bash
# mkimage.sh - merge the stage directories into the root file system image.
#
#   mkimage.sh                 $QTB_BUILD/out/qtb-root.img       (default)
#   QTB_LEAN=1 mkimage.sh      $QTB_BUILD/out/qtb-root-lean.img  (no Mesa
#                              llvmpipe, no system FFmpeg; stages 10-base and
#                              50-tb come from $QTB_BUILD/rootfs/lean/)
#
# Environment:
#   QTB_EROFS_COMPRESS   "none" or empty (default): uncompressed.  Otherwise
#                        the argument of mkfs.erofs -z, e.g. "lz4hc", "zstd"
#                        or "zstd,15".  The guest kernel reads LZ4 and
#                        Zstandard (kernel/storage-fs.config).  README.md,
#                        "Compression", has the measurements behind the
#                        default.
#   QTB_IMAGE_SIZES=1    additionally build the image with lz4hc and zstd and
#                        report the three sizes (the extra images are deleted).
#   QTB_STAGE_LOCK_TIMEOUT   seconds to wait for the stage lock (default 300)
#
# What it does, in this order:
#   1. takes $QTB_BUILD/stage.lock shared, hashes every stage, merges
#      $QTB_BUILD/stage/NN-*/ in name order and applies the .perms files
#      (tools/imgtree.py), hashes every stage again and fails if a hash has
#      changed: an image is only ever made of stages that stood still while
#      they were read.  Stages 20, 30 and 40 belong to other components and
#      may be missing, which is reported loudly because such an image does
#      not boot;
#   2. checks that every DT_NEEDED entry of every ELF file resolves inside the
#      tree, copies missing libraries from the package pool and lists them,
#      fails on anything the pool does not have (tools/elfdeps.py);
#   3. regenerates /etc/ld.so.cache for the merged tree;
#   4. fails on setuid/setgid entries, device nodes, FIFOs and sockets, and on
#      an onion-aliases.json that the browser in the tree would not have
#      written (tools/onion_aliases.py check); warns if there is none;
#   5. writes the image with mkfs.erofs: one fixed timestamp for every inode,
#      fixed UUID.  The same stages give the same image, bit for bit,
#      wherever they lie (README.md, "Same stages, same image");
#   6. writes <image>.manifest (SHA-256 of the image, options, content hash of
#      every stage, libraries added in step 2) and <image>.files (type, mode,
#      owner, size and SHA-256 of every entry).
# Image, .files and .manifest are written under temporary names and renamed
# at the very end, so a reader never finds a half-written image and a failed
# run leaves the previous image in place.  Two runs for the same variant do
# not overlap: the second waits for the first.
#
# mkfs.erofs and ldconfig are the ones of the package pool (Debian trixie):
# their versions are pinned by the pool manifest and do not depend on the
# build machine.
set -euo pipefail
# shellcheck source-path=SCRIPTDIR source=lib/common.sh
. "$(dirname "$0")/lib/common.sh"
need_root
need_tools python3 sha256sum

[ -x "$POOL/usr/bin/mkfs.erofs" ] || die "no mkfs.erofs in the pool $POOL (run steps/10-pool.sh)"

COMPRESS=$(erofs_compression "${QTB_EROFS_COMPRESS:-}")

V=$RB/$VARIANT
TREE=$V/image-tree
IMG=$IMAGE
mkdir -p "$OUT" "$V"
# One run per variant at a time: the merged tree and the temporary output
# names below belong to this run.
exec 8>> "$V/mkimage.lock"
flock --exclusive --timeout "$QTB_STAGE_LOCK_TIMEOUT" 8 ||
    die "another mkimage.sh is still building the $VARIANT image (lock: $V/mkimage.lock)"
# The outputs get their names at the very end; whatever stops the run before
# that must not leave the temporary ones behind.
trap 'rm -f "$IMG.new" "$IMG.files.new" "$IMG.manifest.new"' EXIT

# ---- 1. stages ------------------------------------------------------------------
find_stages() {   # sets "stages" (directories, in merge order) and "missing"
    local name dir
    stages=()
    missing=()
    for name in 10-base 20-agents 30-init 40-socks 50-tb; do
        dir=$(stage_dir "$name")
        if [ -d "$dir" ]; then
            stages+=("$dir")
        else
            missing+=("$name")
        fi
    done
    # Anything else a component may have put there is merged too, in name order.
    for dir in "$STAGE"/[0-9][0-9]-*/; do
        [ -d "$dir" ] || continue
        dir=${dir%/}
        case $(basename "$dir") in
            10-base|20-agents|30-init|40-socks|50-tb) ;;
            *) stages+=("$dir") ;;
        esac
    done
    mapfile -t stages < <(for dir in "${stages[@]}"; do echo "$(basename "$dir") $dir"; done | sort | cut -d' ' -f2-)
}

stage_digests() {   # one line per stage: name, content hash, entries, bytes
    local dir digest
    for dir in "${stages[@]}"; do
        # fails when an entry vanishes under the reader: a stage in mid-rewrite
        digest=$(python3 "$ROOTFS_SRC/tools/imgtree.py" digest "$dir") || return 1
        echo "$(basename "$dir") $digest"
    done
}

# Shared lock: stage writers that follow the protocol (lib/common.sh) wait
# until the copy is done.  Looking at the stages a second time afterwards is
# for writers that do not: a stage that was replaced, removed or added in
# the meantime shows as a difference.
CHANGED="a stage changed while it was being read (a build that does not take $STAGE_LOCK?): run mkimage.sh again"
stage_lock shared
find_stages
stage_digests > "$V/image-stages.txt" || die "$CHANGED"
for name in "${missing[@]}"; do
    case $name in
        10-base|50-tb)
            die "stage $name is missing (run build.sh)" ;;
        *)
            warn "############################################################"
            warn "stage $name is MISSING: the image is built without it."
            warn "It can be used for browser tests, but it WILL NOT BOOT."
            warn "############################################################" ;;
    esac
done
log "merging ${#stages[@]} stages into $TREE"
python3 "$ROOTFS_SRC/tools/imgtree.py" merge "$TREE" "${stages[@]}"
merged=("${stages[@]}")
find_stages
stage_digests > "$V/image-stages.after" || die "$CHANGED"
stage_unlock
if [ "${merged[*]}" != "${stages[*]}" ] || ! cmp -s "$V/image-stages.txt" "$V/image-stages.after"; then
    diff "$V/image-stages.txt" "$V/image-stages.after" >&2 || true
    die "$CHANGED"
fi
rm -f "$V/image-stages.after"

# ---- 2. shared libraries ----------------------------------------------------------
log "checking shared library dependencies"
python3 "$ROOTFS_SRC/tools/elfdeps.py" check "$TREE" --pool "$POOL" > "$V/image-elf.txt" || {
    grep '^unresolved' "$V/image-elf.txt" >&2
    die "unresolvable library dependencies (listed above)"
}
if grep -q '^added' "$V/image-elf.txt"; then
    warn "libraries missing in the stages were copied from the pool:"
    grep '^added' "$V/image-elf.txt" >&2
fi
tail -1 "$V/image-elf.txt" >&2

# ---- 3. ld.so.cache ----------------------------------------------------------------
# -X: do not touch the library symlinks, only write the cache.
in_pool -b "$TREE:/tmp/image-tree" -- /usr/sbin/ldconfig -X -r /tmp/image-tree
[ -s "$TREE/etc/ld.so.cache" ] || die "ldconfig wrote no cache"
rm -rf "$TREE/var/cache/ldconfig"

# ---- 4. forbidden entries ---------------------------------------------------------
python3 "$ROOTFS_SRC/tools/imgtree.py" check "$TREE" || die "forbidden entries in the image tree (listed above)"
for must in bin/sh etc/passwd etc/group opt/tor-browser/Browser/firefox.real etc/qtb/browser.cmd; do
    [ -e "$TREE/$must" ] || die "the image tree has no /$must"
done
if [ -e "$TREE$ALIASES_FILE" ]; then
    aliases=$(python3 "$ROOTFS_SRC/tools/onion_aliases.py" check "$TREE$ALIASES_FILE" \
        --omni "$TREE$TB_BROWSER/omni.ja") || die "wrong onion alias rules in the image tree (the reason is above)"
else
    aliases=none
    warn "no onion alias rules in stage 50-tb: *.securedrop.tor.onion names will not work in a preloaded browser"
fi
python3 "$ROOTFS_SRC/tools/imgtree.py" stamp "$TREE" "$QTB_EPOCH"
python3 "$ROOTFS_SRC/tools/imgtree.py" list "$TREE" > "$IMG.files.new"

# ---- 5. image -------------------------------------------------------------------------
mkfs_version=$(in_pool -- /usr/bin/mkfs.erofs -V 2>&1 | head -1)
log "writing $IMG (compression: ${COMPRESS:-none})"
mkfs_erofs "$TREE" "$IMG.new" "$COMPRESS" "$V/mkfs.log"

sizes=""
if [ -n "${QTB_IMAGE_SIZES:-}" ]; then
    for comp in none lz4hc zstd; do
        mkfs_erofs "$TREE" "$V/size-test.img" "$comp" "$V/mkfs-size-test.log"
        sizes+="size-with $comp $(stat -c %s "$V/size-test.img")"$'\n'
    done
    rm -f "$V/size-test.img"
fi

# ---- 6. manifest -------------------------------------------------------------------
{
    echo "image $(basename "$IMG")"
    echo "sha256 $(sha256sum "$IMG.new" | cut -d' ' -f1)"
    echo "bytes $(stat -c %s "$IMG.new")"
    echo "variant $VARIANT"
    echo "compression ${COMPRESS:-none}"
    echo "mkfs $mkfs_version"
    echo "mkfs-options -T $QTB_EPOCH -U $QTB_IMAGE_UUID${COMPRESS:+ -z $COMPRESS}"
    echo "entries $(wc -l < "$IMG.files.new")"
    echo "tree-bytes $(awk '{s += $5} END {print s}' "$IMG.files.new")"
    echo "files-sha256 $(sha256sum "$IMG.files.new" | cut -d' ' -f1)"
    # the inputs: "imgtree.py digest" of each stage directory says whether
    # it is still the one this image was made of
    while read -r name digest entries bytes; do
        echo "stage $name $entries entries $bytes bytes sha256 $digest"
    done < "$V/image-stages.txt"
    for name in "${missing[@]}"; do
        echo "stage-missing $name"
    done
    echo "onion-aliases $aliases"       # date of the rule set (Unix time) and number of names
    sed -n 's/^added /added-from-pool /p' "$V/image-elf.txt"
    printf '%s' "$sizes"
} > "$IMG.manifest.new"
mv -f "$IMG.new" "$IMG"
mv -f "$IMG.files.new" "$IMG.files"
mv -f "$IMG.manifest.new" "$IMG.manifest"
cat "$IMG.manifest" >&2
log "done: $IMG"
