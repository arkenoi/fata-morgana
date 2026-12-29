#!/bin/bash
# setup.sh - prepare the Tor Browser probe from scratch (idempotent, run as root).
#
#   1. unprivileged user (Tor Browser's start script refuses uid 0)
#   2. extract the verified tarball into $TBPROBE_BUILD/dist  (root-owned,
#      world-readable: this is the "read-only installation")
#   3. a second, user-owned copy in $TBPROBE_BUILD/rw for the tests that run
#      the stock start-tor-browser script (it writes next to itself)
#   4. unpack both omni.ja archives for source reading
#   5. bind-mount $TBPROBE_BUILD at $TBPROBE_MOUNT: the build directory may
#      lie below a directory of mode 0700, where the unprivileged user could
#      not reach the tree.  (One bind mount in the global namespace; undo with
#      `umount $TBPROBE_MOUNT`.)
#   6. compile the two X helpers
#
# Environment (the defaults follow the project's build variables, DESIGN.md
# section 11):
QTB_BUILD="${QTB_BUILD:-$HOME/.cache/qtb-build}"
TBPROBE_BUILD="${TBPROBE_BUILD:-$(dirname "$QTB_BUILD")/tbprobe}"
TBPROBE_TARBALL="${TBPROBE_TARBALL:-${QTB_DL:-$QTB_BUILD/dl}/tor-browser-linux-x86_64-16.0.4.tar.xz}"
TBPROBE_MOUNT="${TBPROBE_MOUNT:-/opt/tbprobe}"
TBPROBE_USER="${TBPROBE_USER:-tbuser}"
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"

id "$TBPROBE_USER" >/dev/null 2>&1 || useradd -m -s /bin/bash "$TBPROBE_USER"

mkdir -p "$TBPROBE_BUILD"/{dist,rw,logs,omni/gre,omni/browser,bin}
chmod 755 "$TBPROBE_BUILD" "$TBPROBE_BUILD/logs"
if [ ! -x "$TBPROBE_BUILD/dist/tor-browser/Browser/firefox.real" ]; then
  tar -C "$TBPROBE_BUILD/dist" -xJf "$TBPROBE_TARBALL"
  chmod -R a+rX "$TBPROBE_BUILD/dist"
fi
if [ ! -d "$TBPROBE_BUILD/rw/tor-browser" ]; then
  cp -a "$TBPROBE_BUILD/dist/tor-browser" "$TBPROBE_BUILD/rw/"
  chown -R "$TBPROBE_USER:" "$TBPROBE_BUILD/rw"
fi
if [ ! -d "$TBPROBE_BUILD/omni/gre/modules" ]; then
  # omni.ja is a zip with a non-standard layout; unzip copes (and warns)
  (cd "$TBPROBE_BUILD/omni/gre" && unzip -q -o "$TBPROBE_BUILD/dist/tor-browser/Browser/omni.ja" || true)
  (cd "$TBPROBE_BUILD/omni/browser" && unzip -q -o "$TBPROBE_BUILD/dist/tor-browser/Browser/browser/omni.ja" || true)
fi
mkdir -p "$TBPROBE_MOUNT"
mountpoint -q "$TBPROBE_MOUNT" || mount --bind "$TBPROBE_BUILD" "$TBPROBE_MOUNT"

gcc -O2 -o "$TBPROBE_BUILD/bin/xwatch" "$HERE/xwatch.c" -lX11
gcc -O2 -o "$TBPROBE_BUILD/bin/xclose" "$HERE/xclose.c" -lX11

echo "ok: install at $TBPROBE_MOUNT/dist/tor-browser/Browser, user $TBPROBE_USER"
"$TBPROBE_MOUNT/dist/tor-browser/Browser/firefox.real" --version 2>/dev/null || true
