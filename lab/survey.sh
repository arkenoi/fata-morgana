#!/bin/bash
# What Debian's units look like, to plan the next services
apt-get -qy install --no-install-recommends tor cups cups-browsed pcscd usbguard tinyproxy redsocks dnscrypt-proxy openvpn msmtp getmail6 htpdate >/dev/null 2>&1 || echo "apt: some failed"
for U in NetworkManager NetworkManager-dispatcher tor@default cups cups-browsed pcscd usbguard tinyproxy redsocks dnscrypt-proxy htpdate openvpn@ ; do
    echo "##### ${U}"
    systemctl cat "${U}.service" 2>&1 | grep -v '^#\|^$'
done
systemd-analyze security --no-pager 2>/dev/null | grep -E 'NetworkManager|tor|cups|pcscd|usbguard|tinyproxy|redsocks|dnscrypt|htpdate|wpa'
cat /usr/share/dbus-1/system.d/wpa_supplicant.conf
dpkg-query -W network-manager wpasupplicant systemd tor cups pcscd usbguard
