#!/bin/bash
# closure-check.sh - the pruned root has everything the browser looks for.
#
#   - no setuid/setgid entry and no special file in stages 10-base and 50-tb
#   - stage 10-base does not ship the X server's GLX module (DESIGN.md
#     section 5)
#   - every ELF file's DT_NEEDED entries resolve inside the two stages, and
#     pointers, icons, file types, sound server and policy file are complete
#     (tools/usecheck.py)
#   - three traced runs in the pruned root (the two stages, nothing else): a
#     start; the probe page with sound and video; and a session with
#     downloads, every dialog, printing, a PDF, menus, side windows and the
#     browser's own pages (tools/ui-exercise.sh).  None looks up a path in
#     vain that the package pool would have had, and no directory they list
#     lacks an entry of the pool's, except what config/base-exclude.txt (and,
#     for the lean variant, the lean mask) leaves out on purpose.  The X
#     server of these runs offers no GLX, like the guest's, so this also
#     covers what the browser looks for when it finds the extension missing.
#
# A run asks only for what it happens to use.  Sets of files of which a
# session picks one (pointer shapes, file type icons, ...) are shipped whole:
# config/base-paths.txt.
#
# First the build tools themselves: tests/test_tools.py.
#
# About 8 minutes.
set -euo pipefail
# shellcheck source-path=SCRIPTDIR source=../lib/common.sh
. "$(dirname "$0")/../lib/common.sh"
need_root

V=$RB/$VARIANT
W=$V/closure-check
[ -d "$V/50-tb" ] || die "missing $V/50-tb (run steps/60-stage-tb.sh)"
rm -rf "$W"
mkdir -p "$W"

python3 "$ROOTFS_SRC/tests/test_tools.py"

for stage in 10-base 50-tb; do
    python3 "$ROOTFS_SRC/tools/imgtree.py" check "$V/$stage" || die "forbidden entries in $stage"
done
[ ! -e "$V/10-base$XORG_GLX_MODULE" ] || die "stage 10-base ships $XORG_GLX_MODULE"

# ELF check on the union of the two stages, through a read-only overlay.
# shellcheck disable=SC2016  # expanded by the inner shell
unshare --mount --propagation private -- /bin/sh -eu -c '
    mount -t tmpfs tmpfs /mnt
    mkdir /mnt/u
    mount -t overlay -o "ro,lowerdir=$1:$2" overlay /mnt/u
    python3 "$3" check /mnt/u
    python3 -B "$4" /mnt/u --cursors "$5"
' sh "$V/50-tb" "$V/10-base" "$ROOTFS_SRC/tools/elfdeps.py" "$ROOTFS_SRC/tools/usecheck.py" \
    "$ROOTFS_SRC/config/cursor-names.txt"

excludes=(--exclude "$ROOTFS_SRC/config/base-exclude.txt")
if [ "$VARIANT" = lean ]; then
    excludes+=(--exclude "$ROOTFS_SRC/config/masks/lean.txt")
fi
for run in start probe ui; do
    case $run in
        start) extra=() ;;
        probe) extra=("${PROBE_RUN[@]}") ;;
        ui) extra=("${UI_RUN[@]}") ;;
    esac
    tbrun "closure-check-$run" "$W/$run" --lower "$V/50-tb" --lower "$V/10-base" --idle 15 \
        --strace "$W/$run/strace.txt" "${extra[@]}" >/dev/null
    if [ "$run" = probe ]; then
        python3 "$ROOTFS_SRC/tools/probecmp.py" show "$W/$run/socks.jsonl" >/dev/null
    fi
    if [ "$run" = ui ]; then
        missing=$(dialogs_missing "$W/ui") || die "the session did not open every dialog (see $W/ui): $missing"
    fi
    python3 "$ROOTFS_SRC/tools/closure.py" parse "$W/$run/strace.txt" --out "$W/$run/access.json" >/dev/null
    python3 "$ROOTFS_SRC/tools/closure.py" lost "$W/$run/access.json" --pool "$POOL" \
        --root "$V/10-base" "${excludes[@]}" \
        || die "the pruned root lacks files the browser looked for (listed above)"
done
echo "PASS: stages clean, libraries resolve, no lookup lost by pruning ($VARIANT)"
