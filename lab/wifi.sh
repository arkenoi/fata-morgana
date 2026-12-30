#!/bin/bash
# WiFi against simulated radios: the same cases with Debian's own wpa_supplicant unit, then with Liteqube's drop-in.
LQ=/share/liteqube
P=/tmp/lab ; mkdir -p /tmp/lab ; cd /tmp/lab || exit 1
install -m 600 -o nobody /dev/null /run/lab-other
FAILS=0
ok()   { echo "PASS [$PHASE] $1" ; }
bad()  { echo "FAIL [$PHASE] $1" ; FAILS=$((FAILS+1)) ; }
want() { local D="$1" ; shift ; if "$@" >"$P/last" 2>&1 ; then ok "$D" ; else bad "$D" ; tail -5 "$P/last" ; fi ; }

### two radios, the access point in a network namespace of its own
modprobe mac80211_hwsim radios=2 ; sleep 2
STA=$(ls /sys/class/ieee80211/phy0/device/net) ; AP=$(ls /sys/class/ieee80211/phy1/device/net)
echo "station $STA, access point $AP"
ip netns add ap ; iw phy phy1 set netns name ap
N="ip netns exec ap"
$N ip link set lo up ; $N ip addr add 192.168.77.1/24 dev "$AP"

### certificates for 802.1X
mkdir -p /etc/lab ; cd /etc/lab || exit 1
openssl req -x509 -newkey rsa:2048 -nodes -days 30 -subj /CN=lab-ca -keyout ca.key -out ca.pem 2>/dev/null
for C in server client ; do
    openssl req -newkey rsa:2048 -nodes -subj /CN=$C -keyout $C.key -out $C.csr 2>/dev/null
    openssl x509 -req -in $C.csr -CA ca.pem -CAkey ca.key -CAcreateserial -days 30 -out $C.pem 2>/dev/null
done
chmod 644 ca.pem client.pem ; chmod 600 client.key ; cd /tmp/lab || exit 1
printf '* PEAP,TLS\n"u" MSCHAPV2 "p4ssword" [2]\n' >eap_users

ap_conf() {
    printf 'interface=%s\ndriver=nl80211\nssid=lab-%s\nhw_mode=g\nchannel=1\nctrl_interface=/run/hostapd-lab\n' "$AP" "$1"
    case "$1" in
        psk) printf 'wpa=2\nwpa_key_mgmt=WPA-PSK\nrsn_pairwise=CCMP\nwpa_passphrase=secretsecret\n' ;;
        sae) printf 'wpa=2\nwpa_key_mgmt=SAE\nrsn_pairwise=CCMP\nieee80211w=2\nsae_password=secretsecret\nsae_pwe=2\n' ;;
        eap) printf 'wpa=2\nwpa_key_mgmt=WPA-EAP\nrsn_pairwise=CCMP\nieee8021x=1\neap_server=1\neap_user_file=%s/eap_users\nca_cert=/etc/lab/ca.pem\nserver_cert=/etc/lab/server.pem\nprivate_key=/etc/lab/server.key\n' "$P" ;;
    esac
}
ap_start() {
    ap_stop
    ap_conf "$1" >"ap-$1.conf"
    $N hostapd -B -P "$P/hostapd.pid" -f "$P/hostapd.log" "$P/ap-$1.conf" >/dev/null || cat hostapd.log
    $N ip addr replace 192.168.77.1/24 dev "$AP"
    $N dnsmasq --conf-file=/dev/null --pid-file="$P/dnsmasq.pid" --interface="$AP" --bind-interfaces --dhcp-range=192.168.77.10,192.168.77.99 --port=0 --dhcp-leasefile="$P/leases"
}
ap_stop() {
    for F in hostapd dnsmasq ; do [ -e "$P/$F.pid" ] && kill "$(cat "$P/$F.pid")" 2>/dev/null ; done
    sleep 1 ; rm -f /tmp/lab/hostapd.pid /tmp/lab/dnsmasq.pid
}

