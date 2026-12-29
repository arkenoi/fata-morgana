#!/bin/bash
# Compile the test helpers in tools/ into $E2E_STAGE/tools/usr/bin:
#
#   qtb-pattern   X client that stands in for the browser (guest)
#   qtb-xprobe    window list / wait / pattern check / hash / screenshot
#                 (dom0 and guest)
#   qtb-clock     clock sampler (static; guest and dom0)
#   qtb-sockstry  one SOCKS greeting to a unix socket (static; guest)
# and $E2E_STAGE/tools/usr/lib/vchan-trace.so, a preload shim that logs the
# first transfers of a vchan connection (the GUI protocol handshake),
# crash-trace.so, a preload shim that prints a backtrace on a fatal signal,
# and mmap-trace.so, a preload shim that prints the errno of a failing mmap.
#
# The X programs link against this host's libX11, like everything else in
# the bench images.  Host packages: libx11-dev, musl-tools.
set -euo pipefail
. "$(dirname "$0")/env.sh"

OUT="$E2E_STAGE/tools/usr/bin"
SRC="$HERE_E2E/tools"
mkdir -p "$OUT"

CFLAGS=(-std=gnu11 -O2 -Wall -Wextra -Werror -Wshadow -Wformat=2 -Wstrict-prototypes
        -fstack-protector-strong -D_FORTIFY_SOURCE=2 -fstack-clash-protection -fcf-protection)
# shellcheck disable=SC2054  # the commas belong to the linker options
PIE=(-fPIE -pie -Wl,-z,relro -Wl,-z,now -Wl,-z,noexecstack)

log "compiling test tools into $OUT"
gcc "${CFLAGS[@]}" "${PIE[@]}" -o "$OUT/qtb-pattern" "$SRC/qtb-pattern.c" -lX11
gcc "${CFLAGS[@]}" "${PIE[@]}" -o "$OUT/qtb-xprobe" "$SRC/qtb-xprobe.c" -lX11
# Static, so the same file runs in any guest image whatever its libc.
for tool in qtb-clock qtb-sockstry; do
    musl-gcc "${CFLAGS[@]}" -static-pie -Wl,-z,relro -Wl,-z,now -Wl,-z,noexecstack \
        -o "$OUT/$tool" "$SRC/$tool.c"
done
# Preload shim for either side of a vchan; needs only the libvchan header.
[ -f "$CORE_R43/sysroot/usr/include/vchan-xen/libvchan.h" ] || "$HERE_E2E/build-qubes-r43.sh"
mkdir -p "$E2E_STAGE/tools/usr/lib"
gcc "${CFLAGS[@]}" -fPIC -shared -Wl,-z,relro -Wl,-z,now -Wl,-z,noexecstack \
    -I"$CORE_R43/sysroot/usr/include/vchan-xen" -o "$E2E_STAGE/tools/usr/lib/vchan-trace.so" "$SRC/vchan-trace.c"
gcc "${CFLAGS[@]}" -fPIC -shared -Wl,-z,relro -Wl,-z,now -Wl,-z,noexecstack \
    -o "$E2E_STAGE/tools/usr/lib/crash-trace.so" "$SRC/crash-trace.c"
gcc "${CFLAGS[@]}" -fPIC -shared -Wl,-z,relro -Wl,-z,now -Wl,-z,noexecstack \
    -o "$E2E_STAGE/tools/usr/lib/mmap-trace.so" "$SRC/mmap-trace.c"
strip --strip-unneeded "$OUT"/qtb-pattern "$OUT"/qtb-xprobe "$OUT"/qtb-clock "$OUT"/qtb-sockstry "$E2E_STAGE"/tools/usr/lib/*.so
log "done: $(cd "$OUT" && echo qtb-*) $(cd "$E2E_STAGE/tools/usr/lib" && echo ./*.so)"
