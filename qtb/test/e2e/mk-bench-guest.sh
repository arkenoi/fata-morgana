#!/bin/bash
# Build the GUI bench guest: $E2E_IMG/guest-gui-<variant>.erofs
#
#   mk-bench-guest.sh [main|r43]      (default: main)
#
# A root file system for the qtb kernel (root=/dev/xvda, erofs, no initramfs)
# made from this Ubuntu host's userland:
#   busybox (static) as /bin/sh and for PID 1 (guest/init)
#   release4.3 qubesdb-daemon, qrexec-agent, libvchan      (build-qubes-r43.sh)
#   the Qubes GUI agent of the chosen variant with its Xorg drivers
#                                                          (build-guest-gui.sh)
#   the host's Xorg server, XKB data, xkbcomp, xmessage, xrandr
#   qtb-pattern, qtb-xprobe, qtb-clock, vchan-trace.so     (build-tools.sh)
#   bt (the bench's timestamp tool)
#
# This is the guest of the GUI experiment only, NOT the Tor Browser image.
# A test with another image needs none of this: see README.md.
set -euo pipefail
. "$(dirname "$0")/env.sh"
. "$XH/env.sh"
. "$HERE_E2E/lib-image.sh"

VARIANT="${1:-main}"
case "$VARIANT" in main|r43) ;; *) die "usage: $0 [main|r43]" ;; esac
GUI="$E2E_STAGE/guest-gui-$VARIANT"
[ -f "$CORE_R43/MANIFEST" ] || "$HERE_E2E/build-qubes-r43.sh"
[ -f "$GUI.MANIFEST" ] || "$HERE_E2E/build-guest-gui.sh" "$VARIANT"
"$HERE_E2E/build-tools.sh"          # a second or two: always, so that they are never stale
[ -x "$HARNESS/tools/bt" ] || die "no $HARNESS/tools/bt: build the bench first (../xen-harness/run.sh build)"
command -v mkfs.erofs > /dev/null || die "mkfs.erofs not found (package erofs-utils)"

ROOT="$E2E_IMG/guest-gui-$VARIANT-root"
OUT="$E2E_IMG/guest-gui-$VARIANT.erofs"
PKGS="$E2E_IMG/guest-gui-$VARIANT.packages"
rm -rf "$ROOT" "$PKGS"
mkdir -p "$ROOT"/{proc,sys,dev,run,tmp,root,home/user,etc/qubes-rpc,etc/X11,var/lib} \
         "$ROOT"/usr/{bin,sbin,lib,lib64}
# Merged /usr as on the host, so that host paths reported by ldd fit.
for d in bin sbin lib lib64; do ln -s "usr/$d" "$ROOT/$d"; done
# The image is mounted read-only; these are written at run time.
ln -s ../run "$ROOT/var/run"
ln -s ../run/log "$ROOT/var/log"

# ---- busybox -------------------------------------------------------------------------------
BB="$(command -v busybox)"
file -L "$BB" | grep -q 'statically linked' || die "$BB is not static (package busybox-static)"
install -m 0755 "$BB" "$ROOT/usr/bin/busybox"
for a in $("$BB" --list); do
    [ -e "$ROOT/usr/bin/$a" ] || ln -s busybox "$ROOT/usr/bin/$a"
done

copy_glibc_extras "$ROOT"

# ---- Qubes agents --------------------------------------------------------------------------
export IMAGE_LIBPATH="$CORE_R43/sysroot/usr/lib:$CORE_R43/guest/usr/lib:$GUI/usr/lib"
cp -a "$CORE_R43/guest/." "$ROOT/"
for b in usr/bin/qubesdb-cmd usr/bin/qubesdb-daemon usr/lib/qubes/qrexec-agent usr/bin/qrexec-client-vm; do
    copy_elf "$ROOT" "$CORE_R43/guest/$b" "/$b"
done
cp -a "$GUI/." "$ROOT/"
copy_elf "$ROOT" "$GUI/usr/bin/qubes-gui" /usr/bin/qubes-gui
for m in drivers/dummyqbs_drv.so drivers/qubes_drv.so; do
    copy_elf "$ROOT" "$GUI/usr/lib/xorg/modules/$m" "/usr/lib/xorg/modules/$m"
done
copy_elf "$ROOT" "$GUI/usr/lib/libxf86-qubes-common.so" /usr/lib/libxf86-qubes-common.so

