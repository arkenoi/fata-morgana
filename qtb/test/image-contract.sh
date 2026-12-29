#!/bin/bash
# image-contract.sh -- does the finished image contain what its components
# expect of each other (DESIGN.md sections 3, 4, 5 and 11)?
#
#   image-contract.sh [IMAGE...]    default: $QTB_BUILD/out/qtb-root.img, and
#                                   qtb-root-lean.img next to it if there is one
#
# Each component tests its own files; this looks at the merged image, where
# one component's file may have replaced another's, a link may lead nowhere,
# or a program may be missing that another one starts. The image is mounted
# read-only through a loop device in a private mount namespace. The only
# program of the image that is run is its static busybox, to resolve symbolic
# links the way the guest will.
#
# guest/rootfs/tests/image-check.sh checks the image as a file system
# (reproducible, content as listed, manifest, ownership). The two overlap on
# purpose where a mistake would be a security problem.
#
# With QTB_ONION_ALIASES=0 an image without the onion alias rules passes, as it
# does in image-check.sh; the check then says that it was built that way.
#
# Needs root, erofs in the running kernel, readelf and objdump (binutils),
# python3. Prints one line per check; exit status 0 only if every check passed
# for every image.
set -euo pipefail
: "${QTB_BUILD:=$HOME/.cache/qtb-build}"

