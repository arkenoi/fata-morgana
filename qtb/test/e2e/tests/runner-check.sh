#!/bin/bash
# runner-check.sh -- does qtb-e2e.sh tell a good run from a bad one, and does a
# run end at once when the guest's kernel panics? Without QEMU, Xen or a guest.
#
# A stand-in takes the place of ../../xen-harness/run.sh. Its "dom0" is a
# directory with busybox in a mount and pid namespace of its own, in which the
# bench's real driver (xen-harness/dom0/main.sh, lib.sh) runs the real dom0
# scripts of the test (qtb-e2e.pre.sh, qtb-e2e.test.sh, lib-e2e.sh). Only the
# programs they call are stand-ins: xl "starts" a guest that writes the console
# lines the case asks for, and nothing in that guest ever answers.
#
# Needs root and busybox (busybox-static). About 20 s. Everything it writes is
# below $QTB_BUILD/test/e2e-runner.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
: "${QTB_BUILD:=$HOME/.cache/qtb-build}"
[ "$(id -u)" = 0 ] || { echo "runner-check.sh: needs root (chroot, namespaces)" >&2; exit 1; }
busybox=$(command -v busybox) || { echo "runner-check.sh: busybox not found (package busybox-static)" >&2; exit 1; }
T=$QTB_BUILD/test/e2e-runner
rm -rf "${T:?}"
mkdir -p "$T"

pass=0 fail=0
ok() { pass=$((pass + 1)); echo "ok   $*"; }
bad() { fail=$((fail + 1)); echo "FAIL $*"; }
check() {   # check DESCRIPTION COMMAND...
    local what=$1
    shift
    if "$@"; then ok "$what"; else bad "$what"; fi
}

# ---- the tree: the real files, but the parts that need the bench ----------------------------
mkdir -p "$T/src/test/xen-harness"
cp -r "$here/.." "$T/src/test/e2e"
cp -r "$here/../../xen-harness/dom0" "$T/src/test/xen-harness/dom0"
printf '#!/bin/sh\n' > "$T/src/test/e2e/mk-dom0-layers.sh"
kernel=$T/build/out/qubes-vm-kernel/qtb-stand-in
mkdir -p "$kernel"
echo image > "$T/build/out/qtb-root.img"
echo kernel > "$kernel/vmlinuz"
echo quiet > "$kernel/default-kernelopts-common.txt"
echo tsc > "$kernel/default-kernelopts-nopci.txt"

# ---- the programs of the stand-in dom0 ------------------------------------------------------
bin=$T/bin
mkdir -p "$bin"
program() { { echo '#!/bin/sh'; cat; } > "$bin/$1"; chmod 755 "$bin/$1"; }
program bt <<'E'
now=$(cut -d' ' -f1 /proc/uptime)
case $1 in
now) echo "$now" ;;
mark) shift; name=$1; shift; echo "@@EVENT $name mono=$now $*" | tee -a "$BT_EVENT_FILE" ;;
esac
E
# The guest: "xl unpause" lets it run. $CASE says how far it gets.
program xl <<'E'
case $1 in
domid) echo 1 ;;
unpause)
    log=/var/log/xen/console/guest-$2.log
    mkdir -p /var/log/xen/console
    echo 'qtb 0.100000 init start' > "$log"
    panic() {
        printf '[   %s] ---[ end trace 0000000000000000 ]---\r\n' "$1" >> "$log"
        printf '[   %s] Kernel panic - not syncing: Fatal exception in interrupt\r\n' "$1" >> "$log"
        printf '[   %s] Kernel Offset: disabled\r\n' "$1" >> "$log"
    }
    case $CASE in
    panic-at-boot) { sleep 2; panic 2.0; } & ;;
    panic-in-session) { sleep 1; touch /run/connected; sleep 4; panic 5.0; } & ;;
    esac
    ;;
esac
E
program qrexec-daemon <<'E'
while [ ! -e /run/connected ]; do sleep 1; done
E
program qrexec-client <<'E'
exec sleep 1000
E
program Xvfb <<'E'
: > /var/run/qubes/shm.id.0
exec sleep 1000
E
program python3 <<'E'
echo listening
exec sleep 1000
E
program qubesdb-daemon < /dev/null
program qubesdb-write < /dev/null

# ---- the stand-in bench ---------------------------------------------------------------------
cat > "$T/src/test/xen-harness/run.sh" <<'E'
#!/bin/bash
set -euo pipefail
shift
files=()
while [ $# -gt 0 ]; do
    case $1 in
    --out) out=$2; shift 2 ;;
    --name) name=$2; shift 2 ;;
    --pre) files+=("$2:/bench/pre.sh"); shift 2 ;;
    --test) files+=("$2:/bench/test.sh"); shift 2 ;;
    --file) files+=("$2"); shift 2 ;;
    --quiet) shift ;;
    *) shift 2 ;;
    esac
