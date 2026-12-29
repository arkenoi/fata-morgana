#!/bin/bash
# native-enter.sh -- runs as PID 1 of fresh PID, mount and network namespaces
# (see run-native.sh) and turns the test root into something a guest's PID 1
# can start in. TEST ONLY.
#
#   native-enter.sh ROOT CONSOLE-LOG pid1 [veth]    exec qtb-init as PID 1
#   native-enter.sh ROOT CONSOLE-LOG run SCRIPT     run a script of the root
#
# pid1: /dev is a tmpfs with a few real device nodes; /dev/console is the log
# file, /dev/kmsg and /dev/xen/* are plain files. Two things qtb-init sets are
# not namespaced and would change the build machine: the clock, for which
# CAP_SYS_TIME is removed, and the hardening sysctls, which are made to look
# absent ("tprobe nosysctl"). reboot(RB_POWER_OFF) in a PID namespace only
# ends the namespace (its PID 1 dies with SIGINT).
set -euo pipefail
ROOT="$1"; LOG="$2"; MODE="$3"; ARG="${4:-}"

# A kernel starts PID 1 with stdio and nothing else. The caller may have more
# open (flock leaves its lock file open in the command it runs), and every
# program in here would inherit it. 255 is bash's own, on this script, and
# close-on-exec.
for fd in /proc/self/fd/*; do
    fd="${fd##*/}"
    if [ "$fd" -gt 2 ] && [ "$fd" != 255 ]; then exec {fd}>&-; fi
done

mount --make-rprivate /
mount -t tmpfs -o mode=0755 qtb-test-dev "$ROOT/dev"
mknod -m 0666 "$ROOT/dev/null" c 1 3
mknod -m 0666 "$ROOT/dev/zero" c 1 5
mknod -m 0666 "$ROOT/dev/random" c 1 8
mknod -m 0666 "$ROOT/dev/urandom" c 1 9
mknod -m 0666 "$ROOT/dev/tty" c 5 0
: > "$ROOT/dev/console"; chmod 0600 "$ROOT/dev/console"
: > "$ROOT/dev/kmsg"; chmod 0600 "$ROOT/dev/kmsg"
mount --bind "$LOG" "$ROOT/dev/console"
mkdir "$ROOT/dev/xen"
# "future-node" stands for a device a later kernel might add; it starts out
# open to everybody so that the test sees qtb-init close it.
for n in evtchn gntdev gntalloc hypercall privcmd xenbus; do : > "$ROOT/dev/xen/$n"; chmod 0600 "$ROOT/dev/xen/$n"; done
: > "$ROOT/dev/xen/future-node"; chmod 0666 "$ROOT/dev/xen/future-node"

case "$MODE" in
    pid1)
        if [ "$ARG" = veth ]; then
            # busybox ip has no "peer name": the kernel names the other end veth0
            busybox ip link add eth0 type veth
            busybox ip link set veth0 up
        fi
        exec setpriv --bounding-set=-sys_time chroot "$ROOT" /usr/lib/qtb-test/tprobe nosysctl /sbin/init
        ;;
    run)
        # No init here: provide what qtb-init would have set up.
        mount -t proc proc "$ROOT/proc"
        mount -t sysfs sysfs "$ROOT/sys"
        mount -t tmpfs -o mode=1777 tmp "$ROOT/tmp"
        mount -t tmpfs -o mode=0755 run "$ROOT/run"
        mkdir -p "$ROOT/tmp/.X11-unix" "$ROOT/run/qtb/session" "$ROOT/run/qubes"
        chmod 1777 "$ROOT/tmp/.X11-unix"
        chown 1000:1000 "$ROOT/run/qtb/session"
        exec chroot "$ROOT" /bin/sh "$ARG"
        ;;
    *) echo "native-enter.sh: unknown mode $MODE" >&2; exit 2 ;;
esac
