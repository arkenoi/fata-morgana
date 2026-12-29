#!/bin/bash
# build.sh -- build everything of qtb from its sources into $QTB_BUILD, in
# dependency order, by calling the components' own build scripts.
#
#   sudo ./build.sh                  everything
#   sudo ./build.sh STEP...          only these steps, in dependency order
#   sudo ./build.sh --from STEP      this step and everything after it
#        ./build.sh --check [STEP...]   only look whether the build machine has
#                                    what the steps need
#        ./build.sh --list           the steps
#
# Steps, and what each one needs of the others:
#
#   kernel    guest kernel and the kernel directory for dom0
#   chroot    Debian trixie chroot in which the agents are compiled (network)
#   agents    Qubes agents, Xorg drivers, from the pinned commits once the
#             signatures on them have been verified
#                                                 stage 20-agents   needs chroot
#   init      PID 1, session, services            stage 30-init
#   socks     qtb-socks                           stage 40-socks
#   pool      Debian package pool (network)       needs agents (package list)
#   tb        Tor Browser, signature verified and unpacked          needs pool
#   trace     traced runs of the browser          needs pool, tb
#   base      pruned Debian root, with the pointers, the icons and the silent
#             sound server                        stage 10-base     needs trace,
#                                                                   agents
#   seed      profile seed, with the onion alias rules fetched from
#             securedrop.org and verified (network)                 needs base
#   stage     browser with its seed               stage 50-tb       needs seed
#   image     all stages merged: the root image   needs all stages
#   prefetch  list of files a start reads, measured on the image; stage 50-tb
#             and the image are then made again with it
#   dist      checks the image against its stages and against what the
#             components expect of each other, then writes the bundle for dom0
#             (needs image, kernel)
#
# After changing a source file run its step and the ones that take its result
# into the image, for example "build.sh init image dist". "dist" refuses an
# image that is older than its stages.
#
# Environment (DESIGN.md section 11):
#   QTB_BUILD   build directory                 [$HOME/.cache/qtb-build]
#               the kernel is built next to it, in ../kernel
#   QTB_DL      downloads                       [$QTB_BUILD/dl]
#               linux-*.tar.xz with linux-*.tar.sign, tor-browser-linux-
#               x86_64-*.tar.xz with .asc, gnupg/pubring.kbx (the Tor Browser
#               signing key). The steps that unpack them verify them.
#               ./fetch.sh downloads all this, and the clones
#   QTB_REFS    clones of the Qubes sources     [$QTB_BUILD/refs]
#               each with the commit checked out that guest/agents/sources.txt
#               names; "--check" lists what is missing, with the commits
#   QTB_QUBES_PINS  another list than sources.txt, to build other commits
#               (guest/agents/README.md, "Building other commits")
#   QTB_LEAN=1  the lean image (no Mesa llvmpipe, no system FFmpeg): the steps
#               from "trace" on make $QTB_BUILD/out/qtb-root-lean.img and the
#               bundle $QTB_BUILD/dist-lean; the steps before are the same for
#               both images
#   QTB_JOBS    parallel compile jobs           [3]
#   QTB_ONION_ALIASES  where "seed" takes the onion alias rules from: 1, the
#               network; cached, $QTB_DL/onion-aliases as an earlier build left
#               it (no network); 0, an image without them [1]
#   QTB_CGROUP2 where cgroup version 2 is mounted [/sys/fs/cgroup/unified or
#               /sys/fs/cgroup, whichever it is]
#   QTB_EROFS_COMPRESS, QTB_STAGE_LOCK_TIMEOUT: see guest/rootfs/README.md
#
# The first step that fails ends the run with its status; the steps that were
# not run are named. Output goes to the terminal and to
# $QTB_BUILD/logs/build/STEP.log (STEP-lean.log for the lean image), the final
# summary to $QTB_BUILD/logs/build/summary.txt.
set -euo pipefail

