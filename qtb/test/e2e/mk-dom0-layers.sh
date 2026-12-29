#!/bin/bash
# Build the opt-in layers for the bench's dom0 (see "--dom0-layer" in
# ../xen-harness/run.sh).  Each is a gzip-compressed cpio archive appended to
# dom0's initramfs.
#
#   $E2E_IMG/dom0-gui.cpio.gz   what a GUI domain needs to show a qube's windows
#       Xvfb (the "screen"), xkbcomp + XKB data, Xlib locale data, setxkbmap, xrandr
#       qubes-guid 4.3.x, shmoverride.so, libqubes-pure   (build-dom0-gui.sh)
#       xdotool (input injection), qtb-xprobe (window wait, pattern check,
#       screenshots), xwininfo, xprop, xdpyinfo, xwd (debugging), qtb-clock, qtb-sockstry,
#       vchan-trace.so (logs a daemon's protocol handshake), crash-trace.so
#       (backtrace on a fatal signal)
#       python3.12 with its standard library (dom0 also plays the tor qube
#       in later tests)
#       /etc/qubes-release  (guid takes its dom0 code path only if it exists)
#       a stand-in label icon at the path R4.3 passes to guid
#
#   $E2E_IMG/dom0-r43.cpio.gz   release4.3 builds of what the base image
#       carries from the main branches: libvchan-xen, libqubesdb,
#       qubesdb-daemon/-cmd, libqrexec-utils, qrexec-daemon, qrexec-client
#       (build-qubes-r43.sh).  Same paths, so the layer replaces them.
#
#   $E2E_IMG/dom0-wm.cpio.gz    a window manager (openbox) with its theme and a
#       font, for tests with more than one window: it frames and places
#       windows and gives the focus, as dom0's does.  Goes on top of "gui";
#       only "qtb-e2e.sh --scenario everyday" uses it.
#
# Everything except the Qubes pieces is copied from this Ubuntu host; the
# package versions are recorded in $E2E_IMG/dom0-gui.packages and
# dom0-wm.packages.
set -euo pipefail
. "$(dirname "$0")/env.sh"
. "$HERE_E2E/lib-image.sh"

[ -f "$CORE_R43/MANIFEST" ] || "$HERE_E2E/build-qubes-r43.sh"
[ -f "$E2E_STAGE/dom0-gui.MANIFEST" ] || "$HERE_E2E/build-dom0-gui.sh"
"$HERE_E2E/build-tools.sh"          # a second or two: always, so that they are never stale
mkdir -p "$E2E_IMG"

# ---- layer "r43" ---------------------------------------------------------------------------
R="$E2E_IMG/dom0-r43-root"
rm -rf "$R"
mkdir -p "$R"
cp -a "$CORE_R43/dom0/." "$R/"
pack_layer "$R" "$E2E_IMG/dom0-r43.cpio.gz"
log "layer r43: $E2E_IMG/dom0-r43.cpio.gz ($(du -sh "$R" | cut -f1) unpacked)"

# ---- layer "gui" ---------------------------------------------------------------------------
R="$E2E_IMG/dom0-gui-root"
PKGS="$E2E_IMG/dom0-gui.packages"
rm -rf "$R" "$PKGS"
mkdir -p "$R"/{usr/bin,usr/lib,etc,var/lib/xkb,tmp/.X11-unix}
# libvchan-xen and libqubesdb are already in the base image (or in layer r43).
export IMAGE_LIBPATH="$CORE_R43/sysroot/usr/lib:$E2E_STAGE/dom0-gui/usr/lib"

X_PROGS=(/usr/bin/Xvfb /usr/bin/xdotool /usr/bin/setxkbmap /usr/bin/xrandr
         /usr/bin/xwininfo /usr/bin/xprop /usr/bin/xdpyinfo /usr/bin/xwd)
for b in "${X_PROGS[@]}"; do copy_elf "$R" "$b"; done
copy_xkb "$R"
# Xlib's locale tables.  Not optional: without them Xlib has no UTF-8
# converters in the C locale, Xutf8TextListToTextProperty() fails, and guid
# 4.3.21 (handle_wmname, which does not check the result) frees an
# uninitialised pointer and dies at the first window title it receives.
copy_tree "$R" /usr/share/X11/locale
install -D -m 0644 /usr/share/X11/XErrorDB "$R/usr/share/X11/XErrorDB"

# Qubes GUI daemon, at the paths build-dom0-gui.sh staged it.
cp -a "$E2E_STAGE/dom0-gui/." "$R/"
copy_elf "$R" "$E2E_STAGE/dom0-gui/usr/bin/qubes-guid" /usr/bin/qubes-guid
copy_elf "$R" "$E2E_STAGE/dom0-gui/usr/lib64/qubes-gui-daemon/shmoverride.so" \
    /usr/lib64/qubes-gui-daemon/shmoverride.so

