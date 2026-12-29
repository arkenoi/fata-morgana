#!/bin/bash
# build.sh -- compile what test/native needs, into $QTB_BUILD/native/bin (or
# $QTB_NATIVE_BIN: tests.sh builds a set of its own and leaves that of a
# running measurement alone).
#
# Sources that belong to other components are compiled where they are, not
# copied: the grant library and the event flood of guest/agents/tests, the
# qrexec client of guest/socks/tests and the X watcher of docs/tb-probe.
#
# Needs gcc, the headers of libX11 and of the kernel (libx11-dev,
# linux-libc-dev) and, for the vchan API's header, the clone of
# qubes-core-vchan-xen in $QTB_REFS/guest-r43.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
: "${QTB_BUILD:=$HOME/.cache/qtb-build}"
: "${QTB_REFS:=$QTB_BUILD/refs}"
BIN="${QTB_NATIVE_BIN:-$QTB_BUILD/native/bin}"
VCHAN_H="$QTB_REFS/guest-r43/qubes-core-vchan-xen/vchan"

command -v gcc > /dev/null || { echo "build.sh: gcc not found" >&2; exit 1; }
[ -f "$VCHAN_H/libvchan.h" ] || { echo "build.sh: $VCHAN_H/libvchan.h is missing (QTB_REFS)" >&2; exit 1; }
rm -rf "${BIN:?}"
mkdir -p "$BIN"

CFLAGS=(-std=gnu11 -O2 -Wall -Wextra -Werror -Wformat=2 -Wstrict-prototypes
        -Wmissing-prototypes -Wpointer-arith -Wwrite-strings -Wvla
        -D_FORTIFY_SOURCE=2 -fstack-protector-strong -fstack-clash-protection
        -fcf-protection=full)
# shellcheck disable=SC2054  # the commas belong to the linker options
LDFLAGS=(-Wl,-z,relro,-z,now,-z,noexecstack)

gcc "${CFLAGS[@]}" -fPIE -pie "${LDFLAGS[@]}" -o "$BIN/nsrun" "$HERE/nsrun.c"
gcc "${CFLAGS[@]}" -fPIE -pie "${LDFLAGS[@]}" -o "$BIN/xshot" "$HERE/xshot.c" -lX11
# The two run inside the image, whose libraries are nobody's business here.
gcc "${CFLAGS[@]}" -static "${LDFLAGS[@]}" -o "$BIN/standin" "$HERE/standin.c"
gcc "${CFLAGS[@]}" -Dmain=fake_main -Wno-missing-prototypes -c \
    -o "$BIN/fake-client.o" "$REPO/guest/socks/tests/fake-qrexec-client-vm.c"
gcc "${CFLAGS[@]}" -static "${LDFLAGS[@]}" -o "$BIN/clientvm" "$HERE/clientvm.c" "$BIN/fake-client.o"
rm "$BIN/fake-client.o"
gcc "${CFLAGS[@]}" -fPIC -shared "${LDFLAGS[@]}" -isystem "$VCHAN_H" \
    -Wl,-soname,libvchan-xen.so.1 -o "$BIN/libvchan-xen.so.1" "$HERE/fake-vchan.c"
gcc "${CFLAGS[@]}" -fPIC -shared "${LDFLAGS[@]}" \
    -Wl,-soname,libxengnttab.so.1 -Wl,--version-script="$REPO/guest/agents/tests/fake-gnttab.map" \
    -o "$BIN/libxengnttab.so.1" "$REPO/guest/agents/tests/fake-gnttab.c"
gcc -O2 -o "$BIN/xwatch" "$REPO/docs/tb-probe/tools/xwatch.c" -lX11
gcc "${CFLAGS[@]}" -fPIE -pie "${LDFLAGS[@]}" -o "$BIN/xflood" "$REPO/guest/agents/tests/xflood.c" -lX11
echo "built: $(cd "$BIN" && echo *)"
