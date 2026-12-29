#!/bin/bash
# Build the Qubes OS IPC stack (vchan, qubesdb, qrexec) from the reference
# checkouts, WITHOUT systemd and WITHOUT PAM, and stage it for dom0 and guest.
#
# This is the recipe meant to be reused for the real guest image.  It never
# writes into $REFS: sources are copied to $QBUILD first.
#
# Inputs (all overridable, see env.sh):
#   REFS    reference checkouts: qubes-core-vchan-xen, qubes-core-qubesdb,
#           qubes-core-qrexec
#   STAGE   output prefix
#   CC      compiler (default gcc)                     -> must match the libc of
#           the image the binaries will run in (here: the host's glibc 2.39)
#   LIBDIR  library dir inside the images (default /usr/lib)
#   NOPAM_SETUID=1 (default)  apply patches/qrexec-agent-nopam-setuid.patch,
#           see README "What had to be patched".  NOPAM_SETUID=0 = pristine.
#   WITH_PAM=1   build qrexec-agent against libpam instead (needs libpam0g-dev
#           and a /etc/pam.d/qrexec in the guest); default 0.
#
# Outputs:
#   $STAGE/sysroot/usr/{include,lib,lib/pkgconfig}   link-time view (headers,
#           .pc files, .so) - point PKG_CONFIG_PATH here to build further
#           Qubes components (e.g. qubes-gui-agent) against these libraries.
#   $STAGE/dom0/...    qubesdb-daemon, qubesdb-* tools, qrexec-daemon,
#                      qrexec-client, shared libs
#   $STAGE/guest/...   qubesdb-daemon, qubesdb-* tools, qrexec-agent,
#                      qrexec-client-vm, qrexec-fork-server, shared libs
#   $STAGE/MANIFEST    file list with sizes and the source commit ids
#
# Build-time dependencies: gcc, make, pkg-config, libxen-dev (libxenvchan,
# libxenctrl, libxenstore, libxengnttab, libxenevtchn).  Nothing else.
# Run-time dependencies of the staged binaries: glibc and the Xen libraries
# listed by "ldd" (libxenvchan, libxenctrl, libxenstore, libxengnttab,
# libxenevtchn, libxencall, libxenforeignmemory, libxendevicemodel,
# libxentoolcore, libxentoollog).
set -euo pipefail
. "$(dirname "$0")/env.sh"

: "${CC:=gcc}"
: "${LIBDIR:=/usr/lib}"
: "${NOPAM_SETUID:=1}"
: "${WITH_PAM:=0}"
export CC

SYSROOT="$STAGE/sysroot"
LOGF="$HARNESS/logs/build-qubes-agents.log"
mkdir -p "$HARNESS/logs"
: > "$LOGF"

run() { echo "+ $*" >>"$LOGF"; "$@" >>"$LOGF" 2>&1 || { tail -40 "$LOGF" >&2; die "command failed: $*"; }; }

for r in qubes-core-vchan-xen qubes-core-qubesdb qubes-core-qrexec; do
    [ -d "$REFS/$r" ] || die "missing reference checkout $REFS/$r"
done

log "copying sources to $QBUILD"
rm -rf "$QBUILD" "$STAGE"
mkdir -p "$QBUILD" "$SYSROOT/usr/lib/pkgconfig" "$SYSROOT/usr/include"
for r in qubes-core-vchan-xen qubes-core-qubesdb qubes-core-qrexec; do
    cp -a "$REFS/$r" "$QBUILD/$r"
done

# pkg-config must find our freshly built vchan, and nothing called "vchan"
# from the host.
export PKG_CONFIG_PATH="$SYSROOT/usr/lib/pkgconfig"

# ---------------------------------------------------------------------------
# 1. libvchan-xen  (thin wrapper around Xen's libxenvchan)
# ---------------------------------------------------------------------------
log "building libvchan-xen"
run $NICE make -C "$QBUILD/qubes-core-vchan-xen/vchan" -f Makefile.linux \
    PREFIX="$SYSROOT/usr" LIBDIR="$SYSROOT/usr/lib" INCLUDEDIR="$SYSROOT/usr/include" all
# The generated vchan-xen.pc points into $SYSROOT, which is what we want for
# linking the next components.
run make -C "$QBUILD/qubes-core-vchan-xen/vchan" -f Makefile.linux \
    PREFIX="$SYSROOT/usr" LIBDIR="$SYSROOT/usr/lib" INCLUDEDIR="$SYSROOT/usr/include" install

# ---------------------------------------------------------------------------
# 2. qubesdb  (daemon is the same binary for dom0 and guest; SYSTEMD=0 makes
#    it fork + signal readiness over a pipe instead of sd_notify)
# ---------------------------------------------------------------------------
log "building qubesdb (SYSTEMD=0)"
run $NICE make -C "$QBUILD/qubes-core-qubesdb/daemon" SYSTEMD=0
run $NICE make -C "$QBUILD/qubes-core-qubesdb/client"
install -m 0644 "$QBUILD/qubes-core-qubesdb/include/qubesdb.h" \
                "$QBUILD/qubes-core-qubesdb/include/qubesdb-client.h" "$SYSROOT/usr/include/"
install -m 0755 "$QBUILD/qubes-core-qubesdb/client/libqubesdb.so" "$SYSROOT/usr/lib/"

