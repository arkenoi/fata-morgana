#!/bin/bash
# Experiment 7: does a smaller system closure start faster?
# R0 (full strace closure), RminA (no web-visible change), RminB (no Mesa, no
# FFmpeg: WebGL and H.264 are gone) - see minroot.py.  Starts are interleaved
# (R0, A, B, R0, A, B, ...) so that drifting load on a shared host hits all
# three alike.  Warm page cache, already-initialised profile, D-Bus disabled
# in all three so that the file set is the only difference.
set -u
T="$(cd "$(dirname "$0")/.." && pwd)"
B="${TBPROBE_BUILD:-$(dirname "${QTB_BUILD:-$HOME/.cache/qtb-build}")/tbprobe}"
L="${TBPROBE_LOGS:-$B/logs}"
SEED="${SEED:-/dev/shm/tbprobe-prof/later}"
N="${N:-5}"
for lv in A B; do [ -d "$B/roots/Rmin$lv" ] || python3 "$T/minroot.py" --root "$B/roots/R0" --out "$B/roots/Rmin$lv" --level $lv; done
for i in $(seq 1 $N); do
  for r in R0 RminA RminB; do
    python3 "$T/tbprobe.py" run --label "r7-$r" --outdir "$L/r7-$r/run$i" --chroot "$B/roots/$r" \
      --socks unix --env TOR_PROVIDER=none --env TOR_SOCKS_IPC_PATH=@SOCKS_UNIX@ \
      --env DBUS_SESSION_BUS_ADDRESS=disabled: \
      --profile-template "$SEED" --template-keep-mtime --idle 15 --quit-gracefully 2>&1 | grep -E '^\[' | cut -c1-200
  done
done
for r in R0 RminA RminB; do python3 "$T/agg.py" "$L/r7-$r"; done
