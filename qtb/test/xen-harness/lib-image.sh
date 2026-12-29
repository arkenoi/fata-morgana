# shellcheck shell=bash
# Helpers for assembling initramfs trees from host binaries.  Sourced.

# install_elf ROOT BIN [DEST]
#   Copy a dynamically linked host binary into ROOT (same absolute path, or
#   DEST if given) together with every shared library "ldd" reports, each at
#   the absolute path the host resolves it to.  Idempotent.
install_elf() {
    local root="$1" bin="$2" dest="${3:-$2}" lib
    [ -e "$bin" ] || die "install_elf: $bin not found"
    mkdir -p "$root$(dirname "$dest")"
    cp -fL "$bin" "$root$dest"
    # LD_LIBRARY_PATH lets staged (not installed) Qubes libs resolve.
    while read -r lib; do
        [ -n "$lib" ] || continue
        case "$lib" in
            "$STAGE"/*) continue ;;                 # staged libs are copied by the caller
        esac
        if [ ! -e "$root$lib" ]; then
            mkdir -p "$root$(dirname "$lib")"
            cp -fL "$lib" "$root$lib"
        fi
    done < <(LD_LIBRARY_PATH="${STAGE_LIBPATH:-}" ldd "$bin" 2>/dev/null |
             awk '$2 == "=>" && $3 ~ /^\// {print $3} $1 ~ /^\// {print $1}')
}

# install_glibc_extras ROOT
#   Libraries glibc dlopen()s at run time and "ldd" therefore never lists.
#   libgcc_s.so.1 is needed for pthread_cancel()/pthread_exit(); without it
#   xl aborts with "libgcc_s.so.1 must be installed for pthread_cancel to work".
install_glibc_extras() {
    local root="$1" lib=/lib/x86_64-linux-gnu/libgcc_s.so.1
    mkdir -p "$root$(dirname "$lib")"
    cp -fL "$lib" "$root$lib"
}

# install_busybox ROOT   - static busybox plus applet symlinks in /bin
install_busybox() {
    local root="$1" a
    mkdir -p "$root/bin" "$root/sbin" "$root/usr/bin" "$root/usr/sbin"
    cp -f /usr/bin/busybox "$root/bin/busybox"
    for a in $("$root/bin/busybox" --list); do
        [ -e "$root/bin/$a" ] || ln -s busybox "$root/bin/$a"
    done
}

# pack_cpio ROOT OUT [gzip|none]
pack_cpio() {
    local root="$1" out="$2" comp="${3:-gzip}"
    case "$comp" in
        gzip) (cd "$root" && find . -print0 | cpio --null -o -H newc --quiet | gzip -1) > "$out" ;;
        none) (cd "$root" && find . -print0 | cpio --null -o -H newc --quiet) > "$out" ;;
        *) die "pack_cpio: unknown compression $comp" ;;
    esac
}

# build_tools   - compile the bench helper programs into $HARNESS/tools
build_tools() {
    mkdir -p "$HARNESS/tools"
    if [ ! -x "$HARNESS/tools/bt" ] || [ "$HERE_XH/tools/bt.c" -nt "$HARNESS/tools/bt" ]; then
        gcc -O2 -static -Wall -Wextra -o "$HARNESS/tools/bt" "$HERE_XH/tools/bt.c"
    fi
    if [ ! -x "$HARNESS/tools/vchan-ping" ] || [ "$HERE_XH/tools/vchan-ping.c" -nt "$HARNESS/tools/vchan-ping" ]; then
        gcc -O2 -Wall -Wextra -I"$STAGE/sysroot/usr/include/vchan-xen" \
            -o "$HARNESS/tools/vchan-ping" "$HERE_XH/tools/vchan-ping.c" \
            -L"$STAGE/sysroot/usr/lib" -lvchan-xen
    fi
}
