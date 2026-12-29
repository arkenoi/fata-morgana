# shellcheck shell=bash
# Helpers for assembling the bench images of test/e2e from this host's
# userland.  Sourced (bash) after env.sh.
#
# Everything here copies host files to the path the host has them at, as the
# bench's own images do (../xen-harness/lib-image.sh): the dynamic loader in
# the image then finds libraries exactly where it finds them on the host.

# Extra directories searched for the libraries of what copy_elf installs
# (colon-separated): the staged Qubes libraries, which are not installed on
# the host.  Libraries found there are NOT copied; the caller stages them.
: "${IMAGE_LIBPATH:=}"

# copy_elf ROOT BIN [DEST]
#   Copy a dynamically linked program or shared object into ROOT (at its own
#   path, or at DEST) together with every shared library "ldd" resolves on
#   the host.  Idempotent.
copy_elf() {
    local root="$1" bin="$2" dest="${3:-$2}" lib d skip
    [ -e "$bin" ] || die "copy_elf: $bin not found"
    mkdir -p "$root$(dirname "$dest")"
    cp -fL "$bin" "$root$dest"
    while read -r lib; do
        [ -n "$lib" ] || continue
        skip=0
        while read -r -d: d; do
            [ -n "$d" ] || continue
            case "$lib" in "$d"/*) skip=1 ;; esac
        done <<< "${IMAGE_LIBPATH:+$IMAGE_LIBPATH:}"
        [ "$skip" = 0 ] || continue
        if [ ! -e "$root$lib" ]; then
            mkdir -p "$root$(dirname "$lib")"
            cp -fL "$lib" "$root$lib"
        fi
    # Lines of interest: "name => /path (0x...)" and "/path/ld.so (0x...)";
    # ldd also prints warnings that start with a path, hence the second test.
    done < <(LD_LIBRARY_PATH="$IMAGE_LIBPATH" ldd "$bin" 2>/dev/null |
             awk '$2 == "=>" && $3 ~ /^\// {print $3} $1 ~ /^\// && $2 ~ /^\(0x/ {print $1}')
    # A library ldd cannot find would only show up as a failure inside the bench.
    if LD_LIBRARY_PATH="$IMAGE_LIBPATH" ldd "$bin" 2>/dev/null | grep -q 'not found'; then
        die "copy_elf: unresolved libraries in $bin"
    fi
}

# copy_glibc_extras ROOT
#   Libraries glibc loads with dlopen() and ldd therefore never shows.
#   libgcc_s.so.1 is needed for pthread_cancel()/pthread_exit(): without it
#   the Qubes vchan client side aborts ("libgcc_s.so.1 must be installed for
#   pthread_cancel to work"), i.e. qubesdb-daemon in a guest does not start
#   and no qrexec call gets its data channel.
copy_glibc_extras() {
    local root="$1" lib=/lib/x86_64-linux-gnu/libgcc_s.so.1
    [ -e "$lib" ] || die "copy_glibc_extras: $lib not found"
    mkdir -p "$root$(dirname "$lib")"
    cp -fL "$lib" "$root$lib"
}

# copy_tree ROOT DIR  - copy a host directory to the same path, following links
copy_tree() {
    local root="$1" dir="$2"
    [ -d "$dir" ] || die "copy_tree: $dir not found"
    mkdir -p "$root$dir"
    cp -aL "$dir/." "$root$dir/"
}

# copy_xkb ROOT
#   What an X server needs to compile its keymap at start-up: the XKB data
#   and xkbcomp (the server runs it through /bin/sh), plus the directory the
#   compiled map is written to.
copy_xkb() {
    local root="$1"
    copy_tree "$root" /usr/share/X11/xkb
    copy_elf "$root" /usr/bin/xkbcomp
    mkdir -p "$root/var/lib/xkb"
}

# pack_layer ROOT OUT  - newc cpio, gzip; owner root for everything
pack_layer() {
    local root="$1" out="$2"
    (cd "$root" && find . -print0 | LC_ALL=C sort -z |
        cpio --null -o -H newc --quiet --owner=0:0 | gzip -1) > "$out"
}

# record_versions FILE PATH...
#   Append the Debian package (name, version) every given host file belongs
#   to; documents which host userland went into an image.  Files dpkg does
#   not know (built here, or reached through a /lib -> /usr/lib link) are
#   looked up by their real path and otherwise left out.
record_versions() {
    local out="$1" f
    shift
    # shellcheck disable=SC2016  # the ${...} are dpkg-query's format fields
    for f in "$@"; do
        dpkg -S "$(realpath "$f")" 2>/dev/null || true
    done | cut -d: -f1 | sort -u | xargs -r dpkg-query -W -f '${Package} ${Version}\n' >> "$out"
}
