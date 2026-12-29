#!/bin/sh
# open-tabs.sh SECONDS URL... - open each URL in a new tab, the way a user does.
#
# Run by "tbrun.py --after" once the browser sits idle.  For every URL: a new
# tab (Ctrl+T, which puts the cursor into the address bar), the URL typed,
# Return, SECONDS of waiting.  Before the first tab and after each wait one
# memory sample (tools/memsample.py) is appended to QTB_OUT/memsamples.jsonl,
# labelled "idle", "tab-1", "tab-2", ...; the moment Return is pressed is
# noted there too, as "go-1", "go-2", ...
#
# Needs DISPLAY, QTB_WIN, QTB_OUT and QTB_CG (and uses QTB_MEMCG) as tbrun.py
# sets them.  The script goes on when a tab fails to load or the browser
# dies: what the samples and the SOCKS stub's log then show is the result.
set -u
[ $# -ge 2 ] || { echo "usage: open-tabs.sh SECONDS URL..." >&2; exit 2; }
wait=$1
shift
here=$(dirname "$0")

sample() {
    python3 "$here/memsample.py" "$1" >> "$QTB_OUT/memsamples.jsonl"
}

: > "$QTB_OUT/memsamples.jsonl"
# No window manager on the test display: give the window the focus by hand.
xdotool windowfocus "$QTB_WIN"
sleep 0.5
sample idle
n=0
for url in "$@"; do
    n=$((n + 1))
    xdotool key --clearmodifiers ctrl+t
    sleep 1
    xdotool type --delay 10 "$url"
    sleep 0.5
    xdotool key --clearmodifiers Return
    python3 "$here/memsample.py" --mark "go-$n" >> "$QTB_OUT/memsamples.jsonl"
    sleep "$wait"
    sample "tab-$n"
done
