#!/bin/bash
# Experiment 2: launch path.
#   wrapper = Browser/firefox       (sh script: dirname, abicheck, exec firefox.real)
#   real    = Browser/firefox.real  (the ELF binary, started directly)
#   stb     = Browser/start-tor-browser --verbose  (bash script; needs a writable install)
# plus: what happens on a read-only install without --profile, and the three
# D-Bus situations (address unset -> libdbus autolaunch, "disabled:", real bus).
# All rows use the already-initialised profile $SEED (copied, mtimes kept) and
# a warm page cache; N starts each.
set -u
T="$(cd "$(dirname "$0")/.." && pwd)"
B="${TBPROBE_BUILD:-$(dirname "${QTB_BUILD:-$HOME/.cache/qtb-build}")/tbprobe}"
M="${TBPROBE_MOUNT:-/opt/tbprobe}"
SEED="${SEED:-/dev/shm/tbprobe-prof/later}"
N="${N:-5}"
P="python3 $T/tbprobe.py run"
STD="--socks unix --env TOR_PROVIDER=none --env TOR_SOCKS_IPC_PATH=@SOCKS_UNIX@ --idle 15 --quit-gracefully"
one() { "$@" 2>&1 | grep -E '^\[' | cut -c1-330; }

prof() { rm -rf "/dev/shm/tbprobe-prof/$1"; cp -a "$SEED" "/dev/shm/tbprobe-prof/$1"; echo "/dev/shm/tbprobe-prof/$1"; }

one $P --label l2-wrapper --repeat $N $STD --profile "$(prof l2a)"
one $P --label l2-real    --repeat $N $STD --profile "$(prof l2b)" --launcher real
one $P --label l2-dbus-disabled --repeat $N $STD --profile "$(prof l2c)" --launcher real \
       --env DBUS_SESSION_BUS_ADDRESS=disabled:
one $P --label l2-dbus-session  --repeat $N $STD --profile "$(prof l2d)" --launcher real --dbus session

# start-tor-browser on a pristine writable copy (run 1 = first run, 2..N later)
rm -rf "$B/rw"; cp -a "$B/dist" "$B/rw"; chown -R "${TBPROBE_USER:-tbuser}": "$B/rw"
one $P --label l2-stb-rw --repeat $N $STD --launcher stb --install "$M/rw/tor-browser/Browser" --save-home

# the same script on the read-only install: expected not to work
one $P --label l2-stb-readonly $STD --launcher stb --no-window-ok 20 --timeout 40 --idle 0
# firefox.real without --profile on the read-only install
one $P --label l2-real-noprofile-readonly $STD --launcher real --no-profile-arg --no-window-ok 20 --timeout 40 --idle 0
