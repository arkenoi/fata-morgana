#!/bin/bash
# check-out.sh -- is what the kernel build hands to the other components
# complete and consistent? Looks at files only (no boot), a few seconds.
#
#   ./check-out.sh            the configurations, the images and the Qubes
#                             kernel directories as they lie in the build
#                             directory
#   ./check-out.sh --build    in addition run build.sh twice into scratch
#                             directories (OUT_DIR, CONFIG_ONLY) and check
#                             that the installed files are not touched by it.
#                             Needs the object directory of an earlier
#                             "build.sh prod" (then about half a minute);
#                             refuses to start a from-scratch build.
#
# Environment: QTB_BUILD or BUILD_DIR, as build.sh. With QTB_BUILD the kernel
# directory below $QTB_BUILD/out/qubes-vm-kernel/ is checked too: that is the
# one dom0/mkdist.sh packs.
#
# Prints one "ok"/"FAIL" line per check and "SUMMARY passed=N failed=M";
# exit status 1 if anything failed.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# The kernel is built next to the project's build directory; that is where
# the other components look for it.
: "${BUILD_DIR:=${QTB_BUILD:+$(dirname "$QTB_BUILD")/kernel}}"
[ -n "$BUILD_DIR" ] || { echo "$0: set QTB_BUILD (the project's build directory) or BUILD_DIR" >&2; exit 2; }
OUT="$BUILD_DIR/out"; OUTQ="$BUILD_DIR/out-qemu"
pass=0; fail=0
ok()   { pass=$((pass + 1)); echo "ok   $1"; }
bad()  { fail=$((fail + 1)); echo "FAIL $1${2:+ -- $2}"; }
# is DESCRIPTION COMMAND...: the check passes when the command succeeds
is()   { local what="$1"; shift; if "$@" > /dev/null 2>&1; then ok "$what"; else bad "$what"; fi; }
on()   { grep -qx "CONFIG_$2=y" "$1"; }
off()  { ! grep -q "^CONFIG_$2=" "$1"; }

# --- configurations -----------------------------------------------------------------
for f in "$OUT/config" "$OUTQ/config"; do
    is "$f exists" test -s "$f"
done
is "production: tmpfs extended attributes on (overlay upper layers)" on "$OUT/config" TMPFS_XATTR
is "production: overlayfs, erofs, tmpfs built in" sh -c \
    "grep -qx CONFIG_OVERLAY_FS=y '$OUT/config' && grep -qx CONFIG_EROFS_FS=y '$OUT/config' && grep -qx CONFIG_TMPFS=y '$OUT/config'"
# The two mount options are requested per mount; the Kconfig symbols would only
# change the default of every other overlay mount.
is "production: overlay redirect_dir/metacopy are not made the default" sh -c \
    "! grep -qE '^CONFIG_OVERLAY_FS_(REDIRECT_DIR|METACOPY)=' '$OUT/config'"
is "production: no modules" sh -c "! grep -q '=m\$' '$OUT/config'"
# The configuration is in the image (/proc/config.gz), so it may not say what
# else was installed where the kernel was built (build.sh, UNUSED_TOOLS).
is "production: configured without a look at the machine's Rust compiler and pahole" sh -c \
    "grep -qx CONFIG_RUSTC_VERSION=0 '$OUT/config' && grep -qx CONFIG_PAHOLE_VERSION=0 '$OUT/config' && ! grep -q '^CONFIG_RUSTC_HAS_' '$OUT/config'"
is "production: no RAM disk, no UART (test-only options stay out)" sh -c \
    "! grep -qE '^CONFIG_(BLK_DEV_RAM|SERIAL_8250)=' '$OUT/config'"
is "production: no memory hotplug (see the marker check below)" off "$OUT/config" XEN_BALLOON_MEMORY_HOTPLUG
is "qemu variant: tmpfs extended attributes on" on "$OUTQ/config" TMPFS_XATTR
is "qemu variant: RAM disk for the overlay probe, UART console" sh -c \
    "grep -qx CONFIG_BLK_DEV_RAM=y '$OUTQ/config' && grep -qx CONFIG_SERIAL_8250_CONSOLE=y '$OUTQ/config'"
