# shellcheck shell=bash
# shellcheck disable=SC2034  # the variables are used by the scripts that source this file
# Shared settings for the guest/rootfs scripts.  Sourced, never executed.
#
# Every path that is not a source file is derived from the three build
# variables of DESIGN.md section 11, so the whole build can be relocated.

QTB_BUILD=${QTB_BUILD:-$HOME/.cache/qtb-build}
QTB_DL=${QTB_DL:-$QTB_BUILD/dl}
QTB_REFS=${QTB_REFS:-$QTB_BUILD/refs}
export QTB_BUILD QTB_DL QTB_REFS

# The tools import each other; no byte code in the source tree.
export PYTHONDONTWRITEBYTECODE=1

# Source tree (this directory's parent).
ROOTFS_SRC=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
QTB_SRC=$(cd "$ROOTFS_SRC/../.." && pwd)
TBPROBE_TOOLS=$QTB_SRC/docs/tb-probe/tools

# Build tree of this component and the stage directories it owns.
RB=$QTB_BUILD/rootfs
POOL=$RB/pool
STAGE=$QTB_BUILD/stage
OUT=$QTB_BUILD/out

# Debian release the pool is made of, and where it comes from.  Only HTTPS
# works from the build machine; package integrity does not depend on the
# transport, it comes from the archive signatures that debootstrap and apt
# verify.
QTB_SUITE=${QTB_SUITE:-trixie}
QTB_MIRROR=${QTB_MIRROR:-https://deb.debian.org/debian}
QTB_SECURITY_MIRROR=${QTB_SECURITY_MIRROR:-https://deb.debian.org/debian-security}
QTB_KEYRING=${QTB_KEYRING:-/usr/share/keyrings/debian-archive-keyring.gpg}

# Tor Browser release.  The tarball and its detached signature are expected in
# $QTB_DL, already fetched; 20-tb-install.sh verifies the signature again.
QTB_TB_VERSION=${QTB_TB_VERSION:-16.0.4}
TB_TARBALL=$QTB_DL/tor-browser-linux-x86_64-$QTB_TB_VERSION.tar.xz
TB_PREFIX=/opt/tor-browser
TB_BROWSER=$TB_PREFIX/Browser
TB_DATA=$TB_BROWSER/TorBrowser/Data

# SecureDrop's onion alias rules (DESIGN.md section 5): steps/50-seed.sh
# fetches them, verifies them (tools/onion_aliases.py) and puts them into the
# profile seed as the browser's own onion-aliases.json.
#   1 (default)  the current rule set, from the network; no network, no seed
#   cached       the rule set the last build left in ALIASES_DL
#   0            none: the seed is left as the seeding runs made it
QTB_ONION_ALIASES=${QTB_ONION_ALIASES:-1}
case $QTB_ONION_ALIASES in
    0|1|cached) ;;
    *) echo "ERROR: QTB_ONION_ALIASES is 0, 1 or cached, not '$QTB_ONION_ALIASES'" >&2; exit 1 ;;
esac
ALIASES_DL=$QTB_DL/onion-aliases
ALIASES_FILE=$TB_DATA/Browser/profile.default/onion-aliases.json

# The X server's GLX extension module.  It is not shipped (DESIGN.md section
# 5, config/base-exclude.txt); guest/agents' qubes-run-xorg tests for this
# path and disables "glx" when it is absent.
XORG_GLX_MODULE=/usr/lib/xorg/modules/extensions/libglx.so

# One timestamp for every inode of the image.  It is the mtime the Tor Browser
# 16.0.4 tarball gives its own files (its build time, 2026-12-07 14:00:00
# UTC), so the browser tree is left exactly as upstream ships it.  The seed
# profile is generated against trees that already carry this mtime, because
# fontconfig and the add-on manager record directory and file mtimes in their
# caches.
QTB_EPOCH=${QTB_EPOCH:-1796652000}

