#!/bin/bash
# Build everything of guest/agents.  Runs INSIDE the Debian trixie build
# chroot (see lib.sh:in_chroot); build.sh on the host calls it.
#
#   /qtb-src     this directory of the repository, read-only
#   /qtb-build   exchange directory, the only writable one:
#       src/<repo>   pristine copies of the Qubes sources (put there by
#                    build.sh, verified by sources.sh; never the clones)
#       sysroot/     link-time view of the Qubes libraries built here
#       out/         files at their final paths in the image
#       logs/        one log per component
set -euo pipefail

W=/qtb-build
S=/qtb-src
SRC=$W/src
SYS=$W/sysroot
OUT=$W/out
LOGS=$W/logs
JOBS=${QTB_JOBS:-3}
MULTIARCH=$(dpkg-architecture -qDEB_HOST_MULTIARCH)
LIBDIR=/usr/lib/$MULTIARCH

log() { printf '[%s] chroot: %s\n' "$(date +%H:%M:%S)" "$*" >&2; }
die() { log "FATAL: $*"; exit 1; }
# run NAME CMD...: run a build step with its output in logs/NAME.log
run() {
    local name="$1"; shift
    echo "+ $*" >> "$LOGS/$name.log"
    "$@" >> "$LOGS/$name.log" 2>&1 || { tail -40 "$LOGS/$name.log" >&2; die "$name: command failed: $*"; }
}

# apply_patches LOGNAME DIR PATCH...: every one of them, exactly as written.
# A patch that is missing, no longer matches the source (no fuzz) or is
# already in it ends the build: each of them is there for a reason, and the
# next version of the source must not lose it unnoticed.
apply_patches() {
    local name="$1" dir="$2" p; shift 2
    for p in "$@"; do
        [ -f "$p" ] || die "$name: no patch $p"
        run "$name" patch -d "$dir" -p1 --fuzz=0 --forward --batch --reject-file=- -i "$p"
        log "$name: applied ${p##*/}"
    done
}

rm -rf "$SYS" "$OUT" "$LOGS"
mkdir -p "$SYS/usr/lib/pkgconfig" "$SYS/usr/include" "$LOGS" \
    "$OUT$LIBDIR" "$OUT/usr/lib/qubes" "$OUT/usr/lib/qtb" "$OUT/usr/lib/qtb-test" "$OUT/usr/bin" \
    "$OUT/usr/lib/xorg/modules/drivers" "$OUT/usr/share/qtb/xkb"

# Compiler flags for the upstream sources: what the Qubes Debian packages use
# (debian/rules: hardening=+all), so that the binaries differ from the stock
# ones only where this file says so.  The flags are passed in the
# environment, never as make arguments: the upstream Makefiles append their
# own flags with "CFLAGS +=", which an argument would silently switch off.
# Several of them ignore CPPFLAGS, hence fortify in CFLAGS.
export DEB_BUILD_MAINT_OPTIONS="hardening=+all reproducible=+fixfilepath"
HARD_CFLAGS="$(dpkg-buildflags --get CFLAGS) $(dpkg-buildflags --get CPPFLAGS)"
HARD_LDFLAGS="$(dpkg-buildflags --get LDFLAGS)"
# The same without "bind now", for the one module that must load with
# unresolved (never called) functions; see the video driver below.
LAZY_LDFLAGS="$(DEB_BUILD_MAINT_OPTIONS="hardening=+all,-bindnow" dpkg-buildflags --get LDFLAGS)"

# pkg-config must find the vchan built here and no other.
export PKG_CONFIG_PATH="$SYS/usr/lib/pkgconfig"

# ---------------------------------------------------------------------------
# 1. libvchan-xen: thin wrapper around Xen's libxenvchan
# ---------------------------------------------------------------------------
log "libvchan-xen"
run vchan env CFLAGS="$HARD_CFLAGS" LDFLAGS="$HARD_LDFLAGS" \
    make -C "$SRC/qubes-core-vchan-xen/vchan" -f Makefile.linux -j"$JOBS" \
    PREFIX="$SYS/usr" LIBDIR="$SYS/usr/lib" INCLUDEDIR="$SYS/usr/include" all
run vchan make -C "$SRC/qubes-core-vchan-xen/vchan" -f Makefile.linux \
    PREFIX="$SYS/usr" LIBDIR="$SYS/usr/lib" INCLUDEDIR="$SYS/usr/include" install
install -m 0644 "$SYS/usr/lib/libvchan-xen.so.1" "$OUT$LIBDIR/"

