#!/bin/bash
# The SSH VPN's script with a real SSH server; stand-ins for Qubes, systemd and the firewall
apt-get install -yq --no-install-recommends openssh-server openssh-client iproute2 procps curl python3 >/dev/null 2>&1
LITEQUBE=$(sed -n 's/^VPN=//p' lab-rdp/ref) ; export LITEQUBE
sed 's/^\. lab-rdp\/ref$//' lab-rdp/common.sh >/tmp/common.sh ; . /tmp/common.sh
install -m 755 /lq/4.VPN/default/debian-core/etc/protect/template.core-vpn/usrlocal/bin/liteqube-vpn /usr/local/bin/
stub sudo 'shift 2 ; exec runuser -u user -- env HOME=/home/user "$@"'
stub systemctl 'echo "systemctl $*" >>/tmp/messages' ; stub nft 'cat >/dev/null </dev/null' ; stub killall ':'
sed -i 's/core-rdp/core-vpn/' /usr/bin/qrexec-client-vm
mkdir -p /run/sshd /srv ; for S in good evil ; do ssh-keygen -q -t ed25519 -N '' -f /srv/$S ; done
runuser -u user -- ssh-keygen -q -t ed25519 -N '' -f /home/user/.ssh/id_ed25519 ; mkdir -p /home/remote/.ssh ; cp /home/user/.ssh/id_ed25519.pub /home/remote/.ssh/authorized_keys ; chown -R remote /home/remote/.ssh ; usermod -p "*" remote
sshd_on() { [ -e /run/lab-sshd.pid ] && kill "$(cat /run/lab-sshd.pid)" && sleep 1 ; printf 'Port 2222\nPidFile /run/lab-sshd.pid\nUsePAM no\nStrictModes no\nHostKey /srv/%s\n' $1 >/srv/cfg ; /usr/sbin/sshd -f /srv/cfg -E /tmp/sshd.log ; sleep 1 ; }
mkdir -p /srv/www ; echo "through the tunnel" >/srv/www/index.html ; python3 -m http.server -b 127.0.0.2 -d /srv/www 8080 >/dev/null 2>&1 &
P=ssh:remote:localhost:2222
start() { reset ; timeout ${1:-20} liteqube-vpn start $P >/tmp/out 2>&1 ; R=$? ; cat /tmp/zenity /tmp/messages >>/tmp/out ; }
tunnel() { curl -s -m 5 --socks5 127.0.0.1:1080 http://127.0.0.2:8080/ | grep -q 'through the tunnel' ; }
up() { reset ; liteqube-vpn start $P >/tmp/out 2>&1 & for _ in $(seq 16) ; do sleep 1 ; grep -q VPN+connected /tmp/messages && break ; done ; }
sshd_on good
no_ ; start ; want "a no ends with 3, so systemd does not try again" test $R = 3 ; want "asks about the server" grep -q 'core-vpn connects to the SSH server localhost:2222 for the first time' /tmp/zenity
echo 1 >/tmp/noscreen ; yes_ ; start ; want "nobody logged in: ends with 1, so it tries again" test $R = 1 ; rm /tmp/noscreen
up ; want "a yes brings the tunnel up" tunnel ; cat $KNOWN
liteqube-vpn stop $P >/dev/null 2>&1 ; sleep 1 ; want "stop ends the tunnel" sh -c '! ss -Hntl "sport = :1080" | grep -q .'
sleep 3 ; up ; want "the second time" tunnel ; want "without a question" test ! -s /tmp/zenity
liteqube-vpn stop $P >/dev/null 2>&1 ; sleep 4
sshd_on evil ; start ; want "another key ends with 3" test $R = 3 ; want "with a message" grep -q 'has changed' /tmp/zenity ; want "and no tunnel" sh -c '! ss -Hntl "sport = :1080" | grep -q .'
kill "$(cat /run/lab-sshd.pid)" ; sleep 1 ; start ; want "server away: ends with 1, so it tries again" test $R = 1 ; want "without a question" test ! -s /tmp/zenity
echo "failures: $FAILS" ; [ $FAILS = 0 ]