# Image variant: empty for the default image, 1 for the one without Mesa
# llvmpipe and the system FFmpeg (no WebGL, no H.264; see README.md).
QTB_LEAN=${QTB_LEAN:-}
if [ -n "$QTB_LEAN" ] && [ "$QTB_LEAN" != 0 ]; then
    VARIANT=lean
else
    VARIANT=default
fi

# Parallelism: the build machine is shared.
QTB_JOBS=${QTB_JOBS:-3}

log()  { printf '== %s\n' "$*" >&2; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

need_root() {
    [ "$(id -u)" = 0 ] || die "must run as root (mount namespaces, chown, loop devices)"
}

need_tools() {
    local t
    for t in "$@"; do
        command -v "$t" >/dev/null 2>&1 || die "missing tool: $t"
    done
}

# The stage directories under $STAGE are written by several components and
# read by mkimage.sh.  One lock file says who may do what:
#   exclusive   while a stage (its directory, .perms file and lists) is replaced
#   shared      while the stages are read to make an image
# Every build.sh that populates a stage prepares the new one next to it and
# lets guest/swap-stage.sh put it in place; that script (and "build.sh
# clean") takes the lock exclusively.  The lock is advisory.  mkimage.sh
# therefore also compares each stage's content hash before and after it has
# copied the stage, which catches a writer that does not take the lock.
STAGE_LOCK=$QTB_BUILD/stage.lock
QTB_STAGE_LOCK_TIMEOUT=${QTB_STAGE_LOCK_TIMEOUT:-300}

# stage_lock shared|exclusive: take the lock on descriptor 9 (waiting up to
# QTB_STAGE_LOCK_TIMEOUT seconds); stage_unlock releases it.
stage_lock() {
    mkdir -p "$QTB_BUILD"
    exec 9>>"$STAGE_LOCK"
    flock "--$1" --timeout "$QTB_STAGE_LOCK_TIMEOUT" 9 ||
        die "could not take the $1 lock $STAGE_LOCK within $QTB_STAGE_LOCK_TIMEOUT s (another build holds it)"
}

stage_unlock() {
    flock --unlock 9
    exec 9>&-
}

# install_stage NAME SRCDIR PERMS: make $STAGE/NAME a copy of SRCDIR and
# $STAGE/NAME.perms a copy of PERMS.
install_stage() {
    local name=$1 src=$2 perms=$3
    mkdir -p "$STAGE"
    rm -rf "$STAGE/.$name.new"
    cp -a "$src" "$STAGE/.$name.new"
    cp "$perms" "$STAGE/.$name.new.perms"
    QTB_STAGE_LOCK_TIMEOUT=$QTB_STAGE_LOCK_TIMEOUT "$QTB_SRC/guest/swap-stage.sh" "$name" ||
        die "stage $name was not replaced"
    log "installed $STAGE/$name"
}

# Run a command inside the pool.  chroot() is fine here (package management
# and small helpers); the browser itself is never entered this way, see
# tools/tbrun.py.  A private mount namespace keeps /proc, /dev and the
# temporary bind mounts away from the host.
# A bind source may be a directory or a single file; mount points below /tmp
# land on the tmpfs and therefore never become part of the pool.
#   in_pool [-b HOSTPATH:POOLPATH]... -- command...
in_pool() {
    local binds=()
    while [ "${1:-}" = "-b" ]; do
        binds+=("$2")
        shift 2
    done
    [ "${1:-}" = "--" ] && shift
    # shellcheck disable=SC2016  # expanded by the inner shell
    POOL_BINDS=$(IFS='|'; echo "${binds[*]:-}") \
    unshare --mount --propagation private -- /bin/bash -c '
        set -eu
        pool=$1; shift
        mount -t proc proc "$pool/proc"
        mount --rbind /dev "$pool/dev"
        mount -t tmpfs -o mode=1777 tmpfs "$pool/tmp"
        if [ -n "$POOL_BINDS" ]; then
            IFS="|"
            for b in $POOL_BINDS; do
                src=${b%%:*} dst=$pool${b#*:}
                if [ -d "$src" ]; then
                    mkdir -p "$dst"
                else
                    mkdir -p "${dst%/*}"
                    : > "$dst"
                fi
                mount --bind "$src" "$dst"
            done
            unset IFS
        fi
        exec chroot "$pool" /usr/bin/env -i \
            PATH=/usr/sbin:/usr/bin:/sbin:/bin HOME=/root LC_ALL=C.UTF-8 \
            DEBIAN_FRONTEND=noninteractive "$@"
    ' in_pool "$POOL" "$@"
}

# Fixed UUID of the image's superblock.  Any constant will do; this one is the
# RFC 4122 version 5 UUID of "qtb-root" in the DNS namespace.
QTB_IMAGE_UUID=${QTB_IMAGE_UUID:-12050eeb-41dd-5bfa-9e52-e3c40ce80cf2}

# erofs_compression NAME: the argument of "mkfs.erofs -z" for a compression
# setting, empty for an uncompressed image.  "none" and the empty string mean
# uncompressed; anything else is passed on as it is ("lz4hc", "zstd",
# "zstd,15", ...).  The guest kernel must be able to read what is chosen:
# kernel/storage-fs.config enables LZ4 (CONFIG_EROFS_FS_ZIP) and Zstandard
# (CONFIG_EROFS_FS_ZIP_ZSTD), not LZMA or DEFLATE.
erofs_compression() {
    case ${1:-none} in
        none) ;;
        *) printf '%s\n' "$1" ;;
    esac
}

