#!/bin/bash
# audio-check.sh - pages find an audio device that works, and only then is
# there a sound server (DESIGN.md section 5, "Sound").
#
# In the pruned root (stages 10-base and 50-tb of this variant) the browser
# loads tools/audio-page.html, which plays into an AudioContext for ten
# seconds after every click, while tools/audio-use.sh watches the processes:
#
#   - no sound server runs while the browser sits idle on about:tor (the
#     state of a preloaded qube), nor after a page without sound has loaded
#   - the first click starts one, as user 1000; resume() settles within a
#     second, the state is "running" and the clock of the device keeps real
#     time within 3 %
#   - a second click uses the same server
#   - after the server was killed, the next click starts another
#   - sound works in a new browser that takes the place of an old one in the
#     same file system, as after a restart from its menu
#   - the server ends by itself 20 s after the last browser has gone (in the
#     guest the end of the session ends everything at once)
#   - control: with the server's program hidden, resume() does not settle in
#     15 s, so the page can tell the difference
#
# Native run on this machine.  About 4 minutes.
set -euo pipefail
# shellcheck source-path=SCRIPTDIR source=../lib/common.sh
. "$(dirname "$0")/../lib/common.sh"
need_root
need_tools python3 xdotool nsenter setpriv

V=$RB/$VARIANT
W=$V/audio-check
[ -d "$V/50-tb" ] || die "missing $V/50-tb (run steps/60-stage-tb.sh)"
rm -rf "$W"
mkdir -p "$W"
AUDIO_PAGE=$ROOTFS_SRC/tools/audio-page.html
root=(--lower "$V/50-tb" --lower "$V/10-base" --socks canned --page "$AUDIO_PAGE" --idle 20)

tbrun "audio-$VARIANT" "$W/sound" "${root[@]}" --kill \
    --after "$ROOTFS_SRC/tools/audio-use.sh $PROBE_URL" >/dev/null
cat "$W/sound/audio.txt"

tbrun "audio-$VARIANT-control" "$W/control" "${root[@]}" --mask "$ROOTFS_SRC/config/masks/no-sound.txt" \
    --after "$ROOTFS_SRC/tools/open-url.sh $PROBE_URL 4; xdotool mousemove 500 400 click 1; sleep 28" >/dev/null

python3 - "$W/sound/audio.txt" "$W/control/socks.jsonl" <<'PY'
import json
import sys

seen = dict(line.rstrip("\n").split(" ", 1) for line in open(sys.argv[1]))
bad = 0


def expect(what, ok):
    global bad
    print("%s: %s" % ("ok" if ok else "FAIL", what))
    bad += not ok


for step, count, what in (
        ("idle", 0, "no sound server while the browser sits idle"),
        ("page", 0, "none after a page has loaded"),
        ("playing", 1, "one after the first click"),
        ("killed", 0, "none after it was killed"),
        ("respawned", 1, "a new one after the next click"),
        ("restarted", 1, "one after a click in the restarted browser"),
        ("unused", 0, "none 25 s after the browser has ended")):
    got = seen.get("daemons-" + step)
    expect("%s (%s)" % (what, got), got == str(count))
expect("it runs as user 1000", seen.get("daemon-uid") == "1000")
for n in range(1, 5):
    r = json.loads(seen.get("click-%d" % n, "{}"))
    expect("click %d: state %s after %s ms, rate %s" % (n, r.get("state"), r.get("resume_ms"), r.get("rate")),
           r.get("state") == "running" and 0 <= r["resume_ms"] < 1000 and abs(r["rate"] - 1) <= 0.03)
control = [json.loads(line).get("report") or {} for line in open(sys.argv[2])]
control = [r for r in control if r.get("stage") == "audio"]
expect("control without the server: %s" % control,
       len(control) == 1 and control[0]["resume_ms"] == -1 and control[0]["rate"] == 0)
sys.exit(bad != 0)
PY
echo "PASS: sound works, on demand only ($VARIANT)"
