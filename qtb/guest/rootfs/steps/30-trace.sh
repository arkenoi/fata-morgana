#!/bin/bash
# 30-trace.sh - find out which files of the pool Tor Browser uses.
#
# Four traced runs of the real browser inside the pool (pivot_root, uid 1000,
# host Xvfb at 1920x1080x24, SOCKS stub on /run/qtb/socks/socks.sock; see
# tools/tbrun.py):
#
#   fresh   first start with the profile as shipped by upstream, stub closes
#           every connection like the activation gate does
#   second  second start with the profile the first run left behind
#   probe   loads the probe page (tools/probe-page.html: WebGL, media, fonts,
#           sound, ...) from the canned stub and gives it a user's input
#   ui      a session: downloads, every dialog, printing, a PDF, menus, side
#           windows and the browser's own pages (tools/ui-exercise.sh)
#
# With QTB_LEAN=1 the Mesa software renderer and FFmpeg are hidden from the
# browser (config/masks/lean.txt), and the result is the file set of the lean
# image.  Output: $QTB_BUILD/rootfs/trace/<variant>/<run>/access.json.
set -euo pipefail
# A variable for the tests, which must not change what is built.
unset QTB_NATIVE_SCREEN
# shellcheck source-path=SCRIPTDIR source=../lib/common.sh
. "$(dirname "$0")/../lib/common.sh"
need_root
need_tools python3 strace Xvfb xdotool xwd convert openbox

[ -x "$POOL/usr/bin/busybox" ] || die "no pool at $POOL (run steps/10-pool.sh)"
[ -x "$RB/tb-root$TB_BROWSER/firefox.real" ] || die "no browser tree (run steps/20-tb-install.sh)"

T=$RB/trace/$VARIANT
rm -rf "$T"
mkdir -p "$T"

# The image's own PulseAudio configuration, not the package's: it decides
# what the sound server loads (config/base-files/etc/pulse).
mkdir -p "$T/etc-layer/etc"
cp -r "$ROOTFS_SRC/config/base-files/etc/pulse" "$T/etc-layer/etc/pulse"

layers=(--lower "$RB/tb-root" --lower "$T/etc-layer" --lower "$POOL")
if [ "$VARIANT" = lean ]; then
    layers+=(--mask "$ROOTFS_SRC/config/masks/lean.txt")
fi

trace() {   # trace RUN [tbrun.py options]
    local run=$1
    shift
    log "traced run: $VARIANT/$run"
    tbrun "trace-$VARIANT-$run" "$T/$run" --strace "$T/$run/strace.txt" "$@"
    python3 "$ROOTFS_SRC/tools/closure.py" parse "$T/$run/strace.txt" --out "$T/$run/access.json"
}

trace fresh "${layers[@]}" --idle 25 --save-ovl "$T/fresh/ovl"
ovl_to_layer "$T/fresh/ovl" "$T/profile-layer"
seeded=(--lower "$T/profile-layer" "${layers[@]}")

trace second "${seeded[@]}" --idle 20
trace probe "${seeded[@]}" "${PROBE_RUN[@]}"
trace ui "${seeded[@]}" "${UI_RUN[@]}"

# The probe run must have produced all its reports, otherwise the trace
# does not cover what a page can make the browser load.
python3 "$ROOTFS_SRC/tools/probecmp.py" show "$T/probe/socks.jsonl" > "$T/probe/report.txt"
# Nor does it if a dialog of the session did not open.
missing=$(dialogs_missing "$T/ui") || die "the session did not open every dialog (screenshots in $T/ui): $missing"
log "traces of variant $VARIANT are in $T"
