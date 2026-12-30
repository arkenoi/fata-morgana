#!/bin/bash
# For now: what Debian 13's client offers
apt-get install -yq --no-install-recommends freerdp3-x11 xvfb xauth xrdp openssl python3 procps >/dev/null 2>&1
dpkg-query -W freerdp3-x11 xrdp ; ls /usr/bin/*freerdp* ; update-alternatives --list xfreerdp
xfreerdp3 /help 2>&1 | grep -i -A12 '/cert\|/sec\|from-stdin\|/auth-only\|/bpp\|/audio-mode\|/sound\|/microphone\|/drive\|/disp\|compression' | head -150
Xvfb :9 -screen 0 1024x768x24 >/dev/null 2>&1 & export DISPLAY=:9 ; sleep 1
useradd -m remote ; echo remote:p4ss | chpasswd
sed -n '/^security_layer\|^crypt_level\|^certificate\|^key_file\|^port/p' /etc/xrdp/xrdp.ini ; ls -l /etc/xrdp/*.pem
xrdp --nodaemon >/tmp/xrdp.log 2>&1 & sleep 2
. lab-rdp/ref ; git clone -q https://github.com/arkenoi/liteqube /lq
eval "$(grep '^RDP_' /lq/6.RDP/default/debian-core/etc/qubes-rpc/liteqube.RDP)"
echo "=== the command as it is"
echo p4ss | timeout 10 xfreerdp3 /t:x /v:127.0.0.1:3389 /d: /u:remote ${RDP_PARAMS} ${RDP_COMPRESSION} ${RDP_SOUND} /from-stdin 2>&1 | tail -15
FP=$(openssl x509 -in /etc/xrdp/cert.pem -noout -fingerprint -sha256 | cut -d= -f2) ; echo "$FP"
for CERT in "/cert:fingerprint:sha256:$FP" "/cert:deny,fingerprint:sha256:$FP" "/cert:fingerprint:sha256:${FP/#??/00}" "/cert:deny,fingerprint:sha256:${FP/#??/00}" /cert:deny ; do
    echo "=== $CERT" ; echo p4ss | timeout 10 xfreerdp3 /v:127.0.0.1:3389 /u:remote /p:p4ss "$CERT" 2>&1 | tail -8 ; echo "status ${PIPESTATUS[1]}"
done
tail -20 /tmp/xrdp.log
