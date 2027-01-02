#!/bin/bash
# The backend under SELinux, in a virtual machine with Fedora: a template of
# Qubes made from Fedora enforces its policy, and programs that are marked
# wrongly do not start there. With backend/selinux/gvpool.cil each part of the
# backend has a domain of its own. A browser has to work in them with nothing
# denied, and what a taken-over part would try has to be denied: selinux-attack.py.
#   test/selinux.sh DIST [RELEASE]   DIST: build.sh's, with gvpool-backend.tar.gz;
#                                    installer and policy are those of this commit
# Needs the network, qemu-system-x86, qemu-utils, cloud-image-utils and /dev/kvm.
# The second half of this file runs in the machine, as root. Without Xen there
# are stand-ins: for Qubes' settings, for the proxies (everyday.py) and for tor
# (socks.py); gvpool-test.cil allows what only they need. Grants and qrexec stay
# untested. Qubes' own SELinux modules are there for the second half.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)

if [ "${1-}" != inside ]; then
    dist=$(realpath "$1") release=${2:-44}
    W=$(mktemp -d)
    trap 'kill $(cat "$W/pid" 2> /dev/null) 2> /dev/null || true; rm -rf "${W:?}"' EXIT
    images=https://download.fedoraproject.org/pub/fedora/linux/releases/$release/Cloud/x86_64/images/
    name=$(curl -fsSL "$images" | grep -oE 'Fedora-Cloud-Base-Generic-[^"<>]*\.qcow2' | head -1)
    echo "$name"
    curl -fsSL --retry 3 -o "$W/disk.qcow2" "$images$name"
    qemu-img resize -q "$W/disk.qcow2" 20G
    ssh-keygen -q -t ed25519 -N '' -f "$W/key"
    printf '#cloud-config\ndisable_root: false\nssh_authorized_keys: ["%s"]\nusers:\n  - name: root\n    ssh_authorized_keys: ["%s"]\n' "$(cat "$W/key.pub")" "$(cat "$W/key.pub")" > "$W/user"
    echo 'instance-id: gvp' > "$W/meta"
    cloud-localds "$W/seed.img" "$W/user" "$W/meta"
    qemu-system-x86_64 -enable-kvm -cpu host -smp 4 -m 6G -display none -daemonize -pidfile "$W/pid" -serial "file:$W/serial" \
        -drive "file=$W/disk.qcow2,if=virtio" -drive "file=$W/seed.img,if=virtio,format=raw" -nic user,model=virtio,hostfwd=tcp:127.0.0.1:2244-:22
    guest() { ssh -q -i "$W/key" -p 2244 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 root@127.0.0.1 "$@"; }
    for i in $(seq 60); do ! guest true || break; [ "$i" != 60 ] || { tail -30 "$W/serial"; exit 1; }; sleep 3; done
    guest 'mkdir -p /root/gvp/test'
    tar -C "$HERE" -cf - --exclude=bench --exclude=wayland . | guest 'tar -C /root/gvp/test --no-same-owner -xf -'
    guest 'cat > /root/gvp/backend.tar.gz' < "$dist/gvpool-backend.tar.gz"
    guest 'cat > /usr/local/bin/qtb-muxd; chmod 755 /usr/local/bin/qtb-muxd' < "$HERE/../../qtb/torvm/qtb-muxd"
    # the installer and the policy of this commit
    guest 'cat > /root/gvp/install.sh' < "$HERE/../backend/install.sh"
    guest 'cat > /root/gvp/gvpool-start' < "$HERE/../backend/qubes/gvpool-start"
    guest 'cat > /root/gvp/gvpool.cil' < "$HERE/../backend/selinux/gvpool.cil"
    rc=0
    guest "bash /root/gvp/test/selinux.sh inside" || rc=$?
    [ $rc = 0 ] || guest 'tar -C /run -czf - gvp-shots' > selinux-shots.tar.gz || true
    exit $rc
fi

