# dom0 side of the bench test (busybox sh; sourced by the Xen harness after
# qrexec-agent connected, see test/xen-harness/run.sh "--test").
#
# Asks the guest, over qrexec, everything tests/bench-test.sh needs to know.
# Every check prints "AGT| PASS name" or "AGT| FAIL name: ..."; guest files
# are dumped with a prefix so that the host script can extract them from
# the console log.  The exit status is the number of failed checks.
#
# EXPECT_SCREEN, EXPECT_KEY29, EXPECT_LAYOUT, BOOT_LAYOUT and STRACE are
# prepended by bench-test.sh; qrun, guest_wait_console, mark_save and
# GUEST_NAME come from the harness (dom0/lib.sh).
# shellcheck shell=sh
# Guest commands are single-quoted on purpose: they expand in the guest.
# shellcheck disable=SC2016
fails=0
T=/usr/lib/qtb-test
check() {  # NAME ERE TEXT
    if echo "$3" | grep -qE -- "$2"; then
        echo "AGT| PASS $1"
    else
        echo "AGT| FAIL $1: wanted /$2/, got: $3"
        fails=$((fails + 1))
    fi
}
q() { qrun "$@" </dev/null 2>&1; }
rpc() { qrexec-client -d "$GUEST_NAME" "$1:QUBESRPC $2 dom0" 2>&1; }
dump() {  # PREFIX USER COMMAND: guest output on the console, line by line
    q "$2" "$3" | sed "s/^/$1| /"
}
# strace lines of open calls on stdin -> "NODE:ok(xN) NODE:refused(xN) ..."
xen_opens() {
    sed -n -E 's|.*"(/dev/xen/[a-z]+)".* = (-?)[0-9]+.*|\1 \2|p' | sort | uniq -c |
        awk '{ printf "%s:%s(x%s) ", $2, ($3 == "-" ? "refused" : "ok"), $1 }'
}

# Emulated machine: give the guest time to bring the X server up.
guest_wait_console 'agents-test init-idle' 600 || echo "AGT| FAIL guest init did not finish"
mark_save agents-guest-idle

echo "== qrexec and qubesdb"
check "command as root" '^0 0$' "$(q root 'echo $(id -u) $(id -G)')"
check "command as user: uid 1000, no supplementary group" '^1000 1000 1000$' "$(q user 'echo $(id -u) $(id -g) $(id -G)')"
check "service as default user, executed directly" \
    '^service uid=1000 gid=1000 groups=1000 name=qtbtest.Id from=dom0 home=/home/user$' "$(echo | rpc DEFAULT qtbtest.Id)"
check "service as root" '^service uid=0 gid=0 groups=0 name=qtbtest.Id from=dom0 home=/root$' "$(echo | rpc root qtbtest.Id)"
# A user dom0 names and the guest does not have: the agent must refuse, not
# run the service under some other identity.
out=$(echo | rpc nosuchuser qtbtest.Id; echo "rc=$?")
check "service as a user that does not exist: exit status 125" '^rc=125$' "$(echo "$out" | tail -n 1)"
check "  the service was not executed" '^0$' "$(echo "$out" | grep -c 'service uid=')"
check "qubesdb read by root" "^$GUEST_NAME\$" "$(q root 'qubesdb-read /name')"
check "snapshot has the keyboard layout" '^keyboard-layout=' "$(q root 'grep ^keyboard-layout= /run/qtb/qdb')"
check "snapshot is readable by user" '^name=' "$(q user 'grep ^name= /run/qtb/qdb')"
check "guest to dom0 service as root" "dom0-test.Echo: service=test.Echo\\+root from=$GUEST_NAME arg=root" \
    "$(q root 'echo x | qrexec-client-vm dom0 test.Echo+root; echo rc=$?')"

