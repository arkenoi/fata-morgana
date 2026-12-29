#!/bin/bash
# Experiment 8: is a pre-seeded first start as fast as a later start?
# Interleaved (fresh, seed1, seed2, later, fresh, ...) so that load drift on a
# shared host affects all rows alike.  Every start gets a pristine copy of its
# profile at the path the profile was created at, and (except "fresh") a copy
# of the HOME of the seeding run (fontconfig cache).
#   fresh  empty profile, empty HOME           = unseeded first start
#   seed1  profile after ONE 45 s run + clean exit (exp/05 part A, freshA)
#   seed2  seed1 after one more 20 s run + clean exit
#   later  the profile used for the "later" timing rows (dozens of starts)
# Part M: install tree with every mtime changed, bind-mounted at the SAME path
# (isolates "mtimes" from "install path", which exp/05 part C2 confounds).
set -u
T="$(cd "$(dirname "$0")/.." && pwd)"
B="${TBPROBE_BUILD:-$(dirname "${QTB_BUILD:-$HOME/.cache/qtb-build}")/tbprobe}"
M="${TBPROBE_MOUNT:-/opt/tbprobe}"
L="${TBPROBE_LOGS:-$B/logs}"
U="${TBPROBE_USER:-tbuser}"
N="${N:-5}"
PD=/dev/shm/tbprobe-prof
P="python3 $T/tbprobe.py run"
STD="--socks unix --env TOR_PROVIDER=none --env TOR_SOCKS_IPC_PATH=@SOCKS_UNIX@ --idle 15 --quit-gracefully"
one() { "$@" 2>&1 | grep -E '^\[' | cut -c1-200; }
clean() { rm -f "$1/lock" "$1/.parentlock"; }

# masters
[ -d "$PD/master-seed1" ] || { cp -a "$PD/freshA" "$PD/master-seed1"; clean "$PD/master-seed1"; }
if [ ! -d "$PD/master-seed2" ]; then
  rm -rf "$PD/seed2"; cp -a "$PD/freshA" "$PD/seed2"; clean "$PD/seed2"
  one $P --label p8-make-seed2 $STD --profile "$PD/seed2" --home-template "$PD/homeA" --idle 20
  mv "$PD/seed2" "$PD/master-seed2"; clean "$PD/master-seed2"
fi
[ -d "$PD/master-later" ] || { cp -a "$PD/later" "$PD/master-later"; clean "$PD/master-later"; }

start() {  # start NAME ORIGPATH MASTER i [args]
  local name=$1 orig=$2 master=$3 i=$4; shift 4
  rm -rf "$orig.bak"; [ -e "$orig" ] && mv "$orig" "$orig.bak"
  if [ -n "$master" ]; then cp -a "$master" "$orig"; else mkdir -p "$orig"; fi
  chown -R $U: "$orig"
  one $P --label "p8-$name" --outdir "$L/p8-$name/run$i" $STD --profile "$orig" "$@"
  rm -rf "$orig"; [ -e "$orig.bak" ] && mv "$orig.bak" "$orig"
}

if [ -z "${PARTS:-}" ] || [[ " $PARTS " == *" S "* ]]; then
  for i in $(seq 1 $N); do
    start fresh "$PD/p8fresh" ""                  $i
    start seed1 "$PD/freshA"  "$PD/master-seed1"  $i --home-template "$PD/homeA"
    start seed2 "$PD/seed2"   "$PD/master-seed2"  $i --home-template "$PD/homeA"
    start later "$PD/later"   "$PD/master-later"  $i --home-template "$PD/homeA"
  done
  for n in fresh seed1 seed2 later; do python3 "$T/agg.py" "$L/p8-$n"; done
fi

if [ -z "${PARTS:-}" ] || [[ " $PARTS " == *" M "* ]]; then
  rm -rf "$B/alt"; mkdir -p "$B/alt"; cp -r "$B/dist/tor-browser" "$B/alt/"; chmod -R a+rX "$B/alt"
  for i in $(seq 1 $N); do
    start newmtime-samepath "$PD/seed2" "$PD/master-seed2" $i --home-template "$PD/homeA" \
          --bind "$B/alt/tor-browser:$M/dist/tor-browser"
    ( cd "$PD" && true )
  done
  python3 "$T/agg.py" "$L/p8-newmtime-samepath"
  rm -rf "$B/alt"
fi