if [ "${1:-}" != --mounted ]; then
    [ "$(id -u)" = 0 ] || { echo "image-contract.sh: must be run as root (loop mount)" >&2; exit 1; }
    for tool in readelf objdump python3 unshare; do
        command -v "$tool" > /dev/null || { echo "image-contract.sh: $tool not found" >&2; exit 1; }
    done
    if [ $# = 0 ]; then
        set -- "$QTB_BUILD/out/qtb-root.img"
        lean=$QTB_BUILD/out/qtb-root-lean.img
        [ ! -e "$lean" ] || set -- "$@" "$lean"
    fi
    status=0
    for image in "$@"; do
        [ -f "$image" ] || { echo "image-contract.sh: no image $image" >&2; exit 1; }
        echo "== $image"
        unshare --mount --propagation private -- "$0" --mounted "$image" || status=1
    done
    exit "$status"
fi

# ---- inside the private mount namespace ---------------------------------------------
src=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
mount -t tmpfs tmpfs /mnt
mkdir /mnt/image
R=/mnt/image
mount -t erofs -o ro,nodev,nosuid,loop "$2" "$R"

pass=0 fail=0
ok() { pass=$((pass + 1)); echo "ok   $*"; }
bad() { fail=$((fail + 1)); echo "FAIL $*"; }
check() {   # check DESCRIPTION COMMAND...
    local what=$1
    shift
    if "$@"; then ok "$what"; else bad "$what"; fi
}

# resolve PATH: where PATH leads inside the image; empty if nowhere.
# shellcheck disable=SC2016  # expanded by the shell in the image
resolve() { chroot "$R" /bin/sh -c 'readlink -f "$1"' sh "$1" 2> /dev/null || true; }
# program PATH: a regular file that root can execute, links followed.
program() {
    local p
    p=$(resolve "$1")
    [ -n "$p" ] && [ -f "$R$p" ] && [ ! -L "$R$p" ] && [ $((0$(stat -c %a "$R$p") & 0111)) = $((0111)) ]
}
# static_program PATH: and an ELF file that needs neither loader nor library.
static_program() {
    local p
    program "$1" || return 1
    p=$R$(resolve "$1")
    readelf -h "$p" > /dev/null 2>&1 || return 1
    ! readelf -lW "$p" | grep -q INTERP && ! readelf -dW "$p" | grep -q NEEDED
}
# file PATH: a regular file with content, links followed.
file() {
    local p
    p=$(resolve "$1")
    [ -n "$p" ] && [ -f "$R$p" ] && [ ! -L "$R$p" ] && [ -s "$R$p" ]
}
link_to() { [ -L "$R$1" ] && [ "$(resolve "$1")" = "$2" ]; }
has_line() { grep -qxF -- "$2" "$R$1"; }
none() { [ -z "$1" ] || { echo "     found: $1"; return 1; }; }
absent() { [ ! -e "$R$1" ] && [ ! -L "$R$1" ]; }
content_is() { [ "$(cat "$R$1")" = "$2" ]; }

# ---- PID 1 and the way out -----------------------------------------------------------
# The kernel starts /sbin/init, and /sbin/poweroff on dom0's shutdown request.
check "/sbin/init is a static program" static_program /sbin/init
check "/sbin/poweroff is a static program" static_program /sbin/poweroff
for p in qtb-session qtb-ready qtb-rpc qtb-socks; do
    check "/usr/lib/qtb/$p is a static program" static_program "/usr/lib/qtb/$p"
done
check "/usr/bin/logger is a static program" static_program /usr/bin/logger
check "/bin/sh is a static program" static_program /bin/sh

# Settings that only exist inside the programs: an image made from an older
# stage would lack them and pass every other check here.
names_all() {   # names_all PATH WORD...: every WORD is a string of the program
    local words word
    words=$(strings -a "$R$(resolve "$1")")
    for word in "${@:2}"; do
        grep -qxF -- "$word" <<< "$words" || { echo "     not in it: $word"; return 1; }
    done
}
check "/sbin/init sets the seven hardening sysctls" names_all /sbin/init \
    /proc/sys/fs/protected_symlinks /proc/sys/fs/protected_hardlinks /proc/sys/fs/protected_regular \
    /proc/sys/fs/protected_fifos /proc/sys/kernel/kptr_restrict /proc/sys/kernel/dmesg_restrict \
    /proc/sys/net/core/bpf_jit_harden
check "/sbin/init knows qtb.prefetch=0" names_all /sbin/init qtb.prefetch=0
check "qtb-session follows a restart of the browser" names_all /usr/lib/qtb/qtb-session browser-restarted

# ---- what those start --------------------------------------------------------------
for p in /usr/lib/qubes/qrexec-agent /usr/bin/qrexec-client-vm /usr/bin/qubesdb-daemon \
         /usr/bin/qubesdb-multiread /usr/bin/qubesdb-read /usr/bin/qubesdb-rm \
         /usr/bin/qubes-gui /usr/bin/qubes-run-xorg /usr/lib/xorg/Xorg /usr/bin/setxkbmap \
         /usr/lib/qtb/on-x-ready /usr/lib/qtb/on-activated /usr/lib/qtb/qtb-set-monitor-layout; do
    check "$p is there and executable" program "$p"
done

# guest/agents/patches/gui-agent-client-strings.patch: the name of an atom is
# text of up to 64 KiB that any X client chooses, and Xlib allocates it. In
# the machine code each message that prints one is the three calls
# XGetAtomName, fprintf, XFree in this order; without the patch the third is
# another function. (What the patch does is tested in guest/agents/tests/
# guid-test.sh and, with this image, in test/native/tests-start.py.)
agent_patched() {
    objdump -d --no-show-raw-insn "$R$(resolve /usr/bin/qubes-gui)" | awk '
        !/[ \t]call / { next }
        after == 2 { total++; freed += /<XFree@plt>/ }
        { after = /<XGetAtomName@plt>/ ? 1 : (after == 1 && /printf/ ? 2 : 0) }
        END {
            if (total && total == freed) exit 0
            printf "     %d messages name an atom, %d free the name\n", total, freed
            exit 1
        }'
}
check "/usr/bin/qubes-gui frees every atom name it prints (local patch)" agent_patched

# The agent recognises a pointer by its name in the browser's theme and tells
# dom0 the shape. The program is guest/agents', the theme guest/rootfs', and so
# is the list of the names that the theme has.
pointers_ok() {
    local name rest n=0 lost=
    while read -r name rest; do
        case $name in "" | "#"*) continue ;; esac
        [ "$rest" != absent ] || continue
        n=$((n + 1))
        grep -qazE -- "$name\$" "$R$(resolve /usr/bin/qubes-gui)" || lost+=" $name(agent)"
        file "/usr/share/icons/Adwaita/cursors/$name" || lost+=" $name(theme)"
    done < "$src/guest/rootfs/config/cursor-names.txt"
    [ "$n" -gt 0 ] || lost=" the list is empty"
    none "$lost"
}
check "pointers that the GUI agent can pass on: known to it, and in the theme" pointers_ok