SRC=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
QTB_BUILD=${QTB_BUILD:-$HOME/.cache/qtb-build}
QTB_DL=${QTB_DL:-$QTB_BUILD/dl}
QTB_REFS=${QTB_REFS:-$QTB_BUILD/refs}
QTB_JOBS=${QTB_JOBS:-3}
QTB_LEAN=${QTB_LEAN:-}
[ "$QTB_LEAN" != 0 ] || QTB_LEAN=
QTB_ONION_ALIASES=${QTB_ONION_ALIASES:-1}
QTB_QUBES_PINS=${QTB_QUBES_PINS:-$SRC/guest/agents/sources.txt}
# A machine that still has version 1 hierarchies has version 2 below them.
if [ -z "${QTB_CGROUP2:-}" ]; then
    QTB_CGROUP2=/sys/fs/cgroup/unified
    [ -e "$QTB_CGROUP2/cgroup.controllers" ] || QTB_CGROUP2=/sys/fs/cgroup
fi
export QTB_BUILD QTB_DL QTB_REFS QTB_JOBS QTB_LEAN QTB_ONION_ALIASES QTB_QUBES_PINS QTB_CGROUP2

ALL_STEPS=(kernel chroot agents init socks pool tb trace base seed stage image prefetch dist)
if [ -n "$QTB_LEAN" ]; then
    SUFFIX=-lean
else
    SUFFIX=
fi
IMAGE=$QTB_BUILD/out/qtb-root$SUFFIX.img
DIST=$QTB_BUILD/dist$SUFFIX
KERNEL_BUILD=$(dirname "$QTB_BUILD")/kernel
LOGS=$QTB_BUILD/logs/build

die() { printf 'build.sh: %s\n' "$*" >&2; exit 1; }
usage() { sed -n '2,/^set -euo/{/^set -euo/d;s/^# \{0,1\}//;p}' "$SRC/build.sh"; }

# The scripts of guest/rootfs refuse any other value, but only when they run.
case $QTB_ONION_ALIASES in
0 | 1 | cached) ;;
*) die "QTB_ONION_ALIASES is 0, 1 or cached, not '$QTB_ONION_ALIASES'" ;;
esac

# ---- which steps ----------------------------------------------------------------------
is_step() { [[ " ${ALL_STEPS[*]} " == *" $1 "* ]]; }
selected=()
check_only=
from=
while [ $# -gt 0 ]; do
    case $1 in
    -h | --help) usage; exit 0 ;;
    --list) printf '%s\n' "${ALL_STEPS[@]}"; exit 0 ;;
    --check) check_only=1 ;;
    --from)
        [ $# -ge 2 ] || die "--from needs a step"
        is_step "$2" || die "unknown step $2 (steps: ${ALL_STEPS[*]})"
        from=$2
        shift
        ;;
    -*) die "unknown option $1 (see --help)" ;;
    *)
        is_step "$1" || die "unknown step $1 (steps: ${ALL_STEPS[*]})"
        selected+=("$1")
        ;;
    esac
    shift
