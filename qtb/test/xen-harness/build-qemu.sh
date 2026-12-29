#!/bin/bash
# OPTIONAL: build a QEMU for the bench that has two faults of the emulated SVM
# mended.  The bench uses the host's QEMU unless QEMU_BIN names this one.
#
# 1. For every mode: QEMU 8.2.2 and 9.2.4 can deliver an interrupt injected by
# Xen twice, which kills the guest's kernel now and then (README, "Guest kernel
# panics").  patches/qemu-svm-injected-intr-once.patch, local, see its header.
#
# 2. For the experimental "run.sh ... --paging hap", in which Xen uses HAP
# (nested paging) for the PVH guest instead of shadow paging (README, "HAP vs
# shadow").  Why: QEMU 8.2.2 (Ubuntu 24.04) emulates SVM nested paging (NPT) under TCG,
# but ignores the nested page tables while the L2 guest has CR0.PG=0.  A PVH
# guest starts exactly like that (32-bit protected mode, paging off), so with
# "-cpu ...,+npt" the guest executes from the wrong physical memory and never
# prints a byte.  Upstream fixed this in commit b56617bbcb47
# "target/i386: Walk NPT in guest real mode" (Fixes: fe441054bb3f), first
# released in QEMU 9.2.  Without this build the bench falls back to shadow
# paging (-cpu qemu64,+svm), which works but is slower and distorts timings
# of everything that touches page tables.
#
# QEMU 9.2 fixes that but has a second bug on the same path (every "mov
# %crN, reg" is checked against the CR0-read intercept), which makes a Linux
# guest under Xen HAP die on its first page fault.  That one is fixed here by
# patches/qemu-svm-cr-read-intercept.patch (local, see its header).
#
# Output: $QEMU_PREFIX/bin/qemu-system-x86_64 (TCG only, x86_64 only, no
# network/graphics/audio), used by "run.sh --paging hap", and by the other mode
# with QEMU_BIN set to it.
#
#   QEMU_VERSION   default 9.2.4
#   QEMU_PREFIX    default $HARNESS/qemu
set -euo pipefail
. "$(dirname "$0")/env.sh"

: "${QEMU_VERSION:=9.2.4}"
: "${QEMU_PREFIX:=$HARNESS/qemu}"
QDL="$HARNESS/qemu-dl"
QSRC="$HARNESS/qemu-src/qemu-$QEMU_VERSION"
QBLD="$HARNESS/qemu-build"
LOGF="$HARNESS/logs/qemu-build.log"
# QEMU release signing key (Michael Roth <flukshun@gmail.com>), as published
# on https://www.qemu.org/download/
QEMU_KEY_FPR="CEACC9E15534EBABB82D3FA03353C9CEF108B584"

# Rebuild when the version or the local patches change.
STAMP="$QEMU_PREFIX/.harness-stamp"
want="$QEMU_VERSION $(cat "$HERE_XH"/patches/qemu-*.patch 2>/dev/null | sha256sum | cut -d' ' -f1)"
if [ -x "$QEMU_PREFIX/bin/qemu-system-x86_64" ] && [ "$(cat "$STAMP" 2>/dev/null)" = "$want" ] && [ -z "${FORCE:-}" ]; then
    log "QEMU up to date: $("$QEMU_PREFIX/bin/qemu-system-x86_64" --version | head -1)"
    exit 0
fi

mkdir -p "$QDL" "$HARNESS/logs" "$(dirname "$QSRC")"
tb="qemu-$QEMU_VERSION.tar.xz"
if [ ! -f "$QDL/$tb" ]; then
    log "downloading $tb"
    curl -fsSL --retry 3 -o "$QDL/$tb.part" "https://download.qemu.org/$tb"
    mv "$QDL/$tb.part" "$QDL/$tb"
fi
[ -f "$QDL/$tb.sig" ] || curl -fsSL --retry 3 -o "$QDL/$tb.sig" "https://download.qemu.org/$tb.sig"

# Signature check.  The key is fetched from a keyserver by full fingerprint;
# if that is not possible the build stops unless ALLOW_UNVERIFIED=1.
export GNUPGHOME="$QDL/gnupg"
mkdir -p "$GNUPGHOME"; chmod 700 "$GNUPGHOME"
if ! gpg --batch --list-keys "$QEMU_KEY_FPR" >/dev/null 2>&1; then
    curl -fsSL --retry 3 -o "$QDL/qemu-key.asc" \
        "https://keys.openpgp.org/vks/v1/by-fingerprint/$QEMU_KEY_FPR" ||
    curl -fsSL --retry 3 -o "$QDL/qemu-key.asc" \
        "https://keyserver.ubuntu.com/pks/lookup?op=get&options=mr&search=0x$QEMU_KEY_FPR" || true
    [ -s "$QDL/qemu-key.asc" ] && gpg --batch --import "$QDL/qemu-key.asc" >/dev/null 2>&1 || true
fi
if gpg --batch --status-fd 1 --verify "$QDL/$tb.sig" "$QDL/$tb" 2>/dev/null | tee "$QDL/verify.status" |
        grep -q "^\[GNUPG:\] VALIDSIG $QEMU_KEY_FPR"; then
    log "signature OK (key $QEMU_KEY_FPR)"
    echo "verified" > "$QDL/$tb.verified"
elif [ "${ALLOW_UNVERIFIED:-0}" = 1 ]; then
    log "WARNING: could not verify the signature of $tb; continuing because ALLOW_UNVERIFIED=1"
    echo "UNVERIFIED sha256=$(sha256sum "$QDL/$tb" | cut -d' ' -f1)" > "$QDL/$tb.verified"
else
    die "could not verify the GPG signature of $tb (set ALLOW_UNVERIFIED=1 to build anyway)"
fi

if [ ! -f "$QSRC/configure" ]; then
    log "extracting"
    $NICE tar -xJf "$QDL/$tb" -C "$(dirname "$QSRC")"
fi
grep -q 'CR0_PG_MASK || use_stage2' "$QSRC/target/i386/tcg/sysemu/excp_helper.c" ||
    die "this QEMU version lacks the 'Walk NPT in guest real mode' fix; use >= 9.2"

# Local patches (idempotent: skipped when already applied).
for p in "$HERE_XH"/patches/qemu-*.patch; do
    [ -f "$p" ] || continue
    if patch -d "$QSRC" -p1 -R --dry-run -s -f < "$p" >/dev/null 2>&1; then
        log "already applied: $(basename "$p")"
    else
        log "applying $(basename "$p")"
        patch -d "$QSRC" -p1 -s < "$p" || die "patch failed: $p"
    fi
done

mkdir -p "$QBLD"; cd "$QBLD"
if [ ! -f build.ninja ]; then
    log "configuring (minimal x86_64 TCG system emulator)"
    "$QSRC/configure" --prefix="$QEMU_PREFIX" --target-list=x86_64-softmmu \
        --without-default-features --enable-tcg --enable-system --enable-install-blobs \
        --disable-docs --disable-werror >"$LOGF" 2>&1 || { tail -30 "$LOGF" >&2; die "configure failed"; }
fi
log "building (make -j$JOBS); log: $LOGF"
start=$(date +%s)
$NICE make -j"$JOBS" >>"$LOGF" 2>&1 || { tail -30 "$LOGF" >&2; die "QEMU build failed"; }
make install >>"$LOGF" 2>&1 || die "install failed"
echo "$want" > "$STAMP"
log "QEMU built in $(( $(date +%s) - start )) s: $("$QEMU_PREFIX/bin/qemu-system-x86_64" --version | head -1)"
