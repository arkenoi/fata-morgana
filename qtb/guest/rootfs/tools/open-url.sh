#!/bin/sh
# open-url.sh URL [SECONDS [RELOAD_SECONDS]] - load a page the way a user does.
#
# Run by "tbrun.py --after" once the browser sits idle: focuses the address
# bar, types the URL, presses Return and waits SECONDS (default 10) for the
# page to finish.  With RELOAD_SECONDS it then reloads the page (F5) and
# waits that long again.  Needs DISPLAY and QTB_WIN (the browser's window).
#
# Tests load the probe page this way rather than by naming it on the command
# line: a browser whose extension storage is new (every boot of the image)
# blocks the scripts of a page that loads while NoScript is still starting,
# so a command-line URL would sometimes be rendered without its scripts.
#
# The reload is for comparisons of what the page reports: the first load
# happens in a content process that is created for it, and the page's script
# can run before that process has been given the window's size (seen once:
# an inner size of 533x47 in a 1400x900 window).  The reports of the reload
# come from a page laid out at the final size.
set -eu
[ $# -ge 1 ] || { echo "usage: open-url.sh URL [SECONDS [RELOAD_SECONDS]]" >&2; exit 2; }

# No window manager on the test display: give the window the focus by hand.
xdotool windowfocus "$QTB_WIN"
sleep 0.5
xdotool key --clearmodifiers ctrl+l
sleep 0.5
xdotool type --delay 10 "$1"
sleep 0.5
xdotool key --clearmodifiers Return
sleep "${2:-10}"
if [ $# -ge 3 ]; then
    xdotool key --clearmodifiers F5
    sleep "$3"
fi
