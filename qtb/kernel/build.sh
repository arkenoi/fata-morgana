#!/bin/bash
# build.sh -- build the minimal Qubes-PVH "Tor Browser launcher" kernel.
#
# Fetch-less: takes an already downloaded kernel tarball, checks it (pinned
# SHA-256, then kernel.org's signature against the key in keys/), applies the
# config fragments in this directory on top of "allnoconfig", builds bzImage
# and vmlinux out-of-tree, verifies that every requested option really made it
# into the final .config, and prints sizes.
#
# Usage:
#   ./build.sh [prod|qemu] [TARBALL]
#
#   prod  (default)  production fragments only            -> $BUILD_DIR/out/
#   qemu             production + qemu-test.config (UART, RAM disk)
#                                                         -> $BUILD_DIR/out-qemu/
#
# Environment (QTB_BUILD or BUILD_DIR is required, the rest is optional):
#   QTB_BUILD     the project's build directory (DESIGN.md section 11). Gives
#                 the default of BUILD_DIR and, for a "prod" build into the
#                 default output directory, the second place the Qubes kernel
#                 directory is written to:
#                 $QTB_BUILD/out/qubes-vm-kernel/qtb-<kver>/, where
#                 dom0/mkdist.sh looks for it (see mk-qubes-kernel-dir.sh)
#   QTB_DL        the project's verified downloads
#   KSRC_TARBALL  kernel tarball            [$QTB_DL/linux-6.18.71.tar.xz; without
#                                            QTB_DL: dl/ next to BUILD_DIR]
#   KSRC_SHA256   SHA-256 the tarball must have before it is unpacked
#                 [that of linux-6.18.71.tar.xz]; set it when building from
#                 another tarball
#   KSRC_SIGN     kernel.org's detached signature of the uncompressed tarball
#                 [the tarball's name with .sign in place of .xz]
#   BUILD_DIR     build root                [$(dirname $QTB_BUILD)/kernel]
#   JOBS          make -j                   [3]      (shared 4-core box)
#   NICE          niceness                  [5]
#   KCOMPRESS     bzImage payload: lz4|zstd|gzip|xz   [lz4]
#   EXTRA_FRAGMENTS  space-separated extra fragment paths, merged last
#   OVERRIDE_FRAGMENTS  like EXTRA_FRAGMENTS but allowed to contradict the
#                 regular fragments (cost experiments, e.g. experiments/*.config)
#   NO_PATCHES    if set, do not apply patches/*.patch
#   VARIANT_NAME  override the object/output dir suffix (for experiments)
#   OUT_DIR       collect the results here instead of $BUILD_DIR/out<suffix>:
#                 a new build can then be tested before it replaces the one
#                 that other components boot
#   CONFIG_ONLY   if set, stop after generating+verifying the .config (it is
#                 left in the object directory and copied to <out>/config.new)
#
# Other components read <out>/ while this script runs (their test runners boot
# <out>/vmlinux.pvh and out-qemu/vmlinux). Nothing is written there before the
# build has succeeded, and every file is then renamed into place, so a reader
# gets the previous file or the new one, never a partial one.
#
# Re-running is incremental (kbuild decides what to rebuild). Delete
# $BUILD_DIR/obj-<variant> for a from-scratch build.
#
# The same sources, configuration and compiler give the same bytes, wherever
# and whenever they are built (section 4 below; repro-check.sh proves it with
# two clean builds).

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

