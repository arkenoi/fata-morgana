#!/bin/bash
# all.sh BUILD OUT: every case of run.sh, as root, four at the same time, each
# with a /run/qubes of its own.
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
BUILD=$1 OUT=$2
one() {
    local name=$1 case=$2
    shift 2
    mkdir -p "$OUT/$name"
    env "$@" unshare -m sh -c 'mount -t tmpfs run /run/qubes && mount -t tmpfs log /var/log/qubes && exec timeout 150 "$0" "$@"' \
        "$HERE/run.sh" "$BUILD" "$OUT/$name" "$case" > "$OUT/$name.txt" 2>&1 || touch "$OUT/$name.failed"
}
rm -f "$OUT"/*.failed
while read -r name case vars; do
    [ -n "$name" ] || continue
    while [ "$(jobs -rp | wc -l)" -ge "${JOBS:-4}" ]; do sleep 0.2; done
    # shellcheck disable=SC2086
    one "$name" "$case" A=1 $vars &
done << 'CASES'
x11 all DESKTOP=x11
plain all
scale-1.25 all SCALE=1.25
scale-1.5 all SCALE=1.5
scale-1.75 all SCALE=1.75 W=2560 H=1440
scale-2 all SCALE=2 W=2560 H=1600
enlarged-by-system all SCALE=1.5 ENLARGE=system
two all SCREENS=2
two-scale-1.5 all SCREENS=2 SCALE=1.5
small-picture all PICTURE=1280x800 LAYOUT=de
fullscreen fullscreen
fullscreen-1.5 fullscreen SCALE=1.5
fullscreen-x11 fullscreen DESKTOP=x11
fullscreen-small-picture fullscreen PICTURE=1280x800
rescale rescale
CASES
wait
cat "$OUT"/*.txt
failed=$(cd "$OUT" && ls ./*.failed 2> /dev/null | sed 's/^..//; s/.failed$//' | paste -sd ' ')
echo "== failed: ${failed:-none}"
[ -z "$failed" ]
