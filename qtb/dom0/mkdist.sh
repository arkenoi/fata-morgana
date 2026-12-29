#!/bin/bash
# mkdist.sh: assemble the bundle that install.sh takes, in the build qube.
#
#   DIST/SHA256SUMS                    sha256sum(1) list of every other file
#   DIST/qtb-root.img                  erofs root image
#   DIST/qtb-image.info                Tor Browser version and date of the image
#   DIST/vm-kernels/qtb-<version>/     kernel directory, name = kernel name
#   DIST/dom0/                         install.sh, uninstall.sh, qtb-launch,
#                                      qtb-bench, policy template, menu entry
#
# The bundle is plain files: dom0 copies them one by one with cat, so that it
# has no archive from another qube to unpack, and checks them before anything
# from the bundle is run. The commands for that are printed at the end
# (docs/install.md, section 3). They take the file names from the list, which
# this qube wrote, so they refuse a name that leads out of the directory.

set -euo pipefail

# Same default as the other components (DESIGN.md section 11).
GIVEN_BUILD=${QTB_BUILD:-}
QTB_BUILD=${QTB_BUILD:-$HOME/.cache/qtb-build}
HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)

IMAGE=$QTB_BUILD/out/qtb-root.img
KERNEL_DIR=
OUT=$QTB_BUILD/dist

usage() {
    cat <<'USAGE'
usage: mkdist.sh [--image FILE] [--kernel-dir DIR] [--out DIR]

  --image FILE       root image (default: $QTB_BUILD/out/qtb-root.img)
  --kernel-dir DIR   kernel directory named qtb-<version>, as written by
                     kernel/mk-qubes-kernel-dir.sh (default: the only
                     $QTB_BUILD/out/qubes-vm-kernel/qtb-*)
  --out DIR          bundle directory, replaced if present
                     (default: $QTB_BUILD/dist)
USAGE
}

die() {
    printf 'mkdist.sh: %s\n' "$*" >&2
    exit 1
}

# A bundle written by this script: a checksum list that names the installer,
# and nothing beside the five entries. A file called SHA256SUMS alone is no
# proof, download directories have one too.
is_bundle() {
    local entry
    [ -f "$1/SHA256SUMS" ] || return 1
    grep -q '  dom0/install\.sh$' -- "$1/SHA256SUMS" || return 1
    for entry in "$1"/* "$1"/.[!.]* "$1"/..?*; do
        [ -e "$entry" ] || [ -L "$entry" ] || continue
        case ${entry##*/} in
            SHA256SUMS | qtb-root.img | qtb-image.info | vm-kernels | dom0) ;;
            *) return 1 ;;
        esac
    done
}

# image_text PATTERN: the one string in the image that matches the extended
# regular expression. The two files it is used for are small, and mkfs.erofs
# stores a file that does not fill a block uncompressed, so a plain search
# finds them without a tool that can read erofs. The same string may occur
# more than once; two different ones mean that this script no longer knows
# where to look, and it must not guess then.
image_text() {
    local -a hits
    mapfile -t hits < <(LC_ALL=C grep -a -o -E -e "$1" -- "$IMAGE" | LC_ALL=C sort -u)
    [ "${#hits[@]}" = 1 ] ||
        die "found ${#hits[@]} different texts '$2' in $IMAGE, expected one: cannot tell the version and age of its browser"
    printf '%s\n' "${hits[0]}"
}

# The browser's version and the date it was built on, from the browser in the
# image itself: Browser/tbb_version.json and BuildID in
# Browser/application.ini. Not the time this script or the image build ran:
# packing an old browser again does not make it any newer, and dom0 warns the
# user by this date (qtb-launch).
read_image_info() {
    local json id
    json=$(image_text '[{]"version":"[0-9][0-9a-z.]{0,30}","architecture":' tbb_version.json)
    IMAGE_BROWSER=${json#*:\"}
    IMAGE_BROWSER=${IMAGE_BROWSER%%\"*}
    id=$(image_text '^BuildID=[0-9]{14}$' BuildID)
    id=${id#BuildID=}
    IMAGE_DATE=${id:0:4}-${id:4:2}-${id:6:2}
    [ "$(date -u -d "$IMAGE_DATE" +%F 2>/dev/null)" = "$IMAGE_DATE" ] ||
        die "BuildID $id in $IMAGE does not begin with a date"
}

# Where the build put its results when nobody said so. sudo gives the build
# another home directory than the user's.
default_hint() {
    [ -n "$GIVEN_BUILD" ] ||
        printf ' (QTB_BUILD is not set, so this is the default below HOME=%s; name the directory the build used: QTB_BUILD=DIR %s)' "$HOME" "$0"
}

while [ $# -gt 0 ]; do
    case $1 in
        --image | --kernel-dir | --out)
            [ $# -ge 2 ] || die "$1 needs a value"
            case $1 in
                --image) IMAGE=$2 ;;
                --kernel-dir) KERNEL_DIR=$2 ;;
                --out) OUT=$2 ;;
            esac
            shift 2
            ;;
        -h | --help)
            usage
            exit 0
            ;;
        *) die "unknown argument $1 (see --help)" ;;
    esac
