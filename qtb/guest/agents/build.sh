#!/bin/bash
# Build the Qubes guest agents and the X server side of qtb, from scratch.
#
# Result:
#   $QTB_BUILD/stage/20-agents/        files at their final paths in the image
#   $QTB_BUILD/stage/20-agents.perms   "path uid gid mode" (empty: all root)
#   $QTB_BUILD/stage/20-agents.pkgs    Debian packages those files need
#   $QTB_BUILD/stage/20-agents.files   the exact Debian files they need
#   $QTB_BUILD/agents/runtime-root/    stage + those Debian files + test
#                                      tools: a root the tests boot and chroot
#   $QTB_BUILD/agents/versions.txt     what was built from which commit
#   $QTB_BUILD/agents/stage-files.txt, stage-sha256.txt, stage-pkgs-versions.txt
#                                      records of the result
#
# Everything is compiled inside the Debian trixie chroot (mkchroot.sh) from
# copies of the pinned commits that sources.sh makes after it has checked their
# signatures; the reference clones are never built in and never written to.
#
# Usage: build.sh [--assemble]
#   Creates the chroot first if there is none.  With --assemble the compiled
#   files of the last full run are kept and only the stage, the lists and
#   the runtime root are made again (after changing a test script).
#   QTB_QUBES_PINS=FILE builds other commits of the Qubes sources; see
#   README.md, "Building other commits".
set -euo pipefail
# shellcheck source-path=SCRIPTDIR source=lib.sh
. "$(dirname "$0")/lib.sh"

[ "$(id -u)" = 0 ] || die "must run as root (chroot)"
[ -x "$AG_CHROOT/usr/bin/env" ] || "$AG_SRC/mkchroot.sh"

WORK="$AG_BUILD/work"
VERSIONS="$AG_BUILD/versions.txt"

if [ "${1:-}" != --assemble ]; then
    # -----------------------------------------------------------------------
    # 1. Pristine source copies
    # -----------------------------------------------------------------------
    log "verifying and exporting sources"
    # The results of the last run go only after the new sources have passed.
    NEW_SRC="$AG_BUILD/src.new"
    rm -rf "$NEW_SRC"
    mkdir -p "$NEW_SRC" "$AG_LOGS"
    "$AG_SRC/sources.sh" export "$NEW_SRC" > "$VERSIONS.new"
    rm -rf "$WORK"
    mkdir -p "$WORK"
    mv "$NEW_SRC" "$WORK/src"
    mv "$VERSIONS.new" "$VERSIONS"

    # -----------------------------------------------------------------------
    # 2. Compile in the chroot
    # -----------------------------------------------------------------------
    log "building in the chroot (log: $AG_LOGS/chroot-build.log, details in $WORK/logs)"
    # shellcheck disable=SC2086   # QTB_NICE is two words on purpose
    in_chroot $QTB_NICE env QTB_JOBS="$QTB_JOBS" /bin/bash /qtb-src/chroot-build.sh \
        > "$AG_LOGS/chroot-build.log" 2>&1 || { tail -50 "$AG_LOGS/chroot-build.log" >&2; die "build failed"; }
fi
OUT="$WORK/out"

# ---------------------------------------------------------------------------
# 3. Stage
# ---------------------------------------------------------------------------
# Made next to the real one, which is replaced at the very end: after the
# checks below, and under the lock guest/rootfs/mkimage.sh reads stages with.
log "assembling the stage"
rm -rf "$NEW_STAGE" "$NEW_STAGE".*
mkdir -p "$NEW_STAGE"
cp -a "$OUT/." "$NEW_STAGE/"
rm -rf "$NEW_STAGE/usr/lib/qtb-test"
# dom0 calls the service by this name; qrexec follows the link.
mkdir -p "$NEW_STAGE/etc/qubes-rpc"
ln -s /usr/lib/qtb/qtb-set-monitor-layout "$NEW_STAGE/etc/qubes-rpc/qubes.SetMonitorLayout"
# qubesdb-daemon refuses to start if it cannot append to
# /var/log/qubes/qubesdb.dom0.log, and the root file system is read-only.
mkdir -p "$NEW_STAGE/var/log"
ln -s /run/qubes "$NEW_STAGE/var/log/qubes"
find "$NEW_STAGE" -type d -exec chmod 0755 {} +
chown -R -h 0:0 "$NEW_STAGE"
# Every entry is root:root with the mode it has in the stage directory.
: > "$NEW_STAGE.perms"