### NetworkManager as Liteqube sets it up; the virtual machine's own uplink is not its business
mkdir -p /usr/lib/NetworkManager/conf.d
cp "$LQ/2.Network/default.net-dispvm/debian-core/usr/lib/NetworkManager/conf.d/30-liteqube.conf" /usr/lib/NetworkManager/conf.d/
sh "$LQ/2.Network/default.net-dispvm/debian-core/usr/lib/qubes/qubes-fix-nm-conf.sh"
printf '[keyfile]\nunmanaged-devices=interface-name:en*;interface-name:eth*\n[main]\nrc-manager=unmanaged\n' >/etc/NetworkManager/conf.d/99-lab.conf
mkdir -p -m 700 /run/liteqube ; echo secret >/run/liteqube/secret_key ; chmod 600 /run/liteqube/secret_key

con() { # name, ssid, key management part of the keyfile
    printf '[connection]\nid=%s\ntype=wifi\nautoconnect=false\n[wifi]\nssid=%s\n[ipv4]\nmethod=auto\n%s\n' "$1" "$2" "$3" >"/etc/NetworkManager/system-connections/$1.nmconnection"
    chmod 600 "/etc/NetworkManager/system-connections/$1.nmconnection"
}
con psk lab-psk $'[wifi-security]\nkey-mgmt=wpa-psk\npsk=secretsecret'
con sae lab-sae $'[wifi-security]\nkey-mgmt=sae\npsk=secretsecret'
con peap lab-eap $'[wifi-security]\nkey-mgmt=wpa-eap\n[802-1x]\neap=peap;\nidentity=u\nphase2-auth=mschapv2\npassword=p4ssword\nca-cert=/etc/lab/ca.pem'
con tls lab-eap $'[wifi-security]\nkey-mgmt=wpa-eap\n[802-1x]\neap=tls;\nidentity=u\nca-cert=/etc/lab/ca.pem\nclient-cert=/etc/lab/client.pem\nprivate-key=/etc/lab/client.key\nprivate-key-password-flags=4'

mkdir -p /rw/system-connections ; mv /etc/NetworkManager/system-connections/* /rw/system-connections/ ; mount --bind /rw/system-connections /etc/NetworkManager/system-connections
mv /etc/NetworkManager/system-connections/sae.nmconnection /run/liteqube/ ; ln -s /run/liteqube/sae.nmconnection /etc/NetworkManager/system-connections/sae.nmconnection

connect() { nmcli -w 45 c up "$1" && ping -c 2 -W 3 -I "$STA" 192.168.77.1 ; }
seen() { for _ in 1 2 3 4 5 6 ; do nmcli d wifi rescan ; sleep 3 ; nmcli -t -f ssid d wifi list --rescan no | grep -qx "$1" && return 0 ; done ; return 1 ; }
state_is() { for _ in $(seq 40) ; do nmcli -t -f device,state d | grep -qx "$STA:$1" && return 0 ; sleep 1 ; done ; nmcli d ; return 1 ; }

cases() {
    systemctl stop NetworkManager wpa_supplicant ; systemctl reset-failed ; systemctl start NetworkManager ; sleep 3
    want "wpa_supplicant started by NetworkManager over D-Bus" systemctl is-active wpa_supplicant
    ps -o user=,args= -C wpa_supplicant
    strace -f -o "$P/strace.$PHASE" -e status=failed -p "$(systemctl show -P MainPID wpa_supplicant)" 2>/dev/null &
    ap_start psk ; want "scan finds the network" seen lab-psk ; want "WPA2 password" connect psk
    want "radio off" sh -c "nmcli r wifi off ; sleep 2 ; rfkill list | grep -q 'Soft blocked: yes'"
    nmcli r wifi on ; sleep 2 ; ap_start psk ; seen lab-psk ; want "radio on again, connects" connect psk
    # the access point goes away and comes back
    nmcli c modify psk connection.autoconnect yes ; ap_stop ; want "loss of the access point is noticed" state_is disconnected
    ap_start psk ; want "reconnects by itself" state_is connected ; nmcli c modify psk connection.autoconnect no
    ap_start sae ; seen lab-sae ; want "WPA3" connect sae
    ap_start eap ; seen lab-eap ; want "802.1X, PEAP with a CA file" connect peap
    [ "$PHASE" != stock ] || want "802.1X, TLS, key file 0600 root" connect tls
    if getent group wpa_supplicant >/dev/null ; then
        chgrp wpa_supplicant /etc/lab/client.key ; chmod 640 /etc/lab/client.key
        want "802.1X, TLS, key file readable for group wpa_supplicant" connect tls
        chown root:root /etc/lab/client.key ; chmod 600 /etc/lab/client.key
    fi
    ap_start psk ; seen lab-psk ; connect psk >/dev/null 2>&1
    nmcli c modify psk connection.autoconnect yes
    kill -9 "$(systemctl show -P MainPID wpa_supplicant)" ; sleep 3
    [ "$PHASE" != stock ] || want "control socket for wpa_cli" wpa_cli -p /run/wpa_supplicant -i "$STA" ping ; want "comes back after a crash" systemctl is-active wpa_supplicant
    want "and connects again" state_is connected ; nmcli c modify psk connection.autoconnect no
    sleep 1
    echo "--- [$PHASE] refused calls:" ; grep -E 'EPERM|EACCES|EROFS' "$P/strace.$PHASE" | sed 's/^[0-9]* *//' | sort | uniq -c | sort -rn | head -20
    echo "--- [$PHASE] service log, warnings:" ; journalctl -b -u wpa_supplicant -u dbus --since "$SINCE" --no-pager -o cat | grep -i 'fail\|denied\|permission\|cannot\|error\|could not\|unknown' | sort | uniq -c | sort -rn | head -20
    systemd-analyze security wpa_supplicant --no-pager | tail -1
}