# Everything the production kernel has, the test variant has with the same value.
missing="$(grep '^CONFIG_' "$OUT/config" | grep -vxF -f <(grep '^CONFIG_' "$OUTQ/config") | tr '\n' ' ')"
if [ -z "$missing" ]; then ok "qemu variant: every production symbol is set identically"
else bad "qemu variant: every production symbol is set identically" "differs: $missing"; fi
echo "info qemu variant only: $(grep '^CONFIG_' "$OUTQ/config" | grep -vxF -f <(grep '^CONFIG_' "$OUT/config") | tr '\n' ' ')"

# --- images -------------------------------------------------------------------------
for f in "$OUT/vmlinux.pvh" "$OUT/bzImage" "$OUT/vmlinux" "$OUT/System.map" "$OUTQ/vmlinux"; do
    is "$f exists" test -s "$f"
done
is "vmlinux.pvh carries the PVH entry note (XEN_ELFNOTE_PHYS32_ENTRY)" sh -c \
    "readelf -n '$OUT/vmlinux.pvh' 2>/dev/null | grep -q 0x00000012"
is "vmlinux.pvh is stripped" sh -c "! readelf -S '$OUT/vmlinux.pvh' 2>/dev/null | grep -q '\.symtab'"
# With UBSAN_TRAP a failed check is a bare "ud2" instruction, and the functions
# that would report it and return are not in the image (hardening.config).
is "production and qemu variant: array index checks that trap (UBSAN_BOUNDS, UBSAN_TRAP)" sh -c \
    "grep -qx CONFIG_UBSAN_BOUNDS=y '$OUT/config' && grep -qx CONFIG_UBSAN_TRAP=y '$OUT/config' && grep -qx CONFIG_UBSAN_BOUNDS=y '$OUTQ/config'"
is "... and nothing that would only log a violation is in the image" sh -c "! grep -q ' __ubsan_handle_' '$OUT/System.map'"
# shmem's xattr code is compiled only with the option: the image must agree with the config next to it.
is "System.map of the production image has tmpfs' xattr handlers" grep -q ' shmem_xattr_handler_get$' "$OUT/System.map"
is "System.map of the qemu variant has them too" grep -q ' shmem_xattr_handler_get$' "$OUTQ/System.map"
is "no partial files left in the output directories" sh -c \
    "! ls -A '$OUT' '$OUTQ' | grep -q '\.tmp\.'"
KVER="$(grep -a -o -m1 'Linux version [0-9][^ ]*' "$OUT/vmlinux.pvh" 2>/dev/null | head -n1 | cut -d' ' -f3)"
if [ -n "$KVER" ]; then ok "kernel version $KVER"; else bad "kernel version string in vmlinux.pvh"; fi

