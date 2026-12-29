#!/bin/bash
# alias-check.sh - *.securedrop.tor.onion names work in a preloaded browser.
#
# First the unit tests of tools/onion_aliases.py, then the file in stage
# 50-tb is checked against the browser it is for, then the real browser is
# started from the stage.  In each run one alias is typed into the address
# bar; the SOCKS stub logs the host name the browser asks tor for.
#
#   handed-out  a pool member: the stub closes every connection, as qtb-socks
#               does before activation, so that the browser's check for newer
#               rules at start fails.  Then the member is "activated" and the
#               alias opened.  The browser must ask for the long .onion name,
#               and must not have asked for the rules again.
#   offline     a cold start whose every connection is refused: the browser
#               must ask for the rules at start, as a new profile does, and
#               must still know the alias after that has failed.
#   without     control: handed-out with onion-aliases.json taken out of the
#               stage.  The long name must NOT be asked for; otherwise the
#               runs above would prove nothing about the file.
#
# No run reaches a network.  tests/alias-live.sh compares the file with one
# the browser fetched itself.
set -euo pipefail
# shellcheck source-path=SCRIPTDIR source=../lib/common.sh
. "$(dirname "$0")/../lib/common.sh"
need_root

V=$RB/$VARIANT
W=$V/alias-check
STAGED=$V/50-tb$ALIASES_FILE
RULES_HOST=securedrop.org:443
[ -d "$V/50-tb" ] || die "missing $V/50-tb (run steps/60-stage-tb.sh)"
rm -rf "$W"
mkdir -p "$W"

QTB_BUILD=$QTB_BUILD python3 -B "$ROOTFS_SRC/tests/test_onion_aliases.py" 2> "$W/unit.log" \
    || { cat "$W/unit.log"; die "the unit tests of tools/onion_aliases.py failed"; }
echo "ok: tests/test_onion_aliases.py: $(sed -n 's/^\(Ran [0-9]* tests\) in.*/\1/p' "$W/unit.log"), $(tail -1 "$W/unit.log")"

if [ ! -e "$STAGED" ] && [ "$QTB_ONION_ALIASES" = 0 ]; then
    echo "skipped: QTB_ONION_ALIASES=0 and the stage has no onion alias rules"
    exit 0
fi
[ -f "$STAGED" ] || die "the stage has no onion alias rules (steps/50-seed.sh; QTB_ONION_ALIASES=0 if that is wanted)"
rules=$(python3 "$ROOTFS_SRC/tools/onion_aliases.py" check "$STAGED" --omni "$RB/tb-root$TB_BROWSER/omni.ja") \
    || die "the stage's onion-aliases.json is not one this browser would have"
read -r alias long < <(python3 -c '
import json, sys
print(*json.load(open(sys.argv[1]))["channels"][0]["mappings"][0])' "$STAGED")
echo "rule set and number of names: $rules; opening $alias"

cp -al "$V/50-tb" "$W/bare"
rm "$W/bare$ALIASES_FILE"

run() {   # run NAME STAGE [tbrun options]
    local name=$1 stage=$2
    shift 2
    tbrun "alias-$name" "$W/$name" --lower "$stage" --lower "$V/10-base" "$@" \
        --idle 12 --save-ovl "$W/$name/ovl" >/dev/null
    echo "== $name: SOCKS targets (seconds after the first one)"
    socks_targets "$W/$name/socks.jsonl" | tee "$W/$name/targets.txt"
}
asked()  { grep -qF " $2" "$W/$1/targets.txt"; }
fail=0
expect() { echo "ok: $1"; }
wrong()  { echo "FAIL: $1"; fail=1; }

HAND_OUT="touch \"\$QTB_OUT/activated\"; $ROOTFS_SRC/tools/open-url.sh http://$alias/ 8"
run handed-out "$V/50-tb" --socks pool --page "$PROBE_PAGE" --after "$HAND_OUT"
if [ -s "$W/handed-out/gate.jsonl" ]; then
    expect "the gate closed $(wc -l < "$W/handed-out/gate.jsonl") connection(s) before activation"
else
    wrong "the gate saw no connection: the browser did not look for newer rules at start"
fi
if asked handed-out "$long:80"; then
    expect "after activation the browser asks tor for $long"
else
    wrong "after activation the browser did not ask tor for $long"
fi
if asked handed-out "$RULES_HOST"; then
    wrong "the browser asked for the rules again after activation: README.md says it waits 24 hours"
else
    expect "no second request for the rules"
fi

run offline "$V/50-tb" --socks refuse --after "$ROOTFS_SRC/tools/open-url.sh http://$alias/ 8"
if asked offline "$RULES_HOST"; then
    expect "a cold start asks for newer rules at once"
else
    wrong "a cold start did not ask $RULES_HOST for newer rules"
fi
if asked offline "$long:80"; then
    expect "the failed update left the rules in place"
else
    wrong "after the failed update the browser did not ask tor for $long"
fi
for name in handed-out offline; do
    # a failed update is not saved, so the overlay has no copy of the file
    [ ! -e "$W/$name/ovl/data${ALIASES_FILE#"$TB_DATA"}" ] ||
        wrong "$name: the browser rewrote onion-aliases.json although no update can have succeeded"
done

run without "$W/bare" --socks pool --page "$PROBE_PAGE" --after "$HAND_OUT"
if asked without "$long:80"; then
    wrong "control: the browser knows $long without the file"
else
    expect "control: without the file the browser does not ask for the long name"
fi

if [ "$fail" = 0 ]; then
    echo "PASS: onion alias rules of the seed are used, with and without a failed update"
fi
exit "$fail"
