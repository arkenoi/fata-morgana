#!/bin/bash
# Create the Debian trixie build chroot for the Qubes guest agents.
#
# Why a chroot: the image is a pruned Debian trixie, so every binary built
# here has to match trixie's glibc and the ABI of trixie's Xorg (video ABI
# 25, input ABI 24).  The host distribution does not matter.
#
# Signatures: debootstrap verifies the Release file against the Debian
# archive keyring on the host, apt inside the chroot verifies with the
# keyring package debootstrap installed.  Nothing here weakens either check.
#
# Usage: mkchroot.sh [--force]     (re-creates the chroot with --force)
set -euo pipefail
# shellcheck source-path=SCRIPTDIR source=lib.sh
. "$(dirname "$0")/lib.sh"

# Build dependencies.  Deliberately absent: libpam0g-dev (qrexec's Makefile
# switches PAM on when it sees the header), libsystemd-dev, pandoc.
BUILD_PKGS=(
    build-essential pkg-config patch file ca-certificates
    autoconf automake libtool xutils-dev
    libxen-dev
    xserver-xorg-dev libgbm-dev
    libx11-dev libxdamage-dev libxcomposite-dev libxcursor-dev libxfixes-dev
    libxrandr-dev libxcvt-dev libunistring-dev libpng-dev
    musl-tools
)
# Run-time packages: what the staged binaries need in the image (the same
# list ends up in 20-agents.pkgs, see build.sh) ...
RUNTIME_PKGS=(
    xserver-xorg-core x11-xkb-utils xkb-data
)
# ... and tools used only by the tests and measurements.
TEST_PKGS=(
    busybox-static x11-xserver-utils x11-utils strace
)

[ "$(id -u)" = 0 ] || die "must run as root (debootstrap, chroot)"
[ -r "$QTB_DEBIAN_KEYRING" ] || die "missing $QTB_DEBIAN_KEYRING (install debian-archive-keyring)"
command -v debootstrap >/dev/null || die "debootstrap is not installed"

if [ "${1:-}" = --force ]; then rm -rf --one-file-system "$AG_CHROOT"; fi
mkdir -p "$AG_BUILD" "$AG_LOGS"

if [ ! -f "$AG_CHROOT/.qtb-debootstrap-done" ]; then
    log "debootstrap $QTB_DEBIAN_SUITE into $AG_CHROOT"
    rm -rf --one-file-system "$AG_CHROOT"
    # shellcheck disable=SC2086   # QTB_NICE is two words on purpose
    $QTB_NICE debootstrap --variant=minbase --arch=amd64 \
        --keyring="$QTB_DEBIAN_KEYRING" \
        --include=ca-certificates \
        "$QTB_DEBIAN_SUITE" "$AG_CHROOT" "$QTB_DEBIAN_MIRROR" \
        > "$AG_LOGS/debootstrap.log" 2>&1 || { tail -30 "$AG_LOGS/debootstrap.log" >&2; die "debootstrap failed"; }
    grep 'Valid Release signature' "$AG_LOGS/debootstrap.log" >&2 || \
        die "debootstrap did not report a valid Release signature"
    touch "$AG_CHROOT/.qtb-debootstrap-done"
fi

cat > "$AG_CHROOT/etc/apt/sources.list" <<SRC
deb $QTB_DEBIAN_MIRROR $QTB_DEBIAN_SUITE main
deb $QTB_DEBIAN_MIRROR $QTB_DEBIAN_SUITE-updates main
deb $QTB_DEBIAN_SECURITY_MIRROR $QTB_DEBIAN_SUITE-security main
SRC
cat > "$AG_CHROOT/etc/apt/apt.conf.d/90qtb" <<'CONF'
APT::Install-Recommends "false";
APT::Install-Suggests "false";
Acquire::Retries "3";
CONF
# A TLS-intercepting build proxy needs its CA inside the chroot for the
# https transport.  This only concerns the transport: apt still verifies
# every index against the Debian keys.
if [ -n "${SSL_CERT_FILE:-}" ] && [ -r "$SSL_CERT_FILE" ]; then
    install -m 0644 "$SSL_CERT_FILE" "$AG_CHROOT/etc/ssl/qtb-build-ca.crt"
    echo 'Acquire::https::CAInfo "/etc/ssl/qtb-build-ca.crt";' >> "$AG_CHROOT/etc/apt/apt.conf.d/90qtb"
fi
# Services must not start inside the chroot.
printf '#!/bin/sh\nexit 101\n' > "$AG_CHROOT/usr/sbin/policy-rc.d"
chmod 0755 "$AG_CHROOT/usr/sbin/policy-rc.d"

log "apt: installing build, run-time and test packages"
in_chroot apt-get -o DPkg::Lock::Timeout=600 update > "$AG_LOGS/apt-update.log" 2>&1 || \
    { tail -20 "$AG_LOGS/apt-update.log" >&2; die "apt-get update failed"; }
if grep -E '^(W|E):' "$AG_LOGS/apt-update.log" >&2; then die "apt-get update reported problems"; fi
in_chroot apt-get -o DPkg::Lock::Timeout=600 -y dist-upgrade > "$AG_LOGS/apt-upgrade.log" 2>&1 || \
    { tail -20 "$AG_LOGS/apt-upgrade.log" >&2; die "apt-get dist-upgrade failed"; }
# shellcheck disable=SC2086
in_chroot $QTB_NICE apt-get -o DPkg::Lock::Timeout=600 -y install \
    "${BUILD_PKGS[@]}" "${RUNTIME_PKGS[@]}" "${TEST_PKGS[@]}" > "$AG_LOGS/apt-install.log" 2>&1 || \
    { tail -30 "$AG_LOGS/apt-install.log" >&2; die "apt-get install failed"; }

[ ! -e "$AG_CHROOT/usr/include/security/pam_appl.h" ] || die "PAM headers ended up in the chroot"

# Record exactly what the chroot is made of.
# shellcheck disable=SC2016   # ${...} is dpkg-query's format syntax
in_chroot dpkg-query -W -f '${Package} ${Version} ${Architecture}\n' | sort > "$AG_BUILD/chroot-packages.txt"
cat "$AG_CHROOT/etc/debian_version" > "$AG_BUILD/chroot-debian-version.txt"
log "chroot ready: Debian $(cat "$AG_BUILD/chroot-debian-version.txt"), $(wc -l < "$AG_BUILD/chroot-packages.txt") packages"
