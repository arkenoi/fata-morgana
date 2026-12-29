#!/bin/bash
# Real tor with the qtb torrc snippet (test g, first half).
#
# Starts the system's tor binary as its own user (debian-tor) with a
# temporary DataDirectory and exactly torrc.d/40_qtb.conf, and shows that
#   1. tor accepts the snippet (--verify-config),
#   2. it creates /run/tor/qtb-socks.sock as a socket with mode 0666,
#   3. tor reports the listener with all flags as configured,
#   4. a user that is neither root nor debian-tor gets a SOCKS5 answer with
#      username/password authentication on it (qtb-muxd --probe),
#   5. the same handshake works through qtb-socks (mode mux), the fake
#      qrexec-client-vm and qtb-muxd,
#   6. a reload with an unchanged configuration keeps the listener that is
#      open, even while tor could not create the socket again: once tor
#      runs, a lost permission (an AppArmor rule that a package took away)
#      only matters at the next start, which is when qtb-tor-setup runs,
#   7. tor refuses a configuration that includes a file which is not there,
#      with and without the snippet: what qtb-tor-setup takes as "not about
#      the listener" (a Whonix gateway before its generated file exists),
#   8. what the installer has to guard against is real: tor refuses the
#      snippet next to "SocksPort 0", and tor exits on reload when it
#      cannot create a listener.
#
# tor cannot reach the network here and is not meant to: its only "bridge"
# is the local discard port, so it never connects anywhere else.
# Needs root. Creates /run/tor (as the tor package's unit would) if missing
# and removes it again; touches nothing else outside its temporary
# directory. Requires guest/socks/build.sh all to have been run.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
torvm=$(dirname "$here")
: "${QTB_BUILD:=$HOME/.cache/qtb-build}"
net=$QTB_BUILD/net
sock=/run/tor/qtb-socks.sock
tor_user=debian-tor
as_tor=(setpriv --reuid "$tor_user" --regid "$tor_user" --init-groups)
fails=0
tor_pid=
socks_pid=
made_run_tor=

# Other users must be able to reach the directory, which they cannot
# inside the build directory.
tmp=$(mktemp -d /var/tmp/qtb-tor-test.XXXXXX)

cleanup() {
    for pid in $tor_pid $socks_pid; do
        kill "$pid" 2>/dev/null || true
    done
    mkdir -p "$net/test"
    cp "$tmp/data/tor.log" "$net/test/tor-test.log" 2>/dev/null || true
    rm -rf "$tmp"
    rm -f "$sock"
    if [ -n "$made_run_tor" ]; then
        rmdir /run/tor 2>/dev/null || true
    fi
}
trap cleanup EXIT

ok() { echo "ok   $*"; }
bad() {
    echo "FAIL $*"
    fails=$((fails + 1))
}

if pgrep -x tor >/dev/null; then
    echo "a tor is already running here; not touching it" >&2
    exit 1
fi
if [ ! -d /run/tor ]; then
    install -m 02755 -o "$tor_user" -g "$tor_user" -d /run/tor
    made_run_tor=1
fi

