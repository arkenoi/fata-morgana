#!/bin/bash
# Removes from dom0 what gvpool's install.sh has made. The template and the
# tor qube stay as they are.
set -euo pipefail
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"
YES=0
if [ "${1-}" = --yes ]; then YES=1; shift; fi
[ $# = 0 ] || die "usage: uninstall.sh [--yes]"
command -v qvm-prefs > /dev/null || die "this is not dom0 of Qubes OS"
mapfile -t PROXIES < <(proxies)
all=()
for q in "${PROXIES[@]}" "$BACKEND" "$DVM"; do
    if exists "$q" && managed "$q"; then all+=("$q"); fi
done
stop_all "${all[@]}"
for q in "${all[@]}"; do run qvm-remove --force "$q"; done
for f in "$AUTOSTART" "$MENU" "$BIN/gvpool-launch" "$BIN/gvpool-manager" "$POLICY"; do
    if [ -e "$f" ] && grep -q "$FILE_MARK" "$f"; then run sudo rm -f "$f"; fi
done
if [ -e "$KERNEL_DIR/vmlinuz" ]; then
    run sudo rm -f "$KERNEL_DIR/vmlinuz"
    run sudo rmdir "$KERNEL_DIR"
fi
echo "Removed."
