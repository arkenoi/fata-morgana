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
# SELinux, which Fedora has and Debian has not. In the bundle's directory selinux
# are the policy, which also marks the files below /usr/lib/gvpool and /run/gvpool,
# and gvpool-call, which only the policy needs.
policy() { [ -z "$DESTDIR" ] && [ -e /etc/selinux/config ] && { command -v semodule > /dev/null || [ -e /sys/fs/selinux/enforce ]; }; }
rm -rf "$LIB.new"
if [ "${1:-}" = --remove ]; then
    if [ -e "$LIB/gvpool.cil" ] && policy; then
        semodule -r gvpool || echo "*** install.sh: SELinux' module gvpool is still there; remove it with: semodule -r gvpool" >&2
    fi
    rm -rf "$LIB" "$UNIT" "$CALL" "$CONF" "$WANT" "$MENU" "$SAFER" "$ICON" "$QUIET" "$CLOCK" "$SWAP"
    echo "removed"
    exit 0
fi
[ -e "$HERE/lib/root.erofs" ] || { echo "install.sh: $HERE is not the unpacked bundle" >&2; exit 1; }
grep -q '^qubes:' "$DESTDIR/etc/group" || { echo "install.sh: this qube has no group qubes" >&2; exit 1; }
[ -x "$DESTDIR/usr/bin/qrexec-client-vm" ] || { echo "install.sh: this qube has no qrexec agent (Debian: qubes-core-qrexec, Fedora: qubes-core-agent-qrexec)" >&2; exit 1; }
# First of all, so that nothing has been replaced yet if it fails: without its
# policy the backend would not start, or not be confined.
if policy && ! semodule -i "$HERE/selinux/gvpool.cil"; then
    cat >&2 <<'E'

*** SELINUX HAS NOT TAKEN FATA MORGANA'S POLICY (gvpool.cil); why, stands above.
*** NOTHING HAS BEEN INSTALLED OR CHANGED.

E
    exit 1
fi
mkdir -p "$(dirname "$UNIT")" "$(dirname "$CALL")" "$(dirname "$CONF")" "$(dirname "$WANT")" "$(dirname "$MENU")" "$(dirname "$ICON")" "$(dirname "$QUIET")" "$DESTDIR/usr/lib"
# not -a: the files are root's, and not marked as what was unpacked in a home directory
cp -dR --preserve=mode,timestamps "$HERE/lib" "$LIB.new"
if policy; then cp --preserve=mode,timestamps "$HERE"/selinux/* "$LIB.new/"; fi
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
if policy && ! restorecon -RF "$LIB"; then
    echo "*** install.sh: SELinux' marks could not be set on $LIB: THE BACKEND WILL NOT START" >&2
    exit 1
fi
echo "installed; shut this template down, then run install.sh of the dom0 bundle in dom0"
