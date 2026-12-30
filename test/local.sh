#!/bin/bash
# Runs a test against real gVisor sessions on this machine, without Xen.
#   sudo test/local.sh everyday         Tor Browser: everyday.py
#   sudo test/local.sh control          Tor Browser and a control port: control.py
#   sudo test/local.sh restart [plain]  the tor qube goes and comes: restart.py
#   sudo test/local.sh pattern [COUNT]  a still picture, resized: pattern.py
#   sudo test/local.sh files            files in and out: files.py
#
# Needs what build.sh has made (steps backend, gvisor, root) in $GVP_BUILD and
# QTB_IMAGE as build.sh does; pattern and files also need bench/mk-image.sh to have run,
# and control and restart TOR_MUXD: _build/default/unix/regress/muxd.exe of qubes-mirage-tor
# (dune build ./unix). SHOTS=DIRECTORY keeps the screenshots.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/bench/env.sh"
QTB_IMAGE=${QTB_IMAGE:-$QTB_BUILD/dist/qtb-root.img}
MODE=${1:-everyday}
case $MODE in
    everyday | control | restart) layers=$GVP_BUILD/layer ;;
    pattern | files) layers=$GVP_BUILD/pattern-layer:$GVP_BUILD/layer ;;
    *) sed -n '2,13s/^# \{0,1\}//p' "$0"; exit 2 ;;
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
    for m in "$W"/run/session-*/fb "$W/run/runsc/null-netns" "$W/cg" "$W/root" "$W/image"; do umount "$m" 2> /dev/null || true; done
    # never into something that is still mounted
    if grep -q " $W/" /proc/mounts; then echo "still mounted under $W" >&2; else rm -rf "${W:?}"; fi
}
trap end EXIT
chmod 711 "$W"
mkdir "$W"/{image,root,cg,run,grants,shots}
if [ "$MODE" = files ]; then
    # a "browser" that downloads what it finds in the folder of files copied in
    mkdir -p "$W/files"/{etc/qtb,gvp/bin}
    install -m 0755 "$(command -v busybox)" "$W/files/gvp/bin/"
    install -m 0755 "$HERE/../files.sh" "$W/files/gvp/bin/"
    printf '%s\n' / /gvp/bin/busybox sh /gvp/bin/files.sh > "$W/files/etc/qtb/browser.cmd"
    layers=$W/files:$layers
fi
mount -o loop,ro "$QTB_IMAGE" "$W/image"
mount -t overlay overlay -o "ro,lowerdir=$layers:$W/image" "$W/root"
mount -t cgroup2 none "$W/cg"

control=() tor="$QTB/torvm/qtb-muxd --verbose --socks $W/tor.sock"
if [ "$MODE" = control ] || [ "$MODE" = restart ]; then
    port=$((20000 + RANDOM % 10000))
    control=(--tor-control)
    tor="$(realpath "${TOR_MUXD:?}") 127.0.0.1:$port"
    export MUXD_VERBOSE=1
fi
if [ "$MODE" = restart ]; then
    if [ "${1-}" = plain ]; then control=(); fi
    # a call to a qube that may be off, as qrexec-client-vm and dom0 treat it
    printf '#!/bin/sh\necho "tor call $$: $1" >&2\n[ ! -e %s ] || { echo "Request refused" >&2; exit 126; }\nexec %s\n' \
        "$W/tor-off" "$tor" > "$W/tor"
    chmod +x "$W/tor"
    tor="$W/tor qtb.SocksMux"
fi
python3 -I "$HERE/../socks.py" "$W/tor.sock" "$W/socks.log" > "$W/socks.err" 2>&1 &
pids+=($!)
"$GVPOOLD" --screen 1920x1080 --root "$W/root" --run "$W/run" --runsc "$RUNSC_DIR/runsc" --listen "$W/display.sock" \
    --cgroup "$W/cg/gvpool-${W##*.}" --no-memory-limit --fake-grants "$W/grants" ${SESSION_LOG:+--session-log "$SESSION_LOG"} \
    "${control[@]}" --tor-command "$tor" > "$W/log" 2>&1 &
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
    control) timeout 200 python3 "$HERE/../control.py" "$W/display.sock" "$W/grants" "$W/log" "$W/shots" "$port" || rc=$? ;;
    restart)
        timeout 200 python3 "$HERE/../restart.py" "$W/display.sock" "$W/grants" "$W/log" "$W/shots" "$port" "$W/tor-off" ${#control[@]} || rc=$? ;;
    files) timeout 100 python3 "$HERE/../files.py" "$W/display.sock" "$W/grants" "$W/shots" || rc=$? ;;
    pattern) timeout 600 python3 "$HERE/../pattern.py" "$W/display.sock" "$W/grants" "$@" || rc=$? ;;
esac
cat "$W/log"
if [ -n "${SHOTS-}" ]; then cp "$W"/shots/* "$SHOTS/" || true; fi
exit "$rc"