# ---- directories and links that must exist, the root file system being read-only ------
for d in /proc /sys /dev /run /tmp /home/user /opt/tor-browser/Browser/TorBrowser/Data; do
    check "$d is a directory" test -d "$R$d"
done
check "/var/run leads to /run" link_to /var/run /run
# Dangling in the image: /run/qubes is made at boot. So only the text counts.
check "/var/log/qubes is a link to /run/qubes" test "$(readlink "$R/var/log/qubes")" = /run/qubes

# ---- users -------------------------------------------------------------------------
check "user root 0:0" grep -q '^root:x:0:0:' "$R/etc/passwd"
check "user qtbx 990:990" grep -q '^qtbx:x:990:990:' "$R/etc/passwd"
check "user qtbnet 991:991" grep -q '^qtbnet:x:991:991:' "$R/etc/passwd"
check "user user 1000:1000, home /home/user" grep -q '^user:x:1000:1000:[^:]*:/home/user:' "$R/etc/passwd"
check "group qubes is 98, with qtbnet only" has_line /etc/group "qubes:x:98:qtbnet"
check "group qtbx is 990, with qtbnet only" has_line /etc/group "qtbx:x:990:qtbnet"
check "group qtbnet is 991, without members" has_line /etc/group "qtbnet:x:991:"
check "group user is 1000, without members" has_line /etc/group "user:x:1000:"
check "\"user\" is in no supplementary group" \
    none "$(awk -F: '("," $4 ",") ~ /,user,/ { print $1 }' "$R/etc/group")"
check "only root has uid 0" none "$(awk -F: '$3 == 0 && $1 != "root" { print $1 }' "$R/etc/passwd")"

# ---- nothing that changes privileges -----------------------------------------------------
check "no setuid or setgid file or directory" none "$(find "$R" -perm /6000 -print | head -n 5)"
check "no device node, FIFO or socket" \
    none "$(find "$R" \( -type b -o -type c -o -type p -o -type s \) -print | head -n 5)"
check "no su, sudo, pkexec, doas" \
    none "$(find "$R" \( -name su -o -name sudo -o -name pkexec -o -name doas \) ! -type d -print | head -n 5)"
check "outside its two trees \"user\" owns nothing" \
    none "$(find "$R" -path "$R/home/user" -prune -o -path "$R/opt/tor-browser/Browser/TorBrowser/Data" -prune \
        -o \( ! -uid 0 -o ! -gid 0 -o \( -perm -o=w ! -type l ! -perm -1000 \) \) -print | head -n 5)"

# ---- the X server --------------------------------------------------------------------
xkbcomp_wrapped() {   # the wrapper of guest/agents won over the Debian program
    static_program /usr/bin/xkbcomp && [ "$(resolve /usr/bin/xkbcomp)" = /usr/bin/xkbcomp ] &&
        grep -qF /usr/lib/qtb/xkbcomp.real "$R/usr/bin/xkbcomp"
}
xkbcomp_real() {
    program /usr/lib/qtb/xkbcomp.real && readelf -dW "$R/usr/lib/qtb/xkbcomp.real" | grep -q 'NEEDED.*libxkbfile'
}
check "/usr/bin/xkbcomp is the wrapper" xkbcomp_wrapped
check "/usr/lib/qtb/xkbcomp.real is the keymap compiler" xkbcomp_real
for f in /usr/share/qtb/xkb/default.xkm /usr/share/qtb/xkb/default.xkb /usr/share/X11/xkb/rules/evdev \
         /usr/lib/xorg/modules/drivers/dummyqbs_drv.so /usr/lib/xorg/modules/drivers/qubes_drv.so; do
    check "$f is there" file "$f"
