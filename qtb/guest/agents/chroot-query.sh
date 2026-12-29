#!/bin/bash
# Questions build.sh asks the build chroot (runs inside it).
#
#   chroot-query.sh needed FILE...   shared objects the ELF files need, as
#                                    the dynamic loader of the chroot
#                                    resolves them, one path per line
#   chroot-query.sh owners           stdin: file paths; stdout: the Debian
#                                    packages owning them, one per line
set -euo pipefail

OUT=/qtb-build/out
MULTIARCH=$(dpkg-architecture -qDEB_HOST_MULTIARCH)

case "${1:-}" in
needed)
    shift
    for f in "$@"; do
        # Static programs need nothing.
        file -bL "$f" | grep -q 'dynamically linked' || continue
        # Our own libraries are found where the image will have them.
        resolved=$(LD_LIBRARY_PATH="$OUT/usr/lib/$MULTIARCH:$OUT/usr/lib" ldd "$f") ||
            { echo "ldd failed for $f" >&2; exit 1; }
        if grep -q 'not found' <<< "$resolved"; then
            echo "unresolved library for $f:" >&2
            grep 'not found' <<< "$resolved" >&2
            exit 1
        fi
        awk '$2 == "=>" && $3 ~ /^\// { print $3 } $1 ~ /^\// { print $1 }' <<< "$resolved"
    done | grep -v "^$OUT/" | sort -u
    ;;
owners)
    while IFS= read -r p; do
        [ -L "$p" ] && continue
        # dpkg knows files by the path their package ships them under.
        dpkg-query -S "$p" 2>/dev/null || dpkg-query -S "${p#/usr}" 2>/dev/null ||
            { echo "no package owns $p" >&2; exit 1; }
    done | sed 's/:.*//' | sort -u
    ;;
*)
    echo "usage: chroot-query.sh needed FILE... | owners" >&2
    exit 2
    ;;
esac
