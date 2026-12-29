#!/bin/bash
# Experiment 5: first-run cost and pre-seeding.
#
# Part A  three profiles created independently and identically (empty dir,
#         45 s of uptime, clean exit); profile_diff.py then reports what is
#         unique per profile.
# Part B  start from a copy of profile A ("seed") under different conditions
#         and see whether the start is as fast as a "later" start and whether
#         the startup cache is reused (hash of startupCache/* before/after).
set -u
T="$(cd "$(dirname "$0")/.." && pwd)"
B="${TBPROBE_BUILD:-$(dirname "${QTB_BUILD:-$HOME/.cache/qtb-build}")/tbprobe}"
M="${TBPROBE_MOUNT:-/opt/tbprobe}"
L="${TBPROBE_LOGS:-$B/logs}"
U="${TBPROBE_USER:-tbuser}"
N="${N:-5}"
PD=/dev/shm/tbprobe-prof
P="python3 $T/tbprobe.py run"
STD="--socks unix --env TOR_PROVIDER=none --env TOR_SOCKS_IPC_PATH=@SOCKS_UNIX@"
one() { "$@" 2>&1 | grep -E '^\[' | cut -c1-330; }
part() { [ -z "${PARTS:-}" ] || [[ " $PARTS " == *" $1 "* ]]; }

if part A; then
  for x in A B C; do
    rm -rf "${PD:?}/fresh$x" "${PD:?}/home$x"; mkdir -p "$PD/fresh$x" "$PD/home$x"; chown $U: "$PD/home$x"
    one $P --label p5-fresh$x $STD --profile "$PD/fresh$x" --home "$PD/home$x" --idle 45 --quit-gracefully
  done
  python3 "$T/profile_diff.py" "$PD/freshA" "$PD/freshB" "$PD/freshC" --json "$L/p5-profile-diff.json" \
      > "$L/p5-profile-diff.txt"
  ( cd "$PD/freshA" && find . -printf '%y %10s %p -> %l\n' | sort -k3 ) > "$L/p5-first-run-profile-files.txt"
  ( cd "$PD/homeA"  && find . -printf '%y %10s %p\n' | sort -k3 ) > "$L/p5-first-run-home-files.txt"
fi

SEED="$PD/freshA"
hashes() { ( cd "$1" && sha256sum startupCache/* compatibility.ini addonStartup.json.lz4 2>/dev/null | sort -k2 ); }
# seeded NAME [tbprobe args]: N starts, each from a pristine copy of the seed
seeded() {
  local name=$1; shift
  local cp="-a"; [ "${NOMTIME:-0}" = 1 ] && cp="-r"
  for i in $(seq 1 $N); do
    rm -rf "$PD/work"; cp $cp "$SEED" "$PD/${WORKNAME:-work}"; chown -R $U: "$PD/${WORKNAME:-work}"
    rm -f "$PD/${WORKNAME:-work}/lock" "$PD/${WORKNAME:-work}/.parentlock"
    hashes "$PD/${WORKNAME:-work}" > "$L/.h-before"
    one $P --label "p5-$name" --outdir "$L/p5-$name/run$i" $STD --profile "$PD/${WORKNAME:-work}" \
        --idle 15 --quit-gracefully "$@"
    hashes "$PD/${WORKNAME:-work}" > "$L/.h-after"
    echo "   rewritten: $(diff "$L/.h-before" "$L/.h-after" | grep '^>' | awk '{print $3}' | tr '\n' ' ')"
    [ -n "${WORKNAME:-}" ] && rm -rf "${PD:?}/$WORKNAME"
  done
  python3 "$T/agg.py" "$L/p5-$name"
}

if part B; then
  # B1 same profile path as the seed was created at? no: a copy at another path, mtimes kept
  echo "== B1 copy of seed at a different profile path, mtimes kept (cp -a), HOME empty"
  seeded seed-copy
  echo "== B2 as B1 but mtimes not kept (cp -r)"
  NOMTIME=1 seeded seed-copy-nomtime
  echo "== B3 as B1 plus HOME pre-seeded (fontconfig + mesa caches from the seeding run)"
  seeded seed-copy-home --home-template "$PD/homeA"
  echo "== B4 seed copied back to the path it was created at"
  mv "$PD/freshA" "$PD/freshA.keep"; SEED="$PD/freshA.keep" WORKNAME=freshA seeded seed-samepath
  mv "$PD/freshA.keep" "$PD/freshA"; SEED="$PD/freshA"
fi

if part C; then
  echo "== C1 install reachable at a different path (bind mount), same files"
  mkdir -p /opt/tbprobe-alt; mountpoint -q /opt/tbprobe-alt || mount --bind "$B" /opt/tbprobe-alt
  seeded seed-otherpath --install /opt/tbprobe-alt/dist/tor-browser/Browser
  umount /opt/tbprobe-alt; rmdir /opt/tbprobe-alt

  echo "== C2 install copied with all mtimes changed (cp -r), at another path"
  rm -rf "$B/alt"; mkdir -p "$B/alt"; cp -r "$B/dist/tor-browser" "$B/alt/"; chmod -R a+rX "$B/alt"
  seeded seed-install-newmtime --install "$M/alt/tor-browser/Browser"
  rm -rf "$B/alt"

  echo "== C3 install on a read-only squashfs image"
  if command -v mksquashfs >/dev/null; then
    rm -f "$B/tb.squashfs"; mksquashfs "$B/dist/tor-browser" "$B/tb.squashfs" -comp zstd -noappend -quiet -processors 2
    ls -l "$B/tb.squashfs"
    mkdir -p /opt/tbprobe-sq
    if mount -o loop,ro "$B/tb.squashfs" /opt/tbprobe-sq; then
      seeded seed-squashfs --install /opt/tbprobe-sq/Browser
      N=5 one $P --label p5-squashfs-later --repeat 5 $STD --profile "$(rm -rf $PD/sq; cp -a $SEED $PD/sq; chown -R $U: $PD/sq; echo $PD/sq)" \
           --install /opt/tbprobe-sq/Browser --idle 15 --quit-gracefully
      umount /opt/tbprobe-sq
    else
      echo "   mounting squashfs via loop failed in this container"
    fi
    rmdir /opt/tbprobe-sq; rm -f "$B/tb.squashfs"
  fi
fi