# --- in the machine
cd /root/gvp
. /etc/os-release; echo "$PRETTY_NAME, $(rpm -q selinux-policy-targeted), $(getenforce)"
[ "$(getenforce)" = Enforcing ]
getent group qubes > /dev/null || groupadd --system qubes
cat > /usr/bin/qubesdb-read <<'Q'
#!/bin/sh
[ "$1" != -q ] || shift
case $1 in
    /vm-config/gvp-screen) echo 1920x1080 ;;
    /vm-config/gvp-pool) echo 1 ;;
    /vm-config/gvp-sessions) echo 3 ;;
    /vm-config/gvp-session-mib) echo 1200 ;;
    *) exit 2 ;;
esac
Q
# what gvpool-call calls; any other call is an error
cat > /usr/bin/qrexec-client-vm <<'Q'
#!/bin/sh
case "$*" in
    "--use-stdin-socket @default qtb.SocksMux" | "--use-stdin-socket @default qtb.SocksMux+again") exec /usr/local/bin/qtb-muxd --socks /run/gvp-tor.sock ;;
esac
exit 126
Q
chmod 755 /usr/bin/qubesdb-read /usr/bin/qrexec-client-vm
tar --no-same-owner -xzf backend.tar.gz
install -d -m 1777 /run/gvp-grants /run/gvp-shots
systemd-run -q --unit gvp-tor python3 -I /root/gvp/test/socks.py /run/gvp-tor.sock /run/gvp-socks.log
mkdir -p /etc/systemd/system/gvpool.service.d
cat > /etc/systemd/system/gvpool.service.d/test.conf <<'U'
[Service]
ExecStart=
ExecStart=/usr/lib/gvpool/gvpool-start --fake-grants /run/gvp-grants
ReadWritePaths=/run/gvp-grants
Restart=no
# the machine stays when the last browser has been closed
ExecStopPost=
U
printf '[Service]\nType=oneshot\nExecStart=/bin/true\n' > /etc/systemd/system/qubes-sync-time.service
restorecon -R /etc/systemd/system

