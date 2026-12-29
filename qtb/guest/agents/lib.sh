# Shared settings for the scripts in guest/agents.  Sourced, never executed.
#
# Build variables (DESIGN.md section 11):
#   QTB_BUILD  build directory, outside the repository
#   QTB_DL     verified downloads (not used by this component)
#   QTB_REFS   clones of the Qubes sources (only read, by sources.sh)
# shellcheck shell=bash
# The variables below are used by the scripts that source this file.
# shellcheck disable=SC2034

: "${QTB_BUILD:=$HOME/.cache/qtb-build}"
: "${QTB_REFS:=$QTB_BUILD/refs}"
: "${QTB_JOBS:=3}"
: "${QTB_NICE:=nice -n 5}"

AG_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"   # guest/agents in the repository
AG_BUILD="$QTB_BUILD/agents"                             # everything this component generates
AG_CHROOT="$AG_BUILD/chroot"                             # Debian trixie build chroot
AG_LOGS="$AG_BUILD/logs"
AG_RUNTIME="$AG_BUILD/runtime-root"                      # self-sufficient root for our own tests
STAGE_DIR="$QTB_BUILD/stage/20-agents"
STAGE_PKGS="$STAGE_DIR.pkgs"
# Where build.sh makes the next stage; ../swap-stage.sh puts it in place.
NEW_STAGE="$QTB_BUILD/stage/.20-agents.new"

# Debian release the image is made of, and where it is fetched from.  Only
# https works from the build machine; package integrity comes from apt's and
# debootstrap's signature checks against the Debian archive keyring, not
# from the transport.
: "${QTB_DEBIAN_SUITE:=trixie}"
: "${QTB_DEBIAN_MIRROR:=https://deb.debian.org/debian}"
: "${QTB_DEBIAN_SECURITY_MIRROR:=https://security.debian.org/debian-security}"
: "${QTB_DEBIAN_KEYRING:=/usr/share/keyrings/debian-archive-keyring.gpg}"

# Fixed ids from DESIGN.md section 3 ("Users").
QTB_UID_X=990
QTB_GID_X=990
QTB_GID_QUBES=98
QTB_UID_USER=1000
QTB_GID_USER=1000
QTB_UID_NET=991
QTB_GID_NET=991

log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*" >&2; }
die() { log "FATAL: $*"; exit 1; }

# in_chroot CMD...: run a command inside the build chroot.
#
# A private mount namespace carries /proc, /dev and the bind mounts, so
# nothing stays mounted on the host when the command ends, however it ends.
# The repository is visible read-only at /qtb-src; /qtb-build is the only
# writable exchange directory.  The reference clones are not visible: what is
# compiled comes from sources.sh, which has checked it.
in_chroot() {
    [ -x "$AG_CHROOT/usr/bin/env" ] || die "no chroot at $AG_CHROOT (run mkchroot.sh)"
    mkdir -p "$AG_CHROOT/qtb-src" "$AG_CHROOT/qtb-build" "$AG_BUILD/work"
    # The variables are meant to expand in the inner shell.
    # shellcheck disable=SC2016
    AG_CHROOT="$AG_CHROOT" AG_SRC="$AG_SRC" AG_WORK="$AG_BUILD/work" \
    unshare --mount --propagation private -- sh -eu -c '
        mount -t proc proc "$AG_CHROOT/proc"
        mount --rbind /dev "$AG_CHROOT/dev"
        mount -t tmpfs -o mode=1777 tmpfs "$AG_CHROOT/tmp"
        mount --bind "$AG_SRC" "$AG_CHROOT/qtb-src"
        mount -o remount,bind,ro "$AG_CHROOT/qtb-src"
        mount --bind "$AG_WORK" "$AG_CHROOT/qtb-build"
        exec chroot "$AG_CHROOT" /usr/bin/env -i \
            PATH=/usr/sbin:/usr/bin:/sbin:/bin HOME=/root LC_ALL=C.UTF-8 TERM=dumb \
            DEBIAN_FRONTEND=noninteractive \
            ${https_proxy:+https_proxy="$https_proxy"} \
            "$@"
    ' in_chroot "$@"
}
