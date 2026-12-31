# Two SSH servers, stand-ins for Qubes' commands, and Liteqube's scripts from the branch in lab-rdp/ref
set -u
. lab-rdp/ref
export LC_ALL=C DEBIAN_FRONTEND=noninteractive
FAILS=0
ok()   { echo "PASS $1" ; }
bad()  { echo "FAIL $1" ; FAILS=$((FAILS+1)) ; }
want() { local D="$1" ; shift ; if "$@" ; then ok "$D" ; else bad "$D" ; sed 's/^/     /' /tmp/out | tail -15 ; fi ; }
git clone -q https://github.com/arkenoi/liteqube /lq && git -C /lq checkout -q "$LITEQUBE"
install -m 755 /lq/6.RDP/default/debian-core/etc/qubes-rpc/liteqube.RDP /etc/liteqube.RDP
mkdir -p /usr/lib/qubes ; install -m 755 /lq/1.Base/default/debian-core/usr/lib/qubes/liteqube-ssh-key /usr/lib/qubes/
install -m 755 /lq/1.Base/default/dom0/etc/qubes-rpc/liteqube.ConfirmServer /lq/1.Base/default/debian-core/etc/qubes-rpc/liteqube.KnownServer /etc/
install -m 755 /lq/6.RDP/files/lq-remote /usr/local/bin/lq-remote
F=/lq/6.RDP/default/debian-core/etc/protect/template.core-rdp/usrlocal/bin/liteqube-rdp-fingerprint ; [ -e $F ] && install -m 755 $F /usr/local/bin/
useradd -m -s /bin/bash user ; useradd -m -s /bin/bash remote ; mkdir -p /run/user/1000 ; chown user /run/user/1000
stub() { printf '#!/bin/bash\n%s\n' "$2" >"/usr/bin/$1" ; chmod 755 "/usr/bin/$1" ; }
# the service in "core-rdp", as qrexec runs it
stub qvm-run 'A="${*: -1}" ; echo "$A" >>/tmp/calls ; exec runuser -u user -- env HOME=/home/user PATH=/usr/bin:/bin DISPLAY="${DISPLAY:-}" /bin/sh /etc/liteqube.RDP "${A#*+}"'
stub qrexec-client-vm 'case "$2" in *SplitPassword*) echo -n "${LAB_PASSWORD:-p4ss}" ;; *KnownServer*) [ "$1" = core-keys ] || exit 1 ; QREXEC_REMOTE_DOMAIN=core-rdp exec /etc/liteqube.KnownServer "${2#*+}" ;; *ConfirmServer*) [ "$1" = dom0 ] || exit 1 ; QREXEC_REMOTE_DOMAIN=core-keys exec /etc/liteqube.ConfirmServer "${2#*+}" ;; *) echo "dom0: $2" >>/tmp/messages ;; esac'
stub xset 'exit "$(cat /tmp/noscreen 2>/dev/null || echo 0)"'
stub zenity 'printf "%s\n" "$@" >>/tmp/zenity ; case "$*" in *through*) sleep "${LAB_THINK:-0}" ;; esac ; exit "$(cat /tmp/answer)"'
stub sudo ':'
touch /tmp/calls /tmp/messages /tmp/zenity ; chmod 666 /tmp/calls /tmp/messages /tmp/zenity
yes_() { echo 0 >/tmp/answer ; } ; no_() { echo 1 >/tmp/answer ; }
reset() { : >/tmp/calls ; : >/tmp/messages ; : >/tmp/zenity ; }
remote() { reset ; timeout 60 bash /usr/local/bin/lq-remote "$@" >/tmp/out 2>&1 ; R=$? ; cat /tmp/zenity /tmp/messages >>/tmp/out ; return $R ; }
KNOWN=/home/user/known-servers ; export HOME=/root
