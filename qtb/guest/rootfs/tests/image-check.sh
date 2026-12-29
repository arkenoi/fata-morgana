#!/bin/bash
# image-check.sh - checks on the finished erofs image.
#
#   - it mounts (loop device, read-only) with this machine's kernel
#   - it contains no setuid/setgid entry, no device node, FIFO or socket
#   - every inode has the one fixed timestamp
#   - users and groups are those of DESIGN.md section 3
#   - /bin/sh is a static busybox that runs with nothing else mounted
#   - the browser's writable trees belong to uid 1000, everything else to root
#   - the mounted content is exactly what <image>.files lists
#   - /etc/qtb/prefetch.list fits qtb-init's buffer and names only regular
#     files that uid 1000 can read
#     Its comment holds no numbers: they would change the image with every
#     measurement.
#   - the X server's GLX module is not in it (DESIGN.md section 5)
#   - pointers, icons, file types, the silent sound server and the policy
#     file are there (tools/usecheck.py): the browser starts without them,
#     but its user, or a page, would miss them.  With $QTB_REFS the list of
#     pointers is compared with the source of the GUI agent.
#   - the profile has onion-aliases.json, owned by uid 1000, and it is one the
#     browser in the image would have written after an update
#     (tools/onion_aliases.py check); the manifest names the same rule set.
#     An image without the file passes only with QTB_ONION_ALIASES=0.
#   - the manifest names the content hash of every stage the image was made
#     of.  The test then says for each stage whether the directory still has
#     that content; with QTB_CHECK_FRESH=1 an image whose stages have moved
#     on fails the test.
#
# With QTB_CHECK_REBUILD=1 the image is first built twice in a row (this
# replaces the image in $QTB_BUILD/out): the two builds must be identical
# bit for bit.  The stages of the other components can change at any time,
# so the two builds are only compared if their inputs were the same, which
# <image>.files (every entry with its SHA-256) shows.
set -euo pipefail
# shellcheck source-path=SCRIPTDIR source=../lib/common.sh
. "$(dirname "$0")/../lib/common.sh"
need_root
need_tools python3 sha256sum setpriv

if [ -n "${QTB_CHECK_REBUILD:-}" ]; then
    stale=""
    if [ -f "$IMAGE" ]; then
        stale=$(sha256sum "$IMAGE" | cut -d" " -f1)
    fi
    sums=()
    for _ in 1 2; do
        "$ROOTFS_SRC/mkimage.sh" 2>/dev/null
        sums+=("$(sha256sum "$IMAGE" | cut -d" " -f1)" "$(sha256sum "$IMAGE.files" | cut -d" " -f1)")
    done
    [ "${sums[1]}" = "${sums[3]}" ] || die "the stages changed between the two builds: run the test again"
    [ "${sums[0]}" = "${sums[2]}" ] \
        || die "two builds from the same stages differ: ${sums[0]} and ${sums[2]}"
    echo "rebuild: two builds from the same stages give the same SHA-256 (${sums[0]})"
    if [ -n "$stale" ] && [ "$stale" != "${sums[0]}" ]; then
        echo "note: the image that was there before ($stale) was built from other stage contents"
    fi
fi
[ -f "$IMAGE" ] || die "missing $IMAGE (run mkimage.sh)"

