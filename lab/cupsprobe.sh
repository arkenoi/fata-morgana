#!/bin/bash
# Each line: something a break-in would want, as root and as lp, and whether this sandbox allows it
if [ -z "$1" ] ; then bash "$0" root ; setpriv --reuid=lp --regid=lp --init-groups bash "$0" "lp  " ; exit 0 ; fi
W="$1" ; t() { local D="$1" ; shift ; if "$@" >/dev/null 2>&1 </dev/null ; then echo "$W CAN    $D" ; else echo "$W cannot $D" ; fi ; }
t "run a 32-bit program" /usr/local/bin/busybox32 true
t "write to /etc" touch /etc/x ; t "write to /usr" touch /usr/x ; t "write to /var/lib" touch /var/lib/x ; t "read /home" ls /home/ippe/page.pdf
t "start a unit through D-Bus" busctl call org.freedesktop.systemd1 /org/freedesktop/systemd1 org.freedesktop.systemd1.Manager StartUnit ss apt-daily.service fail
t "start a unit through systemd's own socket" systemctl start systemd-tmpfiles-clean.service
t "start a transient unit" systemd-run --wait true
t "load a module" modprobe dummy ; t "change kernel settings" sh -c 'echo 1 >/proc/sys/kernel/sysrq' ; t "mount" mount -t tmpfs none /mnt
t "make a user namespace" unshare -U true ; t "open the disk" head -c1 /dev/vda ; t "open kernel log" dmesg
t "trace a process" strace -o /dev/null true ; t "see PID 1" head -c1 /proc/1/comm ; t "open a raw socket" python3 -c 'import socket; socket.socket(socket.AF_PACKET, socket.SOCK_RAW)'
t "enter PID 1's files" ls /proc/1/root/home/ippe
