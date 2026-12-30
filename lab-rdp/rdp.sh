#!/bin/bash
apt-get install -yq --no-install-recommends freerdp3-x11 freerdp3-shadow-x11 winpr3-utils xvfb xauth xrdp openssl openssh-server openssh-client python3 procps pulseaudio pulseaudio-utils >/dev/null 2>&1 || echo "apt failed"
. lab-rdp/common.sh
Xvfb :9 -ac -screen 0 1024x768x24 >/dev/null 2>&1 & Xvfb :8 -ac -screen 0 800x600x24 >/dev/null 2>&1 & export DISPLAY=:9 ; sleep 1
install -d -o user -m 700 /run/user/1000 ; runuser -u user -- env HOME=/home/user XDG_RUNTIME_DIR=/run/user/1000 pulseaudio -n --daemonize=yes --exit-idle-time=-1 -L module-null-sink -L module-native-protocol-unix ; sleep 1 ; runuser -u user -- env XDG_RUNTIME_DIR=/run/user/1000 pactl info | grep 'Server Name\|Default S'
mkdir -p /home/user/tmp ; chown user /home/user/tmp
# the real client, stopped after 8 seconds: 124 means that it was still connected
mv /usr/bin/xfreerdp3 /usr/bin/xfreerdp3.real
stub xfreerdp3 'timeout 8 xfreerdp3.real "$@" >/tmp/client.log 2>&1 ; echo "client: $?" >>/tmp/messages' ; touch /tmp/client.log ; chmod 666 /tmp/client.log
winpr-hash3 -u remote -p p4ss -f sam >/tmp/sam
server() { # good or evil: each has a home, so a certificate, of its own
    [ -n "${SHADOW:-}" ] && kill "$SHADOW" ; sleep 1 ; mkdir -p /srv/$1
    HOME=/srv/$1 DISPLAY=:8 freerdp-shadow-cli3 /port:3390 /sam-file:/tmp/sam /sec:nla >/tmp/shadow.log 2>&1 & SHADOW=$! ; sleep 4
}
connected() { grep -q 'client: 124' /tmp/messages ; }
noclient() { ! grep -q client: /tmp/messages ; }
C="rdp remote@127.0.0.1:3390"
server good
no_ ; remote $C ; want "first connection asks" grep -q 'RDP server 127.0.0.1:3390 for the first time' /tmp/zenity ; cat /tmp/zenity
want "a no does not connect" noclient ; want "and is not remembered" test ! -e $KNOWN
yes_ ; remote $C ; want "a yes connects" connected ; tail -5 /tmp/client.log ; cat $KNOWN
CRT=$(find /srv/good -name '*.crt' | head -1) ; want "the fingerprint is the certificate's" grep -qi "$(openssl x509 -in "$CRT" -noout -fingerprint -sha256 | cut -d= -f2 | tr -d :)" $KNOWN
remote $C ; want "the second time connects" connected ; want "without a question" test ! -s /tmp/zenity
LAB_PASSWORD=wrong remote $C ; want "a wrong password does not connect" sh -c 'grep -q client: /tmp/messages && ! grep -q "client: 124" /tmp/messages'
echo "=== the certificate changes between the look and the connection"
cp /usr/local/bin/liteqube-rdp-fingerprint /tmp/fp.real ; printf '#!/bin/sh\necho %s\n' "$(printf '00%.0s' $(seq 32))" >/usr/local/bin/liteqube-rdp-fingerprint
cp $KNOWN /tmp/k ; echo "rdp 127.0.0.1:3390 $(printf '00%.0s' $(seq 32))" >$KNOWN ; remote $C
want "the client itself refuses" sh -c 'grep -q client: /tmp/messages && ! grep -q "client: 124" /tmp/messages' ; grep -i cert /tmp/client.log | head -4
cp /tmp/fp.real /usr/local/bin/liteqube-rdp-fingerprint ; cp /tmp/k $KNOWN
server evil ; remote $C ; want "another certificate is refused" noclient ; want "with a message" grep -q 'has changed' /tmp/zenity
kill $SHADOW ; SHADOW= ; sleep 1
remote $C ; want "server away: a message, no question" sh -c 'grep -q RDP_server_away /tmp/messages && ! test -s /tmp/zenity' ; want "and no client" noclient
echo "=== xrdp, with TLS and without"
rm $KNOWN ; xrdp --nodaemon >/tmp/xrdp.log 2>&1 & sleep 2
remote rdp remote@127.0.0.1 ; want "xrdp connects after a yes" connected ; echo "=== xrdp with an empty password" ; sed -i "s/LAB_PASSWORD:-p4ss/LAB_PASSWORD-p4ss/" /usr/bin/qrexec-client-vm ; LAB_PASSWORD= remote rdp remote@127.0.0.1 ; grep "client:" /tmp/messages ; tail -5 /tmp/client.log
pkill -x xrdp ; sleep 1 ; sed -i 's/^security_layer=.*/security_layer=rdp/' /etc/xrdp/xrdp.ini ; rm -f /run/xrdp/xrdp.pid /var/run/xrdp.pid ; xrdp --nodaemon >/tmp/xrdp.log 2>&1 & sleep 2
remote rdp remote@127.0.0.1 ; want "without TLS: a message, no client" sh -c 'grep -q without_certificate /tmp/messages && ! grep -q client: /tmp/messages'
echo "=== through SSH"
mkdir -p /run/sshd /srv/ssh ; ssh-keygen -q -t ed25519 -N '' -f /srv/ssh/key
runuser -u user -- ssh-keygen -q -t ed25519 -N '' -f /home/user/.ssh/id_ed25519 ; mkdir -p /home/remote/.ssh ; cp /home/user/.ssh/id_ed25519.pub /home/remote/.ssh/authorized_keys ; chown -R remote /home/remote/.ssh
usermod -p "*" remote
printf 'Port 2222\nUsePAM no\nStrictModes no\nHostKey /srv/ssh/key\n' >/srv/sshd_config ; /usr/sbin/sshd -f /srv/sshd_config -E /tmp/sshd.log
# another address than the tunnel's own end
HOME=/srv/good DISPLAY=:8 freerdp-shadow-cli3 /bind-address:127.0.0.2 /port:3390 /sam-file:/tmp/sam /sec:nla >/tmp/shadow.log 2>&1 & sleep 4
LAB_THINK=35 ; export LAB_THINK ; rm -f $KNOWN ; remote rdp-ssh remote@localhost:2222 remote@127.0.0.2:3390
want "asks about both and connects, after 35 seconds of thinking" connected ; cat $KNOWN ; want "two questions" test "$(grep -c 'for the first time' /tmp/zenity)" = 2
sleep 1 ; ps -u user -o pid,stat,args | tee -a /tmp/out ; want "no tunnel is left" sh -c '! ps -u user -o stat=,comm= | grep -v ^Z | grep -q "ssh$"'  # Z: ended, but this container has no init that collects them
remote rdp-ssh remote@localhost:2222 remote@127.0.0.2:3390 ; want "the second time without a question" sh -c 'grep -q "client: 124" /tmp/messages && ! test -s /tmp/zenity'
echo "failures: $FAILS" ; [ $FAILS = 0 ]
