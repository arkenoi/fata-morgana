#!/bin/bash
# shellcheck disable=SC2086  # $NICE is a command prefix of several words
# Build the dom0 half of the Qubes GUI protocol from the release4.3 branches:
#
#   qubes-guid       qubes-gui-daemon 4.3.x   the GUI daemon, one per qube
#   shmoverride.so   same repository          LD_PRELOADed into dom0's X server;
#                                             maps the guest's grant references
#                                             when guid attaches a "shm segment"
#   libqubes-pure    qubes-linux-utils 4.3.x  qube-name validation used by guid
#
# against Xen 4.17 (the bench's hypervisor; Ubuntu libxen-dev) and the
# release4.3 libvchan built by build-qubes-r43.sh.  Output: $E2E_STAGE/dom0-gui
# with files at the paths an R4.3 dom0 has them (Fedora: /usr/lib64).
#
# No source is patched.  Not built: pacat-simple-vchan (audio), the Xwayland
# wrapper, X-wrapper-qubes (the bench preloads shmoverride into Xvfb itself),
# the screen-layout watcher, the man page.
#
# Host packages: libx11-dev libx11-xcb-dev libxcb1-dev libxcb-shm0-dev
# libxcb-util-dev libglib2.0-dev libpng-dev libnotify-dev libconfig-dev
# libxen-dev.
set -euo pipefail
. "$(dirname "$0")/env.sh"

GUID_SRC="$R43/qubes-gui-daemon"
COMMON_SRC="$R43/qubes-gui-common"
UTILS_SRC="$R43/qubes-linux-utils"
need_ref "$GUID_SRC" "$COMMON_SRC" "$UTILS_SRC"
[ -f "$CORE_R43/sysroot/usr/lib/pkgconfig/vchan-xen.pc" ] || "$HERE_E2E/build-qubes-r43.sh"

LOGF="$E2E_LOGS/build-dom0-gui.log"
OUT="$E2E_STAGE/dom0-gui"
W="$E2E_SRC/dom0-gui"
mkdir -p "$E2E_LOGS"
: > "$LOGF"
rm -rf "$W" "$OUT"
mkdir -p "$W" "$OUT"
cp -a "$GUID_SRC" "$W/qubes-gui-daemon"
cp -a "$COMMON_SRC" "$W/qubes-gui-common"
cp -a "$UTILS_SRC" "$W/qubes-linux-utils"

# What distributions add on top of the projects' own "-O2 -Wall -Wextra -Werror".
HARDEN_C="-fstack-protector-strong -D_FORTIFY_SOURCE=2 -fstack-clash-protection -fcf-protection"
HARDEN_LD="-Wl,-z,relro -Wl,-z,now"
export PKG_CONFIG_PATH="$CORE_R43/sysroot/usr/lib/pkgconfig"

# --- libqubes-pure ---------------------------------------------------------------------
# NO_REBUILD_TABLE=1: use the checked-in Unicode allow-list instead of
# regenerating it with ICU (not needed, and not installed here).
log "building libqubes-pure (qubes-linux-utils $(cat "$UTILS_SRC/version"))"
PURE="$W/qubes-linux-utils/qrexec-lib"
run "$LOGF" $NICE make -C "$PURE" NO_REBUILD_TABLE=1 CFLAGS="$HARDEN_C" LDFLAGS="$HARDEN_LD" libqubes-pure.so.0
ln -sf libqubes-pure.so.0 "$PURE/libqubes-pure.so"
mkdir -p "$W/include/qubes"
cp "$PURE/pure.h" "$W/include/qubes/"

# --- qubes-guid ------------------------------------------------------------------------
log "building qubes-guid (qubes-gui-daemon $(cat "$GUID_SRC/version"), gui-common $(cat "$COMMON_SRC/version"))"
INC="-I$W/qubes-gui-common/include -I$W/include"
run "$LOGF" $NICE make -C "$W/qubes-gui-daemon/gui-daemon" BACKEND_VMM=xen \
    CFLAGS="$INC $HARDEN_C" LDFLAGS="-L$PURE $HARDEN_LD" qubes-guid

# --- shmoverride.so ----------------------------------------------------------------------
log "building shmoverride.so"
run "$LOGF" $NICE make -C "$W/qubes-gui-daemon/shmoverride" BACKEND_VMM=xen LIBDIR=/usr/lib64 \
    CFLAGS="$INC $HARDEN_C $HARDEN_LD" shmoverride.so

# --- stage -------------------------------------------------------------------------------
install -D -m 0755 "$W/qubes-gui-daemon/gui-daemon/qubes-guid"      "$OUT/usr/bin/qubes-guid"
install -D -m 0755 "$W/qubes-gui-daemon/shmoverride/shmoverride.so" "$OUT/usr/lib64/qubes-gui-daemon/shmoverride.so"
install -D -m 0755 "$PURE/libqubes-pure.so.0"                       "$OUT/usr/lib/libqubes-pure.so.0"
install -D -m 0644 "$W/qubes-gui-daemon/gui-daemon/guid.conf"       "$OUT/etc/qubes/guid.conf"
strip --strip-unneeded "$OUT/usr/bin/qubes-guid" "$OUT/usr/lib64/qubes-gui-daemon/shmoverride.so" \
    "$OUT/usr/lib/libqubes-pure.so.0"

{
    echo "# built $(date -u +%Y-%m-%dT%H:%M:%SZ) with $(gcc --version | head -1)"
    echo "# libxen $(pkg-config --modversion xencontrol), libvchan from $CORE_R43"
    echo "# qubes-gui-daemon $(src_id "$GUID_SRC")"
    echo "# qubes-gui-common $(src_id "$COMMON_SRC")"
    echo "# qubes-linux-utils $(src_id "$UTILS_SRC")"
    echo "# guid protocol: $(LD_LIBRARY_PATH="$PURE:$CORE_R43/sysroot/usr/lib" "$W/qubes-gui-daemon/gui-daemon/qubes-guid" --version)"
    (cd "$OUT" && find . -type f -printf '%10s  %p\n' | sort -k2)
} > "$OUT.MANIFEST"
log "done; see $OUT.MANIFEST"