# --- Qubes kernel directories -------------------------------------------------------
# What qubesd makes of the directory, for no-default-kernelopts qubes: the two
# files, joined (DESIGN.md sections 2 and 3).
want_cmdline="$(tr -d '\r\n' < "$HERE/qubes-kernel-dir/default-kernelopts-common.txt" | sed 's/ *$//') $(tr -d '\r\n' < "$HERE/qubes-kernel-dir/default-kernelopts-nopci.txt")"
check_kdir() {
    local d="$1" n
    is "$d exists" test -d "$d"
    is "... vmlinuz is the production vmlinux.pvh" cmp -s "$d/vmlinuz" "$OUT/vmlinux.pvh"
    # qubesd strips the newline only, and the libvirt template appends the
    # qube's kernelopts without a separator.
    is "... default-kernelopts-common.txt is one line ending in a space" sh -c \
        "[ \"\$(wc -l < '$d/default-kernelopts-common.txt')\" = 1 ] && tail -c 2 '$d/default-kernelopts-common.txt' | od -An -c | grep -q '^ *\\\\n\$' && grep -q ' \$' '$d/default-kernelopts-common.txt'"
    is "... default-kernelopts-nopci.txt is one line of at most 512 characters" sh -c \
        "[ \"\$(wc -l < '$d/default-kernelopts-nopci.txt')\" = 1 ] && [ \"\$(wc -c < '$d/default-kernelopts-nopci.txt')\" -le 513 ]"
    if [ "$(cat "$d/default-kernelopts-common.txt" "$d/default-kernelopts-nopci.txt" 2>/dev/null | tr -d '\r\n')" = "$want_cmdline" ]; then
        ok "... the two files concatenated give the command line of qubes-kernel-dir/"
    else
        bad "... the two files concatenated give the command line of qubes-kernel-dir/" "want: $want_cmdline"
    fi
    # Any other file changes what dom0 does: "initramfs" and "modules.img" are
    # attached to the qube, and "memory-hotplug-supported" makes qubesd start
    # a qube with maxmem > 0 for memory hotplug, which this kernel lacks.
    n="$(find "$d" -mindepth 1 ! -name vmlinuz ! -name default-kernelopts-common.txt ! -name default-kernelopts-nopci.txt 2>/dev/null | wc -l)"
    if [ "$n" = 0 ]; then ok "... nothing else in it (no initramfs, modules.img, memory-hotplug-supported)"
    else bad "... nothing else in it (no initramfs, modules.img, memory-hotplug-supported)" "$n more entries"; fi
}
if [ -n "$KVER" ]; then
    check_kdir "$OUT/qubes-vm-kernel/qtb-$KVER"
    if [ -n "${QTB_BUILD:-}" ]; then
        check_kdir "$QTB_BUILD/out/qubes-vm-kernel/qtb-$KVER"
        n="$(find "$QTB_BUILD/out/qubes-vm-kernel" -mindepth 1 -maxdepth 1 -name 'qtb-*' 2>/dev/null | wc -l)"
        if [ "$n" = 1 ]; then ok "exactly one kernel directory below \$QTB_BUILD/out/qubes-vm-kernel (dom0/mkdist.sh takes the only one)"
        else bad "exactly one kernel directory below \$QTB_BUILD/out/qubes-vm-kernel (dom0/mkdist.sh takes the only one)" "found $n"; fi
    else
        echo "info QTB_BUILD is not set: the kernel directory for dom0/mkdist.sh was not checked"
    fi
fi

