#!/bin/bash
# repro-check.sh -- do the same kernel sources give the same bytes?
#
# Builds the production kernel twice from the tarball, from scratch, in two
# new directories, and compares what build.sh delivers. The two builds differ
# in everything that must not matter: length and name of the build directory,
# host name, time zone, locale, umask, number of parallel jobs, left-over
# KBUILD_* variables, the time of day, and whether a Rust compiler, bindgen and
# pahole are installed. Then the first of them is compared
# with the kernel that is installed ($BUILD_DIR/out and the Qubes kernel
# directories), which was built at yet another time and place.
#
#   ./repro-check.sh             both builds, the comparison, then clean up
#   ./repro-check.sh --installed one build only, compared with the installed one
#
# Needs root (a UTS namespace for the host name) and, while it runs, about
# 2.5 GB below BUILD_DIR. Takes as long as two clean builds.
#
# Environment: QTB_BUILD or BUILD_DIR, QTB_DL or KSRC_TARBALL, JOBS, as
# build.sh.
#
# Prints one "ok"/"FAIL" line per check and "SUMMARY passed=N failed=M";
# exit status 1 if anything failed. After a failure the directories are kept.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
: "${BUILD_DIR:=${QTB_BUILD:+$(dirname "$QTB_BUILD")/kernel}}"
[ -n "$BUILD_DIR" ] || { echo "$0: set QTB_BUILD (the project's build directory) or BUILD_DIR" >&2; exit 2; }
QTB_DL="${QTB_DL:-$(dirname "$BUILD_DIR")/dl}"
JOBS="${JOBS:-3}"
both=1
case "${1:-}" in
    "") ;;
    --installed) both= ;;
    *) echo "usage: $0 [--installed]" >&2; exit 2 ;;
esac
pass=0; fail=0
ok()  { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; }

mkdir -p "$BUILD_DIR"
W="$(mktemp -d "$BUILD_DIR/.repro.XXXXXX")"
A="$W/a"
B="$W/another-directory-with-a-longer-name/below/b"

# build DIR HOSTNAME [VAR=value...]: a clean production build in DIR, which
# holds nothing but its own kernel tree. QTB_BUILD is taken away so that the
# Qubes kernel directory of the project is not touched.
build() {
    local dir="$1" host="$2"
    shift 2
    mkdir -p "$dir"
    # shellcheck disable=SC2016  # expanded by the inner shell
    unshare --uts -- /bin/bash -c '
        hostname "$1" && shift && umask "$1" && shift && exec "$@"' sh "$host" "${UMASK:-022}" \
        env -u QTB_BUILD BUILD_DIR="$dir" QTB_DL="$QTB_DL" "$@" "$HERE/build.sh" prod > "$dir/stdout" 2>&1
}
# The delivered files; vmlinux and System.map are not shipped but show at once
# where a difference comes from.
FILES="vmlinux.pvh bzImage vmlinux System.map config"
compare() {   # compare WHAT DIR1 DIR2
    local f
    for f in $FILES; do
        if [ -s "$2/$f" ] && cmp -s "$2/$f" "$3/$f"; then
            ok "$1: $f identical ($(sha256sum < "$2/$f" | cut -c1-16)...)"
        else
            bad "$1: $f differs ($(cmp -l "$2/$f" "$3/$f" 2>/dev/null | wc -l) bytes)"
        fi
    done
}

# Stand-ins for tools that the kernel is not built with, as Kconfig asks them:
# versions no machine has.
mkdir "$W/tools"
# shellcheck disable=SC2016  # expanded by the stand-in
printf '#!/bin/sh\necho "rustc 1.250.0 (stand-in)"\n[ "$2" != --verbose ] || echo "LLVM version: 99.1.0"\n' > "$W/tools/rustc"
printf '#!/bin/sh\necho "bindgen 9.99.0"\n' > "$W/tools/bindgen"
printf '#!/bin/sh\necho v9.99\n' > "$W/tools/pahole"
chmod 755 "$W"/tools/*

t0=$SECONDS
if build "$A" build-host-one JOBS="$JOBS" TZ=UTC LC_ALL=C; then
    ok "clean build in $A ($((SECONDS - t0)) s)"
else
    bad "clean build in $A (see $A/stdout)"
    echo "SUMMARY passed=$pass failed=$fail"
    exit 1
fi
if [ -n "$both" ]; then
    rm -rf "$A/linux" "$A/obj-prod"
    t0=$SECONDS
    if UMASK=077 build "$B" some-other-machine JOBS="$((JOBS > 1 ? JOBS - 1 : 2))" TZ=Asia/Kolkata LC_ALL=C.UTF-8 \
        KBUILD_BUILD_USER=somebody KBUILD_BUILD_VERSION=7 KBUILD_BUILD_TIMESTAMP="1 Jan 2001" \
        PATH="$W/tools:$PATH"; then
        ok "clean build in $B, as another host, time zone, locale and umask, other tools ($((SECONDS - t0)) s)"
        compare "two clean builds" "$A/out" "$B/out"
        if diff -r "$A/out/qubes-vm-kernel" "$B/out/qubes-vm-kernel" > /dev/null; then
            ok "two clean builds: the Qubes kernel directories are identical"
        else
            bad "two clean builds: the Qubes kernel directories differ"
        fi
    else
        bad "clean build in $B (see $B/stdout)"
    fi
fi
if [ -s "$BUILD_DIR/out/vmlinux.pvh" ]; then
    compare "the installed kernel" "$A/out" "$BUILD_DIR/out"
    for d in "$BUILD_DIR/out/qubes-vm-kernel" "${QTB_BUILD:+$QTB_BUILD/out/qubes-vm-kernel}"; do
        [ -n "$d" ] || continue
        if diff -r "$A/out/qubes-vm-kernel" "$d" > /dev/null; then
            ok "the installed kernel: $d identical"
        else
            bad "the installed kernel: $d differs"
        fi
    done
else
    echo "info no kernel in $BUILD_DIR/out: nothing installed to compare with"
fi

if [ "$fail" = 0 ]; then rm -rf "$W"; else echo "info kept $W"; fi
echo "SUMMARY passed=$pass failed=$fail"
[ "$fail" = 0 ]
