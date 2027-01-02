#!/bin/bash
# run.sh BUILD OUT [CASE]: one window of Fata Morgana on a desktop like dom0's;
# scene.py does to it what a user does and looks at what both sides see.
# BUILD: what build.sh made. Needs no root.
#   DESKTOP     wayland: KWin with its Xwayland, on a pretended screen (the
#               default); x11: Xfce's window manager, as on Qubes 4.3
#   SCREENS, W, H, SCALE   the screens, side by side; W and H are their real pixels
#   ENLARGE     with a SCALE: who makes X's windows larger: programs (the default
#               of KDE) or system
#   LAYOUT      keyboard layout of dom0
#   BRIDGE, GRANTS   for CASE browser, see ../local.sh: the real backend, in place of a played one
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
BUILD=$(cd "$1" && pwd)
mkdir -p "$2"
OUT=$(cd "$2" && pwd)
CASE=${3:-all}
rm -f "$OUT"/*.{log,png,txt}
: "${DESKTOP:=wayland}" "${SCREENS:=1}" "${W:=1920}" "${H:=1080}" "${SCALE:=1}" "${LAYOUT:=us}" "${ENLARGE:=programs}"
PERCENT=$(awk "BEGIN { print $SCALE * 100 }")
export ENLARGE DESKTOP SCREENS W H SCALE LAYOUT BUILD
T=$(mktemp -d)
mkdir -p "$T"/{home/.config,run,vchan,shm,grants}
chmod 700 "$T/run"
export HOME=$T/home XDG_CONFIG_HOME=$T/home/.config XDG_RUNTIME_DIR=$T/run VCHAN_SOCKET_DIR=$T/vchan GVP_SHM=$T/shm GVP_GRANTS=$T/grants LC_ALL=C.UTF-8 KWIN_COMPOSE=Q XCURSOR_SIZE=24
export LD_LIBRARY_PATH=$BUILD T
[ -z "${GRANTS-}" ] || export GVP_GRANTS=$GRANTS BRIDGE
unset DISPLAY WAYLAND_DISPLAY
mkdir -p /run/qubes /var/log/qubes
# the pretended screen; what is on it can be photographed, and input goes in there
Xvfb -noreset -displayfd 5 -screen 0 "$((W * SCREENS))x${H}x24" 5> "$T/x" > /dev/null 2>&1 &
X=$!
trap 'kill $X 2> /dev/null; rm -rf "$T"' EXIT
for _ in $(seq 100); do [ -s "$T/x" ] && break; sleep 0.1; done
OUTER=:$(cat "$T/x")
export OUTER
if [ "$DESKTOP" = wayland ]; then
    python3 "$HERE/screens.py" "$OUTER" "$W" > "$T/screens" &
    for _ in $(seq 100); do [ -s "$T/screens" ] && break; sleep 0.1; done
fi
# guid wants to know where shmoverride is, for other kinds of pictures than ours
for i in $(seq 0 60); do [ -e "/run/qubes/shm.id.$i" ] || truncate -s 20M "/run/qubes/shm.id.$i"; done
scene="cd '$HERE' && timeout 100 python3 scene.py '$OUT' $CASE > '$OUT/result.txt' 2>&1"
if [ "$DESKTOP" = wayland ]; then
    printf '[Layout]\nLayoutList=%s\nUse=true\n' "$LAYOUT" > "$XDG_CONFIG_HOME/kxkbrc"
    printf '[KScreen]\nXwaylandClientsScale=%s\n' "$([ "$ENLARGE" = programs ] && echo true || echo false)" > "$XDG_CONFIG_HOME/kdeglobals"
    # KWin writes this when a screen's scale is changed, and reads it at its start
    [ "$ENLARGE" != programs ] || printf '[Xwayland]\nScale=%s\n' "$SCALE" > "$XDG_CONFIG_HOME/kwinrc"
    timeout 130 dbus-run-session -- kwin_wayland --xwayland --x11-display "$OUTER" --width "$((W * 100 / PERCENT))" --height "$((H * 100 / PERCENT))" --scale "$SCALE" \
        --output-count "$SCREENS" --no-lockscreen --no-global-shortcuts --exit-with-session "sh -c \"$scene\"" > "$OUT/kwin.log" 2>&1
else
    setxkbmap -display "$OUTER" -layout "$LAYOUT"
    DISPLAY=$OUTER timeout 130 dbus-run-session -- sh -c "xfwm4 --compositor=off > '$OUT/wm.log' 2>&1 & sleep 2; $scene"
fi
echo "== $DESKTOP $SCREENS x ${W}x$H, scale $SCALE by $ENLARGE, $LAYOUT, $CASE"
cat "$OUT/result.txt"
grep -q '^done$' "$OUT/result.txt" && ! grep -q '^FAIL' "$OUT/result.txt"
