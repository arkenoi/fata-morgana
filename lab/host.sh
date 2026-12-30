#!/bin/bash
# Runs lab/guest.sh in Debian's own Debian 13 image, with this folder and the Liteqube branch shared into it.
set -eu
. lab/ref
sudo apt-get update -q >/dev/null
sudo apt-get install -yq --no-install-recommends qemu-system-x86 qemu-utils cloud-image-utils >/dev/null
sudo chmod a+rw /dev/kvm
mkdir -p share
cp -r lab share/
echo "$1" >share/what
git clone -q https://github.com/arkenoi/liteqube share/liteqube
git -C share/liteqube checkout -q "${LITEQUBE}"
git clone -q --depth 1 https://github.com/QubesOS/qubes-core-agent-linux agent
grep -rl 'wpa_supplicant\|supplicant' agent | head ; ls -d agent/vm-systemd/*.d ; cat agent/vm-systemd/NetworkManager*.d/* agent/network/*nm* 2>/dev/null | head -80
IMG=debian-13-generic-amd64.qcow2
curl -fsSLO "https://cloud.debian.org/images/cloud/trixie/latest/${IMG}"
curl -fsSL "https://cloud.debian.org/images/cloud/trixie/latest/SHA512SUMS" | grep " ${IMG}\$" | sha512sum -c
qemu-img resize -q "${IMG}" 12G
cat >user-data <<'U'
#cloud-config
runcmd:
  - mkdir -p /share
  - mount -t 9p -o trans=virtio,version=9p2000.L share /share
  - bash /share/lab/guest.sh >/share/out.txt 2>&1; echo "exit $?" >>/share/out.txt; sync; poweroff
U
echo 'instance-id: lab' >meta-data
cloud-localds seed.iso user-data meta-data
timeout 1800 qemu-system-x86_64 -enable-kvm -cpu host -smp 4 -m 4096 -nographic -no-reboot \
    -drive "file=${IMG},if=virtio" -drive file=seed.iso,if=virtio,format=raw \
    -nic user,model=virtio-net-pci \
    -virtfs local,path=share,mount_tag=share,security_model=mapped-xattr >serial.txt 2>&1 </dev/null || true
cat share/out.txt || tail -100 serial.txt
grep -q '^exit 0$' share/out.txt
