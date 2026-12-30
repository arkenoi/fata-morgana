#!/bin/bash
# For now: what Debian 13's client offers
apt-get install -yq --no-install-recommends freerdp3-x11 freerdp3-shadow-x11 winpr3-utils xvfb xauth xrdp openssl python3 procps x11-utils >/dev/null 2>&1 || echo "apt failed"
ls /usr/bin/*shadow* /usr/bin/winpr*
Xvfb :9 -screen 0 1024x768x24 >/dev/null 2>&1 & Xvfb :8 -screen 0 800x600x24 >/dev/null 2>&1 & export DISPLAY=:9 ; sleep 1
xfreerdp3 /help 2>&1 | grep -A9 'args-from\|/p: \|/u: '
echo "=== which options are unknown"
for O in /cert-ignore /disp +disp /dynamic-resolution +dynamic-resolution /drive:Qubes,/tmp -clipboard /audio-mode:0 /sound:sys:pulse,format:1,quality:high,rate:44100,latency:50 /microphone:sys:pulse -compression /bpp:16 /from-stdin /d: /t:x ; do
    timeout 5 xfreerdp3 "$O" /v:127.0.0.1:1 </dev/null >/tmp/o 2>&1 ; grep -q 'Keyboard Shortcuts' /tmp/o && echo "bad  $O: $(grep -i 'error\|unexpected\|warn' /tmp/o | head -2)" || echo "good $O"
done
echo "=== a server that checks the password (NLA)"
H=$(winpr-hash3 -u remote -p p4ss -f sam) ; echo "$H" >/tmp/sam ; wc -l /tmp/sam
DISPLAY=:8 freerdp-shadow-cli3 /port:3390 /sam-file:/tmp/sam /sec:nla >/tmp/shadow.log 2>&1 & sleep 3 ; tail -3 /tmp/shadow.log
try() { echo "--- $1 | ${*:2}" ; printf "$1" | timeout 6 xfreerdp3 /v:127.0.0.1:3390 /cert:ignore "${@:2}" >/tmp/o 2>&1 ; echo "status ${PIPESTATUS[1]} (124: stayed connected)" ; grep -i 'error\|password:\|domain:\|username:' /tmp/o | head -4 | cut -c1-200 ; }
try 'p4ss\n' /u:remote /from-stdin
try 'p4ss\n' /u:remote /d: /from-stdin
try 'p4ss\n' /u:remote /d:x /from-stdin
try '\np4ss\n' /u:remote /from-stdin
try 'p4ss\n' /u:remote /from-stdin:force
try 'wrong\n' /u:remote /d: /from-stdin
echo "--- args-from" ; printf '%s\n' /v:127.0.0.1:3390 /cert:ignore /u:remote /p:p4ss | timeout 6 xfreerdp3 /args-from:stdin >/tmp/o 2>&1 ; echo "status ${PIPESTATUS[1]}" ; grep -i error /tmp/o | head -3
echo "=== the certificate, without the client"
cat >/tmp/fp.py <<'P'
import hashlib, socket, ssl, sys
s = socket.create_connection((sys.argv[1], int(sys.argv[2])), 10)
s.sendall(bytes.fromhex("030000130ee000000000000100080003000000"))
print(s.recv(19).hex(), file=sys.stderr)
c = ssl._create_unverified_context().wrap_socket(s)
print(hashlib.sha256(c.getpeercert(True)).hexdigest())
P
python3 /tmp/fp.py 127.0.0.1 3390
xrdp --nodaemon >/tmp/xrdp.log 2>&1 & sleep 2 ; python3 /tmp/fp.py 127.0.0.1 3389 ; openssl x509 -in /etc/xrdp/cert.pem -noout -fingerprint -sha256
echo "=== a server without TLS: is the certificate check skipped?"
pkill -x xrdp ; sleep 1 ; sed -i 's/^security_layer=.*/security_layer=rdp/' /etc/xrdp/xrdp.ini ; rm -f /run/xrdp/xrdp.pid /var/run/xrdp.pid ; xrdp --nodaemon >/tmp/xrdp.log 2>&1 & sleep 2
python3 /tmp/fp.py 127.0.0.1 3389
FP=$(printf '00%.0s' $(seq 32))
for S in "" /sec:rdp:off ; do echo "--- $S" ; echo p4ss | timeout 6 xfreerdp3 /v:127.0.0.1:3389 /u:remote /p:p4ss "/cert:deny,fingerprint:sha256:$FP" $S >/tmp/o 2>&1 ; echo "status ${PIPESTATUS[1]}" ; tail -3 /tmp/o | cut -c1-200 ; done