probe() { # what a program inside the unit's sandbox can still do
    U="${1:-wpa_supplicant}"
    mkdir -p "/run/systemd/system/$U.service.d"
    printf '[Unit]\nStartLimitIntervalSec=0\n[Service]\nType=oneshot\nRestart=no\nBusName=\nExecStart=\nExecStart=/bin/bash /share/lab/probe.sh\nStandardOutput=journal\n' >"/run/systemd/system/$U.service.d/99-probe.conf"
    systemctl stop $U ; rmmod dummy 2>/dev/null ; systemctl daemon-reload ; systemctl start $U
    echo "--- [$PHASE] from inside $U:" ; journalctl -b -u $U -n 60 --no-pager -o cat | grep '^probe:'
    rm "/run/systemd/system/$U.service.d/99-probe.conf" ; systemctl daemon-reload
}

nm_cases() { # what NetworkManager does itself, with Liteqube's dispatcher script and stand-ins for Qubes' tools
    printf '#!/bin/sh\necho "$@" >>/run/qubesdb.log\n' >/usr/bin/qubesdb-write ; chmod 755 /usr/bin/qubesdb-write
    mkdir -p /usr/lib/qubes ; printf '#!/bin/sh\necho dnat >>/run/qubesdb.log\n' >/usr/lib/qubes/qubes-setup-dnat-to-ns ; chmod 755 /usr/lib/qubes/qubes-setup-dnat-to-ns
    install -m 755 "$LQ/2.Network/default.net-dispvm/debian-core/usr/lib/NetworkManager/dispatcher.d/30-liteqube" /usr/lib/NetworkManager/dispatcher.d/
    mv /etc/NetworkManager/conf.d/99-lab.conf /tmp/lab/99-lab.conf.old
    printf '[keyfile]\nunmanaged-devices=interface-name:en*;interface-name:eth*;interface-name:vapp*\n' >/etc/NetworkManager/conf.d/99-lab.conf
    # resolv.conf as core-net's rc.local leaves it
    mv /etc/resolv.conf /tmp/lab/resolv.conf.old 2>/dev/null ; ln -sf /run/resolv.conf /etc/resolv.conf ; ln -sf /run/NetworkManager/resolv.conf /run/resolv.conf
    # a wired network with IPv6 announcements, for DHCP and router advertisements
    ip link add vsta type veth peer name vap ; ip link set vap netns ap ; $N ip addr add 192.168.78.1/24 dev vap ; $N ip addr add fd78::1/64 dev vap ; $N ip link set vap up
    $N dnsmasq --conf-file=/dev/null --pid-file=/tmp/lab/wired.pid --interface=vap --bind-interfaces --port=0 --dhcp-range=192.168.78.10,192.168.78.99 --dhcp-option=6,192.168.78.1 --enable-ra --dhcp-range=fd78::,ra-stateless --dhcp-leasefile=/tmp/lab/wired.leases
    systemctl restart NetworkManager ; sleep 3
    strace -f -o "$P/strace-nm" -e status=failed -p "$(systemctl show -P MainPID NetworkManager)" 2>/dev/null &
    nmcli d set vsta managed yes
    want "a new connection is saved" sh -c 'nmcli c add type ethernet ifname vsta con-name wired ipv4.may-fail no && ls /etc/NetworkManager/system-connections/wired.nmconnection'
    want "wired DHCP" sh -c 'nmcli -w 30 c up wired && ping -c 1 -W 3 192.168.78.1'
    want "IPv6 address from the router's announcement" sh -c 'for _ in 1 2 3 4 5 6 7 8 9 10 ; do ip -6 addr show dev vsta | grep -q fd78: && exit 0 ; sleep 1 ; done ; ip addr show dev vsta ; exit 1'
    want "DNS server reaches resolv.conf" grep 192.168.78.1 /etc/resolv.conf ; ls -l /etc/resolv.conf /run/resolv.conf
    sleep 2 ; want "dispatcher script runs" grep -q 'qubes-netvm-external-ip.*192.168.78' /run/qubesdb.log
    want "WiFi beside it" sh -c "nmcli c up psk || { sleep 5 ; nmcli c up psk ; }"
    want "a connection is deleted" sh -c 'nmcli c delete wired && ! ls /etc/NetworkManager/system-connections/wired.nmconnection'
    want "stable MAC address, not the card's own" sh -c "! ip link show $STA | grep -q 'ether 02:00:00:00:00:00'"
    nmcli -w 5 g hostname >/dev/null
    want "NetworkManager restarts" sh -c 'systemctl restart NetworkManager ; sleep 2 ; systemctl is-active NetworkManager'
    echo "--- [$PHASE] refused calls of NetworkManager:" ; grep -E 'EPERM|EACCES|EROFS' "$P/strace-nm" | sed 's/^[0-9]* *//' | sort | uniq -c | sort -rn | head -20
    echo "--- [$PHASE] NetworkManager, warnings:" ; journalctl -b -u NetworkManager -u NetworkManager-dispatcher --since "$SINCE" --no-pager -o cat | grep '<warn>\|<error>\|denied\|not permitted\|Read-only' | sed 's/\[[0-9.]*\]//' | sort | uniq -c | sort -rn | head -20
    systemd-analyze security NetworkManager --no-pager | tail -1
}

