#!/bin/bash
# probe-parity.sh - can a web page tell this browser from a stock one?
#
# Loads the probe page (tools/probe-page.html: about 550 values, among them
# fonts, text and canvas metrics, WebGL, codecs, media, sound, screen,
# navigator and the interfaces of every global object, with a user's input at
# the end) and compares what it reports:
#
#   stock    the reference: Tor Browser as the tarball has it, started by its
#            own start-tor-browser with a new profile on an ordinary desktop
#            with sound and GLX (tools/stockrun.sh)
#   pruned   stages 10-base + 50-tb of this variant, which is the image's
#            content, with an X server without GLX, as in the guest
#   image    the erofs image itself, if it exists
#   guest    that image as a whole guest, started by its own init in the rig of
#            test/native (tests/guest-probe.py): with the profile seed, the
#            environment and the X server that a page really meets
#
# Default variant: nothing may differ but the time of day (TIME_KEYS in
# tools/probecmp.py).  Lean variant: exactly the keys that match the patterns
# in tests/lean-differences.txt may differ, and each pattern must match
# something.
#
# Two controls show that the comparison sees what it is for (default variant
# only): the pruned root without its sound server, and with a policy file
# that does not give Web Serial back, must each differ from stock.
#
# QTB_NATIVE_SCREEN=WxH (default 1920x1080) is the size of the screen in all of
# these runs.
#
# Native runs on this machine, about 1.5 minutes each. The guest needs what
# test/native/README.md lists, and $QTB_REFS.
set -euo pipefail
# shellcheck source-path=SCRIPTDIR source=../lib/common.sh
. "$(dirname "$0")/../lib/common.sh"
need_root

V=$RB/$VARIANT
W=$V/probe-parity
[ -d "$V/50-tb" ] || die "missing $V/50-tb (run steps/60-stage-tb.sh)"
rm -rf "$W"
mkdir -p "$W"
CMP=$ROOTFS_SRC/tools/probecmp.py
fail=0

probe() {   # probe NAME [root options]
    local name=$1
    shift
    tbrun "parity-$VARIANT-$name" "$W/$name" "$@" "${PROBE_RUN[@]}" >/dev/null
    python3 "$CMP" show "$W/$name/socks.jsonl" > "$W/$name/report.txt"
}

"$ROOTFS_SRC/tools/stockrun.sh" "$TB_TARBALL" "$W/stock"
python3 "$CMP" show "$W/stock/socks.jsonl" > "$W/stock/report.txt"
# A reference without sound, without WebGL or without H.264 is not the
# ordinary desktop it stands for, and would hide what the image lacks.
for want in 'gesture.rate = 1' 'gesture.ac.resume = "resolved"' \
            'gesture.video.video/mp4 = ["played", "noerror", "160x120", 3, 1, true]'; do
    grep -qxF "$want" "$W/stock/report.txt" || die "the reference lacks: $want (see $W/stock)"
done

pruned=(--lower "$V/50-tb" --lower "$V/10-base")
probe pruned "${pruned[@]}"
echo "== $VARIANT: stock vs pruned root"
if [ "$VARIANT" = lean ]; then
    python3 "$CMP" diff "$W/stock/socks.jsonl" "$W/pruned/socks.jsonl" "$ROOTFS_SRC/tests/lean-differences.txt" \
        > "$W/lean-differences.log" || fail=1
    awk '/^on the list/ { skip = 2; next } skip && skip-- { next } { print }' "$W/lean-differences.log"
else
    python3 "$CMP" diff "$W/stock/socks.jsonl" "$W/pruned/socks.jsonl" || fail=1
fi

if [ -f "$IMAGE" ]; then
    probe image --image "$IMAGE"
    echo "== $VARIANT: pruned root vs image"
    # The answers that depend on when a lean browser is asked may differ here, too.
    if [ "$VARIANT" = lean ]; then
        grep '^?' "$ROOTFS_SRC/tests/lean-differences.txt" > "$W/unsettled.txt"
    else
        : > "$W/unsettled.txt"
    fi
    python3 "$CMP" diff "$W/pruned/socks.jsonl" "$W/image/socks.jsonl" "$W/unsettled.txt" || fail=1

    export QTB_NATIVE_BIN=$W/bin
    "$ROOTFS_SRC/../../test/native/build.sh" > "$W/build.log"
    python3 -B "$ROOTFS_SRC/tests/guest-probe.py" "$IMAGE" "$W/guest" "$PROBE_PAGE" "$PROBE_URL"
    python3 "$CMP" show "$W/guest/socks.jsonl" > "$W/guest/report.txt"
    echo "== $VARIANT: pruned root vs whole guest"
    python3 "$CMP" diff "$W/pruned/socks.jsonl" "$W/guest/socks.jsonl" "$W/unsettled.txt" || fail=1
else
    warn "no image at $IMAGE: the image itself was not probed"
fi

if [ "$VARIANT" = default ]; then
    mkdir -p "$W/old-policy$TB_BROWSER/distribution"
    python3 -c 'import json, sys
doc = json.load(open(sys.argv[1]))
del doc["policies"]["DefaultSerialGuardSetting"]
json.dump(doc, open(sys.argv[2], "w"))' "$ROOTFS_SRC/config/policies.json" \
        "$W/old-policy$TB_BROWSER/distribution/policies.json"
    probe control --lower "$W/old-policy" "${pruned[@]}" --mask "$ROOTFS_SRC/config/masks/no-sound.txt"
    echo "== control: stock vs pruned root without the sound server and with a policy file that leaves Web Serial off"
    if python3 "$CMP" diff "$W/stock/socks.jsonl" "$W/control/socks.jsonl" > "$W/control.log"; then
        echo "FAIL: the control does not differ from stock"
        fail=1
    fi
    tail -n 1 "$W/control.log"
    for key in gesture.ac.resume nav.; do
        grep -q "^DIFFERENT: $key" "$W/control.log" || { echo "FAIL: the control does not differ in $key*"; fail=1; }
    done
fi
if [ "$fail" = 0 ]; then
    echo "PASS: a page sees a stock browser, but for the time$([ "$VARIANT" = default ] || echo " and the listed differences") ($VARIANT)"
fi
exit "$fail"