done
check "no GLX module for the X server" none "$(find "$R/usr" -name 'libglx.so*' -print)"
check "libgcc_s.so.1 is there (loaded by glibc at run time)" \
    file /usr/lib/x86_64-linux-gnu/libgcc_s.so.1

# ---- qrexec services --------------------------------------------------------------------
# name:program, the table of DESIGN.md section 4
services=(
    qubes.WaitForRunningSystem:qtb-ready qubes.WaitForSession:qtb-ready
    qubes.SetMonitorLayout:qtb-set-monitor-layout qubes.WaitForNetworkUplink:qtb-rpc
    qubes.SuspendPre:qtb-rpc qubes.SuspendPost:qtb-rpc
    qubes.SuspendPreAll:qtb-rpc qubes.SuspendPostAll:qtb-rpc
    qubes.VMShell:qtb-rpc qubes.VMRootShell:qtb-rpc
)
service_is() { program "/etc/qubes-rpc/$1" && [ "$(resolve "/etc/qubes-rpc/$1")" = "/usr/lib/qtb/$2" ]; }
for s in "${services[@]}"; do
    check "service ${s%:*} is ${s#*:}" service_is "${s%:*}" "${s#*:}"
done
extra=
for f in "$R"/etc/qubes-rpc/* "$R"/usr/local/etc/qubes-rpc/*; do
    [ -e "$f" ] || [ -L "$f" ] || continue
    case " ${services[*]} " in
    *" ${f##*/}:"*) ;;
    *) extra="$extra ${f##*/}" ;;
    esac
done
check "no other service" none "$extra"

# ---- Tor Browser -----------------------------------------------------------------------
B=/opt/tor-browser/Browser
check "browser.cmd: directory and program of the browser" \
    content_is /etc/qtb/browser.cmd "$(printf '%s\n%s' "$B" ./firefox.real)"
check "browser.env: GSETTINGS_BACKEND=memory" content_is /etc/qtb/browser.env GSETTINGS_BACKEND=memory
check "$B/firefox.real is there and executable" program "$B/firefox.real"
prefetch_ok() {
    local n=0 line list=$R/etc/qtb/prefetch.list
    [ "$(stat -c %s "$list")" -lt 65536 ] || { echo "     64 KiB or more"; return 1; }
    while IFS= read -r line; do
        case $line in
        "" | "#"*) continue ;;
        /*) ;;
        *) echo "     not an absolute path: $line"; return 1 ;;
        esac
        [ -f "$R$line" ] || { echo "     not a file: $line"; return 1; }
        n=$((n + 1))
    done < "$list"
    [ "$n" -gt 0 ] || { echo "     names no file (guest/rootfs/build.sh prefetch)"; return 1; }
    grep -qx "$B/libxul.so" "$list" || { echo "     libxul.so is not on it"; return 1; }
}
check "prefetch.list: below 64 KiB, absolute paths of files in the image" prefetch_ok
policy_ok() {
    python3 -I -c '
import json, sys
with open(sys.argv[1], encoding="utf-8") as handle:
    policies = json.load(handle)["policies"]
sys.exit(policies != {"DisableAppUpdate": True, "ExtensionUpdate": False, "DefaultSerialGuardSetting": 3})
' "$R$B/distribution/policies.json"
}
check "policies.json: no updates of browser and add-ons, Web Serial as without a policy, nothing else" policy_ok
# Sound: the browser's library starts the server by what client.conf says, as
# "user" and without D-Bus or udev (DESIGN.md section 5).
pulse_setting() { sed -nE "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*(.*[^[:space:]])[[:space:]]*\$/\1/p" "$R/etc/pulse/client.conf" 2> /dev/null || true; }
sound_ok() {
    local server script module modules="" bad=""
    server=$(pulse_setting daemon-binary)
    script=$(pulse_setting extra-arguments | sed -nE 's/^.*-F +([^ ]+).*$/\1/p')
    file /usr/lib/x86_64-linux-gnu/libpulse.so.0 || bad+=" libpulse"
    [ "$(pulse_setting autospawn)" = yes ] || bad+=" autospawn is not yes"
    { [ -n "$server" ] && program "$server"; } || bad+=" server:${server:-not named}"
    if [ -n "$script" ] && file "$script"; then
        modules=$(sed -n 's/^load-module \([^ ]*\).*/\1/p' "$R$script" | sort | xargs)
    fi
    [ "$modules" = "module-native-protocol-unix module-null-sink" ] || bad+=" script:${script:-not named} loads:$modules"
    for module in $modules; do
        compgen -G "$R/usr/lib/pulse-*/modules/$module.so" > /dev/null || bad+=" $module.so"
    done
    none "$bad"
}
check "sound: a server that plays into nothing, started by the browser's library" sound_ok
check "nothing of Browser/TorBrowser/Tor" absent "$B/TorBrowser/Tor"
check "no tor program and no pluggable transport" \
    none "$(find "$R" -type f \( -name tor -o -name lyrebird -o -name 'conjure-client' -o -name 'snowflake-client' -o -name obfs4proxy \) -print | head -n 5)"