echo "== who can use the Xen devices"
# Identities by number, as qtb-init and qubes-run-xorg set them (runas
# takes nothing from /etc/group).  NET is the SOCKS helper: uid qtbnet with
# the groups qubes and qtbx.
NET="$T/runas 991 991 98,990"
# can_open UID GID GROUPS: the nodes in /dev/xen that identity can open
# read-write, in alphabetical order.
can_open() {
    q root "for d in /dev/xen/*; do $T/runas $1 $2 $3 /bin/sh -c ': <> '\$d 2>/dev/null && echo \${d##*/}; done" | tr '\n' ' '
}
check "nodes in /dev/xen" '^evtchn gntalloc gntdev hypercall privcmd xenbus $' "$(q root 'ls /dev/xen' | tr '\n' ' ')"
check "browser user (1000, no groups) can open none" '^$' "$(can_open 1000 1000 -)"
check "X server identity (990:990, no groups) can open the grant allocator only" '^gntalloc $' "$(can_open 990 990 -)"
check "SOCKS helper identity (991:991 + 98,990) can open what a vchan server needs" \
    '^evtchn gntalloc hypercall privcmd xenbus $' "$(can_open 991 991 98,990)"
check "group qubes alone does not reach the grant allocator" '^evtchn hypercall privcmd xenbus $' "$(can_open 991 991 98)"
check "the X server identity cannot enter /run/qubes" 'rc=[1-9]' "$(q root "$T/runas 990 990 - ls /run/qubes 2>&1; echo rc=\$?")"
check "guest to dom0 service as the SOCKS helper identity" "dom0-test.Echo: service=test.Echo\\+net from=$GUEST_NAME arg=net.*rc=0" \
    "$(q root "echo x | $NET qrexec-client-vm dom0 test.Echo+net; echo rc=\$?" | tr '\n' ' ')"
# Which devices that call opens, and which it could do without.
q root "echo x | strace -f -qq -e trace=open,openat -o /tmp/qcv.trace $NET qrexec-client-vm dom0 test.Echo+trace" > /dev/null
opened=$(q root "grep '/dev/xen/' /tmp/qcv.trace" | xen_opens)
echo "AGT| INFO qrexec-client-vm as 991 with groups 98,990 opens: $opened"
check "qrexec-client-vm opens grant allocator, event channels, xenstore and privcmd" \
    '/dev/xen/evtchn:ok.*/dev/xen/gntalloc:ok.*/dev/xen/privcmd:ok.*/dev/xen/xenbus:ok' "$opened"
check "  it does not ask for the grant mapping device" '^0$' "$(q root 'grep -c /dev/xen/gntdev /tmp/qcv.trace')"
check "  no device was refused to it" '^$' "$(echo "$opened" | tr ' ' '\n' | grep refused)"
dump QCV root 'grep /dev/xen /tmp/qcv.trace'
out=$(q root "echo x | $T/runas 991 991 98 qrexec-client-vm dom0 test.Echo+nogrant 2>&1; echo rc=\$?")
check "without group qtbx (no grant allocator) the call fails" 'rc=[1-9]' "$out"
check "  and nothing reached dom0" '^0$' "$(echo "$out" | grep -c 'dom0-test.Echo')"
out=$(q root "echo x | $T/runas 990 990 - qrexec-client-vm dom0 test.Echo+xserver 2>&1; echo rc=\$?")
check "the X server identity cannot call out through qrexec" 'rc=[1-9]' "$out"
check "  and nothing reached dom0" '^0$' "$(echo "$out" | grep -c 'dom0-test.Echo')"
out=$(q user 'echo x | qrexec-client-vm dom0 test.Echo+user; echo rc=$?')
check "user cannot call out through qrexec" 'rc=[1-9]' "$out"
check "  and nothing reached dom0" '^0$' "$(echo "$out" | grep -c 'dom0-test.Echo')"
check "user cannot read qubesdb" 'rc=[1-9]' "$(q user 'qubesdb-read /name; echo rc=$?')"
# What the agent hands down to a program it starts as the browser user.
fds=$(q user 'for f in /proc/$$/fd/*; do readlink $f; done' | tr '\n' ' ')
echo "AGT| INFO descriptors of a command run as user: $fds"
check "a command run as user inherits no Xen device and no qrexec socket" '^0$' \
    "$(echo "$fds" | tr ' ' '\n' | grep -c -e /dev/xen -e gntalloc -e /run/qubes)"
