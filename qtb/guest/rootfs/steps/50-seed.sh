#!/bin/bash
# 50-seed.sh - generate the profile seed inside the pruned root.
#
# The browser is started twice in the root the image will have (browser tree
# at /opt/tor-browser on top of stage 10-base, 1920x1080 screen, the SOCKS
# stub closing every connection like the activation gate) and closed cleanly
# each time.  What the two runs leave in the overlays over
# Browser/TorBrowser/Data and /home/user is merged into a copy of the browser
# tree:
#
#   $QTB_BUILD/rootfs/<variant>/seed-full       everything the runs wrote
#   $QTB_BUILD/rootfs/<variant>/seed-scrubbed   the same after tools/scrub.py,
#                                               plus onion-aliases.json
#
# onion-aliases.json, the rules behind the *.securedrop.tor.onion names, does
# not come from the runs, which have no network.  tools/onion_aliases.py
# makes it from the rule set SecureDrop publishes, once its signature has been
# verified with the browser's own key.  This is done first: a build without
# network ends here, not after the runs.  QTB_ONION_ALIASES (lib/common.sh)
# selects the network, the downloads of the last build, or no rules at all.
#
# Two runs, because the first one is the "new profile" run (imports, the
# language notification, add-on installation) and only the second writes the
# caches of a normal start.  After each run every entry gets the image's
# timestamp, so the second run and every boot see the same times the caches
# were written against.
set -euo pipefail
# shellcheck source-path=SCRIPTDIR source=../lib/common.sh
. "$(dirname "$0")/../lib/common.sh"
need_root
need_tools python3 Xvfb

V=$RB/$VARIANT
BASE=$V/10-base
FULL=$V/seed-full
SCRUBBED=$V/seed-scrubbed
# Seconds each seeding run stays open: long enough for the work the browser
# postpones after startup (first timers fire after 30 s).
QTB_SEED_IDLE=${QTB_SEED_IDLE:-45}

[ -d "$BASE" ] || die "missing $BASE (run steps/40-base.sh)"
[ -x "$RB/tb-root$TB_BROWSER/firefox.real" ] || die "no browser tree (run steps/20-tb-install.sh)"

normalise() {   # one timestamp for every entry of a tree
    find "$1" -exec touch -h -d "@$QTB_EPOCH" {} +
}

rm -f "$V/onion-aliases.json"
if [ "$QTB_ONION_ALIASES" = 0 ]; then
    warn "QTB_ONION_ALIASES=0: the seed gets no onion alias rules; *.securedrop.tor.onion names" \
        "do not work in a preloaded browser"
else
    need_tools curl openssl
    cached=()
    [ "$QTB_ONION_ALIASES" != cached ] || cached=(--cached)
    rules=$(python3 "$ROOTFS_SRC/tools/onion_aliases.py" make --omni "$RB/tb-root$TB_BROWSER/omni.ja" \
        --dl "$ALIASES_DL" --out "$V/onion-aliases.json" "${cached[@]}") ||
        die "no onion alias rules for the seed (the reason is above). QTB_ONION_ALIASES=cached uses the rule set" \
            "an earlier build left in $ALIASES_DL; QTB_ONION_ALIASES=0 builds an image without the rules, in" \
            "which *.securedrop.tor.onion names do not work in a preloaded browser"
    log "onion alias rules: $rules"
fi

rm -rf "$FULL" "$SCRUBBED" "$V/seed-runs"
mkdir -p "$V/seed-runs"
# "/.": the content, also if tb-root is a symlink to a tree somewhere else.
# Copying the link would let the runs and the scrub write into that tree.
mkdir "$FULL"
cp -a "$RB/tb-root/." "$FULL"

for n in 1 2; do
    run=$V/seed-runs/$n
    log "seeding run $n ($VARIANT)"
    tbrun "seed-$VARIANT-$n" "$run" --lower "$FULL" --lower "$BASE" \
        --idle "$QTB_SEED_IDLE" --save-ovl "$run/ovl"
    python3 - "$run/result.json" <<'PY'
import json
import sys
res = json.load(open(sys.argv[1]))
if not res.get("clean_quit") or res.get("exited_early"):
    sys.exit("seeding run did not end with a clean quit: " + sys.argv[1])
PY
    python3 "$ROOTFS_SRC/tools/ovlmerge.py" "$run/ovl/data" "$FULL$TB_DATA"
    python3 "$ROOTFS_SRC/tools/ovlmerge.py" "$run/ovl/home" "$FULL/home/user"
    # Left behind by every run; they name the process that held the profile.
    find "$FULL$TB_DATA" \( -name lock -o -name .parentlock \) -delete
    normalise "$FULL"
done

if find "$FULL" \( -type b -o -type c -o -type p -o -type s -o -perm /6000 \) | grep -q .; then
    die "special files in the seed"
fi
# The browser writes this file after an update of the rules; a seeding run
# that managed one has talked to the network.
[ ! -e "$FULL$ALIASES_FILE" ] || die "a seeding run updated the onion alias rules: it was not isolated"
python3 "$ROOTFS_SRC/tools/scrub.py" ids "$FULL$TB_DATA" > "$V/seed-full.ids.json"

cp -a "$FULL" "$SCRUBBED"
python3 "$ROOTFS_SRC/tools/scrub.py" scrub "$SCRUBBED$TB_DATA"
if [ "$QTB_ONION_ALIASES" != 0 ]; then
    # owner and mode as the browser would give them
    install -o 1000 -g 1000 -m 0644 "$V/onion-aliases.json" "$SCRUBBED$ALIASES_FILE"
fi
normalise "$SCRUBBED"
# Nothing of the seeding runs' identifiers may be left.
if ! python3 "$ROOTFS_SRC/tools/scrub.py" scan "$SCRUBBED$TB_DATA" "$V/seed-full.ids.json"; then
    die "the scrubbed seed still contains identifiers of the seeding runs (listed above)"
fi
log "seed: full $(du -sh "$FULL$TB_DATA" | cut -f1), scrubbed $(du -sh "$SCRUBBED$TB_DATA" | cut -f1)," \
    "home $(du -sh "$SCRUBBED/home/user" | cut -f1)"
