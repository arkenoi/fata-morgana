#!/bin/bash
# Makes the two packages of a release from the two bundles that build.sh has
# made, for Qubes Update:
#
#   packages.sh BACKEND-BUNDLE DOM0-BUNDLE OUT
#
#   fata-morgana-backend  .deb for the backend's Debian template: everything but
#                         Tor Browser, and the program that gets that from the
#                         Tor Project (backend/browser/fata-morgana-browser)
#   fata-morgana-dom0     .rpm for dom0: the bundle for dom0 as it is, which
#                         gvpool-manager takes into use when no browser is open
#
# The packages are not signed; see sign.sh. To make them find newer ones:
#   REPO_URL   where sign.sh's directory will be (https)
#   REPO_KEY   file with the public key it is signed with (gpg --armor --export)
#
# Needs root, erofs-utils, zstd, gcc, libx11-dev, dpkg-deb, rpmbuild.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
SRC=$(cd "$HERE/.." && pwd) QTB=$(cd "$HERE/../../qtb" && pwd)
[ $# = 3 ] || { sed -n '2,/^set /s/^# \{0,1\}//p' "$0"; exit 2; }
[ "$(id -u)" = 0 ] || { echo "packages.sh: run as root" >&2; exit 1; }
backend=$(realpath "$1") dom0=$(realpath "$2") out=$(realpath -m "$3")
W=$(mktemp -d /var/tmp/fata-morgana-packages.XXXXXX)
trap 'rm -rf "$W"' EXIT
mkdir -p "$out" "$W"/{in,kit,deb,rpm}
tar -C "$W/in" --numeric-owner -xzf "$backend"
tar -C "$W/in" --numeric-owner -xzf "$dom0"
b=$W/in/gvpool-backend d=$W/in/gvpool-dom0
number=$(sed -n 's/^number //p' "$d/RELEASE") protocol=$(cat "$d/PROTOCOL")
[[ $number =~ ^20[0-9]{8}$ && $protocol =~ ^[0-9]{1,3}$ ]] || { echo "packages.sh: these bundles do not tell their number and protocol" >&2; exit 1; }
if [ -n "${REPO_URL:-}" ]; then
    [[ $REPO_URL == https://* ]] && [ -s "${REPO_KEY:?}" ] || { echo "packages.sh: REPO_URL has to be https, with a key" >&2; exit 1; }
fi

echo "== the kit"
# What the bundle's image is made of: the part of Debian that the browser
# needs, gvpool's own files, and Tor Browser, which is left out here.
fsck.erofs --extract="$W/kit/base" --overwrite "$b/lib/root.erofs" > /dev/null
rm "$b/lib/root.erofs"
mkdir -p "$W/kit/layer/run"
mv "$W/kit/base/gvp" "$W/kit/layer/gvp"
rm -rf "$W/kit/layer/gvp/private" "$W/kit/base/opt/tor-browser" "$W/kit/base/home/user"
mv "$b" "$W/kit/bundle"
L=$W/deb/usr/lib/fata-morgana
mkdir -p "$L" "$W/deb/DEBIAN" "$W/deb/etc/apt/apt.conf.d" "$W/deb/etc/apt/sources.list.d" "$W/deb/usr/bin"
tar -C "$W" --numeric-owner --sort=name -cf - kit | zstd -q -T0 -19 -o "$L/kit.tar.zst"

echo "== fata-morgana-backend $number"
echo "$number" > "$L/number"
echo "$protocol" > "$L/protocol"
install -m 0755 "$SRC"/backend/browser/{fata-morgana-browser,assemble.sh,try.sh} "$L/"
install -m 0644 "$SRC/backend/browser/try.py" "$SRC"/test/{fakeproxy,keys,socks}.py "$L/"
# the steps of qtb's build that put the browser and its profile into the image
q=$L/qtb
mkdir -p "$q/guest/rootfs/steps" "$q/docs/tb-probe/tools" "$q/torvm" "$q/bin"
cp -r "$QTB"/guest/rootfs/{lib,tools,config} "$q/guest/rootfs/"
cp "$QTB"/guest/rootfs/steps/{20-tb-install,50-seed}.sh "$q/guest/rootfs/steps/"
cp "$QTB/docs/tb-probe/tools/socks5_logger.py" "$q/docs/tb-probe/tools/"
cp "$QTB/torvm/qtb-muxd" "$q/torvm/"
for x in xwatch xclose; do gcc -O2 -o "$q/bin/$x" "$QTB/docs/tb-probe/tools/$x.c" -lX11; done
find "$L" -name __pycache__ -prune -exec rm -rf {} +
ln -s ../lib/fata-morgana/fata-morgana-browser "$W/deb/usr/bin/fata-morgana-browser"
cat > "$W/deb/etc/apt/apt.conf.d/50fata-morgana" <<'C'
// Before apt refreshes its lists: is there a newer Tor Browser? Then it is
// fetched from the Tor Project and made into a package here. Never fails.
APT::Update::Pre-Invoke {"/usr/lib/fata-morgana/fata-morgana-browser refresh || true";};
C
cat > "$W/deb/etc/apt/sources.list.d/fata-morgana-browser.sources" <<'C'
# Packages that this template makes for itself, see fata-morgana-browser --help.
# Only root can write there, and nothing of it has been on a network.
Types: deb
URIs: file:/var/lib/fata-morgana/repo
Suites: ./
Trusted: yes
C
conffiles="/etc/apt/apt.conf.d/50fata-morgana /etc/apt/sources.list.d/fata-morgana-browser.sources"
if [ -n "${REPO_URL:-}" ]; then
    install -D -m 0644 "$REPO_KEY" "$W/deb/usr/share/keyrings/fata-morgana.asc"
    printf 'Types: deb\nURIs: %s/deb\nSuites: ./\nSigned-By: /usr/share/keyrings/fata-morgana.asc\n' "$REPO_URL" > "$W/deb/etc/apt/sources.list.d/fata-morgana.sources"
    conffiles+=" /etc/apt/sources.list.d/fata-morgana.sources"
fi
printf '%s\n' $conffiles > "$W/deb/DEBIAN/conffiles"
cat > "$W/deb/DEBIAN/control" <<C
Package: fata-morgana-backend
Version: $number
Architecture: amd64
Maintainer: Fata Morgana <https://github.com/arkenoi/fata-morgana>
Section: web
Priority: optional
Installed-Size: $(du -sk "$W/deb" | cut -f1)
Depends: qubes-core-agent-qrexec, apt, bash, ca-certificates, curl, erofs-utils (>= 1.5), gpg, gpgv, libx11-6, mount, openssl, python3 (>= 3.11), systemd, util-linux, xvfb, xz-utils, zstd
Homepage: https://github.com/arkenoi/fata-morgana
Description: Tor Browser in gVisor sandboxes for Qubes OS, for the backend's template
 Gets Tor Browser from the Tor Project each time apt refreshes its lists,
 checks its signature, tries it in its sandbox and offers it to apt as the
 package fata-morgana-browser. For the first time, run as root:
 fata-morgana-browser install
C
cat > "$W/deb/DEBIAN/postinst" <<'C'
#!/bin/sh
set -e
if [ "$1" = configure ]; then /usr/lib/fata-morgana/fata-morgana-browser prepare; fi
C
cat > "$W/deb/DEBIAN/postrm" <<'C'
#!/bin/sh
set -e
if [ "$1" = purge ]; then rm -rf /var/lib/fata-morgana; fi
C
chmod 0755 "$W"/deb/DEBIAN/post*
chmod -R go-w "$W/deb"
dpkg-deb --root-owner-group -Zxz -z1 -b "$W/deb" "$out/fata-morgana-backend_${number}_amd64.deb"

echo "== fata-morgana-dom0 $number"
r=$W/rpm/root
mkdir -p "$r/usr/share/fata-morgana" "$r/usr/bin"
mv "$d" "$r/usr/share/fata-morgana/dom0"
touch "$r/usr/share/fata-morgana/dom0/PACKAGED"
(cd "$r/usr/share/fata-morgana/dom0" && find . -type f ! -name SHA256SUMS -print0 | sort -z | xargs -0 sha256sum > "$W/sums" && mv "$W/sums" SHA256SUMS && chmod 0644 SHA256SUMS)
for x in setup:install.sh remove:uninstall.sh; do
    printf '#!/bin/sh\nexec /usr/share/fata-morgana/dom0/%s "$@"\n' "${x#*:}" > "$r/usr/bin/fata-morgana-${x%%:*}"
    chmod 0755 "$r/usr/bin/fata-morgana-${x%%:*}"
done
files=''
if [ -n "${REPO_URL:-}" ]; then
    install -D -m 0644 "$REPO_KEY" "$r/etc/pki/rpm-gpg/RPM-GPG-KEY-fata-morgana"
    mkdir -p "$r/etc/yum.repos.d"
    printf '[fata-morgana]\nname = Fata Morgana\nbaseurl = %s/rpm\nenabled = 1\ngpgcheck = 1\ngpgkey = file:///etc/pki/rpm-gpg/RPM-GPG-KEY-fata-morgana\nmetadata_expire = 6h\nskip_if_unavailable = 1\n' "$REPO_URL" > "$r/etc/yum.repos.d/fata-morgana.repo"
    files=$'/etc/pki/rpm-gpg/RPM-GPG-KEY-fata-morgana\n%config(noreplace) /etc/yum.repos.d/fata-morgana.repo'
fi
cat > "$W/rpm/fata-morgana-dom0.spec" <<S
%global __os_install_post %{nil}
%global _build_id_links none
%global debug_package %{nil}
Name: fata-morgana-dom0
Version: $number
Release: 1
Summary: Tor Browser in gVisor sandboxes for Qubes OS, the part for dom0
License: MIT AND GPL-2.0-only
URL: https://github.com/arkenoi/fata-morgana
BuildArch: noarch
AutoReqProv: no
Requires: bash, coreutils, python3, qubes-core-dom0-linux >= 4.3

%description
Installing this package changes no qube and no policy. For the first time, run
as the normal user: fata-morgana-setup --help
Later versions are taken into use by gvpool-manager when no browser is open.

%preun
if [ "\$1" = 0 ] && [ -e /usr/local/bin/gvpool-manager ]; then
    echo "Fata Morgana's qubes are still there. fata-morgana-remove, before this, removes them." >&2
fi

%files
/usr/share/fata-morgana
/usr/bin/fata-morgana-setup
/usr/bin/fata-morgana-remove
$files
S
rpmbuild -bb --quiet --buildroot "$W/rpm/br" --define "_topdir $W/rpm" --define "_binary_payload w19.zstdio" \
    --define "__spec_install_pre %{___build_pre} && cp -a $r/. $W/rpm/br/" "$W/rpm/fata-morgana-dom0.spec"
cp "$W"/rpm/RPMS/noarch/*.rpm "$out/"
ls -l "$out"