# mkfs_erofs TREE OUTPUT COMPRESSION LOG: write the directory TREE as an
# erofs image with the pool's mkfs.erofs, its messages to the file LOG.
# Every inode gets the one timestamp and the superblock the fixed UUID, so
# the same tree gives the same image, bit for bit, for a given compression
# setting.
mkfs_erofs() {
    local tree=$1 out=$2 comp log=$4
    comp=$(erofs_compression "$3")
    local opts=(-T "$QTB_EPOCH" -U "$QTB_IMAGE_UUID")
    if [ -n "$comp" ]; then
        opts+=(-z "$comp")
    fi
    rm -f "$out"
    in_pool -b "$tree:/tmp/image-tree" -b "$(dirname "$out"):/tmp/image-out" -- \
        /usr/bin/mkfs.erofs "${opts[@]}" "/tmp/image-out/$(basename "$out")" /tmp/image-tree \
        > "$log" 2>&1 || { tail -20 "$log" >&2; die "mkfs.erofs failed (log: $log)"; }
}

# Address of the probe page for runs against the canned SOCKS stub.  The stub
# answers every request, so the name only has to be one the browser loads
# over plain HTTP: a version 3 onion address (public key = SHA-256 of "qtb
# probe page", with the checksum the address format requires).  No such
# service exists and no run ever reaches a network.
PROBE_URL=http://o6e464cjxjgpnbpxuc6ycxghbiqiogj4wurof6cohdt4w2egq6j5sxad.onion/
PROBE_PAGE=$ROOTFS_SRC/tools/probe-page.html

# Options for tbrun that load the probe page from the canned stub once the
# browser has been idle for 12 s, type and click into it and wait until it has
# reported everything (tools/probe-input.sh; the page takes about 40 s).
# QTB_NATIVE_SCREEN=WxH makes the screen of the tests another one, here, in
# tools/stockrun.sh and in test/native/guest.py. The traced runs of the build
# do not follow it (steps/30-trace.sh).
PROBE_SCREEN=${QTB_NATIVE_SCREEN:-1920x1080}x24
PROBE_RUN=(--screen "$PROBE_SCREEN" --socks canned --page "$PROBE_PAGE" --idle 12
           --after "$ROOTFS_SRC/tools/probe-input.sh $PROBE_URL")