check "user cannot open the Xen devices" 'denied.*rc=[1-9]' "$(q user 'cat /dev/xen/xenbus 2>&1 | head -c 100; (: < /dev/xen/gntalloc); echo rc=$?' | tr '\n' ' ')"
dump PERM root 'stat -c "%U:%G %a %n" /run/qubes /run/qubes/* /dev/xen/* /run/xf86-qubes-socket /tmp/.X11-unix /tmp/.X11-unix/X0 /run/qtb /run/qtb/*'
dump QDB root 'cat /run/qtb/qdb'
dump LIBS root 'grep -h -o "/usr/lib[^ ]*libxen[^ ]*" /proc/$(pidof qubes-gui)/maps /proc/$(pidof Xorg)/maps | sort -u'

echo "== GUI agent and X server"
check "agent status" '^started$' "$(q root 'cat /run/qubes/gui-agent.status')"
st=$(q root 'grep -E "^(Uid|Gid|Groups|NoNewPrivs):" /proc/$(pidof Xorg)/status' | tr '\t\n' '  ')
check "Xorg runs as qtbx" 'Uid: 990 990 990 990 +Gid: 990 990 990 990' "$st"
check "Xorg has no supplementary group" 'Groups: +NoNewPrivs: 1' "$st"
check "the only Xen device Xorg holds open is the grant allocator" '^/dev/xen/gntalloc $' \
    "$(q root 'for f in /proc/$(pidof Xorg)/fd/*; do readlink $f; done | grep ^/dev/xen | sort -u' | tr '\n' ' ')"
check "the Xen devices qubes-gui (root) holds open" '^/dev/xen/' \
    "$(q root 'for f in /proc/$(pidof qubes-gui)/fd/*; do readlink $f; done | grep ^/dev/xen | sort -u' | tr '\n' ' ')"
if [ "$STRACE" = 1 ]; then
    # The whole start of the server was traced: every attempt counts, also
    # one that failed.
    # The server and its threads; the keymap compiler it ran is long gone
    # and was a process of its own.
    xpid=$(q root 'pidof Xorg')
    tids=$(q root 'ls /proc/$(pidof Xorg)/task' | tr '\n' '|' | sed 's/|$//')
    tried=$(q root "grep -E '^($tids) .*/dev/xen/' /run/qtb/strace-gui.txt" | xen_opens)
    echo "AGT| INFO Xorg (pid $xpid, tasks $tids) open calls on Xen devices from its start: $tried"
    check "traced from its start, Xorg opens the grant allocator and no other Xen device" '^/dev/xen/gntalloc:ok\(x[0-9]+\) $' "$tried"
    check "  the trace covers the server's start (it opened its configuration)" '^[1-9]' \
        "$(q root "grep -c '^$xpid .*xorg.conf' /run/qtb/strace-gui.txt")"
    dump XTRACE root "grep -E '^($tids) .*\"/dev/(xen|mem|kmem|port)' /run/qtb/strace-gui.txt"
    dump GTRACE root "grep '\"/dev/xen/' /run/qtb/strace-gui.txt | grep -v -E '^($tids) '"
fi
check "Xorg is the direct child of qubes-gui" '^same$' \
    "$(q root '[ "$(sed "s/.*) //" /proc/$(pidof Xorg)/stat | cut -d" " -f2)" = "$(pidof qubes-gui)" ] && echo same')"
check "the X server's log is on its own tmpfs, mounted as qtb-init mounts it" \
    '^tmpfs /run/qtb/xorg tmpfs rw,nosuid,nodev,noexec,.*size=4096k,nr_inodes=256,mode=750,uid=990.* 990:0 750 [1-9][0-9]*$' \
    "$(q root 'grep " /run/qtb/xorg " /proc/mounts; stat -c "%u:%g %a" /run/qtb/xorg; stat -c %s /run/qtb/xorg/Xorg.0.log' | tr '\n' ' ' | sed 's/ $//')"
check "Xorg command line" '^/usr/lib/xorg/Xorg :0 -nolisten tcp -noreset -config /run/qtb/xorg.conf -logfile /run/qtb/xorg/Xorg.0.log $' \
    "$(q root 'tr "\0" " " < /proc/$(pidof Xorg)/cmdline')"