# --- path defaults from QTB_BUILD ---------------------------------------------------
# The other components address the kernel as $(dirname $QTB_BUILD)/kernel. With
# only QTB_BUILD in the environment the scripts here must use that directory
# too. Tried on a throw-away tree that holds nothing but a link to the image.
if [ -s "$OUT/vmlinux.pvh" ] && [ -n "$KVER" ]; then
    P="$(mktemp -d "$BUILD_DIR/.check-paths.XXXXXX")"
    mkdir -p "$P/kernel/out" "$P/qtb"
    ln -s "$OUT/vmlinux.pvh" "$P/kernel/out/vmlinux.pvh"
    if env -u BUILD_DIR QTB_BUILD="$P/qtb" "$HERE/mk-qubes-kernel-dir.sh" > "$P/log" 2>&1 \
       && cmp -s "$P/kernel/out/qubes-vm-kernel/qtb-$KVER/vmlinuz" "$OUT/vmlinux.pvh" \
       && cmp -s "$P/qtb/out/qubes-vm-kernel/qtb-$KVER/vmlinuz" "$OUT/vmlinux.pvh"; then
        ok "with only QTB_BUILD set, the build directory is \$(dirname \$QTB_BUILD)/kernel"
    else
        bad "with only QTB_BUILD set, the build directory is \$(dirname \$QTB_BUILD)/kernel" "$(tail -n 1 "$P/log")"
    fi
    # The tarball comes from QTB_DL. With an empty one the build must stop at
    # once and name the file it wanted there.
    mkdir -p "$P/dl"
    msg="$(env -u BUILD_DIR -u KSRC_TARBALL QTB_BUILD="$P/qtb" QTB_DL="$P/dl" "$HERE/build.sh" prod 2>&1)"
    if printf '%s\n' "$msg" | grep -qF "kernel tarball not found: $P/dl/linux-"; then
        ok "with QTB_DL set, the kernel tarball is taken from there"
    else
        bad "with QTB_DL set, the kernel tarball is taken from there" "$(printf '%s\n' "$msg" | tail -n 1)"
    fi
    # The pin itself: it must be the hash of the tarball the build would use
    # (a wrong pin would only show in a from-scratch build otherwise).
    tarball="${KSRC_TARBALL:-${QTB_DL:-$(dirname "$BUILD_DIR")/dl}/linux-$KVER.tar.xz}"
    # shellcheck disable=SC2016  # the ${...} is text to find in build.sh, not to expand
    pin="$(sed -n 's/^KSRC_SHA256="\${KSRC_SHA256:-\([0-9a-f]\{64\}\)}"$/\1/p' "$HERE/build.sh")"
    if [ -r "$tarball" ]; then
        if [ -n "$pin" ] && [ "$(sha256sum "$tarball" | cut -d' ' -f1)" = "$pin" ]; then
            ok "the SHA-256 pinned in build.sh is that of $tarball"
        else
            bad "the SHA-256 pinned in build.sh is that of $tarball" "pinned: ${pin:-none}"
        fi
        # The date in the image is the release's, which every file in the
        # tarball has as its time, and not the day of the build.
        release="$(TZ=UTC0 tar -tvf "$tarball" --full-time 2>/dev/null | awk 'NR == 1 { print $4 " " $5 }')"
        release="$(date -u -d "$release UTC" +%s)"
        stamped="#1 SMP $(LC_ALL=C date -u -d "@$release")"
        for f in "$OUT/vmlinux.pvh" "$OUTQ/vmlinux"; do
            if grep -a -q "Linux version $KVER (qtb@qtb) (.*) $stamped\$" "$f"; then
                ok "$f says \"(qtb@qtb) ... $stamped\": no host name, build counter or clock in it"
            else
                bad "$f says \"(qtb@qtb) ... $stamped\": no host name, build counter or clock in it" \
                    "$(grep -a -o 'Linux version [ -~]*' "$f" | head -n 1)"
            fi
        done
        # The built-in initramfs (three entries and the trailer, which has no
        # time) is in the image as it is: "070701" and 13 fields of 8 hex
        # digits, the sixth is the time.
        times="$(grep -a -o '070701[0-9A-F]\{104\}' "$OUT/vmlinux.pvh" | cut -c47-54 | sort -u | tr '\n' ' ')"
        if [ "$times" = "00000000 $(printf '%08X' "$release") " ]; then
            ok "the built-in initramfs has the release's time stamp"
        else
            bad "the built-in initramfs has the release's time stamp" "found: $times"
        fi
    else
        echo "info no kernel tarball at $tarball: the pinned SHA-256 was not compared"
    fi
    # A tarball with another content than the pinned one is not unpacked.
    echo "not the kernel" > "$P/dl/linux-$KVER.tar.xz"
    msg="$(env -u BUILD_DIR -u KSRC_TARBALL -u KSRC_SHA256 QTB_BUILD="$P/qtb" QTB_DL="$P/dl" "$HERE/build.sh" prod 2>&1)"
    if printf '%s\n' "$msg" | grep -q 'expected [0-9a-f]\{64\}: not unpacked' && [ ! -e "$P/kernel/linux" ]; then
        ok "a kernel tarball with the wrong SHA-256 is refused before it is unpacked"
    else
        bad "a kernel tarball with the wrong SHA-256 is refused before it is unpacked" "$(printf '%s\n' "$msg" | tail -n 1)"
    fi
    # Neither is one without a signature by the stable release key: with the
    # signature missing, over other content, and by another key. The content is
    # accepted by its hash in all three cases, so it is the signature that
    # decides (the hash is given to build.sh as for a build from another
    # tarball).
    printf 'not the kernel\n' > "$P/tar"
    xz -c "$P/tar" > "$P/dl/linux-$KVER.tar.xz"
    refused() {   # refused DESCRIPTION: build.sh stops at the signature and unpacks nothing
        local msg
        msg="$(env -u BUILD_DIR -u KSRC_TARBALL -u KSRC_SIGN QTB_BUILD="$P/qtb" QTB_DL="$P/dl" \
            KSRC_SHA256="$(sha256sum "$P/dl/linux-$KVER.tar.xz" | cut -d' ' -f1)" "$HERE/build.sh" prod 2>&1)"
        if printf '%s\n' "$msg" | grep -q 'signature' && [ ! -e "$P/kernel/linux" ]; then
            ok "a kernel tarball is refused: $1"
        else
            bad "a kernel tarball is refused: $1" "$(printf '%s\n' "$msg" | tail -n 1)"
        fi
    }
    refused "signature missing"
    if [ -r "${tarball%.xz}.sign" ]; then
        cp "${tarball%.xz}.sign" "$P/dl/linux-$KVER.tar.sign"
        refused "kernel.org's signature, but of another file"
    fi
    mkdir -m 700 "$P/gpg"
    if GNUPGHOME="$P/gpg" gpg --batch --quiet --passphrase '' --quick-generate-key check-out ed25519 sign never 2> "$P/gpg.log" &&
       GNUPGHOME="$P/gpg" gpg --batch --quiet --yes --detach-sign -o "$P/dl/linux-$KVER.tar.sign" "$P/tar" 2>> "$P/gpg.log"; then
        refused "a good signature by some other key"
    else
        bad "a kernel tarball is refused: a good signature by some other key" "gpg: $(tail -n 1 "$P/gpg.log")"
    fi
    GNUPGHOME="$P/gpg" gpgconf --kill all
    rm -rf "$P"
