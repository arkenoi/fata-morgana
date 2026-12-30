#!/bin/bash
# In the virtual machine: the calls run as "user", as qrexec starts them in core-net, against real NetworkManager.
export DEBIAN_FRONTEND=noninteractive LC_ALL=C
apt-get -q update >/dev/null
apt-get -qy install --no-install-recommends network-manager wpasupplicant hostapd dnsmasq-base iw wireless-regdb rfkill polkitd sudo >/dev/null 2>&1 || echo "FAIL: apt"
systemctl disable --now hostapd wpa_supplicant 2>/dev/null
RPC=/share/liteqube/2.Network/default.first/debian-core/etc/qubes-rpc
mkdir -p /etc/qubes-rpc /tmp/lab ; install -m 755 $RPC/liteqube.* /etc/qubes-rpc/ ; cd /tmp/lab || exit 1
useradd -m user ; echo 'user ALL=(ALL) NOPASSWD: ALL' >/etc/sudoers.d/user
printf '#!/bin/sh\necho "$*" >>/tmp/lab/signals\n' >/usr/bin/qrexec-client-vm ; chmod 755 /usr/bin/qrexec-client-vm ; touch signals ; chmod 666 signals
rpc() { local S=$1 ; shift ; sudo -u user env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin "/etc/qubes-rpc/liteqube.$S" "${1-}" ; }
FAILS=0
want() { local D="$1" ; shift ; if "$@" >last 2>&1 ; then echo "PASS $D" ; else echo "FAIL $D" ; tail -5 last ; FAILS=$((FAILS+1)) ; fi ; }
not() { ! "$@" ; }

