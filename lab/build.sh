#!/bin/bash
# build.sh <liteqube checkout with both changes> <output>
set -e
W=$(mktemp -d); cd "$(dirname "$0")"; HERE=$PWD
S="$1/2.Network/default.first/debian-core"
mkdir -p $W/usr/lib/systemd/system $W/usr/lib/sysusers.d $W/usr/share/dbus-1/system.d
cp -r "$S/lib/systemd/system/wpa_supplicant.service.d" "$S/lib/systemd/system/NetworkManager.service.d" $W/usr/lib/systemd/system/
cp "$S/usr/lib/sysusers.d/liteqube-wpa.conf" $W/usr/lib/sysusers.d/; cp "$S/usr/share/dbus-1/system.d/liteqube-wpa.conf" $W/usr/share/dbus-1/system.d/
chmod -R u=rwX,go=rX $W/usr
{ cat outside.sh; echo '#INSIDE'; cat inside.sh; echo '#FILES'; cd $W; find usr -type f | sort | tar -c --owner=0 --group=0 --mtime=@0 -T - | base64; } >"$2"
bash -n $HERE/inside.sh; bash -n $HERE/outside.sh; chmod +x "$2"