VARIANT="${1:-prod}"
# The kernel is built next to the project's build directory; that is where
# the other components look for it.
BUILD_DIR="${BUILD_DIR:-${QTB_BUILD:+$(dirname "$QTB_BUILD")/kernel}}"
[ -n "$BUILD_DIR" ] || { echo "$0: set QTB_BUILD (the project's build directory) or BUILD_DIR" >&2; exit 2; }
KSRC_TARBALL="${2:-${KSRC_TARBALL:-${QTB_DL:-$(dirname "$BUILD_DIR")/dl}/linux-6.18.71.tar.xz}}"
KSRC_SIGN="${KSRC_SIGN:-${KSRC_TARBALL%.xz}.sign}"
# linux-6.18.71.tar.xz as listed in kernel.org's sha256sums.asc.
KSRC_SHA256="${KSRC_SHA256:-d11c81147c62c5e79497a5b21c53e157cc76ffca768b677f52d8433664896536}"
# The key that signs stable releases; keys/ has it and says where it is from.
KSRC_KEY="$HERE/keys/kernel-stable-release.asc"
KSRC_KEY_FPR=647F28654894E3BD457199BE38DBBDC86092693E
JOBS="${JOBS:-3}"
NICE="${NICE:-5}"
KCOMPRESS="${KCOMPRESS:-lz4}"
EXTRA_FRAGMENTS="${EXTRA_FRAGMENTS:-}"

# Order matters only for readability; no symbol is set twice.
PROD_FRAGMENTS="00-base.config xen-pvh.config storage-fs.config tty-input.config
                net.config firefox-sandbox.config hardening.config debug-off.config"

case "$VARIANT" in
    prod) FRAGMENTS="$PROD_FRAGMENTS";                  SUFFIX="" ;;
    qemu) FRAGMENTS="$PROD_FRAGMENTS qemu-test.config"; SUFFIX="-qemu" ;;
    *) echo "usage: $0 [prod|qemu] [TARBALL]" >&2; exit 2 ;;
esac
[ -n "${VARIANT_NAME:-}" ] && SUFFIX="-$VARIANT_NAME"

case "$KCOMPRESS" in
    lz4)  KC_SYM=KERNEL_LZ4 ;;
    zstd) KC_SYM=KERNEL_ZSTD ;;
    gzip) KC_SYM=KERNEL_GZIP ;;
    xz)   KC_SYM=KERNEL_XZ ;;
    *) echo "KCOMPRESS must be lz4|zstd|gzip|xz" >&2; exit 2 ;;
esac

SRC="$BUILD_DIR/linux"
OBJ="$BUILD_DIR/obj${SUFFIX:--prod}"
DEFAULT_OUT="$BUILD_DIR/out$SUFFIX"
OUT="${OUT_DIR:-$DEFAULT_OUT}"
LOGS="$BUILD_DIR/logs"
mkdir -p "$BUILD_DIR" "$OBJ" "$OUT" "$LOGS"

# --- 1. source tree ---------------------------------------------------------------
# verify_signature: is the tarball signed by the kernel's stable release key?
# kernel.org signs the uncompressed tar file. gpgv accepts signatures by any
# key of the key ring it is given; this one holds a single key, and the
# fingerprint is compared as well, so that a changed key file is noticed.
verify_signature() {
    local tmp status=""
    [ -r "$KSRC_SIGN" ] || { echo "signature of the kernel tarball not found: $KSRC_SIGN" >&2; return 1; }
    tmp="$(mktemp -d "$BUILD_DIR/.verify.XXXXXX")"
    if GNUPGHOME="$tmp" gpg --batch --quiet --dearmor < "$KSRC_KEY" > "$tmp/key.gpg"; then
        status="$(xz -dc "$KSRC_TARBALL" |
            GNUPGHOME="$tmp" gpgv --keyring "$tmp/key.gpg" --status-fd 1 "$KSRC_SIGN" - 2>"$tmp/gpgv.log")" || status=""
    fi
    # The last field of VALIDSIG is the fingerprint of the primary key.
    if printf '%s\n' "$status" | grep -q '^\[GNUPG:\] GOODSIG ' &&
       printf '%s\n' "$status" | grep -q "^\[GNUPG:\] VALIDSIG .* $KSRC_KEY_FPR\$"; then
        rm -rf "$tmp"
        return 0
    fi
    [ ! -e "$tmp/gpgv.log" ] || cat "$tmp/gpgv.log" >&2
    rm -rf "$tmp"
    echo "kernel tarball $KSRC_TARBALL has no good signature by $KSRC_KEY_FPR in $KSRC_SIGN: not unpacked" >&2
    return 1
}

