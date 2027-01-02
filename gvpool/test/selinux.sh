#!/bin/bash
# The backend under SELinux, in a virtual machine with Fedora: a template of
# Qubes made from Fedora enforces its policy, and programs that are marked
# wrongly do not start there.
#   test/selinux.sh DIST [RELEASE]   DIST: build.sh's, with gvpool-backend.tar.gz
# Needs the network, qemu-system-x86, qemu-utils, cloud-image-utils and /dev/kvm.
# The second half of this file runs in the machine, as root. Without Xen there
# are stand-ins: for Qubes' settings, for the proxies (everyday.py) and for tor
# (socks.py). What only Qubes has (its own policy, grants, qrexec) stays untested.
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
    # the installer of this commit
    guest 'cat > /root/gvp/install.sh' < "$HERE/../backend/install.sh"
    rc=0
    guest "bash /root/gvp/test/selinux.sh inside" || rc=$?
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
    /vm-config/gvp-sessions) echo 2 ;;
    /vm-config/gvp-session-mib) echo 1200 ;;
    *) exit 2 ;;
esac
Q
printf '#!/bin/sh\nexit 126\n' > /usr/bin/qrexec-client-vm
chmod 755 /usr/bin/qubesdb-read /usr/bin/qrexec-client-vm
tar --no-same-owner -xzf backend.tar.gz
install -d -m 1777 /run/gvp-grants /run/gvp-shots
systemd-run -q --unit gvp-tor python3 -I /root/gvp/test/socks.py /run/gvp-tor.sock /run/gvp-socks.log
mkdir -p /etc/systemd/system/gvpool.service.d
cat > /etc/systemd/system/gvpool.service.d/test.conf <<'U'
[Service]
ExecStart=
ExecStart=/usr/lib/gvpool/gvpool-start --fake-grants /run/gvp-grants --tor-command "/usr/local/bin/qtb-muxd --socks /run/gvp-tor.sock"
ReadWritePaths=/run/gvp-grants
Restart=no
U
printf '[Service]\nType=oneshot\nExecStart=/bin/true\n' > /etc/systemd/system/qubes-sync-time.service
restorecon -R /etc/systemd/system

try() {
    echo "== $1"
    systemctl daemon-reload
    since=$(date +%s)
    ls -Z /usr/lib/gvpool
    rc=0
    systemctl start gvpool.service || rc=1
    sleep 1; systemctl is-active gvpool-swap.service gvpool.service gvpool-clock.timer || rc=1
    if systemctl is-active -q gvpool.service; then
        sleep 2; chmod 666 /run/gvp-tor.sock; ps -eo label,user,args | grep -E 'gvpool|runsc' | grep -v grep | cut -c1-170 | head
        (cd test && timeout 200 python3 everyday.py /run/gvpool/display.sock /run/gvp-grants /run/gvp-socks.log /run/gvp-shots) || rc=1
    fi
    journalctl --since "@$since" -u gvpool -u gvpool-swap --no-pager | tail -n 15
    journalctl --since "@$since" --no-pager | grep -E 'avc: +denied' | sed 's/.*avc: *//; s/ino=[0-9]* //; s/pid=[0-9]* //' | sort | uniq -c > /run/denied || true
    if [ -s /run/denied ]; then echo "FAIL SELinux has denied:"; head -40 /run/denied; rc=1; else echo "ok   SELinux has denied nothing"; fi
    systemctl stop gvpool.service gvpool-clock.timer gvpool-swap.service; systemctl reset-failed 2> /dev/null || true
    swapoff -a || true; rm -f /run/gvpool-swap
    return $rc
}
cp install.sh gvpool-backend/install.sh
time sh gvpool-backend/install.sh
try "installed from root's home directory"
restorecon -RFv /usr/lib/gvpool | tee /run/anew
[ ! -s /run/anew ] || { echo "FAIL these files would be marked otherwise when the template's are marked anew"; exit 1; }
sh gvpool-backend/install.sh            # once more, as for an update
semodule -l | grep -x gvpool
sh gvpool-backend/install.sh --remove
if [ -e /usr/lib/gvpool ] || semodule -l | grep -x gvpool; then echo "FAIL something is left"; exit 1; fi
echo "PASSED"
