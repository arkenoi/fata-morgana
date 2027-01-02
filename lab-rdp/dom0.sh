#!/bin/bash
# The dom0 service with the real zenity of Qubes 4.3's dom0 (Fedora 41), and the laptop script with stand-ins for Qubes
dnf install -yq zenity xorg-x11-server-Xvfb xset xfwm4 ImageMagick tesseract tesseract-langpack-eng python3 libXtst gawk procps-ng dbus-x11 libglvnd-gles mesa-dri-drivers sudo openssl >/tmp/dnf.log 2>&1 || tail -5 /tmp/dnf.log
. lab-rdp/ref
git clone -q https://github.com/arkenoi/liteqube /lq && git -C /lq checkout -q "$LITEQUBE"
export DISPLAY=:0 LC_ALL=C.UTF-8 HOME=/root
Xvfb :0 -screen 0 1280x800x24 >/dev/null 2>&1 & sleep 1 ; eval "$(dbus-launch --sh-syntax)" ; xfwm4 >/dev/null 2>&1 & sleep 2
mkdir -p /etc/qubes-rpc /etc/qubes/policy.d /srv ; install -m 755 /lq/1.Base/default/dom0/etc/qubes-rpc/liteqube.ConfirmServer /lq/1.Base/default/debian-core/etc/qubes-rpc/liteqube.KnownServer /etc/qubes-rpc/ ; mkdir -p /home/user
printf "liteqube.KnownServer\t*\tcore-rdp\tcore-keys\tallow\nliteqube.KnownServer\t*\tcore-vpn\tcore-keys\tallow\nliteqube.ConfirmServer\t*\tcore-keys\tdom0\tallow\n" >/etc/qubes/policy.d/40-config-liteqube.policy
stub() { printf '#!/bin/bash\n%s\n' "$2" >"/usr/local/bin/$1" ; chmod 755 "/usr/local/bin/$1" ; }
printf 'aa' >/srv/rdp ; echo 'SHA256:aa' >/srv/ssh
stub qvm-check 'case "$*" in *lq-try-server*) test -e /srv/made ;; *--running*core-rdp*) test -e /srv/client ;; esac'
stub qvm-prefs 'case "$*" in *"lq-try-server ip"*) echo 10.137.0.99 ;; "core-rdp netvm"|"core-vpn netvm") cat /srv/netvm ;; "core-rdp netvm "*|"core-vpn netvm "*) echo "$3" >/srv/netvm ;; esac' ; echo fw-net >/srv/netvm
stub qvm-ls 'printf "debian-13-xfce\nfedora-41\ndebian-12\n"' ; stub qvm-create 'echo "$*" ; touch /srv/made' ; stub qvm-start ':' ; stub qvm-remove 'echo "removed $*" ; rm /srv/made' ; stub qvm-shutdown ':'
stub qubes-prefs 'echo fedora-44-xfce' ; stub qvm-features '[ $# = 2 ] && echo 1 ; true'
stub qvm-run 'C="${*: -1}" ; case "$*" in *core-keys*) case "$C" in *known-servers*) cd /home/user ; exec bash -c "$C" ;; esac ;; esac ; case "$C" in nft\ list*) test -e /srv/up ;; *SubState*) cat /srv/state ;; *:8081*) [ -e /srv/up ] && echo lq-try-page ;; *ssh_host_*xrdp*) echo bb >/srv/rdp ; echo SHA256:bb >/srv/ssh ;; *ssh_host_*) echo SHA256:cc >/srv/ssh ;; "systemctl stop ssh"*) touch /srv/away ;; "pgrep -x xfreerdp3") test -e /srv/client ;; pkill*) rm -f /srv/client ;; *"openssl req"*) echo bb >/srv/rdp ; echo SHA256:bb >/srv/ssh ;; *"openssl x509"*) echo "sha256 Fingerprint=$(tr a-f A-F </srv/rdp)" ;; *ssh-keygen\ -lf*) echo "256 $(cat /srv/ssh) x" ;; "systemctl stop xrdp"*) touch /srv/away ;; *useradd*) cat >/dev/null ;; esac'
printf '#!/bin/bash\nQREXEC_REMOTE_DOMAIN=core-keys exec /etc/qubes-rpc/liteqube.ConfirmServer "${2#*+}"\n' >/usr/bin/qrexec-client-vm ; chmod 755 /usr/bin/qrexec-client-vm
stub lq-remote '
ask() { [ "$(printf "%s\n" "$2" "$3" | QREXEC_REMOTE_DOMAIN=core-rdp /etc/qubes-rpc/liteqube.KnownServer "$1")" = "$3" ] || exit 1 ; }
[ -e /srv/away ] && exit 1
if [ "$1" = rdp ] ; then ask rdp "${2#*@}:3389" "$(cat /srv/rdp)" ; else ask ssh "${2#*@}" "$(cat /srv/ssh)" ; ask rdp "$3,through:${2#*@}" "$(cat /srv/rdp)" ; fi
touch /srv/client ; while [ -e /srv/client ] ; do sleep 1 ; done'
time bash lab-rdp/lq-servers-try.sh try ; ls /tmp/lq-servers-try
for P in rdp-no-1 rdp-changed-1 ; do echo "=== picture $P" ; magick /tmp/lq-servers-try/$P.png -colorspace gray -resize 300% /tmp/p.png ; tesseract /tmp/p.png - --psm 11 2>/dev/null | grep . ; done
cat /srv/netvm ; ls /etc/qubes/policy.d /home/user /srv
grep -q 'RESULT: works' /tmp/lq-servers-try/log || exit 1
echo "=== vpn" ; rm -f /srv/away /srv/client /home/user/known-servers ; echo SHA256:aa >/srv/ssh
stub qvm-shutdown 'case "$*" in *core-vpn) rm -f /srv/up ;; esac'
stub lq-vpn '( rm -f /srv/up ; echo start >/srv/state
[ -e /srv/away ] && { sleep 1 ; echo auto-restart >/srv/state ; exit ; }
if [ "$(printf "%s\n" "${2#*:}" "$(cat /srv/ssh)" | QREXEC_REMOTE_DOMAIN=core-vpn /etc/qubes-rpc/liteqube.KnownServer ssh)" = "$(cat /srv/ssh)" ] ; then touch /srv/up ; else echo failed >/srv/state ; fi ) >/dev/null 2>&1 &'
sha256sum /etc/qubes-rpc/liteqube.ConfirmServer >/tmp/before ; stub qvm-ls 'echo debian-13-minimal'
time bash lab-rdp/lq-servers-try.sh vpn ; sha256sum -c /tmp/before || exit 1 ; cat /tmp/lq-servers-try/zenity.log | sort | uniq -c | head ; cat /srv/netvm
grep -q 'RESULT: works' /tmp/lq-servers-try/log || exit 1