# ---------------------------------------------------------------------------
# 2. qubesdb: SYSTEMD=0 makes the daemon fork and report readiness through
#    a pipe (the parent exits 0 once the database is synchronised) instead
#    of sd_notify.  No libsystemd in the image.
# ---------------------------------------------------------------------------
log "qubesdb"
run qubesdb env CFLAGS="$HARD_CFLAGS" LDFLAGS="$HARD_LDFLAGS" \
    make -C "$SRC/qubes-core-qubesdb/daemon" -j"$JOBS" SYSTEMD=0 BACKEND_VMM=xen
run qubesdb env CFLAGS="$HARD_CFLAGS" LDFLAGS="$HARD_LDFLAGS" \
    make -C "$SRC/qubes-core-qubesdb/client" -j"$JOBS" BACKEND_VMM=xen
install -m 0644 "$SRC/qubes-core-qubesdb/include/qubesdb.h" \
                "$SRC/qubes-core-qubesdb/include/qubesdb-client.h" "$SYS/usr/include/"
install -m 0644 "$SRC/qubes-core-qubesdb/client/libqubesdb.so" "$SYS/usr/lib/"
install -m 0644 "$SRC/qubes-core-qubesdb/client/libqubesdb.so" "$OUT$LIBDIR/"
install -m 0755 "$SRC/qubes-core-qubesdb/daemon/qubesdb-daemon" "$OUT/usr/bin/"
install -m 0755 "$SRC/qubes-core-qubesdb/client/qubesdb-cmd" "$OUT/usr/bin/"
for t in read write rm multiread list watch; do ln -sf qubesdb-cmd "$OUT/usr/bin/qubesdb-$t"; done

# ---------------------------------------------------------------------------
# 3. qrexec: agent and qrexec-client-vm, without PAM.
#    agent/Makefile switches PAM on when it finds the header; the chroot has
#    none and HAVE_PAM_APPL= says so explicitly.  Its "all" target wants
#    pandoc for a man page, so the binaries are named.  qrexec-fork-server
#    is not built: nothing in the image starts a per-user fork server.
# ---------------------------------------------------------------------------
log "qrexec"
apply_patches qrexec "$SRC/qubes-core-qrexec" "$S"/patches/qrexec-*.patch
run qrexec env CFLAGS="$HARD_CFLAGS" LDFLAGS="$HARD_LDFLAGS" \
    make -C "$SRC/qubes-core-qrexec/libqrexec" -j"$JOBS" BACKEND_VMM=xen all
run qrexec env CFLAGS="$HARD_CFLAGS" LDFLAGS="$HARD_LDFLAGS" \
    make -C "$SRC/qubes-core-qrexec/agent" -j"$JOBS" BACKEND_VMM=xen HAVE_PAM_APPL= \
    qrexec-agent qrexec-client-vm
if ldd "$SRC/qubes-core-qrexec/agent/qrexec-agent" | grep -q libpam; then die "qrexec-agent links libpam"; fi
install -m 0644 "$SRC/qubes-core-qrexec/libqrexec/libqrexec-utils.so.4" "$OUT$LIBDIR/"
install -m 0755 "$SRC/qubes-core-qrexec/agent/qrexec-agent" "$OUT/usr/lib/qubes/"
install -m 0755 "$SRC/qubes-core-qrexec/agent/qrexec-client-vm" "$OUT/usr/bin/"

# ---------------------------------------------------------------------------
# 4. GUI agent from main (4.4.x: starts Xorg before the GUI daemon connects).
#    Only qubes-gui; qubes-gui-runuser (PAM, D-Bus), PulseAudio and PipeWire
#    modules are not built.  The protocol headers come from qubes-gui-common.
# ---------------------------------------------------------------------------
log "qubes-gui"
GUI=$SRC/qubes-gui-agent-linux
apply_patches gui "$GUI" "$S"/patches/gui-agent-*.patch
run gui env CFLAGS="$HARD_CFLAGS -I$SRC/qubes-gui-common/include -I$SYS/usr/include" \
    LDFLAGS="$HARD_LDFLAGS -L$SYS/usr/lib" \
    make -C "$GUI/gui-agent" -j"$JOBS" qubes-gui
install -m 0755 "$GUI/gui-agent/qubes-gui" "$OUT/usr/bin/"

log "Xorg drivers"
run xf86-common env CFLAGS="$HARD_CFLAGS -I$SRC/qubes-gui-common/include" LDFLAGS="$HARD_LDFLAGS" \
    make -C "$GUI/xf86-qubes-common" libxf86-qubes-common.so