PHASE=stock ; SINCE="$(date '+%F %T')"
if [ "$(cat /share/what)" = stock ] ; then
    systemctl cat wpa_supplicant ; cat /usr/share/polkit-1/rules.d/*NetworkManager* ; ls -l /etc/wpa_supplicant /dev/rfkill
    cases ; nm_cases ; probe ; probe NetworkManager ; echo "failures: $FAILS" ; exit "$FAILS"
fi

PHASE=try
if [ "$(cat /share/what)" = try ] ; then . /share/lab/try.sh ; fi
PHASE=stock

### install the files as push_from_dir does, then post-install.sh, as apt and upgrade.sh do
cd "$LQ/2.Network/default.first" || exit 1
while IFS=$'\t' read -r MODE OWNER GROUP FILE ; do
    case "$FILE" in *wpa*|*NetworkManager.service.d*) ;; *) continue ;; esac
    T="${FILE#./debian-core}" ; echo "installing $T"
    if [ -d "$FILE" ] ; then mkdir "$T" ; else cp "$FILE" "$T" ; fi
    chown "$OWNER:$GROUP" "$T" ; U=${MODE:1:3} G=${MODE:4:3} O=${MODE:7:3} ; chmod "u=${U//-/},g=${G//-/},o=${O//-/}" "$T"
done <permissions
cd /tmp/lab || exit 1
mkdir -p /etc/protect/template.ALL/home/user/.config/autostart
cp "$LQ/1.Base/default/debian-core/root/post-install.sh" /root/ ; /root/post-install.sh >/dev/null 2>&1
want "user is there" getent passwd wpa_supplicant
systemctl daemon-reload ; systemctl reload dbus
systemd-analyze verify wpa_supplicant.service 2>&1 | grep -i wpa
systemctl show wpa_supplicant -p User -p DropInPaths

PHASE=restricted
if [ "$(cat /share/what)" = nm ] ; then
    PHASE=nm
    systemctl show NetworkManager -p DropInPaths
    systemctl daemon-reload ; systemd-analyze verify NetworkManager.service 2>&1 | grep -i networkmanager
fi
SINCE="$(date '+%F %T')" ; cases ; nm_cases ; probe ; probe NetworkManager
ap_stop ; systemctl stop NetworkManager
echo "failures: $FAILS"
[ "$FAILS" = 0 ]