check "screen size as requested, seen by uid 1000" "^uid=1000 screen=$EXPECT_SCREEN " "$(q user "DISPLAY=:0 $T/xprobe info")"
before=$(q root 'grep -c gntalloc /proc/$(pidof Xorg)/maps')
q user "DISPLAY=:0 $T/xprobe map 30 > /tmp/map.out 2>&1 &"
q root "$T/mono wait-word /tmp/map.out mapped 60000 window-mapped" | sed 's/^/AGT| INFO /'
during=$(q root 'grep -c gntalloc /proc/$(pidof Xorg)/maps')
check "uid 1000 maps a window" 'mapped id=0x[0-9a-f]+ viewable=1 size=200x100 uid=1000' "$(q root 'cat /tmp/map.out')"
check "the window's pixmap is shared through the Xen grant device" '^more$' "$([ "$during" -gt "$before" ] && echo more)"
echo "AGT| INFO grant mappings in Xorg: $before before, $during with the window"
check "input driver never slept waiting for the agent" '^0$' "$(q root 'grep -c sleeping /run/qtb/xorg/Xorg.0.log')"
check "no unexpected errors in the Xorg log" '^0$' \
    "$(q root 'grep "(EE)" /run/qtb/xorg/Xorg.0.log | grep -v -e "error, (NI)" -e "dbus-core: error connecting to system bus" -e "Open render /dev/dri/renderD128 fail" | wc -l')"
check "no TCP listener in the guest" '^0$' "$(q root 'cat /proc/net/tcp /proc/net/tcp6 2>/dev/null | awk "\$4 == \"0A\"" | wc -l')"
check "keyboard layout from qubesdb" "layout=evdev\\|pc105\\|$EXPECT_LAYOUT.* key29=$EXPECT_KEY29\$" "$(q user "DISPLAY=:0 $T/xprobe keymap")"

echo "== activation: the layout dom0 has when the disposable is used"
# What qtb-init does when the GUI daemon connects: read /keyboard-layout
# again, bring the snapshot up to date, run the hook as the browser user.
activate() {
    q root 'v=$(qubesdb-read /keyboard-layout) && sed -i "s|^keyboard-layout=.*|keyboard-layout=$v|" /run/qtb/qdb; grep ^keyboard-layout= /run/qtb/qdb'
    q user "DISPLAY=:0 strace -f -qq -e trace=execve,connect -o /tmp/act.trace /usr/lib/qtb/on-activated; echo hook-rc=\$?"
}
keymap_now() { q user "DISPLAY=:0 $T/xprobe keymap"; }
record() { q user 'cat /run/qtb/session/keymap 2>/dev/null || echo none'; }
traced() { q root 'echo execs=$(grep -c "execve(" /tmp/act.trace) connects=$(grep -c "connect(" /tmp/act.trace)'; }
check "unchanged layout: hook exit status" "keyboard-layout=$(echo "$BOOT_LAYOUT" | sed 's/+/\\+/g') hook-rc=0" "$(activate | tr '\n' ' ')"
check "  it executed nothing and connected to nothing" '^execs=1 connects=0$' "$(traced)"
check "  keymap as before" "layout=evdev\\|pc105\\|$EXPECT_LAYOUT.* key29=$EXPECT_KEY29\$" "$(keymap_now)"
qubesdb-write -d "$GUEST_NAME" /keyboard-layout 'fr++'
check "dom0 changes the layout to fr: hook exit status" 'keyboard-layout=fr\+\+ hook-rc=0' "$(activate | tr '\n' ' ')"
check "  it ran setxkbmap" '^execs=2 connects=[1-9]' "$(traced)"
check "  the server has the French layout, no variant, no options" 'layout=evdev\|pc105\|fr,us\|,\|\|* key29=y$' "$(keymap_now)"
check "  recorded for the next time" '^fr,us\|,\|$' "$(record)"
check "  the record is on the browser user's own tmpfs, mounted as qtb-init mounts it" \
    '^tmpfs /run/qtb/session tmpfs rw,nosuid,nodev,noexec,.*size=1024k,nr_inodes=256,mode=755,uid=1000,gid=1000' \
    "$(q root 'grep " /run/qtb/session " /proc/mounts')"
