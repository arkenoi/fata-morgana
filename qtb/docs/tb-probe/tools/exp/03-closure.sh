#!/bin/bash
# Experiment 3: runtime file closure.
#   c1  strace -f of a first start (empty profile), 25 s
#   c2  strace -f of a later start (already-initialised profile), 25 s
# closure.py turns both logs into closure-files.txt / closure-packages.txt /
# closure-missing.txt / closure-sockets.txt / closure-summary.json (written to
# $OUT, default: the directory above tools/).  mkroot.py then builds a root
# directory from the list and the browser is started inside it, which is the
# test that the list is complete.
set -eu
T="$(cd "$(dirname "$0")/.." && pwd)"
B="${TBPROBE_BUILD:-$(dirname "${QTB_BUILD:-$HOME/.cache/qtb-build}")/tbprobe}"
M="${TBPROBE_MOUNT:-/opt/tbprobe}"
L="${TBPROBE_LOGS:-$B/logs}"
OUT="${OUT:-$(dirname "$T")}"
SEED="${SEED:-/dev/shm/tbprobe-prof/later}"
STD="--socks unix --env TOR_PROVIDER=none --env TOR_SOCKS_IPC_PATH=@SOCKS_UNIX@"

python3 "$T/tbprobe.py" run --label c1-strace-fresh --strace $STD --idle 25 --settle 6 --timeout 180 \
        --save-profile --save-home
rm -rf /dev/shm/tbprobe-prof/c2; cp -a "$SEED" /dev/shm/tbprobe-prof/c2
python3 "$T/tbprobe.py" run --label c2-strace-later --strace $STD --profile /dev/shm/tbprobe-prof/c2 \
        --idle 25 --settle 6 --timeout 180

python3 "$T/closure.py" "$L/c1-strace-fresh/strace.txt" "$L/c2-strace-later/strace.txt" --out "$OUT" \
        --exclude "$M/dist/tor-browser" --exclude /dev/shm/tbprobe-run --exclude /dev/shm/tbprobe-prof \
        --exclude "$B"

rm -rf "$B/roots/R0"; mkdir -p "$B/roots"
python3 "$T/mkroot.py" --closure "$OUT/closure-files.txt" --root "$B/roots/R0"
python3 "$T/tbprobe.py" run --label r0-pivot --chroot "$B/roots/R0" $STD --idle 12
