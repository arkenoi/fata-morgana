#!/bin/bash
# 40-base.sh - build stage 10-base, the pruned Debian root.
#
# Input: the traces of steps/30-trace.sh for this variant, the package list
# config/base-packages.txt, the path list config/base-paths.txt, what the
# agents component asks for when it has been built
# ($QTB_BUILD/stage/20-agents.files or 20-agents.pkgs) and the fixed files of
# config/base-files.
# See tools/mkbase.py for what goes in.
#
# Output: $QTB_BUILD/rootfs/<variant>/10-base with its .perms and .files
# (why each entry is there).  The default variant is also installed as
# $QTB_BUILD/stage/10-base; the lean one stays in the build tree and is
# picked up by "QTB_LEAN=1 mkimage.sh".
set -euo pipefail
# shellcheck source-path=SCRIPTDIR source=../lib/common.sh
. "$(dirname "$0")/../lib/common.sh"
need_root
need_tools python3

T=$RB/trace/$VARIANT
V=$RB/$VARIANT
mkdir -p "$V" "$STAGE"

# The agents component may have been built after the pool: install what it
# asks for before copying from the pool.  The test is on content, not on file
# times: that component rewrites its list at every build, and an unchanged
# list must not send this step to the network.
[ -f "$RB/pool-installed.txt" ] || die "no pool at $POOL (run steps/10-pool.sh)"
if [ -f "$STAGE/20-agents.pkgs" ]; then
    # pool-installed.txt: "name[:arch] version arch" per installed package
    absent=$(sed -e 's/#.*//' "$STAGE/20-agents.pkgs" | tr -s '[:space:]' '\n' | sed '/^$/d' |
        awk 'NR == FNR { sub(/:.*/, "", $1); have[$1] = 1; next } !($1 in have)' "$RB/pool-installed.txt" -)
    if [ -n "$absent" ]; then
        log "the pool lacks packages of $STAGE/20-agents.pkgs ($(echo "$absent" | tr '\n' ' ')): updating the pool"
        "$(dirname "$0")/10-pool.sh"
    fi
fi

args=()
for run in fresh second probe ui; do
    [ -f "$T/$run/access.json" ] || die "missing trace $T/$run (run steps/30-trace.sh)"
    args+=(--access "$T/$run/access.json")
done
args+=(--packages "$ROOTFS_SRC/config/base-packages.txt" --paths "$ROOTFS_SRC/config/base-paths.txt")
# What the agents component needs from Debian.  Its exact file list is used
# when it exists; with only the package list, those packages go in whole.
if [ -f "$STAGE/20-agents.files" ]; then
    log "adding the $(wc -l < "$STAGE/20-agents.files") paths of $STAGE/20-agents.files"
    args+=(--paths "$STAGE/20-agents.files")
elif [ -f "$STAGE/20-agents.pkgs" ]; then
    log "adding the packages of $STAGE/20-agents.pkgs: $(tr '\n' ' ' < "$STAGE/20-agents.pkgs")"
    args+=(--packages "$STAGE/20-agents.pkgs")
else
    warn "neither $STAGE/20-agents.files nor 20-agents.pkgs exists:" \
        "only the packages of config/base-packages.txt are added"
fi
args+=(--exclude "$ROOTFS_SRC/config/base-exclude.txt")
if [ "$VARIANT" = lean ]; then
    # The traces cannot contain what the mask hid, but a package list or a
    # library dependency must not bring it back either.
    args+=(--exclude "$ROOTFS_SRC/config/masks/lean.txt")
fi

log "building $V/10-base"
python3 "$ROOTFS_SRC/tools/mkbase.py" --pool "$POOL" --out "$V/10-base" --perms "$V/10-base.perms" \
    --epoch "$QTB_EPOCH" "${args[@]}" \
    --applets "$ROOTFS_SRC/config/busybox-applets.txt" --files "$ROOTFS_SRC/config/base-files" \
    --report "$V/10-base.files"

if find "$V/10-base" -perm /6000 | grep -q .; then
    die "setuid or setgid entries in $V/10-base"
fi

if [ "$VARIANT" = default ]; then
    install_stage 10-base "$V/10-base" "$V/10-base.perms"
fi
