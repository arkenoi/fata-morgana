#!/bin/bash
# mk-ovl-seed.sh -- the lower layer for test-init's overlay probe (qtb.ovl).
#
#   mk-ovl-seed.sh tree  DIR     populate DIR/ovl/ (DIR is the root of a file
#                                system that will be packed as erofs)
#   mk-ovl-seed.sh image FILE    make a small erofs image holding only that tree
#
# The tree stands in for the directories the launcher makes writable (the
# browser's seeded profile, /home/user): files and directories that exist in a
# read-only erofs image and are then removed, renamed and re-created through
# an overlay whose upper layer is a tmpfs. init.c knows these names and
# contents; change both together.
#
#   ovl/seed/                 the lower layer, and the overlay's mount point
#     file-rm.txt             unlinked
#     file-mv.txt             renamed
#     dir-empty/              removed and created again
#     dir-rm/keep.txt         emptied, removed, created again (must come back empty)
#     dir-mv/a.txt, sub/b.txt renamed as a whole
#     big.bin                 64 KiB of 'Q': metadata change, then a data change
#   ovl/rw/                   mount point for the tmpfs with the upper layers
#
# The image is uncompressed, like the production root image.
set -euo pipefail

tree() {
    local d="$1/ovl"
    rm -rf "$d"
    mkdir -p "$d/seed/dir-empty" "$d/seed/dir-rm" "$d/seed/dir-mv/sub" "$d/rw"
    printf 'file-rm\n' > "$d/seed/file-rm.txt"
    printf 'file-mv\n' > "$d/seed/file-mv.txt"
    printf 'rm-keep\n' > "$d/seed/dir-rm/keep.txt"
    printf 'mv-a\n'    > "$d/seed/dir-mv/a.txt"
    printf 'mv-b\n'    > "$d/seed/dir-mv/sub/b.txt"
    head -c 65536 /dev/zero | tr '\0' 'Q' > "$d/seed/big.bin"
    chmod 0644 "$d/seed/big.bin"
}

case "${1:-}" in
tree)
    [ $# -eq 2 ] || { echo "usage: $0 tree DIR" >&2; exit 2; }
    tree "$2" ;;
image)
    [ $# -eq 2 ] || { echo "usage: $0 image FILE" >&2; exit 2; }
    # next to the output: the build directory, not the system's /tmp
    tmp="$(mktemp -d "$(dirname "$2")/.ovl-seed.XXXXXX")"
    trap 'rm -rf "$tmp"' EXIT
    tree "$tmp"
    rm -f "$2"
    # Fixed UUID and timestamp: the image is the same on every build.
    # -x-1: no extended attributes in the image; the kernel is built without
    # erofs xattr support and nothing here needs them.
    mkfs.erofs --quiet -x-1 -T 0 -U 5154422d-6f76-6c2d-7365-656400000000 --all-root "$2" "$tmp" ;;
*)
    echo "usage: $0 tree DIR | image FILE" >&2; exit 2 ;;
esac
