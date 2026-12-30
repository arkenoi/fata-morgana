#!/bin/bash
# The dom0 service with the real zenity of Qubes 4.3's dom0 (Fedora 41)
dnf install -yq zenity xorg-x11-server-Xvfb xset xwininfo xprop xfwm4 ImageMagick tesseract tesseract-langpack-eng python3 libXtst gawk procps-ng dbus-daemon >/tmp/dnf.log 2>&1 || tail -5 /tmp/dnf.log
rpm -q zenity xfwm4 libXtst
. lab-rdp/ref
git clone -q https://github.com/arkenoi/liteqube /lq && git -C /lq checkout -q "$LITEQUBE"
export DISPLAY=:0 LC_ALL=C.UTF-8
Xvfb :0 -screen 0 1280x800x24 >/dev/null 2>&1 & sleep 1 ; eval "$(dbus-launch --sh-syntax)" ; xfwm4 >/dev/null 2>&1 & sleep 2
zenity --help-question ; zenity --help-error | tail -12
FP=SHA256:TuuGngky/o2cconuizQbe/1DeQc/PrdG5D8qMmAG5Zs
ask() { printf '%s\n' "$1" "$2" | QREXEC_REMOTE_DOMAIN=core-rdp timeout 25 bash /lq/1.Base/default/dom0/etc/qubes-rpc/liteqube.ServerKey ssh ; echo "answer ended with $?" ; }
sed 's|>/dev/null 2>&1 ; then|>/tmp/z.log 2>\&1 ; then|;s|KNOWN_SERVERS}" >/dev/null 2>&1|KNOWN_SERVERS}" >/tmp/z.log 2>\&1|' -i /lq/1.Base/default/dom0/etc/qubes-rpc/liteqube.ServerKey
echo "=== question" ; ask example.org:22 "$FP" >/tmp/a & sleep 6
xwininfo -root -tree | grep -i 'server key' ; import -window root /tmp/q.png ; tesseract /tmp/q.png - 2>/dev/null | grep . ; wait $! ; cat /tmp/a /tmp/z.log
echo "=== changed" ; mkdir -p ~/.config/liteqube ; echo "ssh example.org:22 SHA256:old" >~/.config/liteqube/known-servers
ask example.org:22 "$FP" >/tmp/a & sleep 6 ; xwininfo -root -tree | grep -i 'server key' ; import -window root /tmp/q.png ; tesseract /tmp/q.png - 2>/dev/null | grep . ; wait $! ; cat /tmp/a /tmp/z.log
