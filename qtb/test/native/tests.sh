#!/bin/bash
# tests.sh -- tests of the measuring programs, and with them of the images.
#
#   tests.py          is a window painted, when does the rule fire, the
#                     stand-in GUI daemon's conversation (no root needed)
#   nsrun             what the process it starts finds: PID 1, the image
#                     read-only, the memory size it was told, its CPUs, no
#                     way to the clock or to this machine's sysctls, no
#                     descriptors; and what is left afterwards
#   tests-start.py    each image, started for real: ready as DESIGN.md says,
#                     a client that floods the GUI agent, the X server's death
#
#   sudo ./tests.sh [IMAGE...]   default: $QTB_BUILD/out/qtb-root.img, and
#                                qtb-root-lean.img next to it if there is one
#   ./tests.sh --unit            only tests.py
#
# The images are opened read-only. The programs are compiled into a directory
# of their own ($QTB_BUILD/native/tests/bin), so a measurement that is running
# is not disturbed, but both would be slower: a start is timed by its own
# rule. Runs on $QTB_NATIVE_HARNESS_CPUS (default 0,1), the guests on
# $QTB_NATIVE_CPUS (default 2,3). Logs: $QTB_BUILD/native/tests/start.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
: "${QTB_BUILD:=$HOME/.cache/qtb-build}"
export QTB_BUILD PYTHONDONTWRITEBYTECODE=1
CPUS="${QTB_NATIVE_HARNESS_CPUS:-0,1}"
pass=0
fail=0
check() {   # check DESCRIPTION COMMAND...
    if "${@:2}"; then
        pass=$((pass + 1)); echo "ok   $1"
    else
        fail=$((fail + 1)); echo "FAIL $1"
    fi
}

out="$(taskset -c "$CPUS" python3 "$HERE/tests.py" 2>&1)" && good=true || good=false
if "$good"; then echo "$out" | tail -n 3; else echo "$out"; fi
check "tests.py: $(echo "$out" | sed -n 's/^Ran \([0-9]* tests\).*/\1/p')" "$good"

summary() {
    echo "SUMMARY passed=$pass failed=$fail"
    [ "$fail" = 0 ]
}
if [ "${1:-}" = --unit ]; then
    summary
    exit
fi
[ "$(id -u)" = 0 ] || { echo "tests.sh: must run as root (namespaces, loop devices); --unit needs no root" >&2; exit 1; }
if [ $# = 0 ]; then
    set -- "$QTB_BUILD/out/qtb-root.img"
    [ ! -f "$QTB_BUILD/out/qtb-root-lean.img" ] || set -- "$@" "$QTB_BUILD/out/qtb-root-lean.img"
fi
for tool in gcc losetup xdotool; do
    command -v "$tool" > /dev/null || { echo "tests.sh: $tool not found" >&2; exit 1; }
done
for IMAGE in "$@"; do       # the last one, by default the smaller, is the one for nsrun
    [ -f "$IMAGE" ] || { echo "tests.sh: no image $IMAGE (../../build.sh)" >&2; exit 1; }
done

OWN="$QTB_BUILD/native/tests"
export QTB_NATIVE_BIN="$OWN/bin"
"$HERE/build.sh" > /dev/null
T="$(mktemp -d)"
loop=
cleanup() {
    [ -z "$loop" ] || losetup --detach "$loop"
    rm -rf "$T"
}
trap cleanup EXIT
gcc -O2 -Wall -Wextra -Werror -static -o "$T/probe" "$HERE/tests-probe.c"
before="$(sha256sum < "$IMAGE")"
loop="$(losetup --find --show --read-only "$IMAGE")"
mkdir "$T/root" "$T/shared"
touch "$T/shared/marker"
mkfifo "$T/console"
# The image's /sbin/init is a link; the probe goes over what it leads to.
mount -t erofs -o ro "$loop" "$T/root"
init="$(realpath -e --relative-to="$T/root" "$T/root/sbin/init")"
umount "$T/root"

run_probe() {   # run_probe ARGS...: sets $found and $status
    exec 3<> "$T/console"
    status=0
    "$QTB_NATIVE_BIN/nsrun" --dev "$loop" --root "$T/root" --console "$T/console" --shared "$T/shared" \
        --bind "$T/probe:/$init" --cpus "${CPUS%%,*}" "$@" > "$T/stdout" || status=$?
    found="$(timeout 1 cat <&3 || true)"
    exec 3<&-
}
says() { grep -qx "$1" <<< "$found"; }
same() { [ "$1" = "$2" ]; }

run_probe --ram-mib 2000
check "the child's exit status is nsrun's" same "$status" 7
check "nsrun prints the pid" grep -qx 'pid [0-9]*' "$T/stdout"
check "init is PID 1" says 'pid 1'
check "sysinfo() reports the memory asked for" says 'ram-mib 2000'
check "and no swap" says 'swap 0'
check "one CPU, as asked" says 'cpus 1'
check "no descriptors but stdio" says 'open-fds 0'
check "CAP_SYS_TIME is out of reach" says 'cap-sys-time 0'
check "a sysctl does not exist for qtb-init" says 'sysctl-as-init No such file or directory'
check "but for others: it is the filter that hides it" says 'sysctl-otherwise possible'
check "the image is read-only" says 'write-root Read-only file system'
check "the shared directory is there" says 'shared there'
check "it is the real image" says 'real-image there'
check "no mount is left behind" same "$(grep -c "$T" /proc/self/mountinfo || true)" 0
run_probe
check "without --ram-mib: this machine's memory" \
    says "ram-mib $(($(sed -n 's/^MemTotal: *\([0-9]*\) kB/\1/p' /proc/meminfo) / 1024))"
check "and the sysctls are hidden all the same" says 'sysctl-as-init No such file or directory'
status=0
"$QTB_NATIVE_BIN/nsrun" --dev "$loop" --root "$T/root" --console "$T/console" --shared "$T/shared" \
    --bind "$T/absent:/$init" > "$T/stdout" 2> "$T/err" || status=$?
check "a missing stand-in is an error" same "$status" 125
check "with a message" grep -q "bind $T/absent" "$T/err"
check "the image is unchanged" same "$(sha256sum < "$IMAGE")" "$before"

rm -rf "${OWN:?}/start"
rc=0
"$HERE/tests-start.py" "$OWN/start" "$@" > "$T/started" 2>&1 || rc=$?
cat "$T/started"
pass=$((pass + $(grep -c '^ok ' "$T/started" || true)))
fail=$((fail + $(grep -c '^FAIL ' "$T/started" || true)))
check "tests-start.py got to its end" grep -q '^started [0-9]* images, ' "$T/started"
[ "$rc" = 0 ] || [ "$fail" -gt 0 ] || check "tests-start.py: exit status" same "$rc" 0
summary
