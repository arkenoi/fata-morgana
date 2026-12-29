#!/bin/bash
# shellcheck disable=SC2086  # $NICE is a command prefix of several words
# Build the guest half of the Qubes GUI protocol for the BENCH guest:
#
#   qubes-gui                 the GUI agent
#   dummyqbs_drv.so           Xorg video driver; shares window pixmaps with the
#                             GUI domain through /dev/xen/gntalloc
#   qubes_drv.so              Xorg input driver fed by qubes-gui over a socket
#   libxf86-qubes-common.so   shared by the two drivers
#
#   build-guest-gui.sh [main|r43]      (default: main)
#
#   main  qubes-gui-agent-linux main branch (4.4.x) with qubes-gui-common main
#         (protocol 1.9): starts Xorg BEFORE a GUI daemon connects.  This is
#         the agent the project uses.
#   r43   release4.3 (4.3.x, protocol 1.8): starts Xorg only after the daemon
#         has connected.  Built only to show the contrast.
#
# Both are compiled against THIS host's Xorg SDK (xserver-xorg-dev), Xen 4.17
# and the release4.3 libvchan/libqubesdb from build-qubes-r43.sh, because the
# bench guest is assembled from this host's userland (mk-bench-guest.sh).
# The real image is built elsewhere (guest/agents) against Debian trixie.
#
# Output: $E2E_STAGE/guest-gui-<variant>/ and a MANIFEST next to it.
# No source is patched.  Not built: qubes-gui-runuser (needs PAM; the bench's
# qubes-run-xorg does not use it), the PulseAudio and PipeWire modules.
#
# Host packages: xserver-xorg-dev xutils-dev autoconf automake libtool
# libgbm-dev libx11-dev libxdamage-dev libxcomposite-dev libxcursor-dev
# libxfixes-dev libunistring-dev libpng-dev libdbus-1-dev libxen-dev.
set -euo pipefail
. "$(dirname "$0")/env.sh"

VARIANT="${1:-main}"
case "$VARIANT" in
    main) AGENT_SRC="$QTB_REFS/qubes-gui-agent-linux"; COMMON_SRC="$QTB_REFS/qubes-gui-common" ;;
    r43)  AGENT_SRC="$R43/qubes-gui-agent-linux";      COMMON_SRC="$R43/qubes-gui-common" ;;
    *) die "usage: $0 [main|r43]" ;;
esac
need_ref "$AGENT_SRC" "$COMMON_SRC"
[ -f "$CORE_R43/sysroot/usr/lib/pkgconfig/vchan-xen.pc" ] || "$HERE_E2E/build-qubes-r43.sh"

LOGF="$E2E_LOGS/build-guest-gui-$VARIANT.log"
OUT="$E2E_STAGE/guest-gui-$VARIANT"
W="$E2E_SRC/guest-gui-$VARIANT"
mkdir -p "$E2E_LOGS"
: > "$LOGF"
rm -rf "$W" "$OUT"
mkdir -p "$W" "$OUT"
cp -a "$AGENT_SRC" "$W/agent"
cp -a "$COMMON_SRC" "$W/gui-common"
A="$W/agent"

HARDEN_C="-O2 -fstack-protector-strong -D_FORTIFY_SOURCE=2 -fstack-clash-protection -fcf-protection"
INC="-I$W/gui-common/include -I$CORE_R43/sysroot/usr/include"
export PKG_CONFIG_PATH="$CORE_R43/sysroot/usr/lib/pkgconfig"

# --- qubes-gui -----------------------------------------------------------------------------
log "building qubes-gui ($VARIANT: agent $(cat "$AGENT_SRC/version"), gui-common $(cat "$COMMON_SRC/version"))"
# Flags go through the environment: the Makefile appends its own with "+=",
# which a command-line assignment would override.
run "$LOGF" env CFLAGS="$INC $HARDEN_C" LDFLAGS="-L$CORE_R43/sysroot/usr/lib -Wl,-z,relro -Wl,-z,now" \
    $NICE make -C "$A/gui-agent" qubes-gui

# --- Xorg drivers ----------------------------------------------------------------------------
# No "-z now" here: Xorg loads modules with lazy binding on purpose.  The
# video driver refers to glamor symbols that only exist once libglamoregl.so
# is loaded, and Debian builds Xorg drivers without bindnow for that reason.
log "building libxf86-qubes-common.so"
run "$LOGF" env CFLAGS="$INC $HARDEN_C" LDFLAGS="-Wl,-z,relro" \
    $NICE make -C "$A/xf86-qubes-common" libxf86-qubes-common.so

for d in xf86-input-mfndev xf86-video-dummy; do
    log "building $d (Xorg SDK $(pkg-config --modversion xorg-server))"
    # autogen.sh runs autoreconf and then configure with these arguments.
    (cd "$A/$d" && run "$LOGF" env CFLAGS="$INC $HARDEN_C" CPPFLAGS="$INC" LDFLAGS="-Wl,-z,relro" \
        ./autogen.sh --prefix=/usr --libdir=/usr/lib --disable-silent-rules)
    run "$LOGF" $NICE make -C "$A/$d" -j"$JOBS"
done

# --- stage (paths as "make install-common" with LIBDIR=/usr/lib) --------------------------------
install -D -m 0755 "$A/gui-agent/qubes-gui"                          "$OUT/usr/bin/qubes-gui"
install -D -m 0755 "$A/xf86-qubes-common/libxf86-qubes-common.so"    "$OUT/usr/lib/libxf86-qubes-common.so"
install -D -m 0755 "$A/xf86-input-mfndev/src/.libs/qubes_drv.so"     "$OUT/usr/lib/xorg/modules/drivers/qubes_drv.so"
install -D -m 0755 "$A/xf86-video-dummy/src/.libs/dummyqbs_drv.so"   "$OUT/usr/lib/xorg/modules/drivers/dummyqbs_drv.so"
install -D -m 0644 "$A/appvm-scripts/etc/X11/xorg-qubes.conf.template" "$OUT/etc/X11/xorg-qubes.conf.template"
# Kept for reference next to the bench's replacement (guest/qubes-run-xorg).
install -D -m 0644 "$A/appvm-scripts/usrbin/qubes-run-xorg"          "$OUT/usr/share/doc/qubes-gui-agent/qubes-run-xorg.upstream"
find "$OUT" -type f \( -name '*.so' -o -name qubes-gui \) -exec strip --strip-unneeded {} +

{
    echo "# built $(date -u +%Y-%m-%dT%H:%M:%SZ) with $(gcc --version | head -1)"
    echo "# variant $VARIANT; xorg-server SDK $(pkg-config --modversion xorg-server); libxen $(pkg-config --modversion xencontrol)"
    echo "# qubes-gui-agent-linux $(src_id "$AGENT_SRC")"
    echo "# qubes-gui-common $(src_id "$COMMON_SRC")"
    echo "# protocol offered by the agent: $(sed -n 's/^#define QUBES_GUID_PROTOCOL_VERSION_M\(AJOR\|INOR\) //p' "$COMMON_SRC/include/qubes-gui-protocol.h" | paste -sd.)"
    (cd "$OUT" && find . -type f -printf '%10s  %p\n' | sort -k2)
} > "$OUT.MANIFEST"
log "done; see $OUT.MANIFEST"