modprobe mac80211_hwsim radios=4 ; sleep 2
ip netns add ap
hexname() { printf '%s' "$1" | od -An -v -tx1 | tr -d ' \n' ; }
ap() { # radio, network name, lines for hostapd: an access point with DHCP
    local D ; D=$(ls "/sys/class/ieee80211/phy$1/device/net")
    iw phy "phy$1" set netns name ap
    ip netns exec ap ip addr add "192.168.7$1.1/24" dev "$D"
    printf 'interface=%s\ndriver=nl80211\nssid2=%s\nhw_mode=g\nchannel=%s\n%b' "$D" "$(hexname "$2")" "$((1 + 5 * ($1 - 1)))" "$3" >"ap$1.conf"
    ip netns exec ap hostapd -B "ap$1.conf" >/dev/null || cat "ap$1.conf"
    ip netns exec ap ip addr replace "192.168.7$1.1/24" dev "$D"
    ip netns exec ap dnsmasq --conf-file=/dev/null --pid-file="/tmp/lab/dns$1" --interface="$D" --bind-interfaces --dhcp-range="192.168.7$1.10,192.168.7$1.99" --port=0 --dhcp-leasefile="/tmp/lab/leases$1"
}
systemctl stop NetworkManager
ap 1 'Home net' 'wpa=2\nwpa_key_mgmt=WPA-PSK\nrsn_pairwise=CCMP\nwpa_passphrase=secretsecret\n'
SPECIAL='Caf\é : Мир'
printf 'wpa=2\nwpa_key_mgmt=SAE\nrsn_pairwise=CCMP\nieee80211w=2\nsae_password=a\\b c; d=#"$x \nsae_pwe=2\n' >sae.txt
ap 2 "$SPECIAL" '' ; pkill -f ap2.conf ; sleep 1 ; cat sae.txt >>ap2.conf ; ip netns exec ap hostapd -B ap2.conf >/dev/null
ap 3 'Open one' ''
printf '[keyfile]\nunmanaged-devices=interface-name:en*;interface-name:eth*\n' >/etc/NetworkManager/conf.d/99-lab.conf
printf '[connection]\nid=Home net\nuuid=11111111-2222-3333-4444-555555555555\ntype=wifi\nautoconnect=false\n[wifi]\nssid=Home net\n[wifi-security]\nkey-mgmt=wpa-psk\npsk=secretsecret\n' >/etc/NetworkManager/system-connections/home.nmconnection
chmod 600 /etc/NetworkManager/system-connections/*
systemctl start NetworkManager ; sleep 5 ; nmcli d wifi rescan ; sleep 6
nmcli d wifi list ; nmcli --version
list() { rpc WifiList | tee list ; }
list
want "saved network, WPA2" grep -Eq "^$(hexname 'Home net') [0-9]+ wpa-psk 11111111-2222-3333-4444-555555555555 no$" list
want "special name, WPA3" grep -Eq "^$(hexname "$SPECIAL") [0-9]+ sae - no$" list
want "open network" grep -Eq "^$(hexname 'Open one') [0-9]+ open - no$" list
want "connects to the saved network" rpc WifiConnect 11111111-2222-3333-4444-555555555555
list
want "is in use now" grep -Eq " 11111111-2222-3333-4444-555555555555 yes$" list
want "address from the access point" sh -c 'ip -4 addr | grep 192.168.71.'
: >signals ; rpc WifiMonitor ; cat signals ; want "WifiMonitor names it" grep -q 'SignalWifi+AP-Home net' signals ; want "and its signal" grep -Eq 'SI-[1-9][0-9]*$' signals
OTHER=$(nmcli -t -f UUID,TYPE c show | grep -v 802-11 | head -1 | cut -d: -f1)
want "not to a connection that is no WiFi ($OTHER)" not rpc WifiConnect "$OTHER"
for BAD in "" "Home net" "." "11111111-2222-3333-4444-55555555555." "--help" ; do want "not to '$BAD'" not rpc WifiConnect "$BAD" ; done

: >signals ; timeout 5 sh /share/liteqube/2.Network/default.first/debian-core/etc/protect/template.core-net/usrlocal/bin/liteqube-wifi-monitor-state >/dev/null 2>&1 ; cat signals
want "the monitor service names it, too" grep -q 'SignalWifi+AP-Home net' signals ; want "as connected" grep -q 'ST-100' signals
nmcli c down uuid 11111111-2222-3333-4444-555555555555 >/dev/null ; sleep 2 ; : >signals ; rpc WifiMonitor ; want "not connected" grep -q 'ST-0' signals ; want "no other state" not grep -q 'ST-100' signals

add() { printf '%s\n%s\n%s\n' "$1" "$2" "$3" | rpc WifiAdd ; }
want "new network, WPA3, special password" add "$(hexname "$SPECIAL")" sae 'a\b c; d=#"$x '
nmcli -t -f NAME,TYPE,STATE c show ; list
want "is saved and in use" grep -Eq "^$(hexname "$SPECIAL") [0-9]+ sae [0-9a-f-]{36} yes$" list
want "in memory only, for root only" sh -c 'ls -l /run/NetworkManager/system-connections/*.nmconnection | grep -q "^-rw------- 1 root root" && [ "$(ls /etc/NetworkManager/system-connections | wc -l)" = 1 ]'
N=$(nmcli -t c show | wc -l)
want "wrong password fails" not add "$(hexname 'Home net')" wpa-psk 'wrongwrong'
want "and leaves nothing behind" [ "$(nmcli -t c show | wc -l)" = "$N" ]
want "open network" add "$(hexname 'Open one')" open ''
want "password too short" not add "$(hexname 'Home net')" wpa-psk 'short'
want "no name" not add "" open ''
want "name with other characters" not add '41
psk=x' open ''
want "name with a line break, in its title" sh -c "! printf '%s\n%s\n\n' 410a5b785d0a42 open | sudo -u user /etc/qubes-rpc/liteqube.WifiAdd"
journalctl -u NetworkManager --no-pager -o cat | grep -i 'keyfile.*\(warn\|error\|invalid\)' | tail
rpc WifiSetState off ; sleep 2 ; nmcli r ; want "WiFi off" [ "$(nmcli r wifi)" = disabled ]
: >signals ; rpc WifiMonitor ; want "WifiMonitor says so" grep -q 'EN-0' signals ; want "no networks then" [ -z "$(rpc WifiList)" ]
rpc WifiSetState on ; sleep 2 ; want "WiFi on" [ "$(nmcli r wifi)" = enabled ]
echo "failures: $FAILS" ; exit "$FAILS"
