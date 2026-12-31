#!/bin/bash
# Tests the packages of pkg/packages.sh with the real Tor Browser, the Tor
# Project's servers and the updater of Qubes itself, without Qubes:
#
#   packages.sh PACKAGES-DIR QUBES-SOURCES        what pkg/packages.sh has made
#
# QUBES-SOURCES has qubes-core-admin-linux and qubes-core-agent-linux. The
# template is a container with Debian and systemd that has no network but, as a
# template, a proxy at 127.0.0.1:8082 which only passes on https. dom0 is one
# with Fedora, for the rpm. Needs root, docker and tinyproxy.
# Takes about 25 minutes.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
P=$(realpath "$1") Q=$(realpath "$2") W=$(mktemp -d)
cat > "$W/Dockerfile" <<'D'
FROM debian:trixie
RUN apt-get update -q && apt-get install -yq --no-install-recommends systemd systemd-sysv dbus python3-apt python3-pip socat ca-certificates python3-requests >/dev/null
# what a template has from Qubes, as far as it matters here
RUN mkdir -p /s/DEBIAN /s/usr/bin /s/usr/lib/qubes /s/etc/apt/apt.conf.d \
 && printf 'Package: qubes-core-qrexec\nVersion: 4.3.15\nArchitecture: all\nMaintainer: x\nDescription: stand-in\n' > /s/DEBIAN/control \
 && printf '#!/bin/sh\n[ "$2" != qubes.NotifyUpdates ] || "/bin/sh" -c "$5" >> /var/log/told-dom0\n' > /s/usr/lib/qubes/qrexec-client-vm \
 && printf '#!/bin/sh\ncat "/qubesdb$1" 2>/dev/null\n' > /s/usr/bin/qubesdb-read \
 && printf 'Acquire::http::Proxy "http://127.0.0.1:8082/";\nAcquire::https::Proxy "http://127.0.0.1:8082/";\n' > /s/etc/apt/apt.conf.d/01qubes-proxy \
 && chmod 755 /s/usr/lib/qubes/qrexec-client-vm /s/usr/bin/qubesdb-read && dpkg-deb -b /s /q.deb && dpkg -i /q.deb && groupadd -f qubes \
 && sed -i 's,http://deb.debian.org,https://deb.debian.org,' /etc/apt/sources.list.d/debian.sources
CMD ["/sbin/init"]
D
# the names of what our packages need, against Debian's and Qubes' own repositories
docker run --rm -v "$P:/packages:ro" debian:trixie sh -c 'set -e
    apt-get update -q > /dev/null; apt-get install -yq --no-install-recommends ca-certificates > /dev/null 2>&1
    printf "Types: deb\nURIs: https://deb.qubes-os.org/r4.3/vm\nSuites: trixie\nComponents: main\nTrusted: yes\n" > /etc/apt/sources.list.d/qubes.sources
    apt-get update -q > /dev/null
    apt-get install -s --no-install-recommends /packages/fata-morgana-backend_*.deb > /tmp/s 2>&1 || { cat /tmp/s; exit 1; }
    grep "^Inst \(qubes\|fata\)" /tmp/s
    dpkg-deb -x /packages/fata-morgana-backend_*.deb /tmp/x
    apt-get satisfy -s --no-install-recommends "$(sed -n "s/^Depends: \(.*\), fata-morgana-backend\$/\1/p" /tmp/x/usr/lib/fata-morgana/fata-morgana-browser)" > /tmp/s 2>&1 || { cat /tmp/s; exit 1; }
    grep "^Inst qubes" /tmp/s
    echo "ok   Debian and Qubes have all that our packages need"'
# Ubuntu's rule against sandboxes that programs make for themselves; neither Debian nor Qubes' kernels have it
sysctl -q -w kernel.apparmor_restrict_unprivileged_userns=0 2> /dev/null || true
docker build -q -t fm-template "$W" > /dev/null
docker network create --internal fm-inside > /dev/null
gate=$(docker network inspect -f '{{(index .IPAM.Config 0).Gateway}}' fm-inside)
end() {
    docker rm -f fm-template > /dev/null 2>&1 || true
    docker volume rm fm-state > /dev/null 2>&1 || true
    docker network rm fm-inside > /dev/null 2>&1 || true
    [ ! -s "$W/tp.pid" ] || kill "$(cat "$W/tp.pid")" || true
    rm -rf "$W"
}
trap end EXIT
printf 'Port 8082\nListen %s\nTimeout 600\nAllow 0.0.0.0/0\nConnectPort 443\nPidFile "%s/tp.pid"\nLogFile "%s/tp.log"\nMaxClients 50\n' "$gate" "$W" "$W" > "$W/tp.conf"
touch "$W/tp.log"; chmod -R a+rwX "$W"
tinyproxy -c "$W/tp.conf"
docker run -d --name fm-template --privileged --cgroupns=private --network fm-inside --tmpfs /run --tmpfs /tmp:exec -v fm-state:/var/lib/fata-morgana \
    -v "$P:/packages:ro" -v "$Q:/qubes:ro" -v "$HERE:/test:ro" fm-template > /dev/null
sleep 5
docker exec fm-template systemd-run -q --unit proxy socat TCP-LISTEN:8082,bind=127.0.0.1,fork,reuseaddr "TCP:$gate:8082"
rc=0
docker exec fm-template bash /test/packages-template.sh || rc=$?
echo "== what went through the proxy"
grep -o 'CONNECT [^ ]*' "$W/tp.log" | sort | uniq -c || true
if [ "$rc" != 0 ]; then
    docker exec fm-template sh -c 'tail -n 150 /var/lib/fata-morgana/log' || true
    exit "$rc"
fi
