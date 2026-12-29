#!/bin/bash
# alias-live.sh - the seed's onion-aliases.json is the file a real browser
# writes after a real update.
#
# NEEDS NETWORK: the browser itself fetches the rules from securedrop.org.
# Its SOCKS connections end in tools/socks_live.py, which connects to
# securedrop.org:443 and to nothing else, not through tor; so what the
# server sees is one more fetch of a public file from the build machine.
#
#   new      a new profile, the browser as upstream ships it (plus the update
#            policy).  It has no rules, fetches them at start and writes the
#            file.  That file must be tools/onion_aliases.py's, byte for byte,
#            except for the time of the check (lastCheck), which the seed has as 0.
#   seeded   stage 50-tb.  The browser finds the rules in its profile and asks
#            for newer ones at start all the same (that is what lastCheck 0
#            is for).  The file it leaves must again be the same, whether the
#            stage was built with the current rules or with older ones.
#
# QTB_TEST_CA=FILE   a CA certificate (PEM) the browser has to trust for this
#            test, on a build machine whose HTTPS proxy ends the TLS
#            connections and signs with a CA of its own.  It is installed with
#            the browser's certificate policy in a layer that exists only here;
#            the layer also turns off security.nocertdb, with which Tor
#            Browser has no certificate store that could take it.  Server
#            certificates are verified as always.
set -euo pipefail
# shellcheck source-path=SCRIPTDIR source=../lib/common.sh
. "$(dirname "$0")/../lib/common.sh"
need_root
need_tools python3 Xvfb curl openssl

V=$RB/$VARIANT
W=$V/alias-live
OMNI=$RB/tb-root$TB_BROWSER/omni.ja
[ -d "$V/10-base" ] || die "missing $V/10-base (run steps/40-base.sh)"
[ -f "$V/50-tb$ALIASES_FILE" ] || die "the stage has no onion alias rules (steps/50-seed.sh, 60-stage-tb.sh)"
rm -rf "$W"
mkdir -p "$W/dl" "$W/policy$TB_BROWSER/distribution"

if [ -n "${QTB_TEST_CA:-}" ]; then
    mkdir "$W/policy$TB_BROWSER/distribution/certificates"
    install -m 0644 "$QTB_TEST_CA" "$W/policy$TB_BROWSER/distribution/certificates/build-machine-ca.pem"
    python3 - "$ROOTFS_SRC/config/policies.json" > "$W/policy$TB_BROWSER/distribution/policies.json" <<'PY'
import json
import sys
doc = json.load(open(sys.argv[1]))
doc["policies"]["Certificates"] = {"Install": ["build-machine-ca.pem"]}
print(json.dumps(doc))
PY
    mkdir -p "$W/policy${ALIASES_FILE%/*}"
    echo 'user_pref("security.nocertdb", false);' > "$W/policy${ALIASES_FILE%/*}/user.js"
    chown -R 1000:1000 "$W/policy$TB_DATA"
    chmod 0700 "$W/policy${ALIASES_FILE%/*}"
else
    cp "$ROOTFS_SRC/config/policies.json" "$W/policy$TB_BROWSER/distribution/policies.json"
fi

python3 "$ROOTFS_SRC/tools/onion_aliases.py" make --omni "$OMNI" --dl "$W/dl" --out "$W/tool.json" \
    || die "the rules cannot be fetched from here: this test needs the network"

fail=0
run() {   # run NAME EXPECTED LAYER...: start, let the browser update, compare what it wrote
    local name=$1 expected=$2 layers=() written
    shift 2
    for layer in "$W/policy" "$@" "$V/10-base"; do layers+=(--lower "$layer"); done
    tbrun "alias-live-$name" "$W/$name" "${layers[@]}" --socks live --live-host securedrop.org:443 \
        --idle 20 --save-ovl "$W/$name/ovl" >/dev/null
    written=$W/$name/ovl/data${ALIASES_FILE#"$TB_DATA"}
    echo "== $name: SOCKS targets (seconds after the first one)"
    socks_targets "$W/$name/socks.jsonl" | sort | uniq -c -f1
    if ! grep -q '"target": "securedrop.org:443", "reply": "connected"' "$W/$name/socks.jsonl"; then
        echo "FAIL: $name: the browser did not ask securedrop.org for the rules"
        fail=1
    elif [ ! -f "$written" ]; then
        echo "FAIL: $name: the browser wrote no onion-aliases.json (no successful update; QTB_TEST_CA needed?)"
        fail=1
    elif python3 - "$written" "$expected" <<'PY'; then
import re
import sys
import time

written, expected = (open(p, "rb").read() for p in sys.argv[1:3])
m = re.match(rb'\{"lastCheck":(\d+),', written)
if not m or abs(int(m[1]) / 1000 - time.time()) > 600:
    sys.exit("FAIL: the browser's file does not begin with the time of the update: %r" % written[:40])
if not expected.startswith(b'{"lastCheck":0,'):
    sys.exit("FAIL: the expected file does not begin with lastCheck 0: %r" % expected[:40])
if written[m.end():] != expected[len(b'{"lastCheck":0,'):]:
    sys.exit("FAIL: the browser's file has other content than " + sys.argv[2])
print("the file the browser wrote is %s but for lastCheck (%d bytes, %s instead of 0)"
      % (sys.argv[2], len(written), m[1].decode()))
PY
        :
    else
        fail=1
    fi
}

run new "$W/tool.json" "$RB/tb-root"
if cmp -s "$W/tool.json" "$V/50-tb$ALIASES_FILE"; then
    echo "the stage has the current rule set"
else
    echo "note: the stage has another rule set than the current one: the browser has to replace it"
fi
run seeded "$W/tool.json" "$V/50-tb"

[ "$fail" = 0 ] && echo "PASS: tools/onion_aliases.py writes what the browser writes"
exit "$fail"
