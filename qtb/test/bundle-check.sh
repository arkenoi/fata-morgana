#!/bin/bash
# bundle-check.sh -- are the bundles for dom0 whole, and made of what the
# build has now?
#
#   bundle-check.sh [DIR...]        default: $QTB_BUILD/dist, and dist-lean
#                                   next to it if there is one
#
#   - SHA256SUMS holds, and names every file there is and no other, all of them
#     expected (DESIGN.md section 10) and none that leads out of the directory
#   - the root image is the one in $QTB_BUILD/out, the lean one for a directory
#     whose name ends in "-lean"; the kernel is the one there; the programs for
#     dom0 are those of this source tree
#   - qtb-image.info says what the browser in the bundle's image says of
#     itself. dom0/mkdist.sh finds version and date by a text search in the
#     image file and qtb-launch warns by that date; here the image is mounted.
#
# dom0/tests covers mkdist.sh itself on small files. Needs root and erofs in the
# running kernel. Prints one line per check; exit status 0 only if all passed.
set -euo pipefail
src=$(cd "$(dirname "$0")/.." && pwd)
: "${QTB_BUILD:=$HOME/.cache/qtb-build}"
[ "$(id -u)" = 0 ] || { echo "bundle-check.sh: must be run as root (loop mount)" >&2; exit 1; }
if [ $# = 0 ]; then
    set -- "$QTB_BUILD/dist"
    [ ! -e "$QTB_BUILD/dist-lean" ] || set -- "$@" "$QTB_BUILD/dist-lean"
fi

pass=0 fail=0
check() {   # check DESCRIPTION COMMAND...
    local what=$1
    shift
    if "$@"; then
        pass=$((pass + 1)); echo "ok   $what"
    else
        fail=$((fail + 1)); echo "FAIL $what"
    fi
}
same() { diff "$1" "$2" | head -n 20 | sed 's/^/     /'; cmp -s "$1" "$2"; }
hashes_hold() { (cd "$1" && sha256sum --check --strict --quiet SHA256SUMS) 2>&1 | sed 's/^/     /'; [ "${PIPESTATUS[0]}" = 0 ]; }
# What the browser in the image says of itself, in the form of qtb-image.info.
browser_says() {
    # shellcheck disable=SC2016  # expanded by the inner shell
    unshare --mount --propagation private -- /bin/bash -euo pipefail -c '
        mount -t erofs -o ro,nodev,nosuid,noexec,loop "$1" /mnt
        cd /mnt/opt/tor-browser/Browser
        python3 -I -c "import json; print(\"browser\", json.load(open(\"tbb_version.json\"))[\"version\"])"
        sed -nE "s/^BuildID=(....)(..)(..)[0-9]{6}\$/date \1-\2-\3/p" application.ini
    ' sh "$1"
}

T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
for dir in "$@"; do
    echo "== $dir"
    [ -f "$dir/SHA256SUMS" ] || { echo "bundle-check.sh: no bundle $dir (../build.sh dist)" >&2; exit 1; }
    case $dir in
    *-lean) image=$QTB_BUILD/out/qtb-root-lean.img ;;
    *) image=$QTB_BUILD/out/qtb-root.img ;;
    esac
    kernels=("$QTB_BUILD"/out/qubes-vm-kernel/qtb-*)
    kernel=${kernels[0]##*/}
    {
        printf 'dom0/%s\n' 30-qtb.policy.in install.sh qtb-bench qtb-launch qtb-tor-browser.desktop uninstall.sh
        printf '%s\n' qtb-image.info qtb-root.img
        printf "vm-kernels/$kernel/%s\n" default-kernelopts-common.txt default-kernelopts-nopci.txt vmlinuz
    } | LC_ALL=C sort > "$T/expected"
    sed 's/^[0-9a-f]\{64\}  //' "$dir/SHA256SUMS" > "$T/listed"
    (cd "$dir" && find . ! -type d ! -path ./SHA256SUMS -printf '%P\n' | LC_ALL=C sort) > "$T/there"

    check "the list names the eleven files of a bundle" same "$T/expected" "$T/listed"
    check "and there is no other" same "$T/expected" "$T/there"
    check "every checksum holds" hashes_hold "$dir"
    check "the root image is the current ${image##*/}" cmp "$dir/qtb-root.img" "$image"
    check "the kernel directory is the current $kernel" diff -r "${kernels[0]}" "$dir/vm-kernels/$kernel"
    for f in "$dir"/dom0/*; do
        check "dom0/${f##*/} is that of the source tree" cmp "$f" "$src/dom0/${f##*/}"
    done
    browser_says "$dir/qtb-root.img" > "$T/info" || true
    check "qtb-image.info is what the browser in the image says: $(xargs < "$T/info")" same "$T/info" "$dir/qtb-image.info"
done
echo "SUMMARY passed=$pass failed=$fail"
[ "$fail" = 0 ]