# ---------------------------------------------------------------------------
# 3. qrexec  (libqrexec-utils, dom0 daemon+client, guest agent+client-vm)
#    PAM is auto-detected by agent/Makefile from the presence of
#    /usr/include/security/pam_appl.h; force it off with HAVE_PAM_APPL=.
#    The "all" target of agent/ also wants pandoc for a man page, so the
#    three binaries are named explicitly.
# ---------------------------------------------------------------------------
if [ "$WITH_PAM" = 1 ]; then
    PAM_ARG=(HAVE_PAM_APPL=1)
else
    PAM_ARG=(HAVE_PAM_APPL=)
    if [ "$NOPAM_SETUID" = 1 ]; then
        log "applying qrexec-agent-nopam-setuid.patch"
        run patch -d "$QBUILD/qubes-core-qrexec" -p1 -i "$HERE_XH/patches/qrexec-agent-nopam-setuid.patch"
    fi
fi
log "building qrexec (PAM: $WITH_PAM, nopam-setuid patch: $NOPAM_SETUID)"
run $NICE make -C "$QBUILD/qubes-core-qrexec/libqrexec" all
install -m 0755 "$QBUILD/qubes-core-qrexec/libqrexec/libqrexec-utils.so.4" "$SYSROOT/usr/lib/"
ln -sf libqrexec-utils.so.4 "$SYSROOT/usr/lib/libqrexec-utils.so"
install -m 0644 "$QBUILD/qubes-core-qrexec/libqrexec/libqrexec-utils.h" \
                "$QBUILD/qubes-core-qrexec/libqrexec/qrexec.h" "$SYSROOT/usr/include/"
run $NICE make -C "$QBUILD/qubes-core-qrexec/daemon" all
run $NICE make -C "$QBUILD/qubes-core-qrexec/agent" "${PAM_ARG[@]}" \
    qrexec-agent qrexec-client-vm qrexec-fork-server

# ---------------------------------------------------------------------------
# 4. stage
# ---------------------------------------------------------------------------
log "staging into $STAGE/{dom0,guest}"
stage_common() {   # $1 = root
    local root="$1"
    install -d "$root$LIBDIR" "$root/usr/bin" "$root/usr/sbin" "$root/usr/lib/qubes" "$root/etc/qubes-rpc"
    install -m 0755 "$SYSROOT/usr/lib/libvchan-xen.so.1"      "$root$LIBDIR/"
    install -m 0755 "$SYSROOT/usr/lib/libqrexec-utils.so.4"   "$root$LIBDIR/"
    install -m 0755 "$SYSROOT/usr/lib/libqubesdb.so"          "$root$LIBDIR/"
    install -m 0755 "$QBUILD/qubes-core-qubesdb/daemon/qubesdb-daemon" "$root/usr/bin/"
    ln -sf ../bin/qubesdb-daemon "$root/usr/sbin/qubesdb-daemon"
    install -m 0755 "$QBUILD/qubes-core-qubesdb/client/qubesdb-cmd"       "$root/usr/bin/"
    install -m 0755 "$QBUILD/qubes-core-qubesdb/client/qubesdb-read-bool" "$root/usr/bin/"
    local t
    for t in read write rm multiread list watch; do ln -sf qubesdb-cmd "$root/usr/bin/qubesdb-$t"; done
}

stage_common "$STAGE/dom0"
install -m 0755 "$QBUILD/qubes-core-qrexec/daemon/qrexec-daemon" "$STAGE/dom0/usr/sbin/"
install -m 0755 "$QBUILD/qubes-core-qrexec/daemon/qrexec-client" "$STAGE/dom0/usr/bin/"
ln -sf ../../bin/qrexec-client "$STAGE/dom0/usr/lib/qubes/qrexec-client"

stage_common "$STAGE/guest"
install -m 0755 "$QBUILD/qubes-core-qrexec/agent/qrexec-agent"       "$STAGE/guest/usr/lib/qubes/"
install -m 0755 "$QBUILD/qubes-core-qrexec/agent/qrexec-client-vm"   "$STAGE/guest/usr/bin/"
install -m 0755 "$QBUILD/qubes-core-qrexec/agent/qrexec-fork-server" "$STAGE/guest/usr/bin/"
ln -sf ../../bin/qrexec-client-vm "$STAGE/guest/usr/lib/qubes/qrexec-client-vm"
install -m 0755 "$QBUILD/qubes-core-qrexec/qubes-rpc-base/qubes.WaitForSession" "$STAGE/guest/etc/qubes-rpc/"

# Stripped copies are what goes into images; keep debug info in $QBUILD.
find "$STAGE/dom0" "$STAGE/guest" -type f \( -name '*.so*' -o -perm -u+x \) -print0 |
    while IFS= read -r -d '' f; do
        if file -b "$f" | grep -q ELF; then strip --strip-unneeded "$f"; fi
    done

{
    echo "# built $(date -u +%Y-%m-%dT%H:%M:%SZ) with $($CC --version | head -1)"
    echo "# libxen: $(pkg-config --modversion xencontrol 2>/dev/null || echo unknown)   WITH_PAM=$WITH_PAM NOPAM_SETUID=$NOPAM_SETUID"
    for r in qubes-core-vchan-xen qubes-core-qubesdb qubes-core-qrexec; do
        echo "# $r $(cat "$REFS/$r/version" 2>/dev/null) $(git -C "$REFS/$r" rev-parse HEAD 2>/dev/null)"
    done
    (cd "$STAGE" && find dom0 guest \( -type f -o -type l \) -printf '%10s  %p\n' | sort -k2)
} > "$STAGE/MANIFEST"
log "done; see $STAGE/MANIFEST"
