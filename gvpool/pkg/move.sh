#!/bin/bash
# Moves an installation of Fata Morgana from bundles to packages, so that Qubes
# Update brings the new versions. Once, in dom0, as the normal user, with the
# repository in place (add.sh of https://github.com/arkenoi/qubes-packages):
#
#   move.sh
#
# It keeps the options of the installation. Tor Browser comes straight from the
# Tor Project. Browsers can stay open until the last step, which takes some
# seconds and asks first. If anything fails before that, the template goes back
# to what it was, and the installation stays as it is.
set -euo pipefail
B=gvp-backend
die() { echo "move.sh: $*" >&2; exit 1; }
[ $# = 0 ] || { sed -n '2,/^set /s/^# \{0,1\}//p' "$0" | sed '$d'; exit 2; }
[ "$(id -u)" != 0 ] || [ -n "${GVP_DESTDIR:-}" ] || die "run as the normal user, not as root"
[ -n "${DISPLAY:-}" ] || die "run it in a terminal of your desktop session"
read -r -a options < <(qvm-features $B gvpool-options 2> /dev/null) || die "Fata Morgana is not installed here, or a version without gvpool-options"
[ -z "$(qvm-features $B gvpool-packages 2> /dev/null || true)" ] || die "it is installed from packages already"
T=''
for ((i = 0; i < ${#options[@]}; i++)); do [ "${options[i]}" != --template ] || T=${options[i + 1]}; done
[ -n "$T" ] || die "the options do not name the template"
rpm -q arkenoi-qubes-repo > /dev/null || die "first, add the repository: add.sh FINGERPRINT $T"
in_t() { qvm-run --pass-io --no-gui -u root "$T" "export DEBIAN_FRONTEND=noninteractive; $1" < /dev/null; }
revisions() { qvm-volume info "$T:root" revisions; }

echo "Fata Morgana $(qvm-features $B gvpool-release 2> /dev/null || true) in $T, with ${options[*]}"
qvm-shutdown --wait "$T"
before=$(revisions)
changed=0
back() {
    [ $changed = 1 ] || return 0
    echo "== it failed; $T goes back to what it was" >&2
    qvm-shutdown --wait "$T" || qvm-kill "$T"
    if [ "$(revisions)" != "$before" ]; then qvm-volume revert "$T:root"
    else echo "there is no earlier state of $T; 'apt purge fata-morgana-backend' and the old bundle's install.sh bring it back" >&2; fi
}
trap back EXIT
in_t 'dpkg -s arkenoi-qubes-repo > /dev/null 2>&1' || die "first, add the repository: add.sh FINGERPRINT $T"
room=$(in_t 'df -m --output=avail /' | tail -n 1)
[ "$room" -gt 6000 ] || die "$T has only $room MiB free, and 6000 are needed"

echo "== $T: our package, then Tor Browser from the Tor Project; over Tor this can take a while"
changed=1
in_t 'apt-get -q update && apt-get -yq install --no-install-recommends fata-morgana-backend && fata-morgana-browser install'
said=$(in_t 'fata-morgana-browser status')
[[ $said =~ " installed "[0-9.]+"+"[^\ ]*" " ]] || die "Tor Browser did not get installed: $said"
qvm-shutdown --wait "$T"

echo "== dom0"
rpm -q fata-morgana-dom0 > /dev/null || sudo qubes-dom0-update -y fata-morgana-dom0
rpm -q fata-morgana-dom0
read -r -p "The next step closes all browsers of Fata Morgana. Go on? [y/N] " answer || true
[ "$answer" = y ] || die "nothing changed; run this again when it suits you"
changed=0
fata-morgana-setup "${options[@]}" --yes || die "this last step failed. $T has the new version already, so repeat it: fata-morgana-setup ${options[*]} --yes"
(systemd-cat -t gvpool-manager gvpool-manager < /dev/null > /dev/null 2>&1 &)
echo "Done: $(sed 's/.* installed \([^ ]*\)+.*/Tor Browser \1/' <<< "$said"). New versions now come with Qubes Update."
