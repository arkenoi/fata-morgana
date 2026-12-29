#!/bin/sh
# Native tests of the X server side, run by native-test.sh inside the
# runtime root (chroot, private mount/net/pid namespaces, busybox sh).
#
# No Xen here: the grant-table library is replaced by tests/fake-gnttab.c
# and qubes-gui by tests/fake-agent.c.  Everything else is what the image
# runs: qubes-run-xorg, Xorg with the two Qubes drivers, the keymap wrapper,
# qubes.SetMonitorLayout and the keyboard hook.
#
# Output: one PASS/FAIL line per check, MEASURE lines with numbers, logs in
# /run/out.  Exit status: number of failed checks (capped at 100).
set -u
export PATH=/usr/bin:/bin

T=/usr/lib/qtb-test
OUT=/run/out
RUNS=${QTB_NATIVE_RUNS:-15}
FAILS=0
RUN=0

pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; FAILS=$((FAILS + 1)); }
# expect DESCRIPTION EXPECTED ACTUAL
expect() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1: expected '$2', got '$3'"; fi; }
# expect_match DESCRIPTION ERE TEXT
expect_match() { if echo "$3" | grep -qE -- "$2"; then pass "$1"; else fail "$1: '$3' does not match '$2'"; fi; }
# X clients get a time limit: a server that stops answering must fail a
# check, not stall the run.
as_user() { su user -c "DISPLAY=:0 timeout 20 $*"; }
# stamp LINE -> the CLOCK_MONOTONIC value of a "qtb <t> ..." log line, in microseconds
# (%.0f: busybox awk's %d stops at 2^31)
stamp() { echo "$1" | awk '{ split($2, a, "."); printf "%.0f\n", a[1] * 1000000 + a[2] }'; }
median() { sort -n | awk '{ v[NR] = $1 } END { if (NR) print v[int((NR + 1) / 2)] }'; }

