#!/bin/sh
# probe-input.sh URL - load the probe page and give it a user's input.
#
# Run by "tbrun.py --after" (or by tools/stockrun.sh) once the browser sits
# idle.  Types URL into the address bar (see open-url.sh for why not on the
# command line), waits until the page (tools/probe-page.html) has reported its
# last stage before input, then presses the keys, turns the wheel and clicks
# into the page, which is the gesture that lets it play sound, and waits for
# the three stages that follow.  The page's reports are the log of the canned
# SOCKS stub, $QTB_OUT/socks.jsonl.
#
# Needs DISPLAY, QTB_WIN (the browser's window) and QTB_OUT.
set -eu
[ $# = 1 ] || { echo "usage: probe-input.sh URL" >&2; exit 2; }

stage() {   # stage NAME SECONDS: wait for that report
    n=$(($2 * 4))
    while [ "$n" -gt 0 ]; do
        ! grep -q "\"stage\": \"$1\"" "$QTB_OUT/socks.jsonl" || return 0
        n=$((n - 1))
        sleep 0.25
    done
    echo "probe-input.sh: the page did not report stage $1 within $2 s" >&2
    return 1
}

# Focus given by hand: there may be no window manager on the test display.
xdotool windowfocus "$QTB_WIN"
sleep 0.5
xdotool key ctrl+l
sleep 0.5
xdotool type --delay 10 "$1"
sleep 0.5
xdotool key Return
stage ready 120
sleep 0.5

eval "$(xdotool getwindowgeometry --shell "$QTB_WIN")"   # X Y WIDTH HEIGHT
for k in a shift+b z semicolon 1 KP_1 Left Super_L; do
    xdotool key "$k"
    sleep 0.1
done
# Into the lower part of the page, clear of its input field.
xdotool mousemove $((X + WIDTH / 2)) $((Y + HEIGHT - 200))
sleep 0.2
for button in 5 4 1; do                                  # wheel down, wheel up, click
    xdotool click "$button"
    sleep 0.3
done
stage events 60
