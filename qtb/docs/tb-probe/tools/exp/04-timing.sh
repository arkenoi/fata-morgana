#!/bin/bash
# Experiment 4: startup timing matrix.  Standard configuration for all rows:
#   Browser/firefox (the shipped sh wrapper) --profile <tmpfs dir>
#   TOR_PROVIDER=none TOR_SOCKS_IPC_PATH=<unix socket of the logging SOCKS server>
#   read-only install, HOME on tmpfs, Xvfb 1920x1080x24, no WM, no session bus
# "fresh"  = empty profile directory at every start (first-run cost included)
# "later"  = the same profile directory started again after a clean exit
# "cold"   = sync; echo 3 > /proc/sys/vm/drop_caches before every start
# NICE (default 0) is applied to the browser and Xvfb; set NICE=-10 on a busy
# shared host to approximate an idle machine.
set -u
T="$(cd "$(dirname "$0")/.." && pwd)"
P="python3 $T/tbprobe.py run"
STD="--socks unix --env TOR_PROVIDER=none --env TOR_SOCKS_IPC_PATH=@SOCKS_UNIX@ --idle 15 --nice ${NICE:-0}"
SUF="${SUFFIX:-}"
N="${N:-7}"; NC="${NC:-5}"
PROF=/dev/shm/tbprobe-prof/later$SUF
rm -rf "$PROF"; mkdir -p "$PROF"

$P --label t4-warm-fresh$SUF --repeat $N $STD
# seed the "later" profile: one fresh start, 40 s, clean exit
$P --label t4-seed$SUF $STD --profile "$PROF" --idle 40 --quit-gracefully
$P --label t4-warm-later$SUF --repeat $N $STD --profile "$PROF" --quit-gracefully
if [ "${COLD:-1}" = 1 ]; then
  $P --label t4-cold-later$SUF --repeat $NC $STD --profile "$PROF" --quit-gracefully --drop global
  $P --label t4-cold-fresh$SUF --repeat $NC $STD --drop global
  $P --label t4-coldtargeted-later$SUF --repeat $NC $STD --profile "$PROF" --quit-gracefully --drop targeted
fi
