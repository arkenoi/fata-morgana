#!/bin/bash
# The part of packages.sh that runs in the template.
set -euo pipefail
S=/var/lib/fata-morgana F=/usr/bin/fata-morgana-browser number=$(ls /packages/deb/fata-morgana-backend_*.deb | grep -o '_20[0-9]*' | tr -d _)
export DEBIAN_FRONTEND=noninteractive
n=0
check() { local what=$1; shift; if "$@"; then n=$((n + 1)); echo "ok   $what"; else echo "FAIL $what"; echo "status: $($F status)"; cat "$S/failed" 2> /dev/null || true; exit 1; fi; }
status() { echo "     $($F status)"; [[ "$($F status)" == $1 ]]; }
told() { [ "$(tail -n 1 /var/log/told-dom0)" = "$1" ]; }
updater() { mkdir -p /run/qubes-update; cp -r /qubes/qubes-core-admin-linux/vmupdate/agent /run/qubes-update/; (cd /run/qubes-update/agent && python3 entrypoint.py --show-output --no-cleanup "$@") > /tmp/updater 2>&1; }
notify() { /usr/lib/qubes/upgrades-status-notify > /tmp/notify 2>&1; }
mkdir -p /run/qubes /qubesdb/vm-config
touch /run/qubes/persistent-full
install -m 0755 /qubes/qubes-core-agent-linux/package-managers/upgrades-{status-notify,installed-check} /usr/lib/qubes/
proto=$(dpkg-deb --fsys-tarfile /packages/deb/fata-morgana-backend_*.deb | tar -xO ./usr/lib/fata-morgana/protocol)
echo "$proto" > /qubesdb/vm-config/gvp-protocol
today=$(date +%F)

echo "== our package, from a signed repository"
printf 'Types: deb\nURIs: file:/packages/deb\nSuites: ./\nSigned-By: /packages/key.asc\n' > /etc/apt/sources.list.d/kit.sources
apt-get -q update > /tmp/apt 2>&1
apt-get -yq install --no-install-recommends fata-morgana-backend >> /tmp/apt 2>&1 || { tail -n 30 /tmp/apt; exit 1; }
rm /etc/apt/sources.list.d/kit.sources
sed -i 's,^URIs: .*,URIs: file:/packages/deb,' /etc/apt/sources.list.d/fata-morgana.sources     # where it will be is not decided
check "installed, without a browser" status "fata-morgana-browser 1 installed none newest none checked never now current protocol 0"

