#!/bin/sh
# Builds qtb-socks (static, musl) from scratch and populates stage 40-socks.
#
#   QTB_BUILD   build directory (default $HOME/.cache/qtb-build)
#
# Output:
#   $QTB_BUILD/stage/40-socks/usr/lib/qtb/qtb-socks
#   $QTB_BUILD/stage/40-socks.perms
# and, only with "build.sh test" or "build.sh all", two binaries for the tests
# whose reconnect back-off is milliseconds instead of seconds, so that a
# test can go through thousands of mux sessions:
#   $QTB_BUILD/net/qtb-socks.asan   gcc + glibc, AddressSanitizer and UBSan
#   $QTB_BUILD/net/qtb-socks.fast   built like the real one
set -eu

here=$(cd "$(dirname "$0")" && pwd)
: "${QTB_BUILD:=$HOME/.cache/qtb-build}"
out=$QTB_BUILD/net
srcs="main.c child.c tcp.c mux.c seccomp.c"

warn="-Wall -Wextra -Werror -Wshadow -Wconversion -Wstrict-prototypes \
-Wmissing-prototypes -Wformat=2"
harden="-D_FORTIFY_SOURCE=2 -fstack-protector-strong -fstack-clash-protection \
-fcf-protection=full -fno-strict-aliasing"

mkdir -p "$out/obj" "$out/test"

# The kernel headers musl-gcc cannot see by itself. The seccomp filter needs
# three of them; they are the same for every C library, so exactly those
# directories are made visible, behind musl's own.
kinc=$out/kernel-headers

# compile_static <output> [extra compiler flags]
compile_static() {
    target=$1
    shift
    rm -rf "$kinc"
    mkdir -p "$kinc"
    ln -s /usr/include/linux "$kinc/linux"
    ln -s /usr/include/asm-generic "$kinc/asm-generic"
    ln -s "/usr/include/$(gcc -print-multiarch)/asm" "$kinc/asm"

    objs=
    for s in $srcs; do
        o=$out/obj/${s%.c}.o
        # shellcheck disable=SC2086  # the flag lists are meant to split
        musl-gcc -std=gnu11 -O2 $warn $harden -fPIE -D_GNU_SOURCE "$@" \
            -idirafter "$kinc" -c "$here/src/$s" -o "$o"
        objs="$objs $o"
    done
    # shellcheck disable=SC2086
    musl-gcc -static-pie -Wl,-z,relro,-z,now,-z,noexecstack \
        -o "$target" $objs
    strip "$target"
}

build_static() {
    compile_static "$out/qtb-socks"

    # Made next to the stage and swapped in under the stage lock, so that an
    # image that is being made never reads half of it.
    stage=$QTB_BUILD/stage/.40-socks.new
    rm -rf "$stage"
    mkdir -p "$stage/usr/lib/qtb"
    install -m 0755 "$out/qtb-socks" "$stage/usr/lib/qtb/qtb-socks"
    # Lines "path uid gid mode" for entries that are not root:root with the
    # file's own mode. qtb-socks is root:root 0755, so there are none; the
    # file exists because the image builder expects one per stage.
    : > "$stage.perms"
    "$here/../swap-stage.sh" 40-socks

    file "$out/qtb-socks"
    sha256sum "$QTB_BUILD/stage/40-socks/usr/lib/qtb/qtb-socks"
}

test_timing="-DMUX_BACKOFF_MIN_MS=2 -DMUX_BACKOFF_MAX_MS=20 -DMUX_STABLE_MS=200"

build_test() {
    # shellcheck disable=SC2086
    compile_static "$out/qtb-socks.fast" $test_timing
    # Same sources with gcc, glibc and both sanitizers. QTB_SANITIZE keeps
    # ptrace out of the seccomp filter: LeakSanitizer needs it.
    # shellcheck disable=SC2086
    (cd "$here/src" && gcc -std=gnu11 -O1 -g $warn -D_GNU_SOURCE \
        -fsanitize=address,undefined -fno-sanitize-recover=all \
        -fno-omit-frame-pointer -DQTB_SANITIZE $test_timing \
        -o "$out/qtb-socks.asan" $srcs)
    gcc -std=gnu11 -O2 -Wall -Wextra -Werror \
        -o "$out/test/fake-qrexec-client-vm" \
        "$here/tests/fake-qrexec-client-vm.c"
    # The filter with a program around it that tries what it should stop;
    # musl and without QTB_SANITIZE, so it is the filter of the real binary.
    musl-gcc -std=gnu11 -O2 -Wall -Wextra -Werror -static -D_GNU_SOURCE \
        -idirafter "$kinc" -o "$out/test/seccomp-probe" \
        "$here/tests/seccomp-probe.c" "$here/src/seccomp.c"
    echo "built $out/qtb-socks.asan $out/qtb-socks.fast" \
        "$out/test/fake-qrexec-client-vm"
}

case "${1:-static}" in
static) build_static ;;
test) build_test ;;
all) build_static; build_test ;;
*) echo "usage: $0 [static|test|all]" >&2; exit 2 ;;
esac