# shellcheck disable=SC2016  # expanded by the inner shell
unshare --mount --propagation private -- /bin/bash -euo pipefail -c '
    img=$1 epoch=$2 imgtree=$3 browser=$4 glx=$5 aliases=${6#/} aliastool=$7 wanted=$8 src=$9 agent=${10}
    mount -t tmpfs tmpfs /mnt
    mkdir /mnt/img
    mount -t erofs -o ro,loop "$img" /mnt/img
    cd /mnt/img
    fail=0
    bad=$(find . \( -type b -o -type c -o -type p -o -type s -o -perm /6000 \) | head -20)
    [ -z "$bad" ] || { echo "FAIL: forbidden entries:"; echo "$bad"; fail=1; }
    bad=$(find . ! -newermt "@$((epoch - 1))" -o -newermt "@$epoch" | head -5)
    [ -z "$bad" ] || { echo "FAIL: entries with another timestamp:"; echo "$bad"; fail=1; }
    for u in "root:x:0:0:" "qtbx:x:990:990:" "qtbnet:x:991:991:" "user:x:1000:1000:"; do
        grep -q "^$u" etc/passwd || { echo "FAIL: passwd lacks $u"; fail=1; }
    done
    # Supplementary groups: qtbnet is in qubes and qtbx, nobody else in any.
    for g in "root:x:0:" "qubes:x:98:qtbnet" "qtbx:x:990:qtbnet" "qtbnet:x:991:" "user:x:1000:"; do
        grep -qx "$g" etc/group || { echo "FAIL: group lacks the line $g"; fail=1; }
    done
    out=$(chroot /mnt/img /bin/sh -c "echo shell-ok") || true
    [ "$out" = shell-ok ] || { echo "FAIL: /bin/sh does not run"; fail=1; }
    bad=$(find . \( ! -uid 0 -o ! -gid 0 \) ! -path "./home/user*" ! -path "./${browser#/}/TorBrowser/Data*" | head -5)
    [ -z "$bad" ] || { echo "FAIL: entries not owned by root outside the writable trees:"; echo "$bad"; fail=1; }
    [ "$(stat -c %u:%g home/user)" = 1000:1000 ] || { echo "FAIL: /home/user is not owned by user"; fail=1; }
    python3 "$imgtree" list /mnt/img | cmp -s - "$img.files" || { echo "FAIL: content differs from $img.files"; fail=1; }
    # qtb-init reads the list into a 64 KiB buffer and its warmer runs as user
    list=etc/qtb/prefetch.list
    [ "$(stat -c %s "$list")" -lt 65536 ] || { echo "FAIL: $list does not fit qtb-init'"'"'s buffer"; fail=1; }
    n=0
    while IFS= read -r p; do
        case $p in "" | "#"*) continue ;; esac
        n=$((n + 1))
        if ! [ -f "/mnt/img$p" ] || [ -L "/mnt/img$p" ] \
            || ! setpriv --reuid 1000 --regid 1000 --clear-groups test -r "/mnt/img$p"; then
            echo "FAIL: $list names $p, which is not a file that user can read"
            fail=1
        fi
    done < "$list"
    echo "prefetch.list: $n files, all readable by uid 1000"
    if grep "^#" "$list" | grep -q "[0-9]"; then echo "FAIL: $list has numbers in its comment"; fail=1; fi
    use=(--cursors "$src/config/cursor-names.txt")
    [ ! -f "$agent" ] || use+=(--agent-source "$agent")
    python3 -B "$src/tools/usecheck.py" /mnt/img "${use[@]}" || fail=1
    [ ! -e "/mnt/img$glx" ] || { echo "FAIL: the image ships $glx"; fail=1; }
    if [ -e "$aliases" ]; then
        if rules=$(python3 "$aliastool" check "$aliases" --omni "${browser#/}/omni.ja"); then
            echo "onion alias rules: set $rules names"
        else
            echo "FAIL: $aliases is not a file this browser would have"; fail=1
        fi
        [ "$(stat -c "%u:%g %a" "$aliases")" = "1000:1000 644" ] || { echo "FAIL: owner or mode of $aliases"; fail=1; }
    elif [ "$wanted" = 0 ]; then
        rules=none
        echo "onion alias rules: none (QTB_ONION_ALIASES=0)"
    else
        rules=none
        echo "FAIL: the image has no $aliases"; fail=1
    fi
    grep -qx "onion-aliases ${rules:-invalid}" "$img.manifest" ||
        { echo "FAIL: the manifest does not name the onion alias rules in the image"; fail=1; }
    echo "mounted: $(find . | wc -l) entries, $(du -sh . | cut -f1)"
    exit "$fail"
' sh "$IMAGE" "$QTB_EPOCH" "$ROOTFS_SRC/tools/imgtree.py" "$TB_BROWSER" "$XORG_GLX_MODULE" \
    "$ALIASES_FILE" "$ROOTFS_SRC/tools/onion_aliases.py" "$QTB_ONION_ALIASES" "$ROOTFS_SRC" \
    "${QTB_REFS:-/nonexistent}/qubes-gui-agent-linux/gui-agent/vmside.c"

# The inputs.  Manifest line: "stage NAME N entries B bytes sha256 HASH".
[ "$(sha256sum "$IMAGE" | cut -d" " -f1)" = "$(sed -n "s/^sha256 //p" "$IMAGE.manifest")" ] \
    || die "$IMAGE is not the image its manifest describes"
grep -q "^stage " "$IMAGE.manifest" || die "$IMAGE.manifest names no stage"
moved=0
while read -r _ name _ _ _ _ key digest; do
    { [ "$key" = sha256 ] && [ ${#digest} = 64 ]; } || die "$IMAGE.manifest: stage $name has no content hash"
    dir=$(stage_dir "$name")
    now=$(python3 "$ROOTFS_SRC/tools/imgtree.py" digest "$dir" 2>/dev/null | cut -d" " -f1) || true
    if [ "$now" = "$digest" ]; then
        echo "stage $name: as in the image ($digest)"
    else
        echo "stage $name: CHANGED since the image was built (image $digest, now ${now:-absent})"
        moved=1
    fi
done < <(grep "^stage " "$IMAGE.manifest")
if [ "$moved" = 1 ]; then
    [ -z "${QTB_CHECK_FRESH:-}" ] || die "the image is older than its stages: run mkimage.sh"
    echo "note: the image is older than its stages; mkimage.sh makes a current one"
fi

echo "PASS: $IMAGE"
