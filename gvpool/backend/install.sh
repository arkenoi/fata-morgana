#!/bin/sh
# Installs the backend into a template (Debian or Fedora with the Qubes
# agents). Run as root in the template, from the unpacked bundle:
#   sh install.sh [--remove]
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
DESTDIR=${DESTDIR:-}
LIB=$DESTDIR/usr/lib/gvpool
UNIT=$DESTDIR/etc/systemd/system/gvpool.service
CALL=$DESTDIR/etc/qubes-rpc/gvp.Display
CONF=$DESTDIR/etc/qubes/rpc-config/gvp.Display
MENU=$DESTDIR/usr/share/applications/tor-browser.desktop
SAFER=$DESTDIR/usr/share/applications/tor-browser-safer.desktop
# Without this, Qubes would hand the backend all spare memory; dom0 sets its size.
QUIET=$DESTDIR/etc/systemd/system/qubes-meminfo-writer.service.d/gvpool.conf
ICON=$DESTDIR/usr/share/pixmaps/fata-morgana.svg
WANT=$DESTDIR/etc/systemd/system/multi-user.target.wants/gvpool.service
CLOCK=$DESTDIR/etc/systemd/system/gvpool-clock.timer
SWAP=$DESTDIR/etc/systemd/system/gvpool-swap.service

[ "$(id -u)" = 0 ] || { echo "install.sh: run as root" >&2; exit 1; }
# SELinux, which Fedora has and Debian has not
policy() { [ -z "$DESTDIR" ] && [ -e /etc/selinux/config ] && command -v semodule > /dev/null; }
rm -rf "$LIB.new"
if [ "${1:-}" = --remove ]; then
    if [ -e "$LIB/gvpool.cil" ] && policy; then semodule -r gvpool || true; fi
    rm -rf "$LIB" "$UNIT" "$CALL" "$CONF" "$WANT" "$MENU" "$SAFER" "$ICON" "$QUIET" "$CLOCK" "$SWAP"
    echo "removed"
    exit 0
fi
[ -e "$HERE/lib/root.erofs" ] || { echo "install.sh: $HERE is not the unpacked bundle" >&2; exit 1; }
grep -q '^qubes:' "$DESTDIR/etc/group" || { echo "install.sh: this qube has no group qubes" >&2; exit 1; }
[ -x "$DESTDIR/usr/bin/qrexec-client-vm" ] || { echo "install.sh: this qube has no qrexec agent (Debian: qubes-core-qrexec, Fedora: qubes-core-agent-qrexec)" >&2; exit 1; }
mkdir -p "$(dirname "$UNIT")" "$(dirname "$CALL")" "$(dirname "$CONF")" "$(dirname "$WANT")" "$(dirname "$MENU")" "$(dirname "$ICON")" "$(dirname "$QUIET")" "$DESTDIR/usr/lib"
# not -a: the files are root's, and not marked as what was unpacked in a home directory
cp -dR --preserve=mode,timestamps "$HERE/lib" "$LIB.new"
rm -rf "$LIB"
mv "$LIB.new" "$LIB"
install -m 0644 "$HERE/gvpool.service" "$UNIT"
install -m 0644 "$HERE/gvpool-clock.timer" "$CLOCK"
install -m 0644 "$HERE/gvpool-swap.service" "$SWAP"
install -m 0644 "$HERE/rpc-config/gvp.Display" "$CONF"
install -m 0644 "$HERE/tor-browser.desktop" "$MENU"
install -m 0644 "$HERE/tor-browser-safer.desktop" "$SAFER"
install -m 0644 "$HERE/fata-morgana.svg" "$ICON"
cat > "$QUIET" <<'E'
[Service]
ExecCondition=/bin/sh -c '! /usr/bin/qubesdb-read -q /vm-config/gvp-pool > /dev/null'
E
ln -sfn /run/gvpool/display.sock "$CALL"
ln -sfn ../gvpool.service "$WANT"
# Fedora's policy lets systemd start only what is marked as a program, and
# lets only those that are started so run a browser's compiled JavaScript.
# Files below /usr/lib count as libraries, so there is a rule for these, which
# also holds when the template's files are marked anew.
if policy; then
    echo '(filecon "/usr/lib/gvpool(/.*)?" any (system_u object_r bin_t ((s0) (s0))))' > "$LIB/gvpool.cil"
    semodule -i "$LIB/gvpool.cil" && restorecon -RF "$LIB" ||
        echo "install.sh: no rule for SELinux could be added; if it is in use, the backend will not start" >&2
fi
echo "installed; shut this template down, then run install.sh of the dom0 bundle in dom0"