if [ ! -f "$SRC/Makefile" ]; then
    [ -r "$KSRC_TARBALL" ] || { echo "kernel tarball not found: $KSRC_TARBALL" >&2; exit 1; }
    got="$(sha256sum "$KSRC_TARBALL" | cut -d' ' -f1)"
    [ "$got" = "$KSRC_SHA256" ] || {
        echo "kernel tarball $KSRC_TARBALL has sha256 $got, expected $KSRC_SHA256: not unpacked" >&2; exit 1; }
    verify_signature || exit 1
    echo "== $(basename "$KSRC_TARBALL"): SHA-256 as pinned, signature by $KSRC_KEY_FPR"
    echo "== extracting $KSRC_TARBALL -> $SRC"
    mkdir -p "$SRC"
    tar -xf "$KSRC_TARBALL" -C "$SRC" --strip-components=1
fi
# Local patches (patches/*.patch, see the header of each): applied once, in
# name order; a patch that is already in the tree is skipped. NO_PATCHES=1
# builds whatever is in the tree without touching it.
if [ -z "${NO_PATCHES:-}" ]; then
    for p in "$HERE"/patches/*.patch; do
        [ -e "$p" ] || continue
        if patch -d "$SRC" -p1 -R -s -f --dry-run < "$p" > /dev/null 2>&1; then
            echo "== patch already applied: $(basename "$p")"
        else
            echo "== applying $(basename "$p")"
            patch -d "$SRC" -p1 -s -f < "$p"
        fi
    done
fi
KVER="$(make -s -C "$SRC" kernelversion)"
echo "== linux $KVER, variant=$VARIANT, compression=$KCOMPRESS, obj=$OBJ"

# --- 2. merge fragments onto allnoconfig -------------------------------------------
# merge_config.sh greps for symbol names in the merged file, so the prose
# comments in the fragments (which mention CONFIG_ names) are stripped first:
# only "CONFIG_X=..." and "# CONFIG_X is not set" lines survive.
FRAGDIR="$OBJ/.fragments"
rm -rf "$FRAGDIR"; mkdir -p "$FRAGDIR"
CLEAN_LIST=()
for f in $FRAGMENTS $EXTRA_FRAGMENTS; do
    case "$f" in /*) src="$f" ;; *) src="$HERE/$f" ;; esac
    [ -r "$src" ] || { echo "missing fragment: $src" >&2; exit 1; }
    dst="$FRAGDIR/$(basename "$src")"
    grep -E '^(CONFIG_[A-Za-z0-9_]+=|# CONFIG_[A-Za-z0-9_]+ is not set$)' "$src" > "$dst" || true
    CLEAN_LIST+=("$dst")
done
# bzImage payload compression is a build parameter, not a fragment.
echo "CONFIG_${KC_SYM}=y" > "$FRAGDIR/zz-compress.config"
CLEAN_LIST+=("$FRAGDIR/zz-compress.config")

# merge_config.sh -m: merge only (it also reports/fails on fragments that
# disagree about a symbol, -s). The merged list is then used as the forced
# part of an allnoconfig run: everything not named in a fragment is OFF.
# ARCH=x86_64 makes 64BIT non-optional (plain ARCH=x86 allnoconfig is 32-bit).
# OVERRIDE_FRAGMENTS (experiments only) are merged last and without -s, so
# they may flip values set by the regular fragments.
STRICT=-s
if [ -n "${OVERRIDE_FRAGMENTS:-}" ]; then
    STRICT=
    for f in $OVERRIDE_FRAGMENTS; do
        # Relative paths are relative to this directory, like EXTRA_FRAGMENTS
        # (before: relative to the caller's cwd, so the documented
        # "OVERRIDE_FRAGMENTS=experiments/no-vt.config" only worked from here).
        case "$f" in /*) ;; *) f="$HERE/$f" ;; esac
        [ -r "$f" ] || { echo "missing override fragment: $f" >&2; exit 1; }
        grep -E '^(CONFIG_[A-Za-z0-9_]+=|# CONFIG_[A-Za-z0-9_]+ is not set)' "$f" > "$FRAGDIR/zzz-$(basename "$f")"
        CLEAN_LIST+=("$FRAGDIR/zzz-$(basename "$f")")
    done
fi
( cd "$OBJ" && KCONFIG_CONFIG="$OBJ/.merged-fragments" \
      "$SRC/scripts/kconfig/merge_config.sh" -m $STRICT /dev/null "${CLEAN_LIST[@]}" \
      > "$LOGS/merge$SUFFIX.log" 2>&1 ) || { tail -30 "$LOGS/merge$SUFFIX.log"; exit 1; }
# Kconfig also looks for tools that this kernel is not built with, and writes
# what it finds into the configuration: the version of a Rust compiler on the
# PATH, the symbols that follow from it, the version of pahole. The kernel
# carries its configuration (/proc/config.gz), so the image would depend on
# what else is installed on the build machine. These names lead nowhere.
UNUSED_TOOLS=(RUSTC=qtb-unused BINDGEN=qtb-unused PAHOLE=qtb-unused)
make -s -C "$SRC" O="$OBJ" ARCH=x86_64 "${UNUSED_TOOLS[@]}" KCONFIG_ALLCONFIG="$OBJ/.merged-fragments" allnoconfig \
    >> "$LOGS/merge$SUFFIX.log" 2>&1 || { tail -30 "$LOGS/merge$SUFFIX.log"; exit 1; }

# --- 3. verify: every requested value must be in the final .config -----------------
fail=0
while IFS= read -r line; do
    case "$line" in
        CONFIG_*=*)
            grep -qxF -- "$line" "$OBJ/.config" || {
                sym="${line%%=*}"
                echo "!! requested $line   but final has: $(grep -E "^(# )?${sym}[= ]" "$OBJ/.config" || echo '<absent>')"
                fail=1; } ;;
        "# CONFIG_"*" is not set")
            sym="${line#\# }"; sym="${sym%% *}"
            if grep -qE "^$sym=" "$OBJ/.config"; then
                echo "!! requested OFF $sym   but final has: $(grep -E "^$sym=" "$OBJ/.config")"
                fail=1
            fi ;;
    esac
done < "$OBJ/.merged-fragments"
if [ "$fail" != 0 ]; then
    echo "== config verification FAILED (see above); refusing to build" >&2
    exit 1
fi
echo "== config verified: $(grep -c '^CONFIG_' "$OBJ/.config") symbols set," \
     "$(grep -c '=m$' "$OBJ/.config" || true) modules"

# install_out SRC NAME: put SRC into $OUT as NAME by rename (see the header).
install_out() {
    cp -f "$1" "$OUT/.$2.tmp.$$"
    mv -f "$OUT/.$2.tmp.$$" "$OUT/$2"
}
if [ -n "${CONFIG_ONLY:-}" ]; then
    # Not as "config": that name describes the images lying next to it.
    install_out "$OBJ/.config" config.new
    echo "== CONFIG_ONLY set, stopping before the build ($OUT/config.new)"
    exit 0
fi

# --- 4. build ------------------------------------------------------------------------
# What kbuild would otherwise take from the clock, the machine and a counter
# in the object directory. It ends up in the version string ("Linux version
# ... (user@host) ... #N ... <date>"), in the time stamps of the built-in
# initramfs and, through both, in the build ID.
#   The date is that of the kernel release: "git archive" gives every file of
#   the tarball the time of the release's commit, and tar restores it. The
#   top-level Makefile stands for all of them, no patch here touches it.
#   (check-out.sh compares the result with the tarball.)
#   The values are fixed on purpose, not defaults: a variable left over in the
#   caller's environment must not change the image.
# Paths need nothing here: the kernel's Makefile maps the source directory
# away in __FILE__ (-fmacro-prefix-map), and there is no debug information.
KBUILD_BUILD_TIMESTAMP="$(LC_ALL=C TZ=UTC0 date -d "@$(stat -c %Y "$SRC/Makefile")")"
KBUILD_BUILD_VERSION=1
KBUILD_BUILD_USER=qtb
KBUILD_BUILD_HOST=qtb
export KBUILD_BUILD_TIMESTAMP KBUILD_BUILD_VERSION KBUILD_BUILD_USER KBUILD_BUILD_HOST

t0=$(date +%s)
nice -n "$NICE" make -C "$SRC" O="$OBJ" ARCH=x86_64 "${UNUSED_TOOLS[@]}" -j"$JOBS" bzImage vmlinux \
    > "$LOGS/build$SUFFIX.log" 2>&1 || { tail -40 "$LOGS/build$SUFFIX.log"; exit 1; }
t1=$(date +%s)
echo "== build took $((t1 - t0)) s (nice $NICE, -j$JOBS), stamped $KBUILD_BUILD_TIMESTAMP"

# --- 5. collect ----------------------------------------------------------------------
# The image to hand to a PVH domain builder when no decompression is wanted:
# same ELF with .symtab/.strtab/.comment/relocation sections removed. PT_LOAD
# and PT_NOTE (which carries XEN_ELFNOTE_PHYS32_ENTRY) are kept. The PVH entry
# note (type 0x12) must survive strip; checked before anything is installed.
PVH_TMP="$OUT/.vmlinux.pvh.tmp.$$"
strip --strip-all -o "$PVH_TMP" "$OBJ/vmlinux"
if ! readelf -n "$PVH_TMP" 2>/dev/null | grep -q '0x00000012'; then
    rm -f "$PVH_TMP"
    echo "!! vmlinux.pvh: XEN_ELFNOTE_PHYS32_ENTRY note NOT found; $OUT left unchanged" >&2
    exit 1
fi
mv -f "$PVH_TMP" "$OUT/vmlinux.pvh"
install_out "$OBJ/arch/x86/boot/bzImage" bzImage
install_out "$OBJ/vmlinux"               vmlinux        # ELF with symtab (for nm/addr2line)
install_out "$OBJ/System.map"            System.map
install_out "$OBJ/.config"               config

echo "== sizes ($OUT)"
for f in bzImage vmlinux vmlinux.pvh; do
    sz=$(stat -c %s "$OUT/$f")
    printf '   %-12s %10d bytes  %6.2f MiB\n' "$f" "$sz" "$(echo "scale=4; $sz/1048576" | bc)"
done
size "$OBJ/vmlinux" | awk 'NR==2{printf "   vmlinux sections: text=%d data=%d bss=%d\n", $1,$2,$3}'
echo "   vmlinux.pvh: XEN_ELFNOTE_PHYS32_ENTRY present"
( cd "$OUT" && sha256sum vmlinux.pvh bzImage vmlinux | sed 's/^/   sha256 /' )
echo "== done: $OUT/{bzImage,vmlinux,vmlinux.pvh,System.map,config}"

# --- 6. Qubes kernel directory -------------------------------------------------------
# Only for the production kernel in its regular place: an experiment or a
# build that is still to be tested (OUT_DIR) must not replace what the dist
# bundle ships.
if [ "$VARIANT" = prod ] && [ -z "${VARIANT_NAME:-}" ] && [ "$OUT" = "$DEFAULT_OUT" ]; then
    BUILD_DIR="$BUILD_DIR" "$HERE/mk-qubes-kernel-dir.sh"
fi