fi

# No script has a built-in idea of where the build directory is: without
# QTB_BUILD and BUILD_DIR each one must stop before it does anything.
for script in build.sh mk-qubes-kernel-dir.sh run-qemu.sh experiments.sh xen-test/run-xen.sh xen-test/ab-boot.sh; do
    msg="$(env -u QTB_BUILD -u BUILD_DIR "$HERE/$script" 2>&1 < /dev/null)"; rc=$?
    if [ "$rc" = 2 ] && printf '%s\n' "$msg" | grep -q 'set QTB_BUILD'; then
        ok "$script refuses to run without QTB_BUILD or BUILD_DIR"
    else
        bad "$script refuses to run without QTB_BUILD or BUILD_DIR" "exit status $rc"
    fi
done

# --- build.sh must not disturb the installed files ----------------------------------
if [ "${1:-}" = --build ]; then
    if [ ! -f "$BUILD_DIR/obj-prod/vmlinux" ]; then
        bad "--build: an earlier build exists" "no $BUILD_DIR/obj-prod/vmlinux; run ./build.sh prod first"
    else
        T="$(mktemp -d "$BUILD_DIR/.check-out.XXXXXX")"
        state() { find "$OUT" "${QTB_BUILD:+$QTB_BUILD/out/qubes-vm-kernel}" -type f -printf '%p %s %T@\n' 2>/dev/null | sort; }
        before="$(state)"
        # A build into another directory: complete there, nothing changed here.
        if OUT_DIR="$T/staged" BUILD_DIR="$BUILD_DIR" "$HERE/build.sh" prod > "$T/staged.log" 2>&1; then ok "build.sh with OUT_DIR succeeds"
        else bad "build.sh with OUT_DIR succeeds" "see $T/staged.log"; fi
        is "... the results are in OUT_DIR" sh -c \
            "for f in vmlinux.pvh bzImage vmlinux System.map config; do test -s '$T/staged/'\$f || exit 1; done"
        is "... it is the image that is installed (nothing needed rebuilding)" cmp -s "$T/staged/vmlinux.pvh" "$OUT/vmlinux.pvh"
        is "... no partial files left in OUT_DIR" sh -c "! ls -A '$T/staged' | grep -q '\.tmp\.'"
        if [ "$(state)" = "$before" ]; then ok "... the installed images and kernel directories were not touched"
        else bad "... the installed images and kernel directories were not touched"; fi
        # CONFIG_ONLY must not leave a "config" that describes no image.
        if CONFIG_ONLY=1 OUT_DIR="$T/cfg" BUILD_DIR="$BUILD_DIR" "$HERE/build.sh" prod > "$T/cfg.log" 2>&1; then ok "build.sh with CONFIG_ONLY succeeds"
        else bad "build.sh with CONFIG_ONLY succeeds" "see $T/cfg.log"; fi
        is "... it writes config.new, identical to the installed config, and no config" sh -c \
            "cmp -s '$T/cfg/config.new' '$OUT/config' && [ ! -e '$T/cfg/config' ]"
        if [ "$(state)" = "$before" ]; then ok "... the installed files were not touched"
        else bad "... the installed files were not touched"; fi
        if [ "$fail" = 0 ]; then rm -rf "$T"; else echo "info kept $T"; fi
    fi
fi

echo "SUMMARY passed=$pass failed=$fail"
[ "$fail" = 0 ]