chmod 755 "$tmp"
# As user nobody: the source tree may be in a home that only its owner enters.
install -m 0755 "$torvm/qtb-muxd" "$tmp/qtb-muxd"
mkdir "$tmp/data" "$tmp/torrc.d"
chown "$tor_user:$tor_user" "$tmp/data"
chmod 700 "$tmp/data"
cp "$torvm/torrc.d/40_qtb.conf" "$tmp/torrc.d/"
cat >"$tmp/torrc" <<END
DataDirectory $tmp/data
Log notice file $tmp/data/tor.log
PidFile $tmp/data/tor.pid
ControlSocket $tmp/data/control
CookieAuthentication 1
CookieAuthFile $tmp/data/cookie
UseBridges 1
Bridge 127.0.0.1:9
%include $tmp/torrc.d/*.conf
END
tor --version | head -1

# 1
if "${as_tor[@]}" tor --verify-config -f "$tmp/torrc" --hush; then
    ok "tor accepts the snippet"
else
    bad "tor rejects the snippet"
fi

"${as_tor[@]}" tor -f "$tmp/torrc" --quiet &
tor_pid=$!
for _ in $(seq 50); do
    [ -S "$sock" ] && break
    sleep 0.1
done

# 2
if [ "$(stat -c '%F %a %U' "$sock" 2>/dev/null)" = "socket 666 $tor_user" ]; then
    ok "$sock: $(stat -c '%A %U:%G' "$sock")"
else
    bad "$sock: $(stat -c '%F %a %U' "$sock" 2>&1)"
fi
grep -F "Opened Socks listener connection (ready) on $sock" "$tmp/data/tor.log" ||
    bad "tor did not log the listener"

# 3
conf=$(
    python3 -I - "$tmp/data" <<'END'
import socket, sys
d = sys.argv[1]
s = socket.socket(socket.AF_UNIX)
s.connect(d + "/control")
cookie = open(d + "/cookie", "rb").read().hex()
s.sendall(("AUTHENTICATE %s\r\nGETCONF SocksPort\r\n"
           "GETINFO net/listeners/socks\r\nQUIT\r\n" % cookie).encode())
out = b""
while True:
    part = s.recv(4096)
    if not part:
        break
    out += part
print(out.decode().replace("\r", ""))
END
)
while read -r line; do
    echo "     tor says: $line"
done <<<"$conf"
want="250 SocksPort=unix:$sock WorldWritable IPv6Traffic PreferIPv6 KeepAliveIsolateSOCKSAuth ExtendedErrors"
if echo "$conf" | grep -qxF "$want" &&
    echo "$conf" | grep -qF "net/listeners/socks=\"unix:$sock\""; then
    ok "tor reports the listener with all five flags"
else
    bad "tor does not report the listener as configured"
fi

# 4
if setpriv --reuid nobody --regid nogroup --clear-groups \
    python3 -I "$tmp/qtb-muxd" --probe; then
    ok "user nobody: SOCKS5 with username/password on the socket"
else
    bad "probe as user nobody failed"
fi

# 5
: >"$tmp/activated"
QTB_FAKE_MUX_CMD="/usr/bin/python3 -I $torvm/qtb-muxd" \
    "$net/qtb-socks" -m mux -l "$tmp/browser.sock" -g "$tmp/activated" \
    -q "$net/test/fake-qrexec-client-vm" 2>"$tmp/qtb-socks.log" &
socks_pid=$!
for _ in $(seq 50); do
    [ -S "$tmp/browser.sock" ] && break
    sleep 0.1
done
if python3 -I "$tmp/qtb-muxd" --probe --socks "$tmp/browser.sock"; then
    ok "the same handshake through qtb-socks (mux) and qtb-muxd"
else
    bad "handshake through qtb-socks failed"
    cat "$tmp/qtb-socks.log"
fi
kill "$socks_pid"
wait "$socks_pid" || true
socks_pid=

# 6
inode=$(stat -c %i "$sock")
dir_mode=$(stat -c %a /run/tor)
chmod a-w /run/tor
if "${as_tor[@]}" touch /run/tor/qtb-test-probe 2>/dev/null; then
    rm -f /run/tor/qtb-test-probe
    bad "control: tor's user can still create files in /run/tor"
fi
kill -HUP "$tor_pid"
for _ in $(seq 50); do
    grep -q 'Received reload signal' "$tmp/data/tor.log" && break
    sleep 0.1
done
sleep 1
chmod "$dir_mode" /run/tor
if kill -0 "$tor_pid" 2>/dev/null &&
    grep -q 'Received reload signal' "$tmp/data/tor.log" &&
    [ "$(stat -c %i "$sock" 2>/dev/null)" = "$inode" ] &&
    setpriv --reuid nobody --regid nogroup --clear-groups \
        python3 -I "$tmp/qtb-muxd" --probe; then
    ok "reload while tor could not create the socket: the open listener stays"
else
    bad "reload while tor could not create the socket: listener or tor is gone"
fi

# 7
grep -v '^%include' "$tmp/torrc" >"$tmp/torrc.plain"
for conf in torrc torrc.plain; do
    cp "$tmp/$conf" "$tmp/$conf.early"
    echo "%include $tmp/written-later.conf" >>"$tmp/$conf.early"
done
if "${as_tor[@]}" tor --verify-config -f "$tmp/torrc.early" --hush \
    >"$tmp/verify.out" 2>&1 ||
    "${as_tor[@]}" tor --verify-config -f "$tmp/torrc.plain.early" --hush \
        >>"$tmp/verify.out" 2>&1; then
    bad "tor accepts a configuration that includes a missing file"
else
    ok "a missing %include: refused with and without the snippet; tor says:"
    grep -m1 -o 'Error reading included.*' "$tmp/verify.out" | sed 's/^/     /'
fi
: >"$tmp/written-later.conf"
if "${as_tor[@]}" tor --verify-config -f "$tmp/torrc.early" --hush; then
    ok "the same configuration once that file exists: accepted"
else
    bad "tor still refuses the configuration with the file in place"
fi

# 8
echo "SocksPort 0" >"$tmp/torrc.d/10_relay_only.conf"
if "${as_tor[@]}" tor --verify-config -f "$tmp/torrc" --hush \
    >"$tmp/verify.out" 2>&1; then
    bad "tor accepts the snippet next to 'SocksPort 0'"
else
    ok "tor refuses the snippet next to 'SocksPort 0'; --verify-config says:"
    grep -m1 -o 'You specified.*' "$tmp/verify.out" | sed 's/^/     /'
fi
rm "$tmp/torrc.d/10_relay_only.conf"

echo "SocksPort unix:/root/qtb-denied.sock WorldWritable" \
    >"$tmp/torrc.d/50_denied.conf"
if "${as_tor[@]}" tor --verify-config -f "$tmp/torrc" --hush; then
    ok "--verify-config does not notice a socket tor may not create"
else
    bad "unexpected: --verify-config refused the unbindable socket"
fi
kill -HUP "$tor_pid"
gone=
for _ in $(seq 50); do
    if ! kill -0 "$tor_pid" 2>/dev/null; then
        gone=1
        break
    fi
    sleep 0.1
done
if [ -n "$gone" ]; then
    wait "$tor_pid" && status=0 || status=$?
    tor_pid=
    ok "tor exits (status $status) on reload when it cannot create a listener:"
    grep -o 'Restart failed.*' "$tmp/data/tor.log" | tail -1 | sed 's/^/     /'
else
    bad "tor survived a reload with a listener it cannot create"
fi

echo "$fails failed"
[ "$fails" = 0 ]