# ---- X server and clients ------------------------------------------------------------------
# The server binary itself (not the /usr/bin/Xorg wrapper script) and the
# modules the agent's configuration loads: glamoregl by name, glx by default.
copy_elf "$ROOT" /usr/lib/xorg/Xorg
copy_elf "$ROOT" /usr/lib/xorg/modules/libglamoregl.so
copy_elf "$ROOT" /usr/lib/xorg/modules/extensions/libglx.so
install -m 0644 /usr/lib/xorg/protocol.txt "$ROOT/usr/lib/xorg/protocol.txt"
copy_xkb "$ROOT"
# Where a root X server writes the compiled keymap (others use /tmp).
rmdir "$ROOT/var/lib/xkb"
ln -s ../../run/xkb "$ROOT/var/lib/xkb"
X_PROGS=(/usr/bin/xmessage /usr/bin/xrandr /usr/bin/xdpyinfo /usr/bin/xwininfo /usr/bin/xprop)
for b in "${X_PROGS[@]}"; do copy_elf "$ROOT" "$b"; done
# Xlib's locale tables: Xt programs ask for them even in the C locale.
mkdir -p "$ROOT/usr/share/X11/locale"
cp -a /usr/share/X11/locale/{locale.alias,locale.dir,compose.dir,C,en_US.UTF-8,iso8859-1} \
    "$ROOT/usr/share/X11/locale/"
cp -a /usr/share/X11/XErrorDB "$ROOT/usr/share/X11/"

# ---- test tools ----------------------------------------------------------------------------
for t in qtb-pattern qtb-xprobe; do copy_elf "$ROOT" "$E2E_STAGE/tools/usr/bin/$t" "/usr/bin/$t"; done
install -m 0755 "$E2E_STAGE/tools/usr/bin/qtb-clock" "$HARNESS/tools/bt" "$ROOT/usr/bin/"
install -m 0755 "$E2E_STAGE/tools/usr/lib/vchan-trace.so" "$ROOT/usr/lib/vchan-trace.so"

# ---- configuration -------------------------------------------------------------------------
install -m 0755 "$HERE_E2E/guest/init" "$ROOT/usr/sbin/init"
install -m 0755 "$HERE_E2E/guest/qubes-run-xorg" "$ROOT/usr/bin/qubes-run-xorg"
install -m 0755 "$HERE_E2E/guest/qubes.SetMonitorLayout" "$ROOT/etc/qubes-rpc/qubes.SetMonitorLayout"
# Users of DESIGN.md section 3; the default user is not in group qubes.
cat > "$ROOT/etc/passwd" <<'EOP'
root:x:0:0:root:/root:/bin/sh
qtbx:x:990:990:X server:/run/qtb/xorg:/bin/false
user:x:1000:1000:user:/home/user:/bin/sh
EOP
cat > "$ROOT/etc/group" <<'EOP'
root:x:0:
qubes:x:98:qtbx
qtbx:x:990:
user:x:1000:
EOP
echo 'export PATH=/usr/sbin:/usr/bin:/sbin:/bin' > "$ROOT/etc/profile"
echo "$VARIANT" > "$ROOT/etc/qtb-e2e-variant"

record_versions "$PKGS" /usr/lib/xorg/Xorg /usr/lib/xorg/modules/libglamoregl.so "${X_PROGS[@]}" \
    /usr/bin/xkbcomp /usr/share/X11/xkb/rules/base "$BB" /lib/x86_64-linux-gnu/libc.so.6 \
    /lib/x86_64-linux-gnu/libX11.so.6 /lib/x86_64-linux-gnu/libxengnttab.so.1

# Uncompressed: readable by any kernel with erofs, and the bench disk is RAM-backed anyway.
rm -f "$OUT"
mkfs.erofs -T 0 --all-root "$OUT" "$ROOT" > "$E2E_LOGS/mkfs-guest-gui-$VARIANT.log" 2>&1 ||
    { tail -5 "$E2E_LOGS/mkfs-guest-gui-$VARIANT.log" >&2; die "mkfs.erofs failed"; }
log "guest image: $OUT ($(du -h "$OUT" | cut -f1), $(du -sh "$ROOT" | cut -f1) unpacked, $(grep -m1 qubes-gui-agent-linux "$GUI.MANIFEST"))"
