#!/bin/bash
# Experiment 6: what does Tor Browser NOT need?
#
# R0 is the root directory built by mkroot.py from the strace closure (the
# browser is known to start in it).  Each variant is a hard-linked copy of R0
# with one group of files deleted; the browser is started in it (chroot, real
# ENOENT for the removed files) with an already-initialised profile and the
# fingerprint probe page (tools/probe-page.html) as its only tab.
# 06-summarise.py then compares every variant with the unmodified R0:
# started?, new stderr lines, screenshot pixel difference, and which values a
# web page can read changed.
#
#   exp/06-removal.sh            # all variants
#   exp/06-removal.sh no-gl ...  # only the named ones
set -u
T="$(cd "$(dirname "$0")/.." && pwd)"
B="${TBPROBE_BUILD:-$(dirname "${QTB_BUILD:-$HOME/.cache/qtb-build}")/tbprobe}"
R0="$B/roots/R0"
SEED="${SEED:-/dev/shm/tbprobe-prof/later}"
PURL="http://$(printf 'p%.0s' {1..55})d.onion/"
LIB=usr/lib/x86_64-linux-gnu

run() {  # run NAME ROOT [extra tbprobe args]
  local name=$1 root=$2; shift 2
  python3 "$T/tbprobe.py" run --label "r6-$name" --chroot "$root" \
    --socks unix --socks-mode canned --socks-page "$T/probe-page.html" --arg "$PURL" \
    --env TOR_PROVIDER=none --env TOR_SOCKS_IPC_PATH=@SOCKS_UNIX@ \
    --profile-template "$SEED" --template-keep-mtime \
    --idle 0 --settle 8 --timeout 45 --no-window-ok 15 "$@" 2>&1 | tail -1 | cut -c1-200
}

variant() {  # variant NAME "glob glob ..." [extra tbprobe args]
  local name=$1 globs=$2; shift 2
  if [ ${#WANT[@]} -gt 0 ] && [[ " ${WANT[*]} " != *" $name "* ]]; then return; fi
  local root="$B/roots/v-$name"
  rm -rf "$root"; cp -al "$R0" "$root"
  ( cd "$root" && for g in $globs; do rm -rf -- $g; done )
  echo "== $name: removed [$globs]"
  run "$name" "$root" "$@"
  rm -rf "$root"
}
WANT=("$@")

# four starts in the unmodified root: the run-to-run noise floor
for b in baseline baseline-2 baseline-3 baseline-4; do variant $b ""; done
variant no-dbus-binaries "usr/bin/dbus-launch usr/bin/dbus-daemon usr/share/dbus-1 etc/dbus-1"
variant no-machine-id "var/lib/dbus/machine-id etc/machine-id"
variant no-dbus-at-all "usr/bin/dbus-launch usr/bin/dbus-daemon usr/share/dbus-1 etc/dbus-1 var/lib/dbus" --env DBUS_SESSION_BUS_ADDRESS=disabled:
variant no-pulse "$LIB/libpulse* $LIB/pulseaudio"
variant no-alsa-data "usr/share/alsa etc/alsa etc/asound.conf"
variant no-gl "$LIB/libGL* $LIB/libEGL* $LIB/libgallium* $LIB/libLLVM* $LIB/dri $LIB/libdrm* $LIB/libgbm* $LIB/libglapi* usr/share/drirc.d usr/share/glvnd etc/glvnd $LIB/libvulkan* etc/vulkan usr/share/vulkan"
variant no-ffmpeg "$LIB/libavcodec* $LIB/libavutil* $LIB/libswresample*"
variant no-gsettings-schemas "usr/share/glib-2.0"
variant no-gio-modules "$LIB/gio"
variant no-icon-themes "usr/share/icons usr/share/pixmaps"
variant no-gdk-pixbuf-loaders "$LIB/gdk-pixbuf-2.0"
variant no-gtk-modules "$LIB/gtk-3.0 etc/gtk-3.0"
variant no-atk-bridge "$LIB/libatk-bridge* $LIB/libatspi*"
variant no-locale-data "usr/lib/locale usr/share/locale etc/locale.alias $LIB/gconv"
variant no-locale-data-LANG "usr/lib/locale usr/share/locale etc/locale.alias $LIB/gconv" --env LANG=en_US.UTF-8
variant no-fontconfig-conf "etc/fonts usr/share/fontconfig"
variant no-system-fonts "usr/share/fonts usr/local/share/fonts var/cache/fontconfig"
variant no-fonts-no-conf "etc/fonts usr/share/fontconfig usr/share/fonts usr/local/share/fonts var/cache/fontconfig"
variant no-mime "usr/share/mime etc/mime.types usr/share/applications"
variant no-resolver-conf "etc/resolv.conf etc/host.conf etc/nsswitch.conf etc/hosts"
variant no-localtime "etc/localtime usr/share/zoneinfo"
variant no-ld-cache "etc/ld.so.cache etc/ld.so.conf etc/ld.so.conf.d"
variant no-os-release "etc/os-release usr/lib/os-release"
variant no-xdg "etc/xdg"
variant no-sysfs "" --chroot-no sys
variant no-procfs "" --chroot-no proc
variant plain-chroot "" --chroot-mode chroot
variant no-libasound "$LIB/libasound.so*"
variant no-libdbus "$LIB/libdbus-1.so*"

# /etc/passwd variants need edited files rather than deletions
passwd_variant() {
  local name=$1; shift
  if [ ${#WANT[@]} -gt 0 ] && [[ " ${WANT[*]} " != *" $name "* ]]; then return; fi
  local root="$B/roots/v-$name"
  rm -rf "$root"; cp -al "$R0" "$root"
  "$@" "$root"
  echo "== $name"
  run "$name" "$root"
  rm -rf "$root"
}
only_root() { rm -f "$1/etc/passwd" "$1/etc/group"; echo 'root:x:0:0:root:/root:/bin/sh' > "$1/etc/passwd"; echo 'root:x:0:' > "$1/etc/group"; }
no_files()  { rm -f "$1/etc/passwd" "$1/etc/group" "$1/etc/nsswitch.conf"; }
passwd_variant passwd-without-user only_root
passwd_variant no-passwd-file no_files