# Stock location (debian/xserver-xorg-qubes-common.install); both drivers
# have it as DT_NEEDED without a path.
install -m 0644 "$GUI/xf86-qubes-common/libxf86-qubes-common.so" "$OUT/usr/lib/"

# Video driver.  dummy_driver.c calls glamor_*() and gbm_bo_*() without
# linking anything that provides them: the stock configuration loads the
# "glamoregl" module first.  Those calls are only reached when a DRM render
# node can be opened, and the qtb kernel has no DRM.  Linked with lazy
# binding the driver loads without glamoregl (and its libgbm, libepoxy and
# libdrm closure); with "-z now", which the stock package uses, it does not.
# tests/native-test.sh checks both statements.
(
    cd "$GUI/xf86-video-dummy"
    run xf86-video autoreconf -v --install
    run xf86-video ./configure --prefix=/usr --libdir=/usr/lib \
        CFLAGS="$HARD_CFLAGS -I$SRC/qubes-gui-common/include" LDFLAGS="$LAZY_LDFLAGS"
    run xf86-video make -j"$JOBS"
)
install -m 0644 "$GUI/xf86-video-dummy/src/.libs/dummyqbs_drv.so" "$OUT/usr/lib/xorg/modules/drivers/"
# The stock-style variant, only for the test that shows why it is not used.
(
    cd "$GUI/xf86-video-dummy"
    run xf86-video-bindnow make clean
    run xf86-video-bindnow make -j"$JOBS" LDFLAGS="$HARD_LDFLAGS"
)
install -m 0644 "$GUI/xf86-video-dummy/src/.libs/dummyqbs_drv.so" "$OUT/usr/lib/qtb-test/dummyqbs_drv.bindnow.so"

(
    cd "$GUI/xf86-input-mfndev"
    run xf86-input autoreconf -v --install
    run xf86-input ./configure --prefix=/usr --libdir=/usr/lib \
        CFLAGS="$HARD_CFLAGS -I$SRC/qubes-gui-common/include" LDFLAGS="$HARD_LDFLAGS"
    run xf86-input make -j"$JOBS"
)
# Stock Debian location: drivers/, not input/ (debian/*.install).
install -m 0644 "$GUI/xf86-input-mfndev/src/.libs/qubes_drv.so" "$OUT/usr/lib/xorg/modules/drivers/"

# ---------------------------------------------------------------------------
# 5. qtb's own programs
# ---------------------------------------------------------------------------
log "qtb programs"
WARN="-std=gnu11 -Wall -Wextra -Werror -Wformat=2 -Wshadow -Wstrict-prototypes -Wmissing-prototypes -Wvla"
# Programs that use only libc are static, like the rest of qtb's own code:
# they start without the dynamic loader and do not depend on the image's
# glibc.  musl has no _FORTIFY_SOURCE; they get stack protection, CET
# landing pads, full RELRO and are position independent (static PIE).
MUSL_CFLAGS="-O2 -g $WARN -fPIE -fstack-protector-strong -fstack-clash-protection -fcf-protection -fno-strict-aliasing"
MUSL_LDFLAGS="-static-pie -Wl,-z,relro,-z,now,-z,noexecstack"
for prog in qubes-run-xorg qtb-xkbcomp qtb-keymap; do
    # shellcheck disable=SC2086
    run qtb musl-gcc $MUSL_CFLAGS -o "$W/$prog" "$S/src/$prog.c" $MUSL_LDFLAGS
done
install -m 0755 "$W/qubes-run-xorg" "$OUT/usr/bin/qubes-run-xorg"
# One program for both hooks (see src/qtb-keymap.c).
install -m 0755 "$W/qtb-keymap" "$OUT/usr/lib/qtb/on-x-ready"
ln -sf on-x-ready "$OUT/usr/lib/qtb/on-activated"
# Programs that link X libraries: glibc, PIE, full RELRO, fortify.
GLIBC_CFLAGS="$HARD_CFLAGS $WARN"
# shellcheck disable=SC2086
run qtb gcc $GLIBC_CFLAGS -o "$W/qtb-set-monitor-layout" "$S/src/qtb-set-monitor-layout.c" \
    $HARD_LDFLAGS -lXrandr -lX11 -lxcvt
install -m 0755 "$W/qtb-set-monitor-layout" "$OUT/usr/lib/qtb/qtb-set-monitor-layout"