done
mkdir -p "$out/results/bench"
log=$out/guest-console.log
: > "$out/summary.txt"
if [ "$CASE" != panic-at-boot ] && [ "$CASE" != panic-in-session ]; then
    printf 'check.one=ok\ncheck.two=ok\nfails=0\n' > "$out/results/bench/e2e-results.txt"
    echo '@@EVENT xl-create-issued mono=1.0' > "$out/results/bench/marks.txt"
    echo '1.0 | qtb 0.100000 init start' > "$log"
    case $CASE in
    failed-check) sed -i 's/two=ok/two=FAIL/; s/fails=0/fails=1/' "$out/results/bench/e2e-results.txt" ;;
    panic-unnoticed) echo '9.0 | Kernel panic - not syncing: too late' >> "$log" ;;
    crash) echo '!! GUEST CRASH' > "$out/summary.txt" ;;
    esac
    exit 0
fi
root=$out/dom0
mkdir -p "$root"/{bench,bin,usr/bin,proc,dev,run/bench,run/qubes,tmp/.X11-unix,etc,var/log/bench,var/log/qubes,var/run}
ln -s ../../run/qubes "$root/var/run/qubes"
# The socket of an X server, for "is it there" (a relative path: they are short).
(cd "$root/tmp/.X11-unix" && python3 -I -c 'import socket; socket.socket(socket.AF_UNIX).bind("X0")')
cp "$BUSYBOX" "$root/bin/busybox"
for applet in $("$BUSYBOX" --list); do
    case $applet in busybox | dmesg | reboot | poweroff | halt) ;; *) ln -s busybox "$root/bin/$applet" ;; esac
done
cp "$STAND_INS"/* "$root/usr/bin/"
cp "$(dirname "$0")/dom0/lib.sh" "$(dirname "$0")/dom0/main.sh" "$root/bench/"
for f in "${files[@]}"; do
    [ -f "${f%%:*}" ] || continue        # parts of the tor qube, which nobody calls here
    mkdir -p "$root$(dirname "${f#*:}")"
    cp "${f%%:*}" "$root${f#*:}"
done
chmod 755 "$root"/bench/*.sh
cat > "$root/bench/run.env" <<R
GUEST_NAME=$name GUEST_TYPE=pvh GUEST_UUID=0 GUEST_KERNEL=k GUEST_CMDLINE=c GUEST_MEM=1 GUEST_VCPUS=1
GUEST_INITRD= GUEST_DISK= GUEST_CFG_EXTRA= DEFAULT_USER=user QUBES=1 VCHAN_PING=0 QREXEC_TIMEOUT=300
R
# When main.sh ends, the namespace takes everything it has started with it.
rc=0
unshare --mount --pid --fork bash -c '
    mount -t proc proc "$1/proc" && mount --bind /dev "$1/dev" && exec chroot "$1" /bench/main.sh' - "$root" \
    > "$out/serial.log" 2>&1 < /dev/null || rc=$?
cp -r "$root/var/log/bench" "$out/results/"
cp "$root/var/log/xen/console/guest-$name.log" "$log"
exit $rc
E
chmod 755 "$T/src/test/xen-harness/run.sh" "$T/src/test/e2e/mk-dom0-layers.sh"

# session CASE [OPTION...]: status in $rc, seconds in $took
session() {
    local case=$1 start=$SECONDS
    shift
    rc=0
    CASE=$case BUSYBOX=$busybox STAND_INS=$bin QTB_BUILD=$T/build E2E_BUILD=$T/build/benchgui E2E_OUT=$T/out \
        E2E_KERNEL_DIR=$kernel E2E_PREFIX='' BENCH_LOCK=$T/lock \
        timeout 120 "$T/src/test/e2e/qtb-e2e.sh" --label "$case" "$@" > "$T/$case.log" 2>&1 < /dev/null || rc=$?
    took=$((SECONDS - start))
    results=$T/out/runs/$case/run1/results/bench/e2e-results.txt
}
says() { grep -qF -- "$2" "$T/$1.log"; }

session good
check "every check passed: status 0" [ "$rc" = 0 ]
check "every check passed: said so" says good "all 2 checks passed"
session failed-check
check "a failed check: status 1" [ "$rc" = 1 ]
check "a failed check: named" says failed-check "check.two=FAIL"
session crash
check "Xen reports a crash: status 1 in spite of good checks" [ "$rc" = 1 ]
session panic-unnoticed
check "a panic after the last check: status 1" [ "$rc" = 1 ]
check "a panic after the last check: said so" says panic-unnoticed "kernel panicked (Kernel panic - not syncing: too late)"

line='Kernel panic - not syncing: Fatal exception in interrupt'
for when in at-boot in-session; do
    session "panic-$when"
    check "panic $when: status 1" [ "$rc" = 1 ]
    check "panic $when: over within 30 s" [ "$took" -lt 30 ]
    check "panic $when: said so" says "panic-$when" "kernel panicked ($line)"
    check "panic $when: a failed check with the kernel's words" grep -qxF "check.guest-kernel=FAIL ($line)" "$results"
    check "panic $when: the logs were collected" [ -s "$(dirname "$results")/marks.txt" ]
done
check "panic in-session: the test script was running" grep -q '^@@EVENT test-start ' "$T/out/runs/panic-in-session/run1/results/bench/marks.txt"
check "panic at-boot: it was not" [ "$(grep -c '^@@EVENT test-start ' "$T/out/runs/panic-at-boot/run1/results/bench/marks.txt")" = 0 ]

echo "SUMMARY passed=$pass failed=$fail"
[ "$fail" = 0 ]