profile=$B/TorBrowser/Data/Browser/profile.default
check "the seed profile is there and belongs to \"user\"" \
    test "$(stat -c %u:%g "$R$profile")" = 1000:1000
# The rules behind the *.securedrop.tor.onion names, in the form in which
# the browser keeps them. image-check.sh compares the file with what the
# browser in the image would write; this looks at what is needed for a name to
# work at all, without the code that made the file.
aliases_ok() {
    file "$profile/onion-aliases.json" || { echo "     there is no such file"; return 1; }
    python3 -I -c '
import json, re, sys
with open(sys.argv[1], encoding="utf-8") as handle:
    store = json.load(handle)
channel, = store["channels"]
mappings = channel["mappings"]
problems = [text for text, wrong in (
    ("not the channel SecureDropTorOnion... of securedrop.org, switched on",
     not re.fullmatch("SecureDropTorOnion[0-9]*", channel["name"]) or channel["enabled"] is not True
     or not channel["pathPrefix"].startswith("https://securedrop.org/")),
    ("no date of the rule set", type(channel["currentTimestamp"]) is not int or channel["currentTimestamp"] <= 0),
    ("lastCheck is not 0", store["lastCheck"] != 0),
    ("no key", channel["jwk"]["kty"] != "RSA" or len(channel["jwk"]["n"]) < 340),
    ("no mapping", not mappings),
    ("a mapping that is not a .securedrop.tor.onion name and a version 3 onion address",
     not all(re.fullmatch(r"[a-z0-9.-]+\.securedrop\.tor\.onion", name) and re.fullmatch(r"[a-z2-7]{56}\.onion", host)
             for name, host in mappings)),
    ("a name twice", len({name for name, _ in mappings}) != len(mappings))) if wrong]
for text in problems:
    print("     " + text)
sys.exit(bool(problems))
' "$R$profile/onion-aliases.json" && [ "$(stat -c '%u:%g %a' "$R$profile/onion-aliases.json")" = "1000:1000 644" ]
}
if [ "${QTB_ONION_ALIASES:-1}" = 0 ] && absent "$profile/onion-aliases.json"; then
    ok "onion-aliases.json: none, as built with QTB_ONION_ALIASES=0"
else
    check "onion-aliases.json: rules for .securedrop.tor.onion names, owned by \"user\"" aliases_ok
fi

echo "SUMMARY passed=$pass failed=$fail"
[ "$fail" = 0 ]
