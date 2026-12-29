#!/bin/bash
# Step 20: Tor Browser, unpacked at its final path.
#
# Output: $RB/tb-root, a tree with the files at their image paths
#   opt/tor-browser/...     the signed upstream tarball, minus Browser/TorBrowser/Tor,
#                           plus Browser/distribution/policies.json
#   etc/qtb/browser.cmd     how qtb-session starts the browser
#   etc/qtb/browser.env     additions to the environment of DESIGN.md section 5
#   home/user/              the browser user's (still empty) home
# The writable trees (home/user and Browser/TorBrowser/Data) belong to uid
# 1000 in this tree already; steps/50-seed.sh adds the profile seed and
# steps/60-stage-tb.sh turns the result into stage 50-tb with its .perms file.
set -euo pipefail
# shellcheck source-path=SCRIPTDIR source=../lib/common.sh
. "$(dirname "$0")/../lib/common.sh"
need_root
need_tools gpgv tar sha256sum

# Primary key of "Tor Browser Developers (signing key)"; releases are signed
# by one of its subkeys.  The public key itself is expected in the keybox
# below (fetched and checked when the tarball was downloaded).
TB_KEY_FPR=EF6E286DDA85EA2A4BA7DE684E2C6E8793298290
TB_KEYBOX=${QTB_TB_KEYBOX:-$QTB_DL/gnupg/pubring.kbx}

[ -r "$TB_TARBALL" ] || die "missing $TB_TARBALL"
[ -r "$TB_TARBALL.asc" ] || die "missing $TB_TARBALL.asc"
[ -r "$TB_KEYBOX" ] || die "missing keybox $TB_KEYBOX"

log "verifying the signature of $(basename "$TB_TARBALL")"
status=$(gpgv --keyring "$TB_KEYBOX" --status-fd 1 "$TB_TARBALL.asc" "$TB_TARBALL" 2>/dev/null) ||
    die "gpgv rejected the tarball"
grep -q "^\[GNUPG:\] VALIDSIG .* $TB_KEY_FPR\$" <<<"$status" ||
    die "tarball is not signed by a subkey of $TB_KEY_FPR"
TB_SHA256=$(sha256sum "$TB_TARBALL" | cut -d' ' -f1)
log "good signature; sha256 $TB_SHA256"

T=$RB/tb-root
rm -rf --one-file-system "$T" "$RB/tb-extract"
mkdir -p "$RB/tb-extract" "$T/opt" "$T/etc/qtb" "$T/home/user"
# The archive is data: ownership from the archive is ignored and nothing in
# it is executed here.
tar -xJf "$TB_TARBALL" -C "$RB/tb-extract" --no-same-owner
[ -x "$RB/tb-extract/tor-browser/Browser/firefox.real" ] ||
    die "unexpected tarball layout: no tor-browser/Browser/firefox.real"
mv "$RB/tb-extract/tor-browser" "$T$TB_PREFIX"
rmdir "$RB/tb-extract"

bad=$(find "$T" \( -perm /6000 -o -type b -o -type c -o -type p -o -type s \) -print)
[ -z "$bad" ] || die "tarball contains setuid/setgid or special files: $bad"

# The bundled tor, pluggable transports and geoip data are never executed
# with TOR_PROVIDER=none; tor lives in another qube.
rm -rf "$T$TB_BROWSER/TorBrowser/Tor"

# In-browser updates off: the browser's own and those of its add-ons (the
# bundled NoScript).  Updating means rebuilding the image, and a profile on
# tmpfs would fetch the same add-on update again in every session.
# Tor Browser 16.0 is built with --disable-system-policies, so
# /etc/firefox/policies is not read, but the policy file in the
# application's distribution directory is (EnterprisePoliciesParent.sys.mjs:
# XREAppDist/policies.json).  DisableAppUpdate makes
# UpdateServiceStub.updateDisabled true; ExtensionUpdate=false locks
# extensions.update.enabled to false (Policies.sys.mjs).  The other switch
# the update service knows, a file named is-packaged-app, would also move the
# profile out of the browser directory, which DESIGN.md section 5 excludes.
#
# Any active policy also turns Web Serial off (EnterprisePoliciesParent.sys.mjs:
# "Enterprise policies active: Default serial API to disabled"), and pages can
# see that: navigator.serial is gone.  DefaultSerialGuardSetting=3 ("ask", the
# value a browser without policies has) puts it back.  What else an active
# policy changes is listed in README.md, "Updates are disabled";
# tests/probe-parity.sh compares the result with a stock browser.
install -m 0644 "$ROOTFS_SRC/config/policies.json" "$T$TB_BROWSER/distribution/policies.json"

install -m 0644 "$ROOTFS_SRC/config/browser.cmd" "$T/etc/qtb/browser.cmd"
install -m 0644 "$ROOTFS_SRC/config/browser.env" "$T/etc/qtb/browser.env"

# Upstream's start-tor-browser sets HOME to the Browser directory, which makes
# GTK read Browser/.config/gtk-3.0/settings.ini.  Here HOME is /home/user, so
# the same file is put where GTK looks for it.
install -d -m 0755 "$T/home/user/.config/gtk-3.0"
install -m 0644 "$T$TB_BROWSER/.config/gtk-3.0/settings.ini" \
    "$T/home/user/.config/gtk-3.0/settings.ini"

# The browser user owns only what it must be able to write through the
# overlays: its home and TorBrowser/Data.
# The tarball is made for a per-user install: every directory is 0700 and
# every file private to its owner.  Here root owns the tree and uid 1000 runs
# it, so everything becomes world-readable (and searchable or executable where
# the owner bit says so).
chown -R 0:0 "$T"
chmod -R a+rX,go-w "$T"
chown -R 1000:1000 "$T/home/user" "$T$TB_DATA"
chmod 0700 "$T/home/user" "$T$TB_DATA/Browser/profile.default"

find "$T" -print0 | xargs -0 touch -h -d "@$QTB_EPOCH"

{
    echo "tarball $(basename "$TB_TARBALL")"
    echo "sha256 $TB_SHA256"
    echo "signed-by $TB_KEY_FPR"
    sed -n 's/^Version=/firefox-version /p; s/^BuildID=/buildid /p' "$T$TB_BROWSER/application.ini"
} > "$RB/tb-manifest.txt"
log "Tor Browser installed in $T ($(du -sh "$T$TB_PREFIX" | cut -f1))"
