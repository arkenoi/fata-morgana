#!/bin/bash
# update-check.sh - prove that the browser does not try to update anything.
#
# Runs against the logging SOCKS stub (it reads each request's target, logs
# it and refuses), with the update service's own log switched on by a
# test-only user.js.  The policy file Browser/distribution/policies.json
# switches off two things, and each has its own control:
#
#   policy        new profile, the tree as the image has it (read-only, with
#                 the policy).  Must ask for neither update host, and the
#                 update service must say it is disabled.
#   control       new profile, no policy file, in a copy of the tree that the
#                 browser user owns and can write, as in an ordinary
#                 installation.  Must ask for aus1.torproject.org (browser
#                 update): otherwise the absence above would prove nothing.
#                 (On the read-only tree the check is not sent even without
#                 the policy, because the updater cannot create its lock;
#                 that is why this control needs the writable copy.)
#   aged          the image's own profile seed (stage 50-tb) on the pruned
#                 root, with every "last run" time of the update timers that
#                 the seed carries set to 2001: the state of an image older
#                 than the timers' intervals, all of them overdue and firing
#                 30 s after startup.  Must ask for neither update host.
#   aged-control  the same without the policy file.  Must ask for
#                 dist.torproject.org (NoScript's update_url): the timers
#                 did fire, and only the policy keeps the add-on check back.
#
# The two "aged" runs are skipped if the stage is missing.  Each run lasts
# QTB_UPDATE_SECONDS (default 75): the update timers first fire 30 s after
# startup.  Every target the stub saw is printed.
set -euo pipefail
# shellcheck source-path=SCRIPTDIR source=../lib/common.sh
. "$(dirname "$0")/../lib/common.sh"
need_root

SECONDS_OPEN=${QTB_UPDATE_SECONDS:-75}
V=$RB/$VARIANT
BASE=$V/10-base
W=$V/update-check
APP_HOST=aus1.torproject.org        # browser updates
ADDON_HOST=dist.torproject.org      # NoScript's update_url
PROFILE=$TB_DATA/Browser/profile.default
NO_POLICY=(--mask "$ROOTFS_SRC/config/masks/no-update-policy.txt")
[ -d "$BASE" ] || die "missing $BASE (run steps/40-base.sh)"

rm -rf "$W"
mkdir -p "$W/log-layer$PROFILE"
cat > "$W/log-layer$PROFILE/user.js" <<'JS'
user_pref("app.update.log", true);
user_pref("browser.dom.window.dump.enabled", true);
JS
chown -R 1000:1000 "$W/log-layer$TB_DATA"

run() {   # run NAME [tbrun options]
    local name=$1
    shift
    tbrun "update-$name" "$W/$name" "$@" --socks refuse --idle "$SECONDS_OPEN" >/dev/null
    echo "== $name: SOCKS targets (seconds after the first one)"
    socks_targets "$W/$name/socks.jsonl" | tee "$W/$name/targets.txt"
}

asked() {   # asked RUN HOST
    grep -q "$2" "$W/$1/targets.txt"
}

fail=0
must_not_ask() {   # must_not_ask RUN
    local host
    for host in "$APP_HOST" "$ADDON_HOST"; do
        if asked "$1" "$host"; then
            echo "FAIL: run $1 asked for $host although the policy is installed"
            fail=1
        fi
    done
    if ! grep -q 'Current UpdateService status: disabled' "$W/$1/browser.out"; then
        echo "FAIL: run $1: the update service did not report itself disabled"
        fail=1
    fi
}

run policy --lower "$W/log-layer" --lower "$RB/tb-root" --lower "$BASE"
must_not_ask policy

# Control: everything below /opt/tor-browser owned by the user and writable.
cp -a "$RB/tb-root" "$W/user-owned"
cp -a "$W/log-layer/opt/." "$W/user-owned/opt/"
chown -R 1000:1000 "$W/user-owned$TB_PREFIX"
run control --lower "$W/user-owned" --lower "$BASE" "${NO_POLICY[@]}" --rw "$TB_PREFIX"
rm -rf "$W/user-owned"
if ! asked control "$APP_HOST"; then
    echo "FAIL: the control run did not ask for $APP_HOST; the test proves nothing about browser updates"
    fail=1
fi

runs="policy control"
if [ -f "$V/50-tb$PROFILE/prefs.js" ]; then
    mkdir -p "$W/aged-layer$PROFILE"
    sed -E 's/^(user_pref\("app\.update\.lastUpdateTime\.[^"]+", )[0-9]+\);/\11000000000);/' \
        "$V/50-tb$PROFILE/prefs.js" > "$W/aged-layer$PROFILE/prefs.js"
    grep -q 'lastUpdateTime.*, 1000000000);' "$W/aged-layer$PROFILE/prefs.js" \
        || die "the seed's prefs.js has no update timer state to age"
    cp "$W/log-layer$PROFILE/user.js" "$W/aged-layer$PROFILE/user.js"
    chown -R 1000:1000 "$W/aged-layer$TB_DATA"
    chmod 0700 "$W/aged-layer$PROFILE"
    aged=(--lower "$W/aged-layer" --lower "$V/50-tb" --lower "$BASE")
    run aged "${aged[@]}"
    must_not_ask aged
    run aged-control "${aged[@]}" "${NO_POLICY[@]}"
    if ! asked aged-control "$ADDON_HOST"; then
        echo "FAIL: the aged control did not ask for $ADDON_HOST; the test proves nothing about add-on updates"
        fail=1
    fi
    runs+=" aged aged-control"
else
    warn "no profile seed in $V/50-tb: the runs with overdue timers are skipped"
fi

[ "$fail" = 0 ] && echo "PASS: no update request with the policy; the controls without it asked" \
    "($SECONDS_OPEN s per run: $runs)"
exit "$fail"
