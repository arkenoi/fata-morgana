#!/bin/bash
# session-check.sh - pointers and sound in the whole guest.
#
# Starts the finished image's own /sbin/init in namespaces of this machine
# with the rig of test/native, and checks with session-check.py which
# pointers the GUI agent reports to dom0's side, that a sound server exists
# only after a page has used sound, and that it does not keep the guest from
# ending.  Needs the image, $QTB_REFS (a header for the rig) and what
# test/native/README.md lists.
#
# Native run on this machine, no Xen.  About a minute.
set -euo pipefail
# shellcheck source-path=SCRIPTDIR source=../lib/common.sh
. "$(dirname "$0")/../lib/common.sh"
need_root
need_tools python3 gcc xdotool losetup
[ -f "$IMAGE" ] || die "missing $IMAGE (run mkimage.sh)"

W=$RB/$VARIANT/session-check
rm -rf "$W"
mkdir -p "$W"
export QTB_NATIVE_BIN=$W/bin
"$ROOTFS_SRC/../../test/native/build.sh" > "$W/build.log"
gcc -O2 -o "$W/xclose" "$ROOTFS_SRC/../../docs/tb-probe/tools/xclose.c" -lX11
QTB_XCLOSE=$W/xclose QTB_PROBE_URL=$PROBE_URL \
    python3 -B "$ROOTFS_SRC/tests/session-check.py" "$IMAGE" "$W/runs"