# Test tools.
copy_elf "$R" "$E2E_STAGE/tools/usr/bin/qtb-xprobe" /usr/bin/qtb-xprobe
# qtb-sockstry only passes through dom0: the test copies it into the guest.
install -m 0755 "$E2E_STAGE/tools/usr/bin/qtb-clock" "$E2E_STAGE/tools/usr/bin/qtb-sockstry" "$R/usr/bin/"
install -m 0755 "$E2E_STAGE"/tools/usr/lib/vchan-trace.so "$E2E_STAGE"/tools/usr/lib/crash-trace.so \
    "$E2E_STAGE"/tools/usr/lib/mmap-trace.so "$R/usr/lib/"

# Python: the interpreter and the pure-Python standard library with its
# byte-code caches (compiling them on the emulated CPU would take seconds per
# start).  Left out: the C build configuration, tests, and GUI/IDE modules.
PY=/usr/bin/python3.12
PYLIB=/usr/lib/python3.12
copy_elf "$R" "$PY"
ln -sf python3.12 "$R/usr/bin/python3"
copy_tree "$R" "$PYLIB"
(cd "$R$PYLIB" && rm -rf config-* test idlelib tkinter turtledemo lib2to3 ensurepip pydoc_data \
    venv __phello__ sitecustomize.py)
for so in "$PYLIB"/lib-dynload/*.so; do copy_elf "$R" "$so"; done

# guid writes the dom0 keyboard layout to the qube's QubesDB only where
# /etc/qubes-release exists; the bench should take the same path as dom0.
echo "Qubes release 4.3 (bench stand-in)" > "$R/etc/qubes-release"

# R4.3 passes "-i /usr/share/icons/hicolor/128x128/devices/<label icon>.png".
# The real icons belong to qubes-artwork; a solid red square stands in, so
# that guid's PNG loading and _NET_WM_ICON code run as they do in dom0.
ICON="$R/usr/share/icons/hicolor/128x128/devices/appvm-red.png"
mkdir -p "$(dirname "$ICON")"
python3 -I - "$ICON" <<'PYEOF'
import struct, sys, zlib

def chunk(kind, data):
    body = kind + data
    return struct.pack(">I", len(data)) + body + struct.pack(">I", zlib.crc32(body))

size = 128
row = b"\x00" + bytes((0xCC, 0x00, 0x00, 0xFF)) * size          # filter byte + RGBA pixels
png = (b"\x89PNG\r\n\x1a\n"
       + chunk(b"IHDR", struct.pack(">IIBBBBB", size, size, 8, 6, 0, 0, 0))
       + chunk(b"IDAT", zlib.compress(row * size))
       + chunk(b"IEND", b""))
with open(sys.argv[1], "wb") as f:
    f.write(png)
PYEOF

record_versions "$PKGS" "${X_PROGS[@]}" /usr/bin/xkbcomp /usr/share/X11/xkb/rules/base "$PY" \
    /lib/x86_64-linux-gnu/libc.so.6 /lib/x86_64-linux-gnu/libX11.so.6 \
    /lib/x86_64-linux-gnu/libconfig.so.9 /lib/x86_64-linux-gnu/libnotify.so.4
pack_layer "$R" "$E2E_IMG/dom0-gui.cpio.gz"
log "layer gui: $E2E_IMG/dom0-gui.cpio.gz ($(du -h "$E2E_IMG/dom0-gui.cpio.gz" | cut -f1) packed, $(du -sh "$R" | cut -f1) unpacked)"

# ---- layer "wm" ----------------------------------------------------------------------------
R="$E2E_IMG/dom0-wm-root"
PKGS="$E2E_IMG/dom0-wm.packages"
rm -rf "$R" "$PKGS"
mkdir -p "$R"
copy_elf "$R" /usr/bin/openbox
copy_tree "$R" /etc/xdg/openbox
copy_tree "$R" /usr/share/themes/Clearlooks
# Title bars need a font and what fontconfig wants to know about it.
copy_tree "$R" /etc/fonts
copy_tree "$R" /usr/share/fontconfig
for f in DejaVuSans.ttf DejaVuSans-Bold.ttf; do
    install -D -m 0644 "/usr/share/fonts/truetype/dejavu/$f" "$R/usr/share/fonts/truetype/dejavu/$f"
done
record_versions "$PKGS" /usr/bin/openbox /usr/share/fonts/truetype/dejavu/DejaVuSans.ttf \
    /usr/share/fontconfig/conf.avail/10-hinting-slight.conf
pack_layer "$R" "$E2E_IMG/dom0-wm.cpio.gz"
log "layer wm:  $E2E_IMG/dom0-wm.cpio.gz ($(du -h "$E2E_IMG/dom0-wm.cpio.gz" | cut -f1) packed, $(du -sh "$R" | cut -f1) unpacked)"
