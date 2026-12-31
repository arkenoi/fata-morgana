#!/bin/bash
apt-get install -yq --no-install-recommends openssh-server openssh-client netcat-openbsd procps python3 >/dev/null 2>&1
. lab-rdp/common.sh
mkdir -p /run/sshd /srv/good /srv/evil
for S in good evil ; do for T in ed25519 rsa ; do ssh-keygen -q -t $T -N '' -f /srv/$S/$T ; done ; done
runuser -u user -- ssh-keygen -q -t ed25519 -N '' -f /home/user/.ssh/id_ed25519 ; mkdir -p /home/remote/.ssh ; cp /home/user/.ssh/id_ed25519.pub /home/remote/.ssh/authorized_keys ; chown -R remote /home/remote/.ssh ; chmod 700 /home/remote/.ssh
usermod -p "*" remote  # not locked: sshd refuses locked accounts
sshd_on() { # port 2222 is "the server"; which keys it shows
    [ -e /run/lab-sshd.pid ] && kill "$(cat /run/lab-sshd.pid)" ; sleep 1
    printf 'Port 2222\nPidFile /run/lab-sshd.pid\nUsePAM no\nStrictModes no\nLogLevel VERBOSE\n' >/srv/sshd_config
    for K in "$@" ; do echo "HostKey /srv/$K" >>/srv/sshd_config ; done
    /usr/sbin/sshd -f /srv/sshd_config -E /tmp/sshd.log ; sleep 1
}
# a "VNC server", and a viewer that shows what it gets from it
python3 -c '
import socketserver
class H(socketserver.BaseRequestHandler):
    def handle(self): self.request.sendall(b"RFB from the server\n")
socketserver.ThreadingTCPServer.allow_reuse_address=True
socketserver.ThreadingTCPServer(("127.0.0.2",5999),H).serve_forever()' &
stub vncviewer 'A="${*: -1}" ; echo "viewer: $(nc -w 3 "${A%%::*}" "${A##*::}" </dev/null)" >>/tmp/messages'
saw() { grep -q 'viewer: RFB from the server' /tmp/messages ; }
C="vnc-ssh remote@localhost:2222 127.0.0.2:5999"
F() { ssh-keygen -lf /srv/$1.pub | cut -d' ' -f2 ; }

sshd_on good/ed25519 good/rsa
no_ ; remote $C ; want "first connection asks with the right fingerprint" grep -qF "$(F good/ed25519)" /tmp/zenity
want "a no does not connect" sh -c '! grep -q viewer: /tmp/messages' ; want "and is not remembered" test ! -e $KNOWN
echo 1 >/tmp/noscreen ; remote $C ; want "nobody logged in: no question, no connection" sh -c '! test -s /tmp/zenity && ! grep -q viewer: /tmp/messages' ; rm /tmp/noscreen
yes_ ; remote $C ; want "a yes connects through the tunnel" saw ; cat $KNOWN
: >/tmp/sshd.log
remote $C ; want "the second time connects" saw ; want "without a question" test ! -s /tmp/zenity
cp /tmp/zenity /tmp/z ; sleep 1
sshd_on evil/ed25519 evil/rsa
: >/tmp/sshd.log ; yes_ ; remote $C ; want "another key is refused" sh -c '! grep -q viewer: /tmp/messages' ; want "with a message" grep -q 'has changed' /tmp/zenity ; cat /tmp/zenity
want "no login was tried" sh -c '! grep -qi "publickey" /tmp/sshd.log'
# the server's own rsa key, but another ed25519: only the known key may be used
sshd_on evil/ed25519 good/rsa
echo "ssh localhost:2222 $(F good/rsa)" >$KNOWN
remote $C ; want "server with the known key and a new one connects with the known one" saw
sshd_on evil/ed25519 ; echo "ssh localhost:2222 $(F good/ed25519)" >$KNOWN
remote $C ; want "only the other key: refused" sh -c '! grep -q viewer: /tmp/messages'
kill "$(cat /run/lab-sshd.pid)" ; sleep 1
remote $C ; want "server away: a message, no question" sh -c 'grep -q SSH_server_does_not_answer /tmp/messages && ! test -s /tmp/zenity'
sshd_on good/ed25519 ; rm /home/remote/.ssh/authorized_keys
remote $C ; want "login refused: a message, no viewer" sh -c 'grep -q SSH_connection_failed /tmp/messages && ! grep -q viewer: /tmp/messages'
rm $KNOWN ; remote vnc 127.0.0.2:5999 ; want "without SSH nothing changes" saw
[ $FAILS = 0 ] || tail -20 /tmp/sshd.log
echo "=== core-rdp is switching itself off"
stub qvm-check 'echo x >>/tmp/checks ; [ "$(wc -l </tmp/checks)" -lt 5 ]'
mv /usr/bin/qvm-run /usr/bin/qvm-run.real ; stub qvm-run 'case "$*" in *is-system-running*) echo stopping ;; *) wc -l </tmp/checks >/tmp/at ; exec qvm-run.real "$@" ;; esac'
rm -f /tmp/checks ; remote vnc 127.0.0.2:5999 ; want "lq-remote waits until it is off, then connects" sh -c 'grep -q "viewer: RFB" /tmp/messages && [ "$(cat /tmp/at)" = 5 ]'
mkdir -p /tmp/fake /tmp/qubes-rpc ; printf '#!/bin/sh\necho "     1 child:"\n' >/tmp/fake/sudo ; printf '#!/bin/sh\ndate +%%s >/tmp/off\n' >/tmp/fake/systemctl ; chmod 755 /tmp/fake/*
printf '#!/bin/sh\nsleep 25\ntrue\n' >/tmp/qubes-rpc/liteqube.RDP ; sh /tmp/qubes-rpc/liteqube.RDP & S=$(date +%s)
PATH=/tmp/fake:$PATH timeout 60 sh /lq/6.RDP/default/debian-core/etc/protect/template.core-rdp/usrlocal/bin/liteqube-shutdown-inactive ; T=$(( $(cat /tmp/off) - S )) ; echo "off after $T seconds"
want "core-rdp stays on while a connection is made, and goes off after it" test $T -ge 25 -a $T -le 40
echo "failures: $FAILS" ; [ $FAILS = 0 ]
