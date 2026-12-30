#!/bin/bash
# Makes the directory that REPO_URL of packages.sh leads to, signed:
#
#   sign.sh KEY PACKAGES-DIR SITE-DIR
#
# KEY is the fingerprint of the key in this qube's gpg. Meant for a qube without
# a network that has the key and nothing else: PACKAGES-DIR comes in, SITE-DIR
# goes out, by qvm-copy.
#
# dom0 wants a signature in each rpm; for the template the signature is on
# deb/InRelease, which has the checksum of the list, which has those of the debs.
# Needs gpg, dpkg-deb, rpm (rpmsign), createrepo_c.
set -euo pipefail
[ $# = 3 ] || { sed -n '2,/^set /s/^# \{0,1\}//p' "$0"; exit 2; }
key=$1 in=$(realpath "$2") out=$(realpath -m "$3")
[[ $key =~ ^[0-9A-F]{40}$ ]] || { echo "sign.sh: the whole fingerprint is needed" >&2; exit 1; }
gpg --batch --list-secret-keys "$key" > /dev/null
mkdir -p "$out"/{deb,rpm}
[ -z "$(ls "$out/deb" "$out/rpm" | grep -v ':$')" ] || { echo "sign.sh: $3 is not empty" >&2; exit 1; }
cp "$in"/*.deb "$out/deb/"
cp "$in"/*.rpm "$out/rpm/"
rpmsign --define "_gpg_name $key" --define "_openpgp_sign_id $key" --addsign "$out"/rpm/*.rpm
createrepo_c --quiet "$out/rpm"
cd "$out/deb"
for f in *.deb; do
    dpkg-deb -f "$f"
    printf 'Filename: ./%s\nSize: %s\nSHA256: %s\n\n' "$f" "$(stat -c %s "$f")" "$(sha256sum < "$f" | cut -d' ' -f1)"
done > Packages
printf 'Origin: fata-morgana\nLabel: Fata Morgana\nSuite: stable\nDate: %s\nSHA256:\n %s %s Packages\n' \
    "$(LC_ALL=C date -uR)" "$(sha256sum < Packages | cut -d' ' -f1)" "$(stat -c %s Packages)" > Release
gpg --batch --yes --local-user "$key" --clearsign --output InRelease Release
rm Release
gpg --armor --export "$key" > "$out/key.asc"
echo "done: $out"
