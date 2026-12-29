#!/bin/bash
# Removes from dom0 what gvpool's install.sh has made. The template and the
# tor qube stay as they are.
set -euo pipefail
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"
YES=0
if [ "${1-}" = --yes ]; then YES=1; shift; fi
[ $# = 0 ] || die "usage: uninstall.sh [--yes]"
command -v qvm-prefs > /dev/null || die "this is not dom0 of Qubes OS"
stop_all
remove_old
# disposables that were killed are removed by Qubes itself, a moment later
for ((i = 0; i < 20; i++)); do
    [ -n "$(disposables "$GUI")$(disposables "$TOR")" ] || break
    sleep 0.5
done
for q in "$GUI" "$BACKEND" "$DVM" "$TOR"; do
    if exists "$q" && managed "$q"; then run qvm-remove --force "$q"; fi
done
for f in "$AUTOSTART" "$BIN/gvpool-manager" "$POLICY"; do
    if [ -e "$f" ] && grep -q "$FILE_MARK" "$f"; then run sudo rm -f "$f"; fi
done
for k in gvp-proxy gvp-tor; do
    if [ -e "$KERNELS/$k/vmlinuz" ]; then
        run sudo rm -f "$KERNELS/$k/vmlinuz"
        run sudo rmdir "$KERNELS/$k"
    fi
done
echo "Removed."
