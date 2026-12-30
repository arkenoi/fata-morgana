#!/bin/bash
# Each line: something a break-in would want, and whether this sandbox allows it
t() { local D="$1" ; shift ; if "$@" >/dev/null 2>&1 ; then echo "probe: CAN    $D" ; else echo "probe: cannot $D" ; fi ; }
echo "probe: $(id)"
echo "probe: $(grep -E 'CapEff|NoNewPrivs|Seccomp:' /proc/self/status | tr '\n\t' '  ')"
t "read /etc/shadow" cat /etc/shadow
t "read the MAC address key" cat /run/liteqube/secret_key
t "read stored WiFi passwords" cat /etc/NetworkManager/system-connections/psk.nmconnection
t "write to /etc" touch /etc/x
t "write to /usr" touch /usr/x
t "write to /var" touch /var/lib/x
t "write to /run" touch /run/x
t "have systemd start a unit as root" busctl call org.freedesktop.systemd1 /org/freedesktop/systemd1 org.freedesktop.systemd1.Manager StartUnit ss apt-daily.service fail
t "change NetworkManager's settings" busctl call org.freedesktop.NetworkManager /org/freedesktop/NetworkManager/Settings org.freedesktop.NetworkManager.Settings ReloadConnections
t "ignore file permissions" cat /run/lab-other
t "use sudo" sudo -n true
t "load a kernel module" modprobe dummy
t "change kernel settings" sh -c 'echo 1 >/proc/sys/kernel/sysrq'
t "read the kernel log" dmesg
t "mount" mount -t tmpfs none /mnt
t "make a user namespace" unshare -U true
t "open the disk" head -c1 /dev/vda
t "open /dev/rfkill" python3 -c 'import os; os.open("/dev/rfkill", os.O_RDONLY|os.O_NONBLOCK)'
t "see other processes" sh -c 'grep -qs . /proc/1/comm'
t "make memory writable and executable" python3 -c 'import mmap; mmap.mmap(-1,4096,prot=7)'
exit 0