done
[ -z "$from" ] || [ ${#selected[@]} = 0 ] || die "--from and single steps exclude each other"
# Into dependency order, each step once.
STEPS=()
started=
for step in "${ALL_STEPS[@]}"; do
    [ "$step" != "$from" ] || started=1
    if [ -n "$from" ]; then
        [ -z "$started" ] || STEPS+=("$step")
    elif [ ${#selected[@]} = 0 ] || [[ " ${selected[*]} " == *" $step "* ]]; then
        STEPS+=("$step")
    fi
done
runs() {   # runs STEP...: is one of these steps selected?
    local step
    for step in "$@"; do
        [[ " ${STEPS[*]} " != *" $step "* ]] || return 0
    done
    return 1
}

# ---- what the build machine must have ---------------------------------------------------
# Debian and Ubuntu package names. Only what the selected steps use is
# looked for, and everything that is missing is named at once.
packages=()
problems=()
sources=            # set if something is missing that fetch.sh downloads
tool() {   # tool COMMAND PACKAGE STEP...
    local command=$1 package=$2
    shift 2
    if runs "$@" && ! command -v "$command" > /dev/null 2>&1; then
        packages+=("$package")
        problems+=("command $command (package $package)")
    fi
}
header() {   # header FILE PACKAGE STEP...
    local file=$1 package=$2 dir
    shift 2
    runs "$@" || return 0
    for dir in /usr/include "/usr/include/$(uname -m)-linux-gnu"; do
        [ ! -e "$dir/$file" ] || return 0
    done
    packages+=("$package")
    problems+=("header $file (package $package)")
}
source_there() { [ -r "$1" ] || { sources=1; problems+=("file $1"); }; }
filesystem() {   # filesystem NAME STEP...: can this kernel mount it?
    local name=$1
    shift
    if runs "$@" && ! grep -qw "$name" /proc/filesystems && ! modprobe "$name" 2> /dev/null; then
        problems+=("a kernel that can mount $name")
    fi
}
# The clones guest/agents/sources.sh reads, at the commits it wants. What
# signs those commits it verifies itself.
clones() {
    local name clone branch commit _ dir head
    [ -r "$QTB_QUBES_PINS" ] || { problems+=("file $QTB_QUBES_PINS"); return; }
    while read -r name clone branch commit _; do
        case $name in '' | '#'*) continue ;; esac
        dir=$QTB_REFS/$clone
        if [ ! -e "$dir/.git" ]; then
            sources=1
            problems+=("git clone $dir (branch $branch, commit $commit)")
        elif command -v git > /dev/null 2>&1; then
            if ! head=$(git -C "$dir" rev-parse HEAD 2>&1); then
                problems+=("git clone $dir: ${head%%$'\n'*}")
            elif [ "$head" != "$commit" ]; then
                sources=1
                problems+=("commit $commit in $dir (checked out: $head)")
            fi
        fi
    done < "$QTB_QUBES_PINS"
}
check_prerequisites() {
    local f
    tool sha256sum coreutils "${ALL_STEPS[@]}"
    tool flock util-linux agents init socks base stage image prefetch
    tool gcc gcc kernel init socks trace seed prefetch
    tool make make kernel
    tool flex flex kernel
    tool bison bison kernel
    tool bc bc kernel
    tool lz4 lz4 kernel
    tool patch patch kernel
    tool perl perl kernel
    tool xz xz-utils kernel tb
    tool strip binutils kernel socks
    tool readelf binutils kernel init dist
    header gelf.h libelf-dev kernel
    tool debootstrap debootstrap chroot pool
    tool unshare util-linux chroot agents pool trace seed prefetch dist
    tool git git agents
    tool gpg gpg kernel agents
    tool file file agents socks
    tool musl-gcc musl-tools init socks
    header linux/rtnetlink.h linux-libc-dev init socks
    tool gpgv gpgv kernel tb
    tool python3 python3 trace base seed stage image prefetch dist
    tool strace strace trace prefetch
    tool Xvfb xvfb trace seed prefetch
    tool xdotool xdotool trace
    tool openbox openbox trace
    tool xwd x11-apps trace
    tool convert imagemagick trace
    header X11/Xlib.h libx11-dev trace seed prefetch
    tool setpriv util-linux dist
    if [ "$QTB_ONION_ALIASES" != 0 ]; then
        tool curl curl seed
        tool openssl openssl seed
    fi
    f=$QTB_DL/onion-aliases/latest-rulesets-timestamp
    if [ "$QTB_ONION_ALIASES" = cached ] && runs seed && [ ! -r "$f" ]; then
        problems+=("file $f (QTB_ONION_ALIASES=cached needs the rules of an earlier build)")
    fi

    if runs chroot pool; then
        f=/usr/share/keyrings/debian-archive-keyring.gpg
        if [ ! -r "${QTB_KEYRING:-$f}" ] || [ ! -r "${QTB_DEBIAN_KEYRING:-$f}" ]; then
            packages+=(debian-archive-keyring)
            problems+=("$f (package debian-archive-keyring)")
        fi
    fi
    if runs kernel && [ ! -f "$KERNEL_BUILD/linux/Makefile" ]; then
        # The name is kernel/build.sh's, with the version it builds.
        f=${KSRC_TARBALL:-$QTB_DL/$(grep -om 1 'linux-[0-9][0-9.]*\.tar\.xz' "$SRC/kernel/build.sh")}
        source_there "$f"
        source_there "${KSRC_SIGN:-${f%.xz}.sign}"
    fi
    ! runs agents || clones
    if runs tb; then
        # The file names are guest/rootfs's, with the version it builds.
        # shellcheck disable=SC2016  # expanded by the inner shell
        f=$("$BASH" -c '. "$1" && printf %s "$TB_TARBALL"' sh "$SRC/guest/rootfs/lib/common.sh")
        for f in "$f" "$f.asc" "${QTB_TB_KEYBOX:-$QTB_DL/gnupg/pubring.kbx}"; do
            source_there "$f"
        done
    fi
    filesystem overlay trace seed prefetch
    filesystem erofs prefetch dist
    if runs trace seed prefetch && [ ! -e "$QTB_CGROUP2/cgroup.controllers" ]; then
        problems+=("cgroup version 2 at $QTB_CGROUP2 (QTB_CGROUP2 can name another place)")
    fi
    [ ${#problems[@]} = 0 ] || {
        echo "build.sh: missing on this machine, for: ${STEPS[*]}" >&2
        printf '  %s\n' "${problems[@]}" >&2
        if [ ${#packages[@]} -gt 0 ]; then
            echo "  try: apt-get install --no-install-recommends $(printf '%s\n' "${packages[@]}" | sort -u | tr '\n' ' ')" >&2
        fi
        [ -z "$sources" ] || echo "  try: ./fetch.sh, as an ordinary user; it downloads the archives and the clones" >&2
        return 1
    }
}

# ---- the steps ----------------------------------------------------------------------------
# Every step is one command or a chain of && : "set -e" is not in force in
# here, because the caller looks at the status.
make_step() {
    local rootfs=$SRC/guest/rootfs
    case $1 in
    kernel) JOBS=$QTB_JOBS "$SRC/kernel/build.sh" prod ;;
    chroot) "$SRC/guest/agents/mkchroot.sh" ;;
    agents) "$SRC/guest/agents/build.sh" ;;
    init) "$SRC/guest/init/build.sh" ;;
    socks) "$SRC/guest/socks/build.sh" static ;;
    pool | tb | trace | base | seed | stage | image | prefetch) "$rootfs/build.sh" "$1" ;;
    dist)
        # Neither a stale image nor one with a hole in it goes into a bundle.
        QTB_CHECK_FRESH=1 "$rootfs/tests/image-check.sh" &&
            "$SRC/test/image-contract.sh" "$IMAGE" &&
            "$SRC/dom0/mkdist.sh" --image "$IMAGE" --out "$DIST"
        ;;
    esac
}