done

if [ -z "$KERNEL_DIR" ]; then
    shopt -s nullglob
    found=("$QTB_BUILD"/out/qubes-vm-kernel/qtb-*/)
    shopt -u nullglob
    [ "${#found[@]}" = 1 ] ||
        die "found ${#found[@]} kernel directories below $QTB_BUILD/out/qubes-vm-kernel; use --kernel-dir$(default_hint)"
    KERNEL_DIR=${found[0]}
fi
KERNEL_DIR=${KERNEL_DIR%/}
KERNEL=${KERNEL_DIR##*/}
[[ $KERNEL =~ ^qtb-[A-Za-z0-9._-]{1,40}$ ]] ||
    die "the kernel directory must be named qtb-<version>, not $KERNEL"
[ -f "$IMAGE" ] || die "no root image at $IMAGE$(default_hint)"
[ -n "$OUT" ] || die "--out needs a directory name"

KERNEL_FILES=(vmlinuz default-kernelopts-common.txt default-kernelopts-nopci.txt)
DOM0_FILES=(install.sh uninstall.sh qtb-launch qtb-bench 30-qtb.policy.in qtb-tor-browser.desktop)
for f in "${KERNEL_FILES[@]}"; do
    [ -f "$KERNEL_DIR/$f" ] || die "missing $KERNEL_DIR/$f"
done
for f in "${DOM0_FILES[@]}"; do
    [ -f "$HERE/$f" ] || die "missing $HERE/$f"
done

read_image_info

# Refuse to replace anything that is not one of our bundles.
if [ -e "$OUT" ] || [ -L "$OUT" ]; then
    is_bundle "$OUT" || die "$OUT exists and is not a qtb bundle; remove it yourself"
    rm -rf -- "$OUT"
fi
mkdir -p -- "$OUT/vm-kernels/$KERNEL" "$OUT/dom0"
cp --reflink=auto -- "$IMAGE" "$OUT/qtb-root.img"
printf 'browser %s\ndate %s\n' "$IMAGE_BROWSER" "$IMAGE_DATE" >"$OUT/qtb-image.info"
for f in "${KERNEL_FILES[@]}"; do
    install -m 0644 -- "$KERNEL_DIR/$f" "$OUT/vm-kernels/$KERNEL/$f"
done
for f in "${DOM0_FILES[@]}"; do
    mode=0644
    if [ -x "$HERE/$f" ]; then mode=0755; fi
    install -m "$mode" -- "$HERE/$f" "$OUT/dom0/$f"
done
# The list is taken before SHA256SUMS exists, so it does not list itself.
mapfile -t files < <(cd -- "$OUT" && find . -type f -printf '%P\n' | LC_ALL=C sort)
(cd -- "$OUT" && sha256sum -- "${files[@]}" >SHA256SUMS)

OUT=$(cd -- "$OUT" && pwd)
SUMS_HASH=$(sha256sum <"$OUT/SHA256SUMS")
SUMS_HASH=${SUMS_HASH%% *}
# The name dom0 knows this qube by; outside of Qubes a word to fill in.
QUBE=$(qubesdb-read /name 2>/dev/null) || QUBE=BUILD-QUBE
# A command from dom0 runs as "user" unless told otherwise.
case $OUT/ in
    /root/*) AS=' --user root' ;;
    *) AS= ;;
esac

printf 'Bundle written to %s (%s): Tor Browser %s of %s\n' \
    "$OUT" "$(du -sh -- "$OUT" | cut -f1)" "$IMAGE_BROWSER" "$IMAGE_DATE"
cat <<EOF

To copy it into dom0, type this in a dom0 terminal:

    B=$QUBE S='$OUT'
    mkdir ~/qtb-dist && cd ~/qtb-dist
    qvm-run --pass-io --no-gui$AS \$B "cat '\$S/SHA256SUMS'" > SHA256SUMS
    sha256sum SHA256SUMS

and go on only if that prints exactly

    $SUMS_HASH  SHA256SUMS

    while read -r sum f; do
        [[ \$f = /* || \$f = *..* ]] && break
        mkdir -p "\$(dirname "\$f")"
        qvm-run --pass-io --no-gui$AS \$B "cat '\$S/\$f'" > "\$f" < /dev/null || break
    done < SHA256SUMS
    sha256sum --check SHA256SUMS

Every line of the last command must say OK. docs/install.md goes on from there.
EOF
