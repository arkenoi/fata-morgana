#!/bin/bash
# Assemble a Qubes VM-kernel directory from the build output:
#
#   <dest>/vmlinuz                         the stripped ELF (vmlinux.pvh); libxl
#                                          loads an ELF with the PVH note as is,
#                                          no decompression in dom0
#   <dest>/default-kernelopts-common.txt   replaces qubesd's built-in
#                                          kernelopts_common for this kernel
#   <dest>/default-kernelopts-nopci.txt    default of the qube's "kernelopts"
#
# No initramfs and no modules.img: the kernel has neither modules nor an
# initramfs. (qubesd treats both as optional; UNTESTED on a real Qubes dom0.)
# In dom0 the directory goes to /var/lib/qubes/vm-kernels/<name>/ and is
# selected with "qvm-prefs <qube> kernel <name>"; dom0/install.sh does both
# from the dist bundle. See cmdline.txt for every parameter.
#
#   ./mk-qubes-kernel-dir.sh          write $BUILD_DIR/out/qubes-vm-kernel/qtb-<kver>/
#                                     and, when QTB_BUILD is set, also
#                                     $QTB_BUILD/out/qubes-vm-kernel/qtb-<kver>/,
#                                     which is where dom0/mkdist.sh looks
#                                     (DESIGN.md section 11)
#   ./mk-qubes-kernel-dir.sh DEST     write DEST only
#
# "build.sh prod" runs this without arguments after a successful build.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# The kernel is built next to the project's build directory; that is where
# the other components look for it.
: "${BUILD_DIR:=${QTB_BUILD:+$(dirname "$QTB_BUILD")/kernel}}"
[ -n "$BUILD_DIR" ] || { echo "$0: set QTB_BUILD (the project's build directory) or BUILD_DIR" >&2; exit 2; }
OUT="$BUILD_DIR/out"
[ -f "$OUT/vmlinux.pvh" ] || { echo "run ./build.sh prod first" >&2; exit 1; }
KVER="$(grep -a -o -m1 'Linux version [0-9][^ ]*' "$OUT/vmlinux.pvh" | head -n1 | cut -d' ' -f3)"
[ -n "$KVER" ] || { echo "no version string in $OUT/vmlinux.pvh" >&2; exit 1; }

# put SRC DEST: by rename, so that a reader (dom0/mkdist.sh) never sees a
# partial file.
put() {
    cp -f "$1" "$2.tmp.$$"
    mv -f "$2.tmp.$$" "$2"
}

write_dir() {
    local dest="$1" other
    mkdir -p "$dest"
    put "$OUT/vmlinux.pvh" "$dest/vmlinuz"
    # default-kernelopts-common.txt MUST end in a space (before the newline):
    # qubesd strips only "\n\r" from it and the libvirt template then appends the
    # qube's kernelopts with no separator ("{{ vm.kernelopts_common }}{{ vm.kernelopts }}").
    # Without the space the last common option and the first kernelopts option are
    # glued together ("page_alloc.shuffle=1clocksource=tsc") and the second one is
    # silently lost. Stock Qubes writes the file with: echo "$def_kernelopts " > ...
    # The source file is kept free of trailing whitespace; the space is added here.
    printf '%s \n' "$(tr -d '\r\n' < "$HERE/qubes-kernel-dir/default-kernelopts-common.txt" | sed 's/ *$//')" \
        > "$dest/default-kernelopts-common.txt.tmp.$$"
    mv -f "$dest/default-kernelopts-common.txt.tmp.$$" "$dest/default-kernelopts-common.txt"
    put "$HERE/qubes-kernel-dir/default-kernelopts-nopci.txt" "$dest/default-kernelopts-nopci.txt"
    ls -l "$dest"
    # dom0/mkdist.sh takes "the only qtb-*" directory next to this one.
    for other in "$(dirname "$dest")"/qtb-*/; do
        [ "${other%/}" = "$dest" ] || echo "note: another kernel directory lies next to it: ${other%/}" >&2
    done
}

if [ $# -ge 1 ]; then
    write_dir "$1"
else
    write_dir "$OUT/qubes-vm-kernel/qtb-$KVER"
    if [ -n "${QTB_BUILD:-}" ]; then
        write_dir "$QTB_BUILD/out/qubes-vm-kernel/qtb-$KVER"
    fi
fi