# Options for tbrun that use the browser for some minutes (tools/ui-exercise.sh).
UI_PAGE=$ROOTFS_SRC/tools/ui-page.html
UI_RUN=(--socks canned --page "$UI_PAGE" --idle 12
        --after "$ROOTFS_SRC/tools/ui-exercise.sh $PROBE_URL")

# dialogs_missing RUNDIR: the dialogs that tools/ui-exercise.sh waited for in
# vain; fails if there are any, or if the script did not get to its end.
dialogs_missing() {
    python3 - "$1/result.json" <<'PY'
import json
import re
import sys
said = json.load(open(sys.argv[1])).get("after_output", "")
lost = re.findall(r"^no dialog (.+)$", said, re.M)
if not re.search(r"^session done$", said, re.M):
    lost.append("(the session broke off)")
print(", ".join(lost))
sys.exit(1 if lost else 0)
PY
}

# The page the memory measurements load: the older and shorter probe page of
# docs/tb-probe, so that the figures stay comparable with earlier ones.  It
# is left 12 s and gets no input.
MEMORY_PAGE=$TBPROBE_TOOLS/probe-page.html
MEMORY_RUN=(--socks canned --page "$MEMORY_PAGE" --idle 12
            --after "$ROOTFS_SRC/tools/open-url.sh $PROBE_URL 12")

# tbrun LABEL OUTDIR [tbrun.py options]: one browser run with the harness.
# The harness compiles the X watcher of docs/tb-probe on first use (gcc,
# Xlib headers; or takes it from $QTB_X_HELPERS) and shows the browser on an
# Xvfb it starts.
tbrun() {
    local label=$1 out=$2
    shift 2
    need_tools python3 Xvfb
    [ -n "${QTB_X_HELPERS:-}" ] || need_tools gcc
    python3 "$ROOTFS_SRC/tools/tbrun.py" --label "$label" --out "$out" "$@"
}

# ovl_to_layer SAVED LAYER: turn overlay upper directories saved by
# "tbrun.py --save-ovl" into a root layer (files at their image paths) that
# can be stacked on top of the next run.  A whiteout would mean the browser
# deleted something the image ships; no run has done that, and a layer with
# device nodes could not go into the image, so it is an error.
ovl_to_layer() {
    local saved=$1 layer=$2
    if find "$saved" -type c | grep -q .; then
        die "overlay upper $saved contains whiteouts"
    fi
    rm -rf "$layer"
    mkdir -p "$layer$TB_BROWSER/TorBrowser" "$layer/home"
    cp -a "$saved/data" "$layer$TB_DATA"
    cp -a "$saved/home" "$layer/home/user"
    # The browser's lock files name the process of the run that wrote them.
    find "$layer$TB_DATA" \( -name lock -o -name .parentlock \) -delete
}

# Image file of the selected variant.
if [ "$VARIANT" = lean ]; then
    IMAGE=$OUT/qtb-root-lean.img
else
    IMAGE=$OUT/qtb-root.img
fi

# stage_dir NAME: where stage NAME of the selected variant lives.  The lean
# variant keeps its own 10-base and 50-tb in the build tree; everything else
# is in $QTB_BUILD/stage.
stage_dir() {
    if [ "$VARIANT" = lean ]; then
        case $1 in
            10-base|50-tb)
                echo "$RB/lean/$1"
                return ;;
        esac
    fi
    echo "$STAGE/$1"
}

# socks_targets LOG: "seconds-after-first-connection target" for every
# request the logging SOCKS stub saw.
socks_targets() {
    python3 - "$1" <<'PY'
import json
import sys
t0 = None
for line in open(sys.argv[1]):
    rec = json.loads(line)
    if t0 is None:
        t0 = rec["t_mono"]
    print("%7.1f %s" % (rec["t_mono"] - t0, rec.get("target")))
PY
}
