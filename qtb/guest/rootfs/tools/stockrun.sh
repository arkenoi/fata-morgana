#!/bin/bash
# stockrun.sh TARBALL OUT - the probe page in a stock Tor Browser.
#
# The reference of tests/probe-parity.sh: the browser as a user of an
# ordinary Linux desktop runs it.  TARBALL is unpacked into a new directory
# and started by its own start-tor-browser with the profile it brings, so no
# policy file, no profile seed and no file of the image takes part.  The
# desktop is this machine's own: its libraries and fonts configuration, an
# Xvfb with GLX (1920x1080, or $QTB_NATIVE_SCREEN), a window manager, and a
# PulseAudio with one silent sink, for the user id 1000.  The only difference
# to a user's set-up is tor: the canned SOCKS stub is in its place
# (TOR_PROVIDER=none), and the browser has no network.
#
# OUT receives socks.jsonl (the page's reports, see tools/probecmp.py),
# browser.log and shot.png.  Verifying TARBALL is the caller's business:
# steps/20-tb-install.sh has verified the one in $QTB_DL.  About 1.5 minutes.
set -euo pipefail
# shellcheck source-path=SCRIPTDIR source=../lib/common.sh
. "$(dirname "$0")/../lib/common.sh"
[ $# = 2 ] || { echo "usage: stockrun.sh TARBALL OUT" >&2; exit 2; }
TARBALL=$1
need_root
need_tools python3 Xvfb openbox pulseaudio xdotool xwd convert xz

rm -rf "$2"
mkdir -p "$2"
OUTDIR=$(cd "$2" && pwd)
R=$(mktemp -d /tmp/qtb-stock.XXXXXX)
pids=()
cleanup() {
    local p
    for p in "${pids[@]}"; do
        kill "$p" 2>/dev/null || true
    done
    wait 2>/dev/null || true
    rm -rf "$R"
}
trap cleanup EXIT

mkdir "$R/home" "$R/run"
tar -xJf "$TARBALL" -C "$R" --no-same-owner
chown -R 1000:1000 "$R"
chmod 0700 "$R/home" "$R/run"
[ ! -e "$R/tor-browser/Browser/distribution/policies.json" ] || die "$TARBALL brings a policy file: not stock"

wrap=()
as_user() {   # as_user COMMAND...: with the environment of a desktop session
    exec "${wrap[@]}" setpriv --reuid 1000 --regid 1000 --clear-groups \
        env -i PATH=/usr/bin:/bin HOME="$R/home" USER=user LOGNAME=user LANG=en_US.UTF-8 \
        DISPLAY="$DISPLAY" XDG_RUNTIME_DIR="$R/run" "$@"
}

mkfifo "$R/display"
Xvfb -displayfd 7 -screen 0 "$PROBE_SCREEN" -nolisten tcp -ac 7>"$R/display" >"$OUTDIR/xvfb.log" 2>&1 &
pids+=($!)
read -r display < "$R/display"
export DISPLAY=:$display
(as_user openbox) >"$OUTDIR/openbox.log" 2>&1 &
pids+=($!)
(as_user pulseaudio -n --daemonize=no --exit-idle-time=-1 --use-pid-file=no --disable-shm=yes \
    -L "module-null-sink sink_name=null" -L module-native-protocol-unix) >"$OUTDIR/pulse.log" 2>&1 &
pids+=($!)
python3 -I "$TBPROBE_TOOLS/socks5_logger.py" --unix "$R/tor.sock" --mode canned \
    --log "$OUTDIR/socks.jsonl" --page "$PROBE_PAGE" >/dev/null 2>"$OUTDIR/stub.log" &
pids+=($!)
sleep 1

# A network namespace with nothing in it.
(wrap=(unshare --net)
as_user TOR_PROVIDER=none TOR_SOCKS_IPC_PATH="$R/tor.sock" \
    "$R/tor-browser/Browser/start-tor-browser" --verbose) >"$OUTDIR/browser.log" 2>&1 &
browser=$!
pids+=("$browser")

QTB_WIN=
for _ in $(seq 300); do
    kill -0 "$browser" 2>/dev/null || die "the browser ended early (log: $OUTDIR/browser.log)"
    for w in $(xdotool search --onlyvisible --class "Tor Browser" 2>/dev/null); do
        WIDTH=0
        eval "$(xdotool getwindowgeometry --shell "$w" 2>/dev/null)"
        [ "$WIDTH" -le 200 ] || QTB_WIN=$w
    done
    [ -z "$QTB_WIN" ] || break
    sleep 0.2
done
[ -n "$QTB_WIN" ] || die "no browser window within 60 s (log: $OUTDIR/browser.log)"
sleep 12
export QTB_WIN QTB_OUT=$OUTDIR
"$ROOTFS_SRC/tools/probe-input.sh" "$PROBE_URL"
xwd -root -silent | convert xwd:- "$OUTDIR/shot.png"
