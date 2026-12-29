#!/bin/bash
# build.sh - build the root file system of the qtb guest.
#
#   build.sh [all]     everything, in order (see below)
#   build.sh STEP...   only the named steps: pool tb trace base seed stage
#                      image prefetch
#   build.sh clean     remove this component's build tree, its stages and
#                      its images (the package pool included)
#
# QTB_LEAN=1 builds the lean variant (no Mesa llvmpipe, no system FFmpeg; no
# WebGL, no H.264) next to the default one: its stages stay in
# $QTB_BUILD/rootfs/lean/ and its image is $QTB_BUILD/out/qtb-root-lean.img.
# The pool and the browser tree are shared by both variants.
#
# Steps of "all":
#   pool      steps/10-pool.sh        signature-verified Debian trixie package pool
#   tb        steps/20-tb-install.sh  verified Tor Browser tree, update policy
#   trace     steps/30-trace.sh       traced browser runs inside the pool
#   base      steps/40-base.sh        stage 10-base (pruned Debian root)
#   seed      steps/50-seed.sh        profile seed, made in the pruned root
#   stage     steps/60-stage-tb.sh    stage 50-tb
#   image     mkimage.sh              $QTB_BUILD/out/qtb-root.img
#   prefetch  steps/70-prefetch.sh    prefetch.list from a cold start of the image,
#                                     then stage 50-tb and the image once more
#
# QTB_EROFS_COMPRESS selects the image's compression (see mkimage.sh; the
# default is none).
#
# QTB_ONION_ALIASES selects where the seed's onion alias rules come from (see
# steps/50-seed.sh): 1 the network (default), "cached" the last download, 0
# no rules.
#
# Must run as root (debootstrap, mount namespaces, file ownership).  Needs
# network access for "pool" and, unless QTB_ONION_ALIASES says otherwise, for
# "seed" (three small files from securedrop.org).  Logs: $QTB_BUILD/rootfs/logs/; the wall
# time of every step of the last run is in logs/steps-<variant>.txt.
set -euo pipefail
# shellcheck source-path=SCRIPTDIR source=lib/common.sh
. "$(dirname "$0")/lib/common.sh"
need_root

run_step() {
    local name=$1 started=$SECONDS
    shift
    log "step $name ($VARIANT)"
    if ! nice -n 5 "$@" > "$RB/logs/$name-$VARIANT.log" 2>&1; then
        tail -30 "$RB/logs/$name-$VARIANT.log" >&2
        die "step $name failed (log: $RB/logs/$name-$VARIANT.log)"
    fi
    grep -E '^(WARNING:|==) ' "$RB/logs/$name-$VARIANT.log" >&2 || true
    echo "$name $((SECONDS - started))" >> "$TIMES"
}

do_step() {
    case $1 in
        pool)     run_step pool "$ROOTFS_SRC/steps/10-pool.sh" ;;
        tb)       run_step tb "$ROOTFS_SRC/steps/20-tb-install.sh" ;;
        trace)    run_step trace "$ROOTFS_SRC/steps/30-trace.sh" ;;
        base)     run_step base "$ROOTFS_SRC/steps/40-base.sh" ;;
        seed)     run_step seed "$ROOTFS_SRC/steps/50-seed.sh" ;;
        stage)    run_step stage "$ROOTFS_SRC/steps/60-stage-tb.sh" ;;
        image)    run_step image "$ROOTFS_SRC/mkimage.sh" ;;
        prefetch) run_step prefetch "$ROOTFS_SRC/steps/70-prefetch.sh"
                  run_step image-with-prefetch "$ROOTFS_SRC/mkimage.sh" ;;
        *)        die "unknown step: $1 (see the head of build.sh)" ;;
    esac
}

if [ "${1:-all}" = clean ]; then
    if [ -d "$STAGE" ]; then
        # not while an image is being made of them
        stage_lock exclusive
        rm -rf --one-file-system "$STAGE/10-base" "$STAGE/10-base.perms" "$STAGE/50-tb" "$STAGE/50-tb.perms"
        stage_unlock
    fi
    rm -rf --one-file-system "$RB" "$OUT"/qtb-root.img* "$OUT"/qtb-root-lean.img*
    exit 0
fi

if [ $# -eq 0 ] || [ "$1" = all ]; then
    set -- pool tb trace base seed stage image prefetch
fi
mkdir -p "$RB/logs"
TIMES=$RB/logs/steps-$VARIANT.txt
: > "$TIMES"
for step in "$@"; do
    do_step "$step"
done
log "wall time per step, seconds:"
cat "$TIMES" >&2
if [ -f "$IMAGE.manifest" ]; then
    head -3 "$IMAGE.manifest"
fi
