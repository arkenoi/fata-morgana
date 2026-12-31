#!/bin/bash
# try.sh BUNDLE: does the browser in BUNDLE/lib work in its sandbox, on this
# machine? For fata-morgana-browser, before a new one takes the place of an old
# one: a new Tor Browser may need a system call that gvpoold does not let
# through yet, or another library.
#
# gvpoold runs as gvpool.service says, but for what only the backend qube has.
# In place of the proxy qube and of tor there are the programs of gvpool's
# tests, so nothing here reaches a network. Needs systemd.
set -euo pipefail
HERE=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
b=$(cd "${1:?}" && pwd)
unit=fata-morgana-try.service W=/run/fata-morgana-try stub=''
end() {
    systemctl stop "$unit" 2> /dev/null || true
    [ -z "$stub" ] || kill "$stub" 2> /dev/null || true
    rm -rf "$W" "/run/systemd/system/$unit"
    systemctl daemon-reload
}
trap end EXIT
systemctl stop "$unit" 2> /dev/null || true
rm -rf "$W"
mkdir -m 0711 "$W"
mkdir "$W"/{tor,grants,log}
chown 65534:65534 "$W/tor"
chmod 1777 "$W/log"
setpriv --reuid=65534 --regid=65534 --clear-groups python3 -I "$HERE/socks.py" "$W/tor/socket" "$W/tor/log" &
stub=$!
for _ in $(seq 100); do [ ! -S "$W/tor/socket" ] || break; sleep 0.1; done
chmod 666 "$W/tor/socket"
{
    sed -E '/^(ExecCondition|ExecStart|ExecStartPost|ExecStopPost|RuntimeDirectory|RuntimeDirectoryMode|Restart|RestartSec|After|Wants|Before)=/d; /^\[Install\]/,$d' "$b/gvpool.service"
    printf 'RuntimeDirectory=%s/run\nRuntimeDirectoryMode=0711\nReadWritePaths=%s/grants %s/log\n' "${W#/run/}" "$W" "$W"
    printf 'ExecStart=%s/lib/gvpoold --screen 1920x1080 --root %s/lib/root.erofs --runsc %s/lib/runsc --run %s/run --listen %s/run/display.sock' "$b" "$b" "$b" "$W" "$W"
    printf ' --no-memory-limit --start-timeout 180 --tor-control --session-log %s/log --fake-grants %s/grants --tor-command "%s/qtb/torvm/qtb-muxd --socks %s/tor/socket"\n' "$W" "$W" "$HERE" "$W"
} > "/run/systemd/system/$unit"
systemctl daemon-reload
systemctl start "$unit"
for _ in $(seq 300); do [ ! -S "$W/run/display.sock" ] || break; sleep 0.1; done
rc=0
timeout 900 python3 -B "$HERE/try.py" "$W/run/display.sock" "$W/grants" "$W/tor/log" || rc=$?
if [ "$rc" != 0 ]; then
    journalctl -u "$unit" -n 50 --no-pager || true
    tail -n 50 "$W"/log/* || true
    if [ -n "${SHOTS-}" ]; then cp "$W"/grants/*.png "$SHOTS/" || true; fi
fi
exit "$rc"