summary() {
    local entry f
    echo "== summary ($(date -u '+%Y-%m-%d %H:%M:%S') UTC, $([ -n "$QTB_LEAN" ] && echo lean || echo default) image)"
    echo "wall time per step:"
    for entry in "${times[@]}"; do
        printf '  %-10s %5d s\n' "${entry% *}" "${entry#* }"
    done
    echo "outputs (those of steps not run now are from an earlier run):"
    for f in "$KERNEL_BUILD/out/vmlinux.pvh" "$QTB_BUILD"/out/qubes-vm-kernel/qtb-*/vmlinuz \
             "$IMAGE" "$DIST/SHA256SUMS"; do
        if [ -f "$f" ]; then
            printf '  %s %12d  %s\n' "$(sha256sum < "$f" | cut -d' ' -f1)" "$(stat -c %s "$f")" "$f"
        else
            printf '  %-64s %12s  %s\n' "not built" - "$f"
        fi
    done
}

check_prerequisites || exit 1
if [ -n "$check_only" ]; then
    echo "build.sh: this machine has what these steps need: ${STEPS[*]}"
    exit 0
fi
[ "$(id -u)" = 0 ] || die "must be run as root (chroots, mount namespaces, file owners)"

mkdir -p "$LOGS"
times=()
for i in "${!STEPS[@]}"; do
    step=${STEPS[$i]}
    log=$LOGS/$step$SUFFIX.log
    echo "== $step ($((i + 1)) of ${#STEPS[@]}, log: $log)"
    begin=$SECONDS
    status=0
    make_step "$step" 2>&1 | tee "$log" || status=$?
    times+=("$step $((SECONDS - begin))")
    if [ "$status" != 0 ]; then
        echo "build.sh: step $step FAILED with status $status after $((SECONDS - begin)) s (log: $log)" >&2
        rest=${STEPS[*]:$((i + 1))}
        [ -z "$rest" ] || echo "build.sh: not run: $rest" >&2
        exit "$status"
    fi
done
summary | tee "$LOGS/summary.txt"
