#!/bin/bash
# The live half of install.sh: what it does to a tor that is running. Above
# all, that a tor which cannot open the new listener is running again when
# install.sh ends, and still runs after its next start and the next boot: the
# qubes behind a tor qube have no other way to the network.
#
# Real here: the scripts, and tor with the configuration of its package. A
# tor that may not create a unix socket exits when it is reloaded; when it is
# started as root it only warns, and exits at the next reload. Whonix reloads
# it right after every start (ExecStartPost=/bin/kill -HUP, in a drop-in of
# anon-gw-anonymizer-config for tor@default.service), and so does the sandbox
# for mode appvm. The network is not real: tor
# gets a network namespace of its own with nothing in it. A stand-in is
# systemctl (written below). It does what was read in systemd v257 (README.md,
# "Before every start of tor") for the unit tor@default.service:
#   - a start and a restart first run the unit that qtb links to it, once
#     "daemon-reload" has made the links known;
#   - a tor that ends with an error is started again (Restart=on-failure in
#     tor's unit), five times, and then no start is accepted. systemd forgets
#     that after 10 s or on "reset-failed", the stand-in only on the latter.
#
# Everything happens in namespaces of its own (mount, pid, network) and in a
# chroot whose files are an overlay on this machine's: nothing is written to
# the machine, and every process ends with the test.
# Needs root and the tor package. Prints one line per check.
set -euo pipefail

self=$(readlink -f "${BASH_SOURCE[0]}")
torvm=$(dirname "$(dirname "$self")")
# TORVM: another copy of the scripts to test, for example without a fix.
torvm=${TORVM:-$torvm}
defaults=/usr/share/tor/tor-service-defaults-torrc

if [ "${1:-}" != --inside ]; then
    if [ "$(id -u)" != 0 ] || [ ! -f "$defaults" ] || ! command -v tor >/dev/null; then
        echo "test_live.sh: needs root and the Debian or Ubuntu package of tor" >&2
        exit 1
    fi
    export TORVM="$torvm"
    exec unshare --mount --net --pid --fork --kill-child bash "$self" --inside
fi

# ---- the sandbox ---------------------------------------------------------

mount --make-rprivate /
base=$(mktemp -d)
mount -t tmpfs tmpfs "$base"
trap 'umount -l "$base" && rmdir "$base"' EXIT

live=/run/qtb-live # in the sandbox: what the stand-in remembers
fails=0
root=

ok() { echo "ok   $*"; }
bad() {
    echo "FAIL $*"
    fails=$((fails + 1))
}

inside() { chroot "$root" /usr/bin/env PATH="$live/bin:/usr/sbin:/usr/bin:/sbin:/bin" "$@"; }

# sandbox NAME [no-default-ports]: a fresh copy of this machine's files in
# $root, with a running tor and no trace of qtb. With the second argument the
# package's defaults file sets no SocksPort, as another package's might not.
sandbox() {
    # The tor of the sandbox before this one: they share the port 9050.
    [ -z "$root" ] || inside systemctl stop tor@default.service
    root=$base/$1/root
    mkdir -p "$base/$1/upper" "$base/$1/work" "$root"
    mount -t overlay overlay \
        -o "lowerdir=/,upperdir=$base/$1/upper,workdir=$base/$1/work" "$root"
    mount -t proc proc "$root/proc"
    mount --bind /dev "$root/dev"
    if [ "${2:-}" = no-default-ports ]; then
        sed -i '/^SocksPort/d' "$root$defaults"
    fi
    # A copy of the scripts, wherever the original is mounted.
    mkdir -p "$root/run/systemd/system" "$root$live/bin" "$root$live/torvm" "$root/rw/config"
    cp -r "$torvm/." "$root$live/torvm/"
    rm -rf "$root/run/tor" "$root/etc/torrc.d"
    systemctl_stand_in >"$root$live/bin/systemctl"
    chmod 755 "$root$live/bin/systemctl"
    : >"$root$live/starts"
    inside systemctl start tor@default.service
    before=$(sha256sum <"$root/etc/tor/torrc")
}

systemctl_stand_in() {
    printf '%s\n' '#!/bin/sh' "live=$live" "defaults=$defaults"
    cat <<'END'
sock=/run/tor/qtb-socks.sock
unit=tor@default.service
repair=qtb-tor-setup.service

running() { # zombies do not count
    pid=$(cat "$live/pid" 2>/dev/null) &&
        grep -qs '^State:[^Z]*$' "/proc/$pid/status"
}
stop() {
    if running; then
        kill -INT "$pid"
        while running; do sleep 0.1; done
    fi
}
start() {
    [ "$(wc -l <"$live/starts")" -lt 5 ] || {
        echo "Start request repeated too quickly." >&2
        return 1
    }
    echo start >>"$live/starts"
    if [ -e "$live/wanted" ]; then
        # ExecStart= of the unit; its failure does not keep tor from starting.
        sh -c "$(sed -n 's/^ExecStart=//p' "/etc/systemd/system/$repair")"
    fi
    # The ExecStartPre= and ExecStart= of tor's unit.
    install -m 02755 -o debian-tor -g debian-tor -d /run/tor
    rm -f /run/tor/control
    tor --defaults-torrc "$defaults" -f /etc/tor/torrc --RunAsDaemon 0 \
        >>"$live/tor.log" 2>&1 &
    echo $! >"$live/pid"
    for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25; do
        sleep 0.2
        running || return 1
        if [ -S /run/tor/control ]; then
            if [ -e "$live/whonix" ]; then kill -HUP "$pid"; fi
            sleep 1
            running
            return
        fi
    done
    return 1
}
start_again() { # Restart=on-failure
    until start; do
        [ "$(wc -l <"$live/starts")" -lt 5 ] || return 1
    done
}

echo "$*" >>"$live/calls"
case "$1 ${2:-} ${3:-}" in
"is-active --quiet $unit") running ;;
"is-active --quiet "*) exit 3 ;;
"daemon-reload "*)
    if [ -e "/etc/systemd/system/$unit.wants/$repair" ]; then
        : >"$live/wanted"
    else
        rm -f "$live/wanted"
    fi
    ;;