denied() {      # SINCE: what SELinux has denied since then
    awk -v since="$1" 'match($0, /audit\([0-9]+/) && substr($0, RSTART + 6, RLENGTH - 6) >= since' /var/log/audit/audit.log |
        grep -E 'avc: +denied|SELINUX_ERR' | sed -E 's/.*avc: +//; s/type=(SELINUX_ERR) msg=[^ ]*/\1/; s/ino=[0-9]* //; s/pid=[0-9]* //; s/ permissive=[01].*//' | sort | uniq -c > /run/denied || true
    if [ -s /run/denied ]; then echo "FAIL SELinux has denied:"; head -60 /run/denied; return 1; fi
    echo "ok   SELinux has denied nothing"
}
domains() {     # every process of the backend is in the domain that it should be in
    local bad=0 label args want
    while read -r label args; do
        case $args in
            */gvpoold\ --screen*) want=gvpoold_t ;;
            *exe\ relay*) want=gvpool_relay_t ;;
            */gvpool/runsc\ *) want=gvpool_runsc_t ;;
            runsc-sandbox* | '[exe]') want=gvpool_sentry_t ;;
            *gvisor-proc-umounter*) want=gvpool_umount_t ;;
            *qtb-muxd\ --socks*) want=gvpool_call_t ;;
            *) continue ;;
        esac
        echo "     $want ${args:0:60}"
        [ "$label" = "system_u:system_r:$want:s0" ] || { echo "FAIL $label instead"; bad=1; }
    done < <(ps -eo label,args) > /run/domains
    sort /run/domains | uniq -c
    return $bad
}
try() {
    echo "== $1"
    systemctl daemon-reload
    since=$(date +%s)
    ls -Z /usr/lib/gvpool /usr/lib/gvpool/gvisor-bin
    rc=0
    systemctl start gvpool.service || rc=1
    sleep 1; systemctl is-active gvpool-swap.service gvpool.service gvpool-clock.timer || rc=1
    if systemctl is-active -q gvpool.service; then
        chmod 666 /run/gvp-tor.sock
        # The title says that memory is short if the browser had to wait for it in the
        # last ten seconds, as it has just after its start here.
        for i in $(seq 90); do ! journalctl --since "@$since" -u gvpool | grep -q 'session 1 ready' || break; sleep 1; done; sleep 15
        (cd test && timeout 200 python3 everyday.py /run/gvpool/display.sock /run/gvp-grants /run/gvp-socks.log /run/gvp-shots) || rc=1
        # two at once, one Safer, a sandbox that is ended by its filter
        (cd test && timeout 300 python3 windows.py /run/gvpool/display.sock /run/gvp-grants /run/gvp-shots) & windows=$!
        until [ -e /run/gvp-grants/two ] || ! kill -0 $windows 2> /dev/null; do sleep 1; done
        domains || rc=1
        rm -f /run/gvp-grants/two
        wait $windows || rc=1
        for i in $(seq 20); do systemctl is-active -q gvpool.service || break; sleep 1; done
        [ "$(systemctl show -p ExecMainStatus --value gvpool.service)" = 75 ] && echo "ok   gvpoold gives up the qube after that" || { echo "FAIL gvpoold did not give up"; rc=1; }
    fi
    journalctl --since "@$since" -u gvpool -u gvpool-swap --no-pager | tail -n 25
    denied "$since" || rc=1
    systemctl stop gvpool.service gvpool-clock.timer gvpool-swap.service; systemctl reset-failed 2> /dev/null || true
    swapoff -a || true; rm -f /run/gvpool-swap
    return $rc
}
attack() {
    echo "== what a taken-over part would try"
    mkdir -p /run/gvp-attack /run/qubes /home/user
    chmod 755 /home/user
    echo secret > /home/user/secret; echo x > /var/log/gvp-attack; echo x > /run/gvp-attack/file
    chmod 644 /home/user/secret /var/log/gvp-attack
    restorecon -RF /home/user /var/log/gvp-attack
    # not in /run, where no device can be opened
    mknod /dev/gvp-xen c 1 3; mknod /dev/gvp-disk b 7 0; modprobe loop
    chcon -t xen_device_t /dev/gvp-xen; chcon -t fixed_disk_device_t /dev/gvp-disk
    # a small module that is not loaded
    modprobe -r dummy 2> /dev/null || true
    cp "$(modinfo -n dummy)" /run/gvp-attack/module.ko.xz; xz -df /run/gvp-attack/module.ko.xz; chcon -t modules_object_t /run/gvp-attack/module.ko
    systemctl start gvpool.service; sleep 2
    chmod 777 /run/gvpool                   # so that only SELinux can be what stops root there
    cat > /run/gvp-attack/listen.py <<'P'
import os, socket, time
s = []
for p in "/run/qubes/qrexec-agent", "/run/qubes/qubesdb.sock":
    if os.path.exists(p):
        os.unlink(p)
    s.append(socket.socket(socket.AF_UNIX))
    s[-1].bind(p)
    s[-1].listen(99)
time.sleep(1000)
P
    systemd-run -q --unit gvp-listen python3 -I /run/gvp-attack/listen.py
    until [ -S /run/qubes/qubesdb.sock ]; do sleep 0.2; done
    chcon -t qubes_qrexec_socket_t /run/qubes/qrexec-agent; chcon -t qubes_qubesdb_socket_t /run/qubes/qubesdb.sock
    rc=0
    semodule -i test/selinux-attack.cil
    # a service, so that it is system_u:system_r, as they are
    systemd-run -q --wait --collect -p StandardOutput=file:/run/gvp-attack.log -p StandardError=inherit python3 -I /root/gvp/test/selinux-attack.py || rc=1
    semodule -r selinux-attack; rm /dev/gvp-xen /dev/gvp-disk
    cat /run/gvp-attack.log
    grep -q '^ok ' /run/gvp-attack.log || rc=1
    systemctl stop gvp-listen.service gvpool.service gvpool-swap.service gvpool-clock.timer; swapoff -a || true; rm -f /run/gvpool-swap
    return $rc
}

