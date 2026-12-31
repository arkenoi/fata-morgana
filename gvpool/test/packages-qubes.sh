#!/bin/bash
# Tests the packages on a real Qubes system that has Fata Morgana from bundles.
# For a machine that is there for tests: it closes browsers and updates the
# template. Run in dom0, as the normal user, with gvpool-manager running:
#
#   packages-qubes.sh QUBE DIR    QUBE:DIR has the .deb and the .rpm, made
#   packages-qubes.sh back QUBE DIR
#                                 QUBE:DIR has the two bundles to go back to
#
# QUBE can be dom0. Nobody has to be there, and the screen can be locked. What
# has to be there is looked at first, before anything is changed.
# First the version before the current one is installed, so that there is an
# update to be made. Takes about half an hour, most of it over the network. To
# run it again, also after a failure, go back first.
set -euo pipefail
back=0
if [ "${1-}" = back ]; then back=1; shift; fi
[ $# = 2 ] || { sed -n '2,/^set /s/^# \{0,1\}//p' "$0"; exit 2; }
q=$1 dir=$2 B=gvp-backend
[[ $dir =~ ^/[A-Za-z0-9/._-]+$ ]] || { echo "not a plain path: $dir" >&2; exit 2; }
read -r -a options < <(qvm-features $B gvpool-options)
T=''
for ((i = 0; i < ${#options[@]}; i++)); do [ "${options[i]}" != --template ] || T=${options[i + 1]}; done
[ -n "$T" ] || { echo "Fata Morgana is not installed here" >&2; exit 1; }
W=$(mktemp -d)
trap 'rm -rf "$W"' EXIT
f() { qvm-features $B "$1" 2> /dev/null || true; }
in_t() { qvm-run --pass-io --no-gui -u root "$T" "$1"; }
from() { if [ "$q" = dom0 ]; then bash -c "$1"; else qvm-run --pass-io --no-gui "$q" "$1" < /dev/null; fi; }
# dom0's disk can be small: what is there already is not copied
get() { if [ "$q" = dom0 ]; then ln -sf "$dir/$1" "$W/$2"; else from "cat $dir/$1" > "$W/$2"; fi; [ -s "$W/$2" ]; }
n=0
check() { local what=$1; shift; if "$@"; then n=$((n + 1)); echo "ok   $what"; else echo "FAIL $what"; qvm-features $B | grep gvpool || true; exit 1; fi; }
# until SECONDS COMMAND...
until_() { local end=$((SECONDS + $1)); shift; until "$@"; do [ $SECONDS -lt $end ] || return 1; sleep 3; done; }
runs() { [ "$(qvm-run --pass-io --no-gui -u root $B 'cat /usr/lib/gvpool/release' 2> /dev/null | cut -d+ -f1)" = "$1" ]; }
installed() { [ "$(f gvpool-release | cut -d' ' -f2)" = "$1" ]; }
off() { ! qvm-check --quiet --running "$1" 2> /dev/null; }
windows() { qvm-ls --raw-data --fields NAME,STATE,TEMPLATE | awk -F'|' '$2 == "Running" && $3 == "fata-morgana"' | wc -l; }
open_now() { [ "$(windows)" -ge "$1" ]; }
state() { [ "$(f gvpool-state)" = "$1" ]; }
known() { [ "$(qvm-features "$T" updates-available 2> /dev/null)" = 1 ]; }
look() { qvm-features --unset $B gvpool-looked 2> /dev/null || true; }       # the manager's daily look, now

if [ $back = 1 ]; then
    get gvpool-dom0.tar.gz dom0.tar.gz; get gvpool-backend.tar.gz backend.tar.gz
    in_t 'cat > /var/tmp/b.tar.gz' < "$W/backend.tar.gz"
    in_t 'apt-get -yq purge fata-morgana-backend && tar -C /var/tmp -xzf /var/tmp/b.tar.gz && sh /var/tmp/gvpool-backend/install.sh && rm -rf /var/tmp/gvpool-backend /var/tmp/b.tar.gz /var/tmp/says'
    qvm-shutdown --wait "$T"
    tar -C "$W" -xzf "$W/dom0.tar.gz"
    "$W/gvpool-dom0/install.sh" "${options[@]}" --older --yes
    ! rpm -q fata-morgana-dom0 > /dev/null || sudo rpm -e fata-morgana-dom0
    # versions before the packages do not know these
    for x in gvpool-packages gvpool-state gvpool-protocol gvpool-looked; do qvm-features --unset $B $x 2> /dev/null || true; done
    echo "back; start gvpool-manager again: (systemd-cat -t gvpool-manager gvpool-manager &)"
    exit 0
fi

echo "== the packages, over what is there"
names=$(from "cd $dir && ls" | grep -E '^fata-morgana-(backend_[0-9]+_amd64\.deb|dom0-[0-9]+-1\.noarch\.rpm)$')
[ "$(wc -l <<< "$names")" = 2 ] || { echo "$q:$dir does not have one of each" >&2; exit 1; }
get "$(grep deb <<< "$names")" p.deb
get "$(grep rpm <<< "$names")" p.rpm
# With what each Debian template has; curl only comes with our package. The first
# try can fail when it is what starts the Tor qube.
now=''
for _ in 1 2 3 4 5; do
    now=$(in_t '/usr/lib/apt/apt-helper download-file https://aus1.torproject.org/torbrowser/update_3/release/download-linux-x86_64.json /var/tmp/now.json > /dev/null 2>&1 && cat /var/tmp/now.json; rm -f /var/tmp/now.json' < /dev/null | grep -oE '"version" *: *"[0-9.]+"' | grep -oE '[0-9.]+') && break
    sleep 20
done
[[ $now =~ ^[0-9.]+$ ]] || { echo "$T does not reach the Tor Project through Qubes' updates proxy" >&2; exit 1; }
room=$(in_t 'df -m --output=avail /' | tail -n 1)
! in_t 'dpkg -s fata-morgana-backend' > /dev/null 2>&1 < /dev/null || { echo "$T has the packages already: go back first" >&2; exit 1; }
[ -n "${DISPLAY:-}" ] && [ -n "${DBUS_SESSION_BUS_ADDRESS:-}" ] || { echo "this needs DISPLAY and DBUS_SESSION_BUS_ADDRESS of the user's session" >&2; exit 1; }
[ "$room" -gt 6000 ] || { echo "$T has only $room MiB free, and 6000 are needed" >&2; exit 1; }
pgrep -u "$(id -u)" -f gvpool-manager > /dev/null || { echo "gvpool-manager does not run" >&2; exit 1; }
echo "     from $(f gvpool-release), options: ${options[*]}, $room MiB free in $T"
in_t 'cat > /var/tmp/p.deb' < "$W/p.deb"
in_t 'apt-get -q update && apt-get -yq install --no-install-recommends /var/tmp/p.deb && rm /var/tmp/p.deb'
before=${now%.*}.$((${now##*.} - 1))
echo "     Tor Browser $now is the current one, $before goes first"
t=$SECONDS
in_t "echo '{\"version\": \"$before\"}' > /var/tmp/says; FMB_CURRENT=file:///var/tmp/says FMB_PROTO==https,file FMB_DIST=https://archive.torproject.org/tor-package-archive/torbrowser fata-morgana-browser install" | grep "^Fata Morgana" || true
check "the template has Tor Browser $before, after $((SECONDS - t)) s" [ "$(in_t 'fata-morgana-browser status' | cut -d' ' -f4 | cut -d+ -f1)" = "$before" ]
in_t 'df -h /' | tail -1
qvm-shutdown --wait "$T"
sudo rpm -U --replacepkgs "$W/p.rpm"
fata-morgana-setup "${options[@]}" --yes
qvm-features $B gvpool-looked "$(date +%s)"      # not at once: there has to be a window first
(systemd-cat -t gvpool-manager gvpool-manager > /dev/null 2>&1 &)
check "the backend runs it" until_ 180 runs "$before"

echo "== the daily look"
qvm-run -q -a --service --dispvm=fata-morgana -- qubes.StartApp+tor-browser > /dev/null 2>&1 &
check "a window opens" until_ 60 open_now 1
sleep 20
open=$(windows)
qvm-features --unset "$T" updates-available 2> /dev/null || true
t=$SECONDS
look
check "it finds $now, after some minutes" until_ 2400 state "ready $now"
echo "     $((SECONDS - t)) s"
check "Qubes knows of the update" until_ 30 known
check "the template is off again" until_ 120 off "$T"

echo "== Qubes Update"
t=$SECONDS
sudo qubes-vm-update --targets "$T" --show-output > "$W/update" 2>&1 || { tail -n 40 "$W/update"; exit 1; }
grep -i fata-morgana "$W/update" || true
check "it installs $now, after $((SECONDS - t)) s" grep -q "fata-morgana-browser.* $now" "$W/update"
qvm-shutdown --wait "$T" 2> /dev/null || true
check "the window is still there" open_now "$open"
check "  with the browser it had" runs "$before"
echo "== CLOSE THE BROWSER'S WINDOW NOW, or wait: it is ended in a minute"
sleep 60
for x in $(qvm-ls --raw-data --fields NAME,STATE,TEMPLATE | awk -F'|' '$2 == "Running" && $3 == "fata-morgana" { print $1 }'); do qvm-kill "$x" || true; done
check "then the backend starts with $now" until_ 600 runs "$now"
look
check "the manager knows, too" until_ 900 installed "$now"
echo "all $n checks passed"