"reload $unit ")
    running || exit 1
    kill -HUP "$pid"
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        sleep 0.2
        running || break
    done
    running || start_again || exit 0 # after "reload" has returned
    ;;
"stop $unit ") stop ;;
"start $unit " | "restart $unit ")
    stop
    start || start_again
    ;;
"reset-failed $unit ") : >"$live/starts" ;;
*)
    echo "stand-in for systemctl: not prepared for: $*" >&2
    exit 64
    ;;
esac
END
}

# The nearest thing to an AppArmor or SELinux rule that is not in force: tor
# can create everything it could before, but not this one socket.
forbid() { mkdir -p "$root/run/tor/qtb-socks.sock/in-the-way"; }

tor_runs() { inside systemctl is-active --quiet tor@default.service; }
as_before() {
    [ "$(sha256sum <"$root/etc/tor/torrc")" = "$before" ] &&
        [ ! -e "$root/etc/tor/qtb-socks.torrc" ] &&
        [ ! -e "$root/etc/torrc.d/40_qtb.conf" ]
}
log() { echo "$root$live/install.log"; }
# The two listeners of the package's defaults file.
port_9050() { grep -q ' 0100007F:235A 00000000:0000 0A ' /proc/net/tcp; }
own_listeners() { [ -S "$root/run/tor/socks" ] && port_9050; }
install_in() { inside sh "$live/torvm/install.sh" --mode "$1" >"$(log)" 2>&1; }
# See what happened when a check failed; the sandbox is gone afterwards.
show() { sed 's/^/     | /' "$(log)" "$root$live/calls"; tail -n 5 "$root$live/tor.log"; }

# ---- the cases -----------------------------------------------------------

sandbox works
if tor_runs && install_in system && grep -q 'check passed' "$(log)" && tor_runs; then
    ok "tor may open the listener: it does, on reload, and the check passes"
else
    bad "tor may open the listener, but the installation failed"
    show
fi
if inside systemctl restart tor@default.service >"$(log)" 2>&1 && tor_runs &&
    inside sh "$live/torvm/install.sh" --check --mode system >>"$(log)" 2>&1; then
    ok "and again after a restart of tor"
else
    bad "after a restart of tor"
    show
fi
if own_listeners; then
    ok "tor still has its own listeners, 127.0.0.1:9050 and /run/tor/socks"
else
    bad "tor lost a listener that it had before"
fi
# The unit that runs before tor puts the qtb block behind the user's new line.
# Without that, tor would open port 9050 twice, and exit.
echo 'SocksPort 9050 IsolateDestAddr' >>"$root/etc/tor/torrc"
if inside systemctl restart tor@default.service >"$(log)" 2>&1 && tor_runs &&
    inside sh "$live/torvm/install.sh" --check --mode system >>"$(log)" 2>&1; then
    ok "a SocksPort line of the user's after the qtb block: tor restarts"
else
    bad "a SocksPort line of the user's after the qtb block"
    show
fi
sed -i '/^SocksPort 9050 IsolateDestAddr$/d' "$root/etc/tor/torrc"
if inside sh "$live/torvm/uninstall.sh" --mode system >"$(log)" 2>&1 && tor_runs && as_before; then
    ok "uninstall: tor keeps running, with its configuration as before"
else
    bad "uninstall on a running system"
    show
fi

sandbox built-in no-default-ports
if ! port_9050; then
    bad "control: tor has no built-in port 9050 to lose"
elif install_in system &&
    inside systemctl restart tor@default.service >>"$(log)" 2>&1 && tor_runs && port_9050 &&
    inside sh "$live/torvm/install.sh" --check --mode system >>"$(log)" 2>&1; then
    ok "no SocksPort anywhere: tor keeps its built-in 127.0.0.1:9050"
else
    bad "no SocksPort anywhere: tor lost its built-in 127.0.0.1:9050"
    show
fi

for mode in system appvm; do
    sandbox "refused-$mode"
    forbid
    if [ "$mode" = appvm ]; then : >"$root$live/whonix"; fi
    if install_in "$mode"; then
        bad "$mode: tor cannot open the listener, yet install reports success"
        show
    elif ! tor_runs; then
        bad "$mode: tor cannot open the listener, and does not run any more"
        show
    elif ! as_before; then
        bad "$mode: tor cannot open the listener, which is still configured"
        show
    else
        ok "$mode: tor cannot open the listener: it runs again without it"
    fi
    # The next start of tor, and what the next boot of an AppVM runs first.
    # (systemd-run finds no systemd here; the hook goes on without it.)
    hook=/rw/config/rc.local-early.d/40_qtb.rc
    if [ "$mode" = appvm ] && [ -e "$root$hook" ]; then
        mkdir -p "$root/rw/usrlocal"
        cp -r "$root/usr/local/lib" "$root/rw/usrlocal/"
        inside sh "$hook" >>"$(log)" 2>&1 || true
    fi
    inside systemctl reset-failed tor@default.service
    if ! inside systemctl restart tor@default.service >>"$(log)" 2>&1 || ! tor_runs; then
        bad "$mode: tor does not come up at its next start"
        show
    elif ! as_before; then
        bad "$mode: the next start puts the listener back"
        show
    else
        ok "$mode: and it runs after its next start"
    fi
done

echo "$fails failed"
[ "$fails" = 0 ]