echo "== the version before the current one, as if it were that time"
now=$(curl -sf -x http://127.0.0.1:8082 https://aus1.torproject.org/torbrowser/update_3/release/download-linux-x86_64.json | python3 -c 'import json, sys; print(json.load(sys.stdin)["version"])')
before=${BEFORE:-$(python3 -c 'import sys; v = sys.argv[1].split("."); v[-1] = str(int(v[-1]) - 1); print(".".join(v))' "$now")}
says() { echo "{\"version\": \"$1\"}" > /tmp/says; export FMB_CURRENT=file:///tmp/says FMB_PROTO==https,file; }
says "$before"
t=$SECONDS
FMB_DIST=https://archive.torproject.org/tor-package-archive/torbrowser $F install > /tmp/apt 2>&1 || true
grep "^Fata Morgana" /tmp/apt || tail -n 30 /tmp/apt
check "Tor Browser $before installed, after $((SECONDS - t)) s" status "fata-morgana-browser 1 installed $before+$number newest $before checked * now current protocol $proto"
du -sh $S /usr/lib/gvpool /usr/lib/fata-morgana
check "its files are in place" test -s /usr/lib/gvpool/root.erofs -a -L /etc/qubes-rpc/gvp.Display -a -e /etc/systemd/system/multi-user.target.wants/gvpool.service
unset FMB_CURRENT FMB_PROTO

echo "== Qubes Update, with the Tor Project's own answer"
t=$SECONDS
notify
grep "^Fata Morgana" /tmp/notify || tail -n 30 /tmp/notify
check "the daily look finds $now, after $((SECONDS - t)) s" status "fata-morgana-browser 1 installed $before+$number newest $now checked * now ready protocol $proto"
check "dom0 is told that there is an update" told 1
t=$SECONDS
updater
check "Qubes' updater installs it, after $((SECONDS - t)) s" status "fata-morgana-browser 1 installed $now+$number newest $now checked $today now current protocol $proto"
grep -i "fata-morgana" /tmp/updater || true
check "dom0 is told that there is no other" told 0
check "nothing of it is left behind but its download" test -z "$(ls $S/repo/*.deb 2> /dev/null)" -a ! -e $S/work

echo "== what must not get in"
have="installed $now+$number"
refused() {     # NAME WORDS [refresh's options]
    $F refresh "${@:3}" > /tmp/said 2>&1 || { echo "refresh failed"; exit 1; }
    sed 's/^/     /' /tmp/said
    check "$1" grep -q "$2" /tmp/said
    check "  and $now stays" status "fata-morgana-browser 1 $have *"
    check "  with nothing on offer" test -z "$(ls $S/repo/*.deb 2> /dev/null)"
}
says "$before"
refused "a server that says an older version is the current one" "is installed already"
next=$now.1
mkdir -p "/tmp/dist/$next"
from=$S/dl/tor-browser-linux-x86_64-$now.tar.xz to=/tmp/dist/$next/tor-browser-linux-x86_64-$next.tar.xz
export FMB_DIST=file:///tmp/dist
says "$next"
refused "a version that is not there" "could not be fetched"
refused "  the same within the next hours" "failed here less than"
cp "$from" "$to"; cp "$from.asc" "$to.asc"
refused "an old version under a new name" "is $now" --again
printf x | dd of="$to" bs=1 seek=50000000 conv=notrunc 2> /dev/null
rm -f $S/dl/tor-browser-*-"$next"*
refused "a changed file" "SIGNATURE" --again
unset FMB_DIST
says x
refused "an answer that is none" "could not be asked"
check "  what failed before is not forgotten" status "* now failed *"
FMB_PROTO==https FMB_CURRENT=http://127.0.0.1/x refused "no network" "could not be asked"
check "  apt goes on without it" env FMB_CURRENT=https://nothing.invalid/x apt-get -q update
says "$now"
mv /usr/lib/fata-morgana/number /tmp/number; echo $((number + 1)) > /usr/lib/fata-morgana/number
echo $((proto + 1)) > /tmp/p; cp /usr/lib/fata-morgana/protocol /tmp/protocol; cp /tmp/p /usr/lib/fata-morgana/protocol
refused "a kit that dom0's part does not understand yet" "update dom0 first"
cp /tmp/protocol /usr/lib/fata-morgana/protocol
mv /usr/lib/fata-morgana/try.sh /tmp/try.sh; printf '#!/bin/sh\nexit 1\n' > /usr/lib/fata-morgana/try.sh; chmod 755 /usr/lib/fata-morgana/try.sh
refused "a new kit with which the browser does not work" "does not work here yet"
check "  dom0 hears of that" status "* now failed *"
mv /tmp/number /usr/lib/fata-morgana/number; mv /tmp/try.sh /usr/lib/fata-morgana/try.sh
$F refresh
check "all is well again" status "fata-morgana-browser 1 $have newest $now checked $today now current protocol $proto"
rm /run/qubes/persistent-full
says "$next"
check "in a qube that is based on the template it does nothing" test -z "$($F refresh 2>&1)"

echo "== removal"
umount $S        # a volume here, since docker's own file system cannot be a part of an overlay
$F prepare; touch $S/dl/x
apt-get -yq purge fata-morgana-backend > /tmp/apt 2>&1 || { tail -n 30 /tmp/apt; exit 1; }
check "nothing is left" test ! -e /usr/lib/gvpool -a ! -e /usr/lib/fata-morgana -a ! -e /etc/qubes-rpc/gvp.Display -a -z "$(ls -A $S 2> /dev/null)" -a ! -e /etc/apt/apt.conf.d/50fata-morgana
check "apt works" apt-get -q update
echo "all $n checks passed"