systemctl is-active auditd
auditctl -b 65536 -r 0 > /dev/null
cp install.sh gvpool-backend/install.sh; cp gvpool-start gvpool-backend/lib/
# a policy that SELinux does not take
echo '(allow no_such_type_t' > gvpool-backend/selinux/gvpool.cil
if sh gvpool-backend/install.sh 2> /run/said; then echo "FAIL the installer says nothing about a broken policy"; exit 1; fi
if [ -e /usr/lib/gvpool ] || ! grep '^\*\*\*' /run/said; then echo "FAIL a broken policy:"; cat /run/said; exit 1; fi
echo "ok   a broken policy: the installer says so and changes nothing"
# The neverallow rules. Fedora does not look at them when it loads a module, since a
# module of its own breaks some of its own. So here only those of gvpool.cil count;
# of Fedora's it breaks the one that every process is in the attribute "domain".
never() {       # FILE: loads nothing
    sed -i '/^expand-check/d' /etc/selinux/semanage.conf; echo expand-check=1 >> /etc/selinux/semanage.conf
    cp "$1" /run/gvpool.cil; ! semodule -i /run/gvpool.cil 2> /run/said || semodule -r gvpool
    sed -i 's/^expand-check.*/expand-check=0/' /etc/selinux/semanage.conf
    grep -A9 'neverallow check failed at .*/gvpool/cil' /run/said
}
if never gvpool.cil; then echo "FAIL the policy breaks a neverallow rule"; exit 1; fi
awk 'BEGIN { RS = ""; FS = "\n" } /\/gvpool\/cil/ { print "     of Fedora'"'"'s it breaks" $2 }' /run/said
{ cat gvpool.cil; echo '(allow gvpool_sentry_t user_home_t (file (open)))'; } > /run/bad.cil
never /run/bad.cil > /dev/null || { echo "FAIL a rule that gives the browser a user's files is not noticed"; tail -n 20 /run/said; exit 1; }
echo "ok   the policy keeps its neverallow rules, and a rule that gives the browser a user's files breaks one"
# the module of the first version, which an update replaces
echo '(filecon "/usr/lib/gvpool(/.*)?" any (system_u object_r bin_t ((s0) (s0))))' > /run/gvpool.cil; semodule -i /run/gvpool.cil
cp gvpool.cil gvpool-backend/selinux/
time sh gvpool-backend/install.sh
semodule -i test/gvpool-test.cil
for e in 1 0; do for q in 1 4; do
setenforce $e; systemctl daemon-reload; systemctl reset-failed || true; systemctl start gvpool.service; sleep 3; chmod 666 /run/gvp-tor.sock
echo "LAB enforce $(getenforce)"; (cd test; timeout 500 python3 closes.py /run/gvpool/display.sock /run/gvp-grants $q) || echo LAB $?
systemctl stop gvpool.service gvpool-swap.service; swapoff -a || true; rm -f /run/gvpool-swap
done; done
exit 1
bad=0
try "installed from root's home directory" || bad=1
# Qubes' own modules, as in its templates
qubes=https://yum.qubes-os.org/r4.3/current/vm/fc${VERSION_ID}/rpm/
mkdir -p /run/rpm; cd /run/rpm
for n in core-agent core-qrexec-vm db-vm gui-agent utils; do
    f=$(curl -fsSL "$qubes" | grep -oE "qubes-$n-selinux-[0-9][^\"<>]*\.(noarch|x86_64)\.rpm" | sort -uV | tail -n 1); echo "$f"; curl -fsSLO "$qubes$f"
done
for r in *.rpm; do rpm2cpio "$r" | cpio -idm --quiet; done
semodule -i usr/share/selinux/packages/qubes-*.pp; semodule -l | grep qubes
cd /root/gvp
attack || bad=1
restorecon -RFv /usr/lib/gvpool | tee /run/anew
[ ! -s /run/anew ] || { echo "FAIL these files would be marked otherwise when the template's are marked anew"; exit 1; }
sh gvpool-backend/install.sh            # once more, as for an update
semodule -l | grep -x gvpool
try "once more, with Qubes' modules" || bad=1
semodule -r gvpool-test
sh gvpool-backend/install.sh --remove
if [ -e /usr/lib/gvpool ] || semodule -l | grep -x gvpool; then echo "FAIL something is left"; exit 1; fi
[ $bad = 0 ] && echo "PASSED" || { echo "FAILED"; exit 1; }
