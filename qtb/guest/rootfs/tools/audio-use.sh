#!/bin/bash
# audio-use.sh URL - play sound in the browser, stop its sound server, restart it.
#
# Run by "tbrun.py --after" (tests/audio-check.sh).  URL is an address at which
# the canned SOCKS stub serves tools/audio-page.html, which plays for ten
# seconds after every click and reports how that went.  Each step appends
# lines "KEY VALUE" to $QTB_OUT/audio.txt:
#
#   daemons-<step>   the sound servers running then: a count
#   click-<n>        the page's report of the n-th click
#   daemon-pss-kb, daemon-uid, daemon-args, daemon-threads   of the first one
#   daemon-idle-ticks   CPU time (1/100 s) it took in ten seconds without sound
#
# Needs DISPLAY, QTB_WIN, QTB_OUT, QTB_CG and QTB_BROWSER_PID.
set -euo pipefail
[ $# = 1 ] || { echo "usage: audio-use.sh URL" >&2; exit 2; }
URL=$1
HERE=$(cd "$(dirname "$0")" && pwd)
R=$QTB_OUT/audio.txt
: > "$R"
clicks=0

daemons() {   # the pids of the sound servers of this browser session
    local p
    while read -r p; do
        # a process can end while this loop looks at it
        [ "$(cat "/proc/$p/comm" 2>/dev/null)" != pulseaudio ] || echo "$p"
    done < "$QTB_CG/cgroup.procs"
}

note_daemons() { echo "daemons-$1 $(daemons | wc -l)" >> "$R"; }

reports() { grep -c "\"stage\": \"$1\"" "$QTB_OUT/socks.jsonl" || true; }

wait_report() {   # wait_report STAGE COUNT SECONDS
    local i
    for ((i = 0; i < $3 * 4; i++)); do
        [ "$(reports "$1")" -lt "$2" ] || return 0
        sleep 0.25
    done
    echo "audio-use.sh: no report $1 number $2 within $3 s" >&2
    return 1
}

load() {   # load the page in the window QTB_WIN
    local before
    before=$(reports loaded)
    "$HERE/open-url.sh" "$URL" 1
    wait_report loaded $((before + 1)) 60
    eval "$(xdotool getwindowgeometry --shell "$QTB_WIN")"      # X Y WIDTH HEIGHT
    xdotool mousemove $((X + WIDTH / 2)) $((Y + HEIGHT / 2))
    sleep 1
}

click() {   # click, wait for the report
    clicks=$((clicks + 1))
    xdotool click 1
    wait_report audio "$clicks" 60
    echo "click-$clicks $(grep '"stage": "audio"' "$QTB_OUT/socks.jsonl" | tail -n 1 |
        python3 -c 'import json, sys; print(json.dumps(json.load(sys.stdin)["report"], sort_keys=True))')" >> "$R"
}

note_daemons idle
load
note_daemons page
click                                   # starts the server
note_daemons playing
first=$(daemons | head -n 1)
{
    echo "daemon-pss-kb $(awk '/^Pss:/ { print $2 }' "/proc/$first/smaps_rollup")"
    echo "daemon-uid $(awk '/^Uid:/ { print $2 }' "/proc/$first/status")"
    echo "daemon-args $(tr '\0' ' ' < "/proc/$first/cmdline")"
    echo "daemon-threads $(awk '/^Threads:/ { print $2 }' "/proc/$first/status")"
} >> "$R"
ticks() { awk '{ print $14 + $15 }' "/proc/$first/stat"; }
before=$(ticks)
sleep 10
echo "daemon-idle-ticks $(($(ticks) - before))" >> "$R"
click                                   # finds it running

kill -KILL "$first"                     # a server that died takes the sound along once
sleep 1
note_daemons killed
click
note_daemons respawned

# A restart of the browser: the old one ends, a new one starts in the same
# file system, with the same user and environment, while the server is there.
nsenter --target "$QTB_BROWSER_PID" --mount --ipc --net sleep 600 &
holder=$!
second=
trap 'kill $second "$holder" 2>/dev/null || true' EXIT
# It has to be inside before the browser, whose namespaces these are, ends.
for ((i = 0; i < 100; i++)); do
    [ "$(cat "/proc/$holder/comm")" != sleep ] || break
    sleep 0.1
done
mapfile -d '' -t envs < "/proc/$QTB_BROWSER_PID/environ"
old=$QTB_BROWSER_PID
kill -TERM "$old"
for ((i = 0; i < 200; i++)); do
    # tbrun.py collects its child only at the end: a zombie has ended
    grep -q '^State:.*Z' "/proc/$old/status" 2>/dev/null || { sleep 0.1; continue; }
    break
done
note_daemons browser-ended
env -i "${envs[@]}" "$(command -v nsenter)" --target "$holder" --mount --ipc --net \
    --wdns=/opt/tor-browser/Browser --setuid 1000 --setgid 1000 \
    ./firefox.real >> "$QTB_OUT/browser2.out" 2>&1 &
second=$!
echo "$second" > "$QTB_CG/cgroup.procs"
QTB_WIN=
for ((i = 0; i < 300; i++)); do
    for w in $(xdotool search --onlyvisible --name . 2>/dev/null); do
        WIDTH=0
        eval "$(xdotool getwindowgeometry --shell "$w" 2>/dev/null)"
        [ "$WIDTH" -le 200 ] || QTB_WIN=$w
    done
    [ -z "$QTB_WIN" ] || break
    sleep 0.2
done
sleep 8
export QTB_WIN
load
click
note_daemons restarted

# The server ends by itself when it has had no client for 20 s.
kill -TERM "$second"
wait "$second" || true
sleep 25
note_daemons unused
