#!/bin/bash
# seed-check.sh - the scrubbed seed gives every boot its own identifiers.
#
# Starts the browser twice from stage 50-tb in the pruned root (new overlays
# each time, as two boots of the image would have) and compares the
# per-profile identifiers each start ended with (tools/scrub.py ids):
# WebExtension UUIDs, nimbus.profileId, toolkit.profiles.storeID and its
# database, the add-ons' syncGUIDs, the extension's storage origin, bookmark
# and place GUIDs.
#
#   - every identifier of the first start differs from the second start's
#   - none of them is one of the seeding runs' identifiers
#   - nothing in the stage contains a seeding-run identifier
#   - onion-aliases.json, which every session has in common on purpose (it
#     says which rules SecureDrop had published, nothing about the profile),
#     is after both starts the one of the stage, byte for byte
#   - a third start loads the probe page through the address bar; its
#     scripts run and report (the page is served by the canned SOCKS stub)
#   - tests/alias-check.sh: the onion alias rules are used
set -euo pipefail
# shellcheck source-path=SCRIPTDIR source=../lib/common.sh
. "$(dirname "$0")/../lib/common.sh"
need_root

V=$RB/$VARIANT
W=$V/seed-check
[ -d "$V/50-tb" ] || die "missing $V/50-tb (run steps/60-stage-tb.sh)"
rm -rf "$W"
mkdir -p "$W"

python3 "$ROOTFS_SRC/tools/scrub.py" scan "$V/50-tb$TB_DATA" "$V/seed-full.ids.json" \
    || die "the stage contains identifiers of the seeding runs"

for n in 1 2; do
    tbrun "seed-check-$n" "$W/run$n" --lower "$V/50-tb" --lower "$V/10-base" \
        --idle 15 --save-ovl "$W/run$n/ovl" >/dev/null
    # the profile as that boot left it: the stage's Data with the overlay applied
    cp -a "$V/50-tb$TB_DATA" "$W/run$n/data"
    python3 "$ROOTFS_SRC/tools/ovlmerge.py" "$W/run$n/ovl/data" "$W/run$n/data"
    python3 "$ROOTFS_SRC/tools/scrub.py" ids "$W/run$n/data" > "$W/run$n/ids.json"
    if [ -e "$V/50-tb$ALIASES_FILE" ]; then
        cmp "$V/50-tb$ALIASES_FILE" "$W/run$n/data${ALIASES_FILE#"$TB_DATA"}" ||
            die "start $n changed onion-aliases.json: sessions could be told apart by it"
        echo "start $n left onion-aliases.json as the stage has it"
    elif [ "$QTB_ONION_ALIASES" != 0 ]; then
        die "the stage has no onion-aliases.json (run steps/50-seed.sh and 60-stage-tb.sh)"
    fi
done

python3 - "$V/seed-full.ids.json" "$W/run1/ids.json" "$W/run2/ids.json" <<'PY'
import json
import sys

seed, one, two = (json.load(open(p)) for p in sys.argv[1:4])
fail = 0
wanted = ("webext-uuid {73a6fe31-595d-460b-a920-fcc0f8843232}", "nimbus.profileId",
          "toolkit.profiles.storeID", "profile-group-db",
          "syncGUID {73a6fe31-595d-460b-a920-fcc0f8843232}", "moz_bookmarks.guid 7", "moz_places.guid 1")
for label in wanted:
    if label not in one or label not in two:
        print("FAIL: a start did not create %s" % label)
        fail = 1
for label in sorted(set(one) & set(two)):
    if one[label] == two[label]:
        print("FAIL: both starts have the same %s = %s" % (label, one[label]))
        fail = 1
old = set(seed.values())
for name, ids in (("first", one), ("second", two)):
    for label, value in sorted(ids.items()):
        if value in old:
            print("FAIL: %s start reused a seeding-run identifier: %s = %s" % (name, label, value))
            fail = 1
print("%d identifiers per start compared; extension UUID %s vs %s" % (
    len(set(one) & set(two)), one.get(wanted[0]), two.get(wanted[0])))
sys.exit(fail)
PY

tbrun seed-check-probe "$W/probe" --lower "$V/50-tb" --lower "$V/10-base" "${PROBE_RUN[@]}" >/dev/null
python3 "$ROOTFS_SRC/tools/probecmp.py" show "$W/probe/socks.jsonl" > "$W/probe/report.txt"
echo "PASS: fresh identifiers in both starts; probe page reported $(wc -l < "$W/probe/report.txt") values"

"$ROOTFS_SRC/tests/alias-check.sh"
