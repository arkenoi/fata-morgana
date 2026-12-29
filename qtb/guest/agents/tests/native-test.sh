#!/bin/bash
# Native tests of the X server side: qubes-run-xorg, Xorg with the Qubes
# drivers, the keymap wrapper, qubes.SetMonitorLayout, the keyboard hook.
#
# Runs tests/native-inner.sh inside $QTB_BUILD/agents/runtime-root, in
# private mount, network and pid namespaces: the runtime root is not
# modified (overlay with a tmpfs upper layer), the X server's abstract socket for
# display :0 cannot collide with anything else on the machine, and every
# process started is gone when the script ends.
#
# Conditions: native x86-64 on the build machine, no Xen (grant library and
# GUI agent are stand-ins, see tests/fake-gnttab.c and tests/fake-agent.c).
#
# Usage: native-test.sh [--glx]   (after build.sh; needs root)
#   --glx                      the same tests with the server's GLX module
#                              and Mesa's software renderer added from the
#                              build chroot (what an image that ships them
#                              gets); results in test-native-glx
#   QTB_NATIVE_RUNS=N          server starts per timing series (default 15)
#   QTB_NATIVE_TIMEOUT=S       give up after S seconds (default 900)
# Output: $QTB_BUILD/agents/test-native/{native-test.log,Xorg.*.log,...}
set -euo pipefail
# shellcheck source-path=SCRIPTDIR source=../lib.sh
. "$(dirname "$0")/../lib.sh"

[ "$(id -u)" = 0 ] || die "must run as root (namespaces, chroot)"
[ -x "$AG_RUNTIME/usr/lib/qtb-test/native-inner.sh" ] || die "no runtime root (run build.sh)"
OUT="$AG_BUILD/test-native"
GLX_FILES=/dev/null
case "${1:-}" in
    '') ;;
    --glx) OUT="$AG_BUILD/test-native-glx" ;;
    *) die "unknown option $1" ;;
esac
rm -rf "$OUT"
mkdir -p "$OUT/ovl"
if [ "${1:-}" = --glx ]; then
    # The module, the renderer the server loads for it (a small loader
    # that opens Mesa's gallium library by name), and all they need.
    GLX_FILES="$OUT/glx-files.txt"
    glx_roots=(/usr/lib/xorg/modules/extensions/libglx.so /usr/lib/x86_64-linux-gnu/dri/swrast_dri.so)
    for f in "$AG_CHROOT"/usr/lib/x86_64-linux-gnu/libgallium-*.so; do
        glx_roots+=("${f#"$AG_CHROOT"}")
    done
    { printf '%s\n' "${glx_roots[@]}"; in_chroot /bin/bash /qtb-src/chroot-query.sh needed "${glx_roots[@]}"; } |
        sort -u > "$GLX_FILES"
fi

rc=0
# The variables are meant to expand in the inner shell.
# shellcheck disable=SC2016
timeout -k 10 "${QTB_NATIVE_TIMEOUT:-900}" \
unshare --mount --net --pid --fork --kill-child --propagation private -- /bin/sh -eu -c '
    lower=$1; out=$2; runs=$3; chroot=$4; extra=$5
    # The tests see the runtime root through an overlay whose upper layer
    # is memory: nothing they or the --glx variant add reaches the disk.
    mount -t tmpfs tmpfs "$out/ovl"
    mkdir "$out/ovl/upper" "$out/ovl/work" "$out/ovl/root"
    rt=$out/ovl/root
    mount -t overlay -o "lowerdir=$lower,upperdir=$out/ovl/upper,workdir=$out/ovl/work" overlay "$rt"
    while IFS= read -r f; do
        mkdir -p "$rt${f%/*}"
        cp -L "$chroot$f" "$rt$f"
    done < "$extra"
    mount -t tmpfs -o mode=0755 tmpfs "$rt/dev"
    for d in null zero full random urandom tty; do
        : > "$rt/dev/$d"
        mount --bind "/dev/$d" "$rt/dev/$d"
    done
    mount -t proc proc "$rt/proc"
    mount -t tmpfs -o mode=0755 tmpfs "$rt/run"
    mount -t tmpfs -o mode=1777 tmpfs "$rt/tmp"
    mkdir "$rt/run/out"
    mount --bind "$out" "$rt/run/out"
    # No Xen on this machine: the stand-in takes the place of the grant
    # library (the link in the runtime root is relative, so this resolves
    # to the file inside it).
    mount --bind "$rt/usr/lib/qtb-test/libxengnttab.so.1" \
        "$(readlink -f "$rt/usr/lib/x86_64-linux-gnu/libxengnttab.so.1")"
    exec chroot "$rt" /usr/bin/env -i QTB_NATIVE_RUNS="$runs" /usr/lib/qtb-test/native-inner.sh
' sh "$AG_RUNTIME" "$OUT" "${QTB_NATIVE_RUNS:-15}" "$AG_CHROOT" "$GLX_FILES" > "$OUT/native-test.log" 2>&1 || rc=$?
rmdir "$OUT/ovl"

grep -E '^(FAIL|MEASURE|==)' "$OUT/native-test.log" || true
log "$(grep -c '^PASS' "$OUT/native-test.log" || true) passed, $(grep -c '^FAIL' "$OUT/native-test.log" || true) failed; full log: $OUT/native-test.log"
exit "$rc"
