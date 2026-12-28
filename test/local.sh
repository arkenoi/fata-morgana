#!/bin/bash
# Runs a test against real gVisor sessions on this machine, without Xen.
#   sudo test/local.sh everyday         Tor Browser: everyday.py
#   sudo test/local.sh pattern [COUNT]  a still picture, resized: pattern.py
#
# Needs what build.sh has made (steps backend, gvisor, root) in $GVP_BUILD and
# QTB_IMAGE as build.sh does; pattern also needs bench/mk-image.sh to have run.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/bench/env.sh"
QTB_IMAGE=${QTB_IMAGE:-$QTB_BUILD/dist/qtb-root.img}
MODE=${1:-everyday}
case $MODE in
    everyday) layers=$GVP_BUILD/layer ;;
    pattern) layers=$GVP_BUILD/pattern-layer:$GVP_BUILD/layer ;;
    *) sed -n '2,7s/^# \{0,1\}//p' "$0"; exit 2 ;;
esac
shift || true

W=$(mktemp -d /run/gvp-test.XXXXXX)
pids=()
# shellcheck disable=SC2317
end() {
    [ ${#pids[@]} = 0 ] || kill "${pids[@]}" 2> /dev/null || true
    wait || true
    for g in "$W"/cg/gvpool-"${W##*.}"/session-*/cgroup.kill; do [ ! -e "$g" ] || echo 1 > "$g"; done
    sleep 0.5
    find "$W/cg/gvpool-${W##*.}" -mindepth 1 -depth -type d -exec rmdir {} + 2> /dev/null || true
    rmdir "$W/cg/gvpool-${W##*.}" || true
    for m in "$W/run/runsc/null-netns" "$W/cg" "$W/root" "$W/image"; do umount "$m" 2> /dev/null || true; done
    # never into something that is still mounted
    if grep -q " $W/" /proc/mounts; then echo "still mounted under $W" >&2; else rm -rf "${W:?}"; fi
}
trap end EXIT
mkdir "$W"/{image,root,cg,run,grants,shots}
mount -o loop,ro "$QTB_IMAGE" "$W/image"
mount -t overlay overlay -o "ro,lowerdir=$layers:$W/image" "$W/root"
mount -t cgroup2 none "$W/cg"

python3 -I "$HERE/../socks.py" "$W/tor.sock" "$W/socks.log" > "$W/socks.err" 2>&1 &
pids+=($!)
"$GVPOOLD" --screen 1920x1080 --root "$W/root" --run "$W/run" --runsc "$RUNSC_DIR/runsc" --listen "$W/display.sock" \
    --cgroup "$W/cg/gvpool-${W##*.}" --no-memory-limit --fake-grants "$W/grants" \
    --tor-command "$QTB/torvm/qtb-muxd --verbose --socks $W/tor.sock" > "$W/log" 2>&1 &
pids+=($!)
until [ -S "$W/display.sock" ] && [ -S "$W/tor.sock" ]; do
    kill -0 "${pids[@]}" 2> /dev/null || { cat "$W/log" "$W/socks.err" >&2; exit 1; }
    sleep 0.1
done
rc=0
case $MODE in
    everyday)
        touch "$W/socks.log"
        timeout 200 python3 "$HERE/../everyday.py" "$W/display.sock" "$W/grants" "$W/socks.log" "$W/shots" || rc=$? ;;
    pattern) timeout 600 python3 "$HERE/../pattern.py" "$W/display.sock" "$W/grants" "$@" || rc=$? ;;
esac
cat "$W/log"
exit "$rc"