# ---------------------------------------------------------------------------
# 6. Prebuilt keymap for the server's default layout.
#    Xorg compiles its keymap at every start by running
#    /bin/sh -c '"/usr/bin/xkbcomp" -w 1 "-R/usr/share/X11/xkb" -xkm "-" ...'
#    with a five-line keymap description on stdin.  src/default-keymap.xkb is
#    that description for the default rules/model/layout (evdev, pc105, us);
#    it is compiled here with the same options, and qtb-xkbcomp (installed as
#    /usr/bin/xkbcomp) answers from the result when the request matches and
#    runs the real compiler otherwise.
# ---------------------------------------------------------------------------
log "prebuilt keymap"
install -m 0644 "$S/src/default-keymap.xkb" "$OUT/usr/share/qtb/xkb/default.xkb"
# The compiler writes some padding bytes without initialising them: they are
# what its stack held before, which changes with the address the kernel put it
# at and with the length of its arguments and environment.  With all of that
# fixed, builds on one machine give the same file and so the same image.
# Where address randomisation cannot be switched off (some container runtimes
# refuse personality(2)) those bytes (136 of 12052 in a test) vary.
norandom="setarch -R"
$norandom true 2>/dev/null || { norandom=""; log "address randomisation stays on: default.xkm will vary"; }
compile_default() {  # -> $W/default.xkm
    # shellcheck disable=SC2086   # a program and its option, or nothing
    run xkm env -i $norandom /usr/bin/xkbcomp -w 1 -R/usr/share/X11/xkb -xkm - "$W/default.xkm" \
        < "$S/src/default-keymap.xkb"
}
compile_default
install -m 0644 "$W/default.xkm" "$OUT/usr/share/qtb/xkb/default.xkm"
# Compile a second time.  The keymap must be the same in any case, the bytes
# too if the first remark holds.
compile_default
[ -z "$norandom" ] || cmp "$OUT/usr/share/qtb/xkb/default.xkm" "$W/default.xkm" ||
    die "two compilations of the default keymap differ in their padding"
run xkm /usr/bin/xkbcomp -xkb "$OUT/usr/share/qtb/xkb/default.xkm" "$W/default-1.txt"
run xkm /usr/bin/xkbcomp -xkb "$W/default.xkm" "$W/default-2.txt"
cmp "$W/default-1.txt" "$W/default-2.txt" || die "two compilations of the default keymap differ"
install -m 0755 /usr/bin/xkbcomp "$OUT/usr/lib/qtb/xkbcomp.real"
install -m 0755 "$W/qtb-xkbcomp" "$OUT/usr/bin/xkbcomp"

# ---------------------------------------------------------------------------
# 7. Test helpers (never part of the stage)
# ---------------------------------------------------------------------------
log "test helpers"
# shellcheck disable=SC2086
run tests gcc $GLIBC_CFLAGS -o "$OUT/usr/lib/qtb-test/xprobe" "$S/tests/xprobe.c" $HARD_LDFLAGS -lX11
# shellcheck disable=SC2086
run tests gcc $GLIBC_CFLAGS -o "$OUT/usr/lib/qtb-test/xflood" "$S/tests/xflood.c" $HARD_LDFLAGS -lX11
# shellcheck disable=SC2086
run tests musl-gcc $MUSL_CFLAGS -o "$OUT/usr/lib/qtb-test/mono" "$S/tests/mono.c" $MUSL_LDFLAGS
# shellcheck disable=SC2086
run tests musl-gcc $MUSL_CFLAGS -o "$OUT/usr/lib/qtb-test/fake-agent" "$S/tests/fake-agent.c" $MUSL_LDFLAGS
# shellcheck disable=SC2086
run tests musl-gcc $MUSL_CFLAGS -o "$OUT/usr/lib/qtb-test/runas" "$S/tests/runas.c" $MUSL_LDFLAGS
# Stand-ins for the Xen grant and vchan libraries, so that Xorg and
# qubes-gui can run on a machine without Xen (tests/native-test.sh).
# shellcheck disable=SC2086
run tests gcc $GLIBC_CFLAGS -fPIC -shared -Wl,-soname,libxengnttab.so.1 \
    -Wl,--version-script="$S/tests/fake-gnttab.map" \
    -o "$OUT/usr/lib/qtb-test/libxengnttab.so.1" "$S/tests/fake-gnttab.c" $HARD_LDFLAGS

# Stripped copies go into the image; the unstripped ones stay in src/.
find "$OUT" -type f | while IFS= read -r f; do
    if file -b "$f" | grep -q '^ELF'; then strip --strip-unneeded "$f"; fi
done
log "done"