check "the same again: nothing is run" 'hook-rc=0 execs=1 connects=0' "$(activate | tr '\n' ' '; traced)"
qubesdb-write -d "$GUEST_NAME" /keyboard-layout 'us++'
check "dom0 changes the layout back to us: hook exit status" 'keyboard-layout=us\+\+ hook-rc=0' "$(activate | tr '\n' ' ')"
check "  the server has the us layout again" 'layout=evdev\|pc105\|us\|\|.* key29=y$' "$(keymap_now)"
check "  recorded" '^us\|\|$' "$(record)"

echo "== qubes.SetMonitorLayout over qrexec"
check "one monitor: service exit status" '^rc=0$' "$(printf '1280 800 0 0\n' | rpc DEFAULT qubes.SetMonitorLayout; echo "rc=$?")"
check "  screen" '^uid=1000 screen=1280x800 ' "$(q user "DISPLAY=:0 $T/xprobe info")"
check "two monitors with physical size: service exit status" '^rc=0$' \
    "$(printf '1920 1200 0 0 518 324\n1024 768 1920 0 270 203\n' | rpc DEFAULT qubes.SetMonitorLayout; echo "rc=$?")"
check "  screen is the bounding box" '^uid=1000 screen=2944x1200 ' "$(q user "DISPLAY=:0 $T/xprobe info")"
xr=$(q user 'DISPLAY=:0 xrandr --query' | grep '^DUMMY[01] ' | tr '\n' ' ')
check "  outputs" 'DUMMY0 connected (primary )?1920x1200\+0\+0 .*518mm x 324mm.*DUMMY1 connected 1024x768\+1920\+0 .*270mm x 203mm' "$xr"
out=$(printf 'what\n' | rpc DEFAULT qubes.SetMonitorLayout; echo "rc=$?")
check "bad input: refused" 'bad line.*rc=1' "$(echo "$out" | tr '\n' ' ')"
check "back to the first size" '^rc=0$' "$(printf '%s 0 0\n' "$(echo "$EXPECT_SCREEN" | tr x ' ')" | rpc DEFAULT qubes.SetMonitorLayout; echo "rc=$?")"
check "  screen" "^uid=1000 screen=$EXPECT_SCREEN " "$(q user "DISPLAY=:0 $T/xprobe info")"
check "still no unexpected errors in the Xorg log" '^0$' \
    "$(q root 'grep "(EE)" /run/qtb/xorg/Xorg.0.log | grep -v -e "error, (NI)" -e "dbus-core: error connecting to system bus" -e "Open render /dev/dri/renderD128 fail" | wc -l')"

echo "== keymap compiler cost in this machine"
# Five calls each, as the X server makes them: the real compiler, then
# whatever is installed as /usr/bin/xkbcomp in this boot.
xk='-w 1 "-R/usr/share/X11/xkb" -xkm "-" -em1 "a" -emp "> " -eml "b" "/tmp/bench.xkm" < /usr/share/qtb/xkb/default.xkb'
dump XKB root "$T/mono mark real-begin; for i in 1 2 3 4 5; do /bin/sh -c '\"/usr/lib/qtb/xkbcomp.real\" $xk'; done; $T/mono mark real-end; for i in 1 2 3 4 5; do /bin/sh -c '\"/usr/bin/xkbcomp\" $xk'; done; $T/mono mark installed-end"

dump GUI root 'cat /run/qtb/gui-agent.log'
dump XCONF root 'cat /run/qtb/xorg.conf'
dump XLOG root 'cat /run/qtb/xorg/Xorg.0.log'
dump MEM root 'grep -E "^(VmRSS|VmHWM|RssAnon|RssFile|RssShmem):" /proc/$(pidof Xorg)/status /proc/$(pidof qubes-gui)/status /proc/$(pidof qrexec-agent | cut -d" " -f1)/status; grep -E "^(MemTotal|MemFree|MemAvailable|Shmem):" /proc/meminfo'
dump PS root 'ps -o pid,ppid,user,group,vsz,rss,args'

echo "AGT| RESULT fails=$fails"
mark_save agents-test-done
exit "$fails"
