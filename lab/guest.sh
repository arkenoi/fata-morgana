#!/bin/bash
export DEBIAN_FRONTEND=noninteractive LC_ALL=C
cat /etc/debian_version; uname -r
if [ "$(cat /share/what)" = cups ] ; then apt-get -q update >/dev/null ; bash /share/lab/cups.sh ; exit ; fi
apt-get -q update >/dev/null
apt-get -qy install --no-install-recommends network-manager wpasupplicant hostapd dnsmasq-base iw wireless-regdb openssl strace python3 rfkill \
    dbus polkitd sudo >/dev/null 2>&1 || echo "FAIL: apt"
systemctl disable --now hostapd wpa_supplicant 2>/dev/null
bash /share/lab/wifi.sh