# ---------------------------------------------------------------------------
# 4. What the stage needs from Debian
# ---------------------------------------------------------------------------
# Programs of Debian packages that the stage starts by path.
DEBIAN_PROGRAMS=(
    /usr/lib/xorg/Xorg       # the server itself; /usr/bin/Xorg is a shell wrapper
    /usr/bin/setxkbmap       # on-x-ready, for a non-default keyboard layout
)
# Libraries no ELF file names as needed but that are loaded at run time.
DEBIAN_DLOPENED=(
    # glibc loads it for pthread_cancel(), which libxenstore uses to stop
    # its reader thread: without it every vchan connection attempt of
    # qubesdb-daemon and qrexec-agent ends in abort().
    /usr/lib/x86_64-linux-gnu/libgcc_s.so.1
)
# Tools only the tests use (never listed in 20-agents.files).
TEST_PROGRAMS=(
    /usr/bin/busybox /usr/bin/xrandr /usr/bin/xdpyinfo /usr/bin/strace
)

# needed_by FILE...: shared objects (and the loader) the given chroot paths
# need, one absolute chroot path per line.  Paths below /qtb-build/out are
# our own files and are not reported.
needed_by() {
    in_chroot /bin/bash /qtb-src/chroot-query.sh needed "$@"
}

# copy_chroot_path PATH DEST: copy PATH from the chroot into DEST, keeping
# symbolic links as links and copying what they point to as well.
# Prints every path it copies.
copy_chroot_path() {
    local p="$1" dest="$2" target
    while :; do
        # Debian has /bin, /sbin, /lib, /lib64 as links into /usr.
        case "$p" in /bin/*|/sbin/*|/lib/*|/lib64/*) p="/usr$p" ;; esac
        [ -e "$AG_CHROOT$p" ] || [ -L "$AG_CHROOT$p" ] || die "not in the chroot: $p"
        mkdir -p "$dest$(dirname "$p")"
        cp -a -f "$AG_CHROOT$p" "$dest$p"
        printf '%s\n' "$p"
        [ -L "$AG_CHROOT$p" ] || break
        target=$(readlink "$AG_CHROOT$p")
        case "$target" in /*) p="$target" ;; *) p="$(dirname "$p")/$target" ;; esac
        p=$(realpath -ms "$p")
    done
}

log "assembling $AG_RUNTIME"
rm -rf "$AG_RUNTIME"
mkdir -p "$AG_RUNTIME"/{usr/bin,usr/sbin,usr/lib,usr/lib64,etc,dev,proc,sys,run,tmp,root,home/user,var}
for l in bin sbin lib lib64; do ln -s "usr/$l" "$AG_RUNTIME/$l"; done
ln -s ../run "$AG_RUNTIME/var/run"
cp -a "$NEW_STAGE/." "$AG_RUNTIME/"

stage_elfs=()
while IFS= read -r f; do
    stage_elfs+=("/qtb-build/out/${f#"$NEW_STAGE"/}")
done < <(find "$NEW_STAGE" -type f -exec sh -c 'file -b "$1" | grep -q "^ELF.*dynamically linked"' _ {} \; -print | sort)

{
    for p in "${DEBIAN_PROGRAMS[@]}" "${DEBIAN_DLOPENED[@]}"; do copy_chroot_path "$p" "$AG_RUNTIME"; done
    needed_by "${DEBIAN_PROGRAMS[@]}" "${DEBIAN_DLOPENED[@]}" "${stage_elfs[@]}" | while IFS= read -r p; do
        copy_chroot_path "$p" "$AG_RUNTIME"
    done
    # Keyboard data: everything the keymap compiler and setxkbmap read.  The
    # XML descriptions are for layout choosers and are left out.
    (cd "$AG_CHROOT" && find usr/share/X11/xkb \( -type f -o -type l \) ! -name '*.xml' ! -name '*.dtd' ! -name README) |
        while IFS= read -r p; do copy_chroot_path "/$p" "$AG_RUNTIME"; done
} | sort -u > "$NEW_STAGE.files"

in_chroot /bin/bash /qtb-src/chroot-query.sh owners < "$NEW_STAGE.files" > "$NEW_STAGE.pkgs"
[ -s "$NEW_STAGE.pkgs" ] || die "empty package list"
# The versions the stage was built and tested against, for the record.
grep -F -w -f "$NEW_STAGE.pkgs" "$AG_BUILD/chroot-packages.txt" |
    awk 'NR == FNR { want[$1] = 1; next } $1 in want { print $1, $2 }' "$NEW_STAGE.pkgs" - > "$AG_BUILD/stage-pkgs-versions.txt"

# Test additions to the runtime root.
{
    for p in "${TEST_PROGRAMS[@]}"; do copy_chroot_path "$p" "$AG_RUNTIME"; done
    needed_by "${TEST_PROGRAMS[@]}" /qtb-build/out/usr/lib/qtb-test/{xprobe,xflood} | while IFS= read -r p; do
        copy_chroot_path "$p" "$AG_RUNTIME"
    done
} | sort -u > "$AG_BUILD/runtime-root-test-files.txt"
mkdir -p "$AG_RUNTIME/usr/lib/qtb-test"
cp -a "$OUT/usr/lib/qtb-test/." "$AG_RUNTIME/usr/lib/qtb-test/"
install -m 0755 "$AG_SRC/tests/bench-init" "$AG_RUNTIME/usr/sbin/init"
install -m 0755 "$AG_SRC/tests/native-inner.sh" "$AG_RUNTIME/usr/lib/qtb-test/native-inner.sh"
install -m 0755 "$AG_SRC/tests/qtbtest.Id" "$AG_RUNTIME/etc/qubes-rpc/qtbtest.Id"
install -m 0644 "$AG_SRC/tests/passwd" "$AG_SRC/tests/group" "$AG_RUNTIME/etc/"
"$AG_RUNTIME/usr/bin/busybox" --list | while IFS= read -r applet; do
    [ -e "$AG_RUNTIME/usr/bin/$applet" ] || [ -e "$AG_RUNTIME/usr/sbin/$applet" ] || \
        ln -s busybox "$AG_RUNTIME/usr/bin/$applet"
done
chown "$QTB_UID_USER:$QTB_GID_USER" "$AG_RUNTIME/home/user"
chmod 1777 "$AG_RUNTIME/tmp"

# ---------------------------------------------------------------------------
# 5. Checks and records
# ---------------------------------------------------------------------------
# Every dynamic ELF file of the runtime root must find its libraries inside
# it, without ld.so.cache (the image has none).
missing=$(find "$AG_RUNTIME/usr" -type f -exec sh -c 'file -b "$1" | grep -q "^ELF.*dynamically linked"' _ {} \; -print |
    while IFS= read -r f; do
        rel="/${f#"$AG_RUNTIME"/}"
        case "$rel" in /usr/lib/qtb-test/*.so*|*/ld-linux-x86-64.so.2) continue ;; esac
        chroot "$AG_RUNTIME" /usr/lib64/ld-linux-x86-64.so.2 --list "$rel" 2>&1 |
            grep 'not found' | sed "s|^|$rel: |" || true
    done)
[ -z "$missing" ] || die "unresolved libraries in the runtime root:
$missing"

(cd "$NEW_STAGE" && find . \( -type f -o -type l \) | sort | while IFS= read -r p; do
    if [ -L "$p" ]; then
        printf '%9s  %s -> %s\n' link "${p#.}" "$(readlink "$p")"
    else
        printf '%9d  %s\n' "$(stat -c %s "$p")" "${p#.}"
    fi
done) > "$AG_BUILD/stage-files.txt"
(cd "$NEW_STAGE" && find . -type f -print0 | sort -z | xargs -0 sha256sum) > "$AG_BUILD/stage-sha256.txt"

"$AG_SRC/../swap-stage.sh" 20-agents
log "stage: $(find "$STAGE_DIR" -type f | wc -l) files, $(du -sh "$STAGE_DIR" | cut -f1)"
log "runtime root: $(du -sh "$AG_RUNTIME" | cut -f1); Debian packages needed: $(tr '\n' ' ' < "$STAGE_PKGS")"
log "done"