# ---------------------------------------------------------------------------
echo "== A. qubes-run-xorg: configuration"
# ---------------------------------------------------------------------------
conf() { env -i "$@" /usr/bin/qubes-run-xorg --dump-config 2>/dev/null; }
# The numbers the stock script (qubes-gui-agent-linux 4.4.2,
# appvm-scripts/usrbin/qubes-run-xorg) puts into its template, with its own
# shell arithmetic.
stock_numbers() {
    w=$1; h=$2
    htotal=$((w + 3)); vtotal=$((h + 3))
    clock=$((50 * htotal / 1000)); [ "$clock" -gt 300 ] && clock=300
    hs=$((clock * 1000 / htotal)); vr=$((clock * 1000000 / htotal / vtotal))
    mem=$((w * h * 4 / 1024 + 1920 * 1080 * 4 / 1024))
    echo "Modeline \"QB${w}x${h}\" $clock $w $((w + 1)) $((w + 2)) $htotal $h $((h + 1)) $((h + 2)) $vtotal|HorizSync $hs-$((hs + 1))|VertRefresh $vr-$((vr + 1))|VideoRam $mem|Modes \"QB${w}x${h}\""
}
our_numbers() {
    conf "W=$1" "H=$2" | awk '
        { sub(/^[ \t]+/, "") }
        /^Modeline/ { m = $0 } /^HorizSync/ { h = $0 } /^VertRefresh/ { v = $0 }
        /^VideoRam/ { r = $0 } /^Modes/ { o = $0 }
        END { print m "|" h "|" v "|" r "|" o }'
}
for size in 1920x1080 1280x800 1366x768 1024x768 2560x1440 3840x2160 6000x3000 640x480 320x200 8192x8192; do
    w=${size%x*}; h=${size#*x}
    expect "config for $size follows the stock arithmetic" "$(stock_numbers "$w" "$h")" "$(our_numbers "$w" "$h")"
done
default=$(conf W=1920 H=1080)
expect "no W/H: 1920x1080" "$default" "$(conf)"
expect "W without H: default" "$default" "$(conf W=1280)"
expect "non-numeric W: default" "$default" "$(conf W=abc H=100)"
expect "trailing garbage: default" "$default" "$(conf W=1280 H=800x)"
expect "oversized W: default" "$default" "$(conf W=100000 H=1000)"
expect "too small: default" "$default" "$(conf W=10 H=10)"
expect_match "GUI domain id reaches the driver option" 'Option "GUIDomID" "7"' "$(conf GUI_DOMID=7)"
expect_match "driver sections" 'Driver "dummyqbs".*Driver "qubes"' "$(echo "$default" | tr '\n' ' ')"
# GLX follows the image: this root has the module only in the --glx variant
# of the test (see native-test.sh).
if [ -e /usr/lib/xorg/modules/extensions/libglx.so ]; then
    GLX=yes
    expect "GLX module shipped: left to the server's default" "0" "$(echo "$default" | grep -c 'Disable "glx"')"
else
    GLX=no
    expect "GLX module not shipped: disabled in the configuration" "1" "$(echo "$default" | grep -c 'Disable "glx"')"
fi
echo "$default" > $OUT/xorg.conf.default

# ---------------------------------------------------------------------------
echo "== B. keyboard hook: what it would run"
# ---------------------------------------------------------------------------
hook=/usr/lib/qtb/on-x-ready
act=/usr/lib/qtb/on-activated
state=/run/qtb/session/keymap
SX="/usr/bin/setxkbmap -display :0"
# Every command names layout, variant and options, so that its result does
# not depend on what the server had before.
expect "us++" "$SX -layout us -variant '' -option ''" "$($hook -n 'us++')"
expect "empty value means us" "$SX -layout us -variant '' -option ''" "$($hook -n '')"
expect "plain us" "$SX -layout us -variant '' -option ''" "$($hook -n 'us')"
expect "de++" "$SX -layout de,us -variant , -option ''" "$($hook -n 'de++')"
expect "de+nodeadkeys+" "$SX -layout de,us -variant nodeadkeys, -option ''" "$($hook -n 'de+nodeadkeys+')"
expect "us+dvorak+" "$SX -layout us -variant dvorak -option ''" "$($hook -n 'us+dvorak+')"
expect "us++compose:ralt" "$SX -layout us -variant '' -option '' -option compose:ralt" "$($hook -n 'us++compose:ralt')"
expect "si is not given a second group" "$SX -layout si -variant '' -option ''" "$($hook -n 'si++')"
expect "shell metacharacters are refused" "1" "$($hook -n 'de;reboot++' >/dev/null 2>&1; echo $?)"
expect "option-like layout is refused" "1" "$($hook -n '-print++' >/dev/null 2>&1; echo $?)"
expect "a value of 256 characters is refused" "1" "$($hook -n "$(head -c 256 /dev/zero | tr '\0' a)" >/dev/null 2>&1; echo $?)"
expect "on-activated is the same program" "on-x-ready $SX -layout de,us -variant , -option ''" \
    "$(readlink $act) $($act -n 'de++')"
# What qtb-init provides: the snapshot, and a directory of the browser user.
mkdir -p /run/qtb/session
chown user:user /run/qtb/session
for line in 'keyboard-layout=fr++' '/keyboard-layout=fr++' '/keyboard-layout = fr++' 'keyboard-layout = fr++'; do
    printf 'name=x\n%s\nqubes-ip=10.0.0.1\n' "$line" > /run/qtb/qdb
    expect "snapshot line '$line'" "$SX -layout fr,us -variant , -option ''" "$($hook -n)"
done
printf 'name=x\nkeyboard-layout-other=fr++\n' > /run/qtb/qdb
expect "similar key is not taken: nothing to do" "unchanged" "$($hook -n)"
rm -f /run/qtb/qdb
expect "no snapshot, nothing applied yet: nothing to do" "unchanged" "$($hook -n)"

# hook_trace NAME HOOK: run the hook as the browser user against a display
# that does not exist, under strace; sets RC, EXECS (programs executed,
# the hook included), CONNECTS (sockets connected) and FORKS.
hook_trace() {
    su user -c "DISPLAY=:9 strace -f -qq -e trace=execve,connect,clone,clone3,fork,vfork -o /tmp/hook.$1.trace $2" \
        > "/tmp/hook.$1.out" 2>&1
    RC=$?
    EXECS=$(grep -c 'execve(' "/tmp/hook.$1.trace")
    CONNECTS=$(grep -c 'connect(' "/tmp/hook.$1.trace")
    FORKS=$(grep -c -E '(clone|clone3|fork|vfork)\(' "/tmp/hook.$1.trace")
}
hook_trace nosnap $hook
expect "no snapshot: exit status, programs executed, connections, child processes" "0 1 0 0" "$RC $EXECS $CONNECTS $FORKS"
expect "no snapshot: no record is created" "absent" "$([ -e $state ] || echo absent)"
printf 'keyboard-layout=us++\n' > /run/qtb/qdb
hook_trace default $act
expect "default layout at activation, nothing applied before: nothing is run" "0 1 0 0" "$RC $EXECS $CONNECTS $FORKS"
expect "  and no record is created" "absent" "$([ -e $state ] || echo absent)"
# A layout was applied earlier and the snapshot still asks for it.
printf 'keyboard-layout=fr++\n' > /run/qtb/qdb
printf 'fr,us|,|\n' > $state; chown user:user $state
expect "snapshot equals the record: nothing to do" "unchanged" "$($act -n)"
hook_trace same $act
expect "unchanged layout at activation: nothing is run (no child, no X connection)" "0 1 0 0" "$RC $EXECS $CONNECTS $FORKS"
expect "  and the record stays" "fr,us|,|" "$(cat $state)"
# The snapshot changed: setxkbmap is run (and fails here, there is no display).
printf 'keyboard-layout=de+nodeadkeys+\n' > /run/qtb/qdb
expect "snapshot differs from the record: the command" "$SX -layout de,us -variant nodeadkeys, -option ''" "$($act -n)"
hook_trace changed $act
expect "changed layout without an X server: setxkbmap is run and its failure reported" "1 2" "$RC $EXECS"
expect_match "  setxkbmap is what was run" 'execve\("/usr/bin/setxkbmap", \["/usr/bin/setxkbmap", "-display", ":9", "-layout", "de,us", "-variant", "nodeadkeys,", "-option", ""\]' \
    "$(grep 'execve("/usr/bin/setxkbmap"' /tmp/hook.changed.trace)"
expect "  a failed change is not recorded" "fr,us|,|" "$(cat $state)"
# Back to the server's own layout: that is a change too.
printf 'keyboard-layout=us++\n' > /run/qtb/qdb
expect "record differs from the default: the command for us" "$SX -layout us -variant '' -option ''" "$($act -n)"
# A record that is no layout (a writer died half-way) never matches.
printf 'us|\n' > $state
expect "damaged record: the layout is applied again" "$SX -layout us -variant '' -option ''" "$($act -n)"
: > $state
expect "empty record: as if nothing had been applied" "unchanged" "$($act -n)"
# Without the directory nothing can be recorded; the hook still works.
rm -rf /run/qtb/session
printf 'keyboard-layout=us++\n' > /run/qtb/qdb
hook_trace nodir $hook
expect "no state directory, default layout: nothing is run" "0 1 0" "$RC $EXECS $CONNECTS"
rm -f /run/qtb/qdb
mkdir -p /run/qtb/session
chown user:user /run/qtb/session

# ---------------------------------------------------------------------------
echo "== C. keymap compiler wrapper"
# ---------------------------------------------------------------------------
# The command line the X server uses (xorg-server xkb/ddxLoad.c), through
# the shell like popen() does.
server_xkbcomp() {  # $1 = compiler path, $2 = keymap text, $3 = output
    /bin/sh -c "\"$1\" -w 1 \"-R/usr/share/X11/xkb\" -xkm \"-\" -em1 \"The XKEYBOARD keymap compiler (xkbcomp) reports:\" -emp \"> \" -eml \"Errors from xkbcomp are not fatal to the X server\" \"$3\"" < "$2"
}
X=/usr/share/qtb/xkb
server_xkbcomp /usr/bin/xkbcomp $X/default.xkb /tmp/hit.xkm
expect "matching request: exit status" "0" "$?"
expect "matching request: prebuilt keymap delivered" "0" "$(cmp -s /tmp/hit.xkm $X/default.xkm; echo $?)"
sed 's/pc+us+inet/pc+de+inet/' $X/default.xkb > /tmp/de.xkb
server_xkbcomp /usr/bin/xkbcomp /tmp/de.xkb /tmp/miss.xkm
expect "other keymap: exit status" "0" "$?"
server_xkbcomp /usr/lib/qtb/xkbcomp.real /tmp/de.xkb /tmp/miss-real.xkm
/usr/lib/qtb/xkbcomp.real -xkb /tmp/miss.xkm /tmp/miss.txt 2>/dev/null
/usr/lib/qtb/xkbcomp.real -xkb /tmp/miss-real.xkm /tmp/miss-real.txt 2>/dev/null
expect "other keymap: same result as the real compiler" "0" "$(cmp -s /tmp/miss.txt /tmp/miss-real.txt; echo $?)"
expect_match "other keymap: it is the German one" 'pc\+de\+inet' "$(grep xkb_symbols /tmp/miss.txt)"
# and the prebuilt map is what the real compiler makes of the same request
server_xkbcomp /usr/lib/qtb/xkbcomp.real $X/default.xkb /tmp/real.xkm
/usr/lib/qtb/xkbcomp.real -xkb /tmp/hit.xkm /tmp/hit.txt 2>/dev/null
/usr/lib/qtb/xkbcomp.real -xkb /tmp/real.xkm /tmp/real.txt 2>/dev/null
expect "prebuilt keymap equals a fresh compilation (as text)" "0" "$(cmp -s /tmp/hit.txt /tmp/real.txt; echo $?)"
echo precious > /tmp/victim
ln -s /tmp/victim /tmp/link.xkm
server_xkbcomp /usr/bin/xkbcomp $X/default.xkb /tmp/link.xkm
expect "output through a planted symlink: link replaced, target untouched" "precious regular" \
    "$(cat /tmp/victim) $([ ! -L /tmp/link.xkm ] && [ -f /tmp/link.xkm ] && echo regular)"
/usr/bin/xkbcomp -xkb /tmp/hit.xkm /tmp/pass.txt 2>/dev/null
expect "other command lines go to the real compiler" "0" "$(cmp -s /tmp/pass.txt /tmp/hit.txt; echo $?)"
printf 'xkb_keymap "default" {\n' | cat - /dev/zero 2>/dev/null | head -c 200000 > /tmp/big.xkb
if server_xkbcomp /usr/bin/xkbcomp /tmp/big.xkb /tmp/big.xkm >/dev/null 2>&1; then big=accepted; else big=rejected; fi
expect "oversized request: handed to the real compiler, which rejects it" "rejected no-output" \
    "$big $([ ! -s /tmp/big.xkm ] && echo no-output)"

time_compiler() {  # $1 = compiler; prints microseconds per call
    n=100
    a=$(stamp "$($T/mono mark a)")
    i=0
    while [ $i -lt $n ]; do
        server_xkbcomp "$1" $X/default.xkb /tmp/t.xkm
        i=$((i + 1))
    done
    b=$(stamp "$($T/mono mark b)")
    echo $(((b - a) / n))
}
real_us=$(time_compiler /usr/lib/qtb/xkbcomp.real)
wrap_us=$(time_compiler /usr/bin/xkbcomp)
echo "MEASURE xkbcomp-call-us real=$real_us wrapper=$wrap_us (mean of 100 calls through /bin/sh -c, default keymap, native)"

# ---------------------------------------------------------------------------
echo "== D. Xorg under qubes-run-xorg"
# ---------------------------------------------------------------------------
# start_x DELAY_MS [VAR=VALUE...]: start the stand-in agent, which starts
# qubes-run-xorg; wait until the server serves a client of uid 1000.
launch_agent() {
    delay=$1; shift
    RUN=$((RUN + 1))
    rm -rf /run/qtb/xorg /run/qtb/xorg.conf /tmp/.X11-unix /tmp/.X0-lock /run/xf86-qubes-socket
    env -i PATH=/usr/bin:/bin "$@" $T/fake-agent -d "$delay" > $OUT/agent.$RUN.log 2>&1 &
    AGENT=$!
}
start_x() {
    launch_agent "$@"
    READY=$(as_user $T/xprobe ready 2>&1)
}
stop_x() {
    kill -TERM $AGENT 2>/dev/null
    wait $AGENT 2>/dev/null
    cp /run/qtb/xorg/Xorg.0.log $OUT/Xorg.$RUN.log 2>/dev/null
}
xlog() { cat /run/qtb/xorg/Xorg.0.log 2>/dev/null; }

start_x 300 W=1280 H=800
expect_match "server answers a client of uid 1000" 'x-accepting uid=1000' "$READY"
xpid=$(pidof Xorg)
expect_match "one Xorg process" '^[0-9]+$' "$xpid"
st=$(tr '\t' ' ' < "/proc/$xpid/status")
expect "Xorg uid" "Uid: 990 990 990 990" "$(echo "$st" | grep '^Uid:')"
expect "Xorg gid" "Gid: 990 990 990 990" "$(echo "$st" | grep '^Gid:')"
expect "Xorg has no supplementary group (in particular not qubes)" "Groups:" "$(echo "$st" | grep '^Groups:' | tr -d ' ')"
expect "Xorg cannot regain privileges" "NoNewPrivs: 1" "$(echo "$st" | grep '^NoNewPrivs:')"
expect "Xorg is the process the agent forked (no intermediate process)" "$AGENT" "$(sed 's/.*) //' "/proc/$xpid/stat" | cut -d' ' -f2)"
expect "screen size as requested" "screen=1280x800" "$(as_user $T/xprobe info | awk '{ print $2 }')"
expect_match "depth 24" 'depth=24' "$(as_user $T/xprobe info)"
expect_match "uid 1000 maps a window" 'mapped id=0x[0-9a-f]+ viewable=1 size=200x100 uid=1000' "$(as_user $T/xprobe map 2>&1)"
expect_match "uid 991 connects too" 'uid=991 screen=1280x800' "$(su qtbnet -c "DISPLAY=:0 timeout 20 $T/xprobe info" 2>&1)"
expect_match "default keymap is us (key right of T gives y)" 'layout=evdev\|pc105\|us\|.* key29=y' "$(as_user $T/xprobe keymap)"
expect "no TCP listener" "0" "$(awk 'NR > 1 && $4 == "0A"' /proc/net/tcp /proc/net/tcp6 2>/dev/null | wc -l)"
expect "input socket belongs to the X user only" "990 98 600" "$(stat -c '%u %g %a' /run/xf86-qubes-socket)"
expect "X socket directory" "0 0 1777" "$(stat -c '%u %g %a' /tmp/.X11-unix)"
expect "configuration file" "0 0 644" "$(stat -c '%u %g %a' /run/qtb/xorg.conf)"
expect "log directory" "990 0 750" "$(stat -c '%u %g %a' /run/qtb/xorg)"
# Two errors are expected: the server looks for a D-Bus system bus (for
# logind) and the image has none; the video driver looks for a DRM render
# node (for glamor) and the kernel has no DRM.
errors() {
    xlog | grep '(EE)' | grep -v -e 'error, (NI)' -e 'dbus-core: error connecting to system bus' \
        -e 'Open render /dev/dri/renderD128 fail'
}
expect "no errors in the Xorg log (other than no D-Bus, no render node)" "" "$(errors)"
expect "input driver never slept waiting for the agent" "0" "$(xlog | grep -c 'sleeping')"
waited=$(sed -n 's/.*run-xorg exec input_socket_wait_us=\([0-9-]*\).*/\1/p' $OUT/agent.$RUN.log)
expect_match "qubes-run-xorg waited for the late socket (agent delayed 300 ms)" '^(2[5-9]|3[0-9]|4[0-9])[0-9]{4}$' "$waited"
expect "glamoregl is not loaded" "0" "$(xlog | grep -c 'LoadModule: "glamoregl"')"
if [ "$GLX" = yes ]; then
    expect_match "GLX is offered, rendered in software" 'GLX: Initialized DRISWRAST GL provider' "$(xlog)"
    expect_match "  and a client sees the extension" '(^| )GLX( |$)' "$(as_user xdpyinfo -queryExtensions | tr -s ' \t\n' ' ')"
else
    expect "glx is not loaded" "0" "$(xlog | grep -c 'LoadModule: "glx"')"
    expect "  and no client sees the extension" "0" "$(as_user xdpyinfo -queryExtensions | grep -cw GLX)"
fi
echo "INFO  modules loaded: $(xlog | sed -n 's/.*LoadModule: "\([^"]*\)".*/\1/p' | tr '\n' ' ')"
echo "INFO  warnings in the Xorg log:"
xlog | grep '(WW)' | sed 's/^\[[^]]*\] //' | sort | uniq -c | sed 's/^/INFO    /'

echo "== D2. qubes.SetMonitorLayout"
svc=/etc/qubes-rpc/qubes.SetMonitorLayout
layout() { printf '%b' "$1" | su user -c "timeout 20 $svc" 2>&1; echo "rc=$?"; }
size() { as_user $T/xprobe info | awk '{ print $2 " " $3 }'; }
# Outputs that show a picture, as "NAME:WxH+X+Y".
outputs() {
    as_user xrandr --query | awk '
        /^DUMMY[0-9]+ connected/ {
            g = ($3 == "primary") ? $4 : $3
            if (g ~ /^[0-9]+x[0-9]+\+[0-9]+\+[0-9]+$/) printf "%s:%s ", $1, g
        }' | sed 's/ $//'
}
expect "one monitor, smaller" "rc=0" "$(layout '1024 768 0 0\n')"
expect "  screen" "screen=1024x768" "$(size | cut -d' ' -f1)"
expect "  outputs" "DUMMY0:1024x768+0+0" "$(outputs)"
expect "one monitor, larger than the initial video memory, with physical size" "rc=0" "$(layout '2560 1440 0 0 597 336\n')"
expect "  screen" "screen=2560x1440" "$(size | cut -d' ' -f1)"
expect_match "  physical size reaches RandR" 'DUMMY0 connected (primary )?2560x1440\+0\+0 .*597mm x 336mm' "$(as_user xrandr --query | grep '^DUMMY0')"
expect "two monitors" "rc=0" "$(layout '1280 800 0 0\n1024 768 1280 0\n')"
expect "  screen is the bounding box" "screen=2304x800" "$(size | cut -d' ' -f1)"
expect "  outputs" "DUMMY0:1280x800+0+0 DUMMY1:1024x768+1280+0" "$(outputs)"
expect "back to one monitor" "rc=0" "$(layout '1280 800 0 0\n')"
expect "  screen" "screen=1280x800" "$(size | cut -d' ' -f1)"
expect "  second output is off" "DUMMY0:1280x800+0+0" "$(outputs)"
expect "width that is not a multiple of 8" "rc=0" "$(layout '1366 768 0 0\n')"
expect "  screen is exactly that size" "screen=1366x768" "$(size | cut -d' ' -f1)"
expect "same layout again" "rc=0" "$(layout '1366 768 0 0\n')"
expect_match "garbage is refused" 'bad line.*rc=1' "$(layout 'foo bar\n' | tr '\n' ' ')"
expect_match "empty input is refused" 'empty layout.*rc=1' "$(layout '' | tr '\n' ' ')"
expect_match "absurd size is refused" 'bad line.*rc=1' "$(layout '99999 768 0 0\n' | tr '\n' ' ')"
expect "  screen unchanged by refused requests" "screen=1366x768" "$(size | cut -d' ' -f1)"
expect "no errors in the Xorg log after the layout changes" "" "$(errors)"

echo "== D3. keyboard hooks against the server"
keymap() { as_user $T/xprobe keymap; }
rm -f $state
printf 'keyboard-layout=us++\n' > /run/qtb/qdb
as_user $hook; expect "default layout: hook exit status" "0" "$?"
expect_match "default layout: keymap untouched" 'layout=evdev\|pc105\|us\|\|.* key29=y' "$(keymap)"
expect "default layout: no record" "absent" "$([ -e $state ] || echo absent)"
printf 'name=test\n/keyboard-layout = de+nodeadkeys+\n' > /run/qtb/qdb
as_user $hook; expect "German layout at x-ready: hook exit status" "0" "$?"
expect_match "German layout applied (key right of T gives z)" 'layout=evdev\|pc105\|de,us\|nodeadkeys,\|.* key29=z' "$(keymap)"
expect "German layout recorded, by the browser user" "de,us|nodeadkeys,| 1000 644" "$(cat $state) $(stat -c '%u %a' $state)"
# Activation with the layout the browser was preloaded under.
su user -c "DISPLAY=:0 strace -f -qq -e trace=execve,connect -o /tmp/act.same.trace $act"
expect "activation, same layout: exit status, programs executed, connections" "0 1 0" \
    "$? $(grep -c 'execve(' /tmp/act.same.trace) $(grep -c 'connect(' /tmp/act.same.trace)"
expect_match "activation, same layout: keymap as before" 'de,us\|nodeadkeys,\|.* key29=z' "$(keymap)"
# Activation under another layout: back to us, which is not "nothing to do".
printf 'keyboard-layout=us++\n' > /run/qtb/qdb
as_user $act; expect "activation, layout changed to us: hook exit status" "0" "$?"
expect_match "  the server has the us layout again, variant cleared" 'layout=evdev\|pc105\|us\|\|.* key29=y' "$(keymap)"
expect "  recorded" "us||" "$(cat $state)"
# Options are set, and cleared again by a layout without them.
printf 'keyboard-layout=us++compose:ralt\n' > /run/qtb/qdb
as_user $act; expect "activation, layout with an option: hook exit status" "0" "$?"
expect_match "  option set" 'layout=evdev\|pc105\|us\|\|compose:ralt\|* key29=y' "$(keymap)"
printf 'keyboard-layout=fr++\n' > /run/qtb/qdb
as_user $act; expect "activation, another layout without options: hook exit status" "0" "$?"
expect_match "  layout set, option cleared" 'layout=evdev\|pc105\|fr,us\|,\|\|* key29=y' "$(keymap)"
# Both hooks at once (a GUI daemon that connects while the session starts):
# one of them changes the keymap, the other waits and finds it done.
printf 'keyboard-layout=de++\n' > /run/qtb/qdb
su user -c "DISPLAY=:0 strace -f -qq -e trace=execve -o /tmp/both.1.trace $hook" & p1=$!
su user -c "DISPLAY=:0 strace -f -qq -e trace=execve -o /tmp/both.2.trace $act" & p2=$!
wait $p1; r1=$?; wait $p2; r2=$?
expect "both hooks at once: exit statuses" "0 0" "$r1 $r2"
expect "both hooks at once: setxkbmap ran once" "1" "$(cat /tmp/both.1.trace /tmp/both.2.trace | grep -c 'execve("/usr/bin/setxkbmap"')"
expect_match "both hooks at once: layout applied" 'de,us\|,\|.* key29=z' "$(keymap)"
expect "both hooks at once: recorded" "de,us|,|" "$(cat $state)"
rm -f /run/qtb/qdb $state
cp /run/qtb/xorg.conf $OUT/xorg.conf.1280x800
stop_x
expect "server exits with status 0 on SIGTERM" "1" "$(grep -c 'stopped xorg-status=0' $OUT/agent.$RUN.log)"

echo "== E. variants"
# E1: the video driver as the stock package links it (-z now) cannot be
# loaded without the glamoregl module.
mount --bind $T/dummyqbs_drv.bindnow.so /usr/lib/xorg/modules/drivers/dummyqbs_drv.so
launch_agent 0
wait $AGENT
expect_match "bind-now driver without glamoregl: server exits" 'xorg-exited' "$(cat $OUT/agent.$RUN.log)"
expect_match "  because of the unresolved glamor symbols" 'undefined symbol: (glamor|gbm)_' "$(xlog | grep -m1 'undefined symbol')"
cp /run/qtb/xorg/Xorg.0.log $OUT/Xorg.$RUN.log 2>/dev/null
umount /usr/lib/xorg/modules/drivers/dummyqbs_drv.so

# E2: the same late agent socket without qubes-run-xorg's wait: the stock
# start order makes the input driver sleep one second.
printf '#!/bin/sh\nmkdir -p /run/qtb/xorg\nexec /usr/lib/xorg/Xorg :0 -nolisten tcp -config %s -logfile /run/qtb/xorg/Xorg.0.log\n' \
    $OUT/xorg.conf.1280x800 > /run/no-wait-run-xorg
chmod 0755 /run/no-wait-run-xorg
mount --bind /run/no-wait-run-xorg /usr/bin/qubes-run-xorg
start_x 300
expect_match "without the wait: driver sleeps" '^[1-9]' "$(xlog | grep -c 'sleeping')"
late=$(sed -n 's/^connected ms=//p' $OUT/agent.$RUN.log)
expect_match "without the wait: driver connects a second late" '^1[0-9]{3}$' "$late"
stop_x
umount /usr/bin/qubes-run-xorg

# E2b: an agent that does not listen within qubes-run-xorg's 5 s.  No server
# may be started then: its user could never open the socket the agent
# creates afterwards (root:qubes 0770), and would wait for it for good.
launch_agent 5500
i=0
while kill -0 $AGENT 2>/dev/null && [ $i -lt 10 ]; do sleep 1; i=$((i + 1)); done
if kill -0 $AGENT 2>/dev/null; then
    fail "agent 5.5 s late: still running after 10 s, input driver slept $(xlog | grep -c 'sleeping') times"
    kill -KILL "$(pidof Xorg)" 2>/dev/null
fi
wait $AGENT
expect "agent 5.5 s late: qubes-run-xorg ends with status 1, which the agent sees" "xorg-exited status=256" \
    "$(grep xorg-exited $OUT/agent.$RUN.log)"
expect_match "  and says why" 'run-xorg fatal msg="nobody listens on /var/run/xf86-qubes-socket after 5000 ms" errno=110$' \
    "$(grep ' run-xorg fatal ' $OUT/agent.$RUN.log)"
expect "  no server was started" "absent" "$([ -e /run/qtb/xorg/Xorg.0.log ] || echo absent)"

# E3: how often the server runs the keymap compiler, whether the wrapper
# answered from the prebuilt map, and which files a server start reads.
RUN=$((RUN + 1))
rm -rf /run/qtb/xorg /tmp/.X11-unix /tmp/.X0-lock /run/xf86-qubes-socket
env -i PATH=/usr/bin:/bin strace -f -qq -e trace=execve,open,openat -o $OUT/strace.start.log $T/fake-agent > $OUT/agent.$RUN.log 2>&1 &
AGENT=$!
READY=$(as_user $T/xprobe ready 2>&1)
expect_match "server up under strace" 'x-accepting' "$READY"
rss=$(awk '/^VmRSS:/ { print $2 }' "/proc/$(pidof Xorg)/status")
kill -TERM "$(pidof fake-agent)" 2>/dev/null
wait $AGENT 2>/dev/null
expect "keymap compiler runs once per server start" "1" "$(grep -c 'execve("/usr/bin/xkbcomp"' $OUT/strace.start.log)"
expect "  and the real compiler was not needed" "0" "$(grep -c 'xkbcomp.real' $OUT/strace.start.log)"
echo "INFO  programs executed for a server start: $(sed -n 's/^[0-9]* *execve("\([^"]*\)".*= 0$/\1/p' $OUT/strace.start.log | tr '\n' ' ')"
# Files of the image a start with the default layout opens (the list is
# also what a page-cache warmer would want).
sed -n 's/^[0-9]* *open[a-z]*(.*"\(\/[^"]*[^"\/]\)".*) = [0-9][0-9]*$/\1/p' $OUT/strace.start.log |
    grep -v -E '^/(proc|dev|run|tmp|sys)/' | sed 's|^/lib|/usr/lib|; s|^/bin/|/usr/bin/|' | sort -u > $OUT/files-opened-at-start.txt
echo "INFO  image files opened for a server start: $(wc -l < $OUT/files-opened-at-start.txt) (list: files-opened-at-start.txt), of which keyboard data: $(grep '/usr/share/X11/xkb/' $OUT/files-opened-at-start.txt | tr '\n' ' ')"
echo "MEASURE xorg-rss-kb after-start=$rss glx=$GLX (1920x1080, no client windows, native, grant library stand-in)"

# E3b: the smallest and a large size really come up.
for size in 320x200 3840x2160; do
    start_x 0 "W=${size%x*}" "H=${size#*x}"
    expect "server starts with $size" "screen=$size" "$(as_user $T/xprobe info | awk '{ print $2 }')"
    stop_x
done

# E4: without a system bus the server retries every ten seconds and logs
# an error each time; show how much that is.
start_x 0
sleep 21
n=$(xlog | grep -c 'dbus-core: error connecting to system bus')
bytes=$(xlog | grep 'dbus-core: error connecting to system bus' | wc -c)
expect_match "D-Bus retry: one log line at start and one every 10 s" '^[34]$' "$n"
echo "MEASURE dbus-retry lines-in-21s=$n bytes-per-line=$((bytes / n))"
stop_x

# E5: qtb-init mounts a small tmpfs on the server's log directory, which the
# D-Bus line above fills in a few days.  Here it is full from the start.
mkdir -p /run/qtb/xorg
mount -t tmpfs -o nosuid,nodev,noexec,mode=0750,uid=990,gid=0,size=65536,nr_inodes=256 tmpfs /run/qtb/xorg
head -c 65536 /dev/zero > /run/qtb/xorg/fill 2>/dev/null
RUN=$((RUN + 1))
rm -rf /run/qtb/xorg.conf /tmp/.X11-unix /tmp/.X0-lock /run/xf86-qubes-socket
env -i PATH=/usr/bin:/bin W=1280 H=800 $T/fake-agent > $OUT/agent.$RUN.log 2>&1 &
AGENT=$!
expect_match "log directory full: the server starts and answers" 'x-accepting uid=1000' "$(as_user $T/xprobe ready 2>&1)"
expect "  its log is empty, the mount is the one that was there" "0 990 0 750 1" \
    "$(stat -c %s /run/qtb/xorg/Xorg.0.log) $(stat -c '%u %g %a' /run/qtb/xorg) $(grep -c ' /run/qtb/xorg tmpfs ' /proc/mounts)"
expect_match "  uid 1000 maps a window" 'mapped id=0x[0-9a-f]+ viewable=1 size=200x100 uid=1000' "$(as_user $T/xprobe map 2>&1)"
stop_x
expect "  the server ends with status 0 on SIGTERM" "1" "$(grep -c 'stopped xorg-status=0' $OUT/agent.$RUN.log)"
umount /run/qtb/xorg

echo "== F. start time, native"
# From "qubes-run-xorg start" to the moment a waiting client is served.
time_starts() {  # $1 = label
    : > /tmp/times.total; : > /tmp/times.pre
    i=0
    while [ $i -lt "$RUNS" ]; do
        start_x 0 W=1920 H=1080
        t_start=$(stamp "$(grep -m1 'run-xorg start' $OUT/agent.$RUN.log)")
        t_exec=$(stamp "$(grep -m1 'run-xorg exec' $OUT/agent.$RUN.log)")
        t_ready=$(stamp "$READY")
        echo $((t_ready - t_start)) >> /tmp/times.total
        echo $((t_exec - t_start)) >> /tmp/times.pre
        stop_x
        i=$((i + 1))
    done
    echo "MEASURE xorg-start-us $1 glx=$GLX runs=$RUNS median=$(median < /tmp/times.total) min=$(sort -n /tmp/times.total | head -1) max=$(sort -n /tmp/times.total | tail -1) of-which-before-exec-median=$(median < /tmp/times.pre)"
}
time_starts "prebuilt-keymap"
mount --bind /usr/lib/qtb/xkbcomp.real /usr/bin/xkbcomp
time_starts "real-xkbcomp"
umount /usr/bin/xkbcomp

echo "== G. dynamic loading, native"
# What the dynamic loader itself reports for the long-running programs
# (they are linked with immediate binding, like the stock packages).  The
# programs that use vchans need the real grant library to load at all, so
# the stand-in goes first; nothing below starts an X server.
umount "$(readlink -f /usr/lib/x86_64-linux-gnu/libxengnttab.so.1)"
for prog in "/usr/lib/xorg/Xorg -version" "/usr/bin/qubes-gui -h" "/usr/lib/qubes/qrexec-agent --help" \
    "/usr/bin/qubesdb-daemon" "/usr/bin/qrexec-client-vm" "/usr/lib/qtb/qtb-set-monitor-layout"; do
    # shellcheck disable=SC2086   # program and its argument
    stats=$(LD_DEBUG=statistics $prog 2>&1 </dev/null | awk '
        /total startup time in dynamic loader/ { t = $(NF - 1) " " $NF }
        /number of relocations:/ { r = $NF }
        END { print "loader=" t " relocations=" r }')
    echo "MEASURE dynamic-loading ${prog%% *} $stats"
done

echo "== result: $FAILS failed"
[ "$FAILS" -le 100 ] || FAILS=100
exit "$FAILS"
