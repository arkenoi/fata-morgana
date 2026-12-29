# shellcheck shell=sh
# xen-dom0-test.sh -- dom0 side of run-xen.sh. Sourced by the bench (busybox
# sh in dom0, test/xen-harness/dom0/main.sh) after the guest was started and
# its qrexec agent connected. run-xen.sh puts VARIANT=shutdown|exit|tcp in front.
#
# Prints "XT PASS|FAIL|INFO ..." lines; the exit status fails the bench run.
# shellcheck disable=SC2154  # GUEST_NAME, VARIANT come from the caller
# shellcheck disable=SC2016  # single-quoted texts are scripts for the guest
C="/var/log/xen/console/guest-$GUEST_NAME.log"
XFAIL=0
p() { echo "XT PASS $1"; }
f() { echo "XT FAIL $1 :: $2"; XFAIL=1; }
is() { if [ "$2" = "$3" ]; then p "$1"; else f "$1" "got '$2', expected '$3'"; fi; }
has() { case "$2" in *"$3"*) p "$1" ;; *) f "$1" "'$3' not in: $(echo "$2" | tr '\n' '|')" ;; esac; }
# g USER COMMAND: run a command in the guest over qrexec, both streams
g() { u="$1"; shift; qrun "$u" "$*" < /dev/null 2>&1; }
# rpc USER SERVICE: call a qrexec service the way dom0 does
rpc() { qrexec-client -d "$GUEST_NAME" "$1:QUBESRPC $2 dom0" < /dev/null; }
browser_pid() { g root 'sed "s/.* pid=\([0-9]*\) .*/\1/" /run/qtb/session/browser-id' | tr -d '\r'; }
domain_gone() { ! xl list "$GUEST_NAME" > /dev/null 2>&1; }
wait_gone() {
    n=$(($1 * 10))
    until domain_gone; do n=$((n - 1)); [ "$n" -le 0 ] && return 1; usleep 100000; done
}

# The console lines end in CR LF: patterns for guest_wait_console must not
# be anchored at the end.

# ---- 1. qrexec works with qtb-init as PID 1 ---------------------------------
p "dom0 sees qrexec connected (qrexec-daemon returned 0)"
has "PID 1 of the guest is qtb-init" "$(g root 'readlink /proc/1/exe; cat /proc/1/comm')" "/sbin/init"
has "the agent is the real qrexec-agent, started by PID 1" \
    "$(g root 'for p in /proc/[0-9]*; do [ "$(readlink $p/exe)" = /usr/lib/qubes/qrexec-agent ] && echo "ppid=$(sed -n "s/^PPid:[^0-9]*//p" $p/status)."; done | sort -u')" "ppid=1."
is "a command as the default user runs as uid 1000 without supplementary groups" \
    "$(g DEFAULT 'id -u; id -G')" "1000
1000"

# ---- 2. the preload checkpoint ------------------------------------------------
if grep -q ' session ready ' "$C"; then
    f "session is not ready yet when the checkpoint is called" "already ready: the call cannot be seen blocking"
else
    p "session is not ready yet when the checkpoint is called"
fi
mark_save wfrs-called
rpc DEFAULT qubes.WaitForRunningSystem; rc=$?
mark_save wfrs-returned "rc=$rc"
is "qubes.WaitForRunningSystem (default user) returns 0" "$rc" 0
if grep -q ' session ready ' "$C"; then
    p "it returned only after the session logged ready"
else
    f "it returned only after the session logged ready" "no ready line on the console at return"
fi
is "the ready file exists at return" "$(g root 'test -e /run/qtb/session/ready && echo yes')" yes
took=$(t_between wfrs-called wfrs-returned)
if [ "$VARIANT" = exit ]; then
    # The browser of this variant shows its window after 70 s, and dom0 set
    # /vm-config/qtb-ready-timeout to 600: with the default of 45 s the
    # service would have answered before the session was ready.
    if awk -v t="$took" 'BEGIN { exit !(t > 45) }'; then
        p "the checkpoint waited longer than the default 45 s ($took s) and still returned at readiness"
    else
        f "the checkpoint waited longer than the default 45 s" "$took s"
    fi
fi
case "$(grep -c 'what=bad-qtb-ready-timeout' "$C")" in
    0) p "no complaint about the configured timeout" ;;
    *) f "no complaint about the configured timeout" "$(grep 'bad-qtb-ready-timeout' "$C")" ;;
esac
# The session connects to the X server only after qtb-init saw the GUI agent
# say "started" and passed that on.
order=$(grep -n -o ' init gui-agent-started \| init gui-started\| session x-ready \| session browser-exec ' "$C" | sed 's/^[0-9]*: *//' | tr -s ' \n' ' ')
is "console order: agent started, its readiness passed on, X connection, browser" "$order" \
    "init gui-agent-started init gui-started session x-ready session browser-exec "
is "the marker for the browser user" "$(g DEFAULT 'stat -c "%u:%g %a" /run/qtb/gui-started')" "0:0 644"
has "the agent was started without the fork-server lookup" \
    "$(g root 'for p in /proc/[0-9]*; do [ "$(readlink $p/exe)" = /usr/lib/qubes/qrexec-agent ] && tr "\0" " " < $p/cmdline && echo; done | sort -u')" \
    "/usr/lib/qubes/qrexec-agent --no-fork-server"
rpc root qubes.WaitForSession; is "qubes.WaitForSession (root) returns 0" "$?" 0

# ---- 3. state of the guest ------------------------------------------------------
m=$(g root 'cat /proc/mounts')
has "root is the erofs image, read-only" "$m" "/dev/root / erofs ro"
has "overlay on the Tor Browser data directory" "$m" "overlay /opt/tor-browser/Browser/TorBrowser/Data overlay rw,nosuid,nodev"
has "overlay on /home/user" "$m" "overlay /home/user overlay rw,nosuid,nodev"
# The directories below /run that others than root fill: each a tmpfs of its
# own, so that filling them (20 MB asked for; /run has 16 MiB) leaves /run
# usable for root.
for d in session socks log xorg; do
    has "/run/qtb/$d is a tmpfs of its own, noexec" "$m" "tmpfs /run/qtb/$d tmpfs rw,nosuid,nodev,noexec"
done
case "$(g DEFAULT 'dd if=/dev/zero of=/run/qtb/session/fill bs=65536 count=306 2> /dev/null; stat -c %s /run/qtb/session/fill')" in
    10[0-4][0-9][0-9][0-9][0-9]) p "the browser user filling /run/qtb/session stops at 1 MiB" ;;
    *) f "the browser user filling /run/qtb/session stops at 1 MiB" "$(g DEFAULT 'stat -c %s /run/qtb/session/fill')" ;;
esac
case "$(g root 'dd if=/dev/zero of=/run/qtb/log/fill bs=65536 count=306 2> /dev/null; stat -c %s /run/qtb/log/fill')" in
    4[01][0-9][0-9][0-9][0-9][0-9]) p "a daemon log that grows without end stops at 4 MiB" ;;
    *) f "a daemon log that grows without end stops at 4 MiB" "$(g root 'stat -c %s /run/qtb/log/fill')" ;;
esac
has "  /run has room for root while both are full" \
    "$(g root 'echo x > /run/qtb/fill-probe && echo run-writable; rm -f /run/qtb/fill-probe /run/qtb/session/fill /run/qtb/log/fill')" "run-writable"
is "hardening sysctls: links, files and fifos planted in /tmp, kernel pointers, kernel log, BPF JIT" \
    "$(g root 'cd /proc/sys && for s in fs/protected_symlinks fs/protected_hardlinks fs/protected_regular fs/protected_fifos kernel/kptr_restrict kernel/dmesg_restrict net/core/bpf_jit_harden; do cat $s; done' | tr -d '\r' | tr '\n' ' ')" "1 1 2 2 2 1 2 "
# qtb-session runs under the browser's uid and has the console as stderr.
has "browser user cannot look at the descriptors of qtb-session" \
    "$(g DEFAULT 'ls /proc/$(pidof qtb-session)/fd')" "Permission denied"
s=$(g root 'stat -c "%n %u:%g %a" /dev/xen/* /run/qubes /run/qtb/session /run/qtb/socks /run/qtb/qdb')
echo "$s" | sed 's/^/XT INFO stat /'
for n in evtchn hypercall privcmd xenbus; do
    has "/dev/xen/$n is root:qubes 0660" "$s" "/dev/xen/$n 0:98 660"
done
has "/dev/xen/gntalloc is root:qtbx 0660" "$s" "/dev/xen/gntalloc 0:990 660"
has "/dev/xen/gntdev is for root only" "$s" "/dev/xen/gntdev 0:0 600"
is "no node in /dev/xen is left with other owner or mode" \
    "$(echo "$s" | grep '^/dev/xen/' | grep -v -e ' 0:98 660$' -e '/gntalloc 0:990 660$' -e ' 0:0 600$')" ""
# The real nodes, opened read-write under the identities qtb-init and
# qubes-run-xorg give their children (uid, gid, supplementary groups).
can_open() {
    g root "for d in /dev/xen/*; do /usr/lib/qtb-test/tprobe as $1 /bin/busybox sh -c ': <> '\$d 2>/dev/null && echo \${d##*/}; done" | tr '\n' ' '
}
is "browser user (1000, no groups) can open no Xen device" "$(can_open '1000 1000 -')" ""
is "X server identity (990:990, no groups) can open the grant allocator only" "$(can_open '990 990 -')" "gntalloc "
is "qtb-socks identity (991:991 with 98,990) can open what a vchan server needs, not gntdev" \
    "$(can_open '991 991 98,990')" "evtchn gntalloc hypercall privcmd xenbus "
has "/run/qubes is root:qubes 0750" "$s" "/run/qubes 0:98 750"
has "qtb-socks runs as qtbnet with the groups qubes and qtbx" "$(g root 'cat /run/qtb/log/qtb-socks.log')" \
    "uid=991 euid=991 gid=991 egid=991 groups=98,990 "
out=$(g root 'echo x | /usr/lib/qtb-test/tprobe as 991 991 98,990 /usr/bin/qrexec-client-vm dom0 test.Echo+socks; echo rc=$?' | tr '\n' ' ')
has "a qrexec call to dom0 under qtb-socks's identity reaches the service" "$out" \
    "dom0-test.Echo: service=test.Echo+socks from=$GUEST_NAME arg=socks"
has "  and returns 0" "$out" " rc=0"
out=$(g root 'echo x | /usr/lib/qtb-test/tprobe as 990 990 - /usr/bin/qrexec-client-vm dom0 test.Echo+xserver; echo rc=$?')
case "$out" in
    *dom0-test.Echo*|*rc=0*) f "the X server's identity cannot make qrexec calls" "$out" ;;
    *) p "the X server's identity cannot make qrexec calls" ;;
esac
q=$(g DEFAULT 'cat /run/qtb/qdb')
echo "$q" | sed 's/^/XT INFO qdb /'
is "qdb file: keys as qubesdb-multiread names them, GUI domain from the real qubesdb" \
    "$(echo "$q" | grep '^qubes-gui-domain-xid=')" "qubes-gui-domain-xid=0"
is "qdb file: vm-config key written by dom0" "$(echo "$q" | grep '^vm-config/qtb-screen=')" "vm-config/qtb-screen=1280x800"
is "qdb file: keyboard layout at boot" "$(echo "$q" | grep '^keyboard-layout=')" "keyboard-layout=us++"
is "qdb file: no key with a leading slash" "$(echo "$q" | grep -c '^/')" 0
case "$q" in *random-seed*) f "qdb file has no seed" "seed present" ;; *) p "qdb file has no seed" ;; esac
has "screen size reached the GUI agent stand-in" "$(grep ' init gui-agent-started ' "$C")" "xid=0 w=1280 h=800"
if qubesdb-read -d "$GUEST_NAME" /qubes-random-seed > /dev/null 2>&1; then
    echo "XT INFO seed key still readable in dom0's qubesdb after the guest removed it"
else
    echo "XT INFO seed key is gone from dom0's qubesdb too"
fi
for l in qubesdb-daemon qrexec-agent; do
    g root "tail -n 4 /run/qtb/log/$l.log" | sed "s/^/XT INFO $l.log: /"
done
has "qubesdb synchronised" "$(grep ' init qubesdb-synced ' "$C")" "ms="
case "$(grep -c ' init warn what=\(bad-random-seed\|no-random-seed\|seed-credit-failed\)' "$C")" in
    0) p "the seed from the real qubesdb was decoded and credited" ;;
    *) f "the seed from the real qubesdb was decoded and credited" "$(grep 'random-seed\|seed-credit' "$C")" ;;
esac
has "browser user cannot open /dev/xen/privcmd" "$(g DEFAULT 'cat /dev/xen/privcmd; echo rc=$?')" "Permission denied"
# The agent's socket is in /run/qubes, which only root and group qubes may enter.
has "browser user cannot make qrexec calls" "$(g DEFAULT '/usr/bin/qrexec-client-vm dom0 test.Echo+x; echo rc=$?')" "connect: Permission denied"
has "a member of group qubes can reach the agent's socket" \
    "$(g root '/usr/lib/qtb-test/tprobe as 991 991 98 /bin/busybox ls /run/qubes/')" "qrexec-agent"
D=/opt/tor-browser/Browser/TorBrowser/Data/Browser
is "overlay over erofs: the browser user can write in the profile" \
    "$(g DEFAULT "echo new > $D/profile.default/created && cat $D/profile.default/created $D/profile.default/seed")" "new
seed-data"
# Directories that exist in the image can be removed and renamed only when
# the upper layer (tmpfs) stores extended attributes: CONFIG_TMPFS_XATTR.
# qtb-init says which case it found, and the two must agree.
rm_out=$(g DEFAULT "rm -r $D/Caches/lowerdir && mkdir $D/Caches/lowerdir; echo rc=\$?" | tr '\n' ' ')
mv_out=$(g DEFAULT "mv $D/Caches/lowerdir2 $D/Caches/renamed && ls $D/Caches/renamed; echo rc=\$?" | tr '\n' ' ')
echo "XT INFO overlay rmdir+mkdir of a seed directory: $rm_out"
echo "XT INFO overlay rename of a seed directory: $mv_out"
echo "XT INFO guest dmesg overlayfs: $(g root 'dmesg | grep -i overlayfs' | tr '\n' '|')"
echo "$m" | grep ' overlay ' | sed 's/^/XT INFO mount /'
if grep -q 'what=tmpfs-without-xattr' "$C"; then
    echo "XT INFO this kernel's tmpfs has no extended attributes: plain overlays"
    case "$m" in *redirect_dir=on*|*metacopy=on*) f "without xattr no overlay feature is asked for" "$(echo "$m" | grep ' overlay ')" ;; *) p "without xattr no overlay feature is asked for" ;; esac
    case "$rm_out$mv_out" in *"rc=0"*) f "without xattr the directory operations fail, as the warning says" "$rm_out / $mv_out" ;; *) p "without xattr the directory operations fail, as the warning says" ;; esac
else
    is "both overlays are mounted with redirect_dir and metacopy" "$(echo "$m" | grep ' overlay ' | grep -c 'redirect_dir=on.*metacopy=on')" 2
    is "a directory of the image can be removed and made again" "$rm_out" "rc=0 "
    is "a directory of the image can be renamed and keeps its content" "$mv_out" "file-in-lower rc=0 "
fi
case "$(grep -c 'what=overlay-features-refused' "$C")" in
    0) p "the kernel refused none of the overlay options" ;;
    *) f "the kernel refused none of the overlay options" "$(grep 'overlay-features-refused' "$C")" ;;
esac
is "a change of mode on a large file of the image keeps its content" \
    "$(g DEFAULT "chmod 600 $D/profile.default/large && sha256sum < $D/profile.default/large | cut -d' ' -f1")" \
    "$(g root 'cut -d" " -f1 /etc/qtb-test/large.sha256')"
# The guest reads its clock at some moment between two looks at dom0's: the
# offset is in an interval as long as the qrexec call.
realtime() { sed 's/^realtime=\([0-9.]*\) .*/\1/'; }
t0=$(tprobe clock | realtime); gt=$(g root '/usr/lib/qtb-test/tprobe clock' | realtime); t1=$(tprobe clock | realtime)
off=$(awk -v g="$gt" -v a="$t0" -v b="$t1" 'BEGIN { printf "%.2f %.2f", g - b, g - a }')
if echo "$off" | awk '{ exit !(NF == 2 && $1 <= 1.05 && $2 >= -1.05) }'; then
    p "guest clock within +-1 s of dom0's (offset between ${off% *} and ${off#* } s)"
else
    f "guest clock within +-1 s of dom0's" "offset between ${off% *} and ${off#* } s"
fi
is "hostname" "$(g root hostname)" host
is "descriptor limits" "$(g DEFAULT 'ulimit -S -n; ulimit -H -n')" "1024
524288"

# ---- 4. services ----------------------------------------------------------------
rpc root qubes.SuspendPre; is "qubes.SuspendPre returns 0" "$?" 0
rpc root qubes.SuspendPost; is "qubes.SuspendPost returns 0" "$?" 0
rpc DEFAULT qubes.VMShell; is "qubes.VMShell is refused outside debug mode (126)" "$?" 126
if [ "$VARIANT" != tcp ]; then
    rpc root qubes.WaitForNetworkUplink; is "qubes.WaitForNetworkUplink in mode mux returns 0" "$?" 0
fi

# ---- 4b. network mode tcp: a real Xen network interface ---------------------------
# net_state: address, routes and neighbours of the guest, on one line
net_state() { g root 'ip -4 addr show dev eth0; echo "#"; ip route show; echo "#"; ip neigh show' | tr '\n' ' '; }
net_checks() {
    n=$(net_state)
    echo "XT INFO $1 net: $n"
    has "$1: address /32 on eth0" "$n" "inet 10.137.0.50/32"
    has "$1: host route to the gateway" "$n" "10.137.0.9 dev eth0 scope link"
    has "$1: permanent neighbour entry with the backend's MAC" "$n" "10.137.0.9 dev eth0 lladdr fe:ff:ff:ff:ff:ff"
    case "$n" in *default*) f "$1: no default route" "$n" ;; *) p "$1: no default route" ;; esac
    if ping -c 2 -W 5 10.137.0.50 > /dev/null 2>&1; then p "$1: dom0 (the gateway) reaches the guest"; else f "$1: dom0 (the gateway) reaches the guest" "ping failed"; fi
}
if [ "$VARIANT" = tcp ]; then
    has "qtb-socks got the gateway and the default port" "$(g root 'cat /run/qtb/log/qtb-socks.log')" "args=[-m tcp -H 10.137.0.9 -P 9150]"
    net_checks "boot"
    # What dom0 does when the tor qube was restarted: the old interface goes
    # away, a new one is attached, then the service is called (10 s limit).
    xl network-detach "$GUEST_NAME" 0
    n=100; while g root 'test -e /sys/class/net/eth0' > /dev/null && [ "$n" -gt 0 ]; do n=$((n - 1)); usleep 100000; done
    is "after detach the guest has no eth0" "$(g root 'test -e /sys/class/net/eth0 || echo gone')" gone
    xl network-attach "$GUEST_NAME" script=/etc/xen/scripts/vif-qtb ip=10.137.0.50 backend=0
    mark_save uplink-called
    rpc root qubes.WaitForNetworkUplink; rc=$?
    mark_save uplink-returned "rc=$rc"
    is "qubes.WaitForNetworkUplink after a hot attach returns 0" "$rc" 0
    took=$(t_between uplink-called uplink-returned)
    echo "XT INFO uplink service took $took s (emulated)"
    if awk -v t="$took" 'BEGIN { exit !(t < 10) }'; then p "it answered within dom0's 10 s limit"; else f "it answered within dom0's 10 s limit" "$took s"; fi
    net_checks "hot-attach"
fi

# ---- 5. activation ----------------------------------------------------------------
is "gate is closed before a GUI daemon connects" "$(g root 'test -e /run/qtb/activated || echo closed')" closed
is "the activation hook has not run yet" "$(g root 'test -e /run/qtb/session/hook-activated || echo no')" no
# A preloaded disposable is used under whatever layout dom0 has by then.
if [ "$VARIANT" = shutdown ]; then
    qubesdb-write -d "$GUEST_NAME" /keyboard-layout 'de+nodeadkeys+'
    layout_now='de+nodeadkeys+'
else
    layout_now='us++'
fi
g root 'echo connected > /run/qubes/gui-agent.status' > /dev/null
if guest_wait_console ' init activated' 30; then p "activation when the status file says connected"; else f "activation when the status file says connected" "no activated line"; fi
is "gate is open" "$(g root 'stat -c "%u:%g %a" /run/qtb/activated')" "0:0 644"
n=100; until g root 'test -s /run/qtb/session/hook-activated-qdb' > /dev/null || [ "$n" -le 0 ]; do n=$((n - 1)); usleep 100000; done
hk=$(g root 'cat /run/qtb/session/hook-activated')
has "the activation hook ran as the browser user without groups" "$hk" "uid=1000 euid=1000 gid=1000 egid=1000 groups=none "
has "  with the display in its environment" "$hk" "DISPLAY=:0"
is "the snapshot has dom0's layout of this moment" "$(g DEFAULT 'grep ^keyboard-layout= /run/qtb/qdb')" "keyboard-layout=$layout_now"
is "the hook saw that snapshot" "$(g root 'grep ^keyboard-layout= /run/qtb/session/hook-activated-qdb')" "keyboard-layout=$layout_now"
is "the snapshot is still root's, 0644, with the other keys" \
    "$(g root 'stat -c "%u:%g %a" /run/qtb/qdb; grep -c -e ^qubes-gui-domain-xid=0 -e ^vm-config/qtb-screen=1280x800 /run/qtb/qdb')" "0:0 644
2"
if [ "$VARIANT" = shutdown ]; then
    has "qtb-init logged the change, read from the real qubesdb" "$(grep ' init keyboard-layout ' "$C")" "changed=1 value=de+nodeadkeys+ ms="
    echo "XT INFO $(grep -o ' init keyboard-layout .*' "$C" | tr -d '\r')"
else
    is "unchanged layout: no change is logged" "$(grep -c ' init keyboard-layout changed=1' "$C")" 0
fi
case "$(grep -c 'waiting=qubesdb-read' "$C")" in
    0) p "the read of the layout neither failed nor timed out" ;;
    *) f "the read of the layout neither failed nor timed out" "$(grep 'waiting=qubesdb-read' "$C")" ;;
esac
is "no process of the activation is left behind" \
    "$(g root 'for p in /proc/[0-9]*; do case "$(readlink $p/exe)" in */qubesdb-cmd|*/qubesdb-read|*/on-activated) echo left;; esac; done')" ""

# ---- 6. the end -------------------------------------------------------------------
case "$VARIANT" in
    shutdown)
        mark_save shutdown-issued
        xl shutdown "$GUEST_NAME"
        if guest_wait_console ' init poweroff reason=helper-poweroff' 60; then
            p "xl shutdown: the kernel ran /sbin/poweroff"
        else
            f "xl shutdown: the kernel ran /sbin/poweroff" "no poweroff line"
        fi
        if wait_gone 60; then mark_save domain-gone; p "xl shutdown: the domain is gone"; else f "xl shutdown: the domain is gone" "still listed"; fi
        ;;
    exit | tcp)
        if [ "$VARIANT" = exit ]; then
            # "Save and restart" in the security settings: another process is
            # the browser afterwards, and the guest goes on.
            old=$(browser_pid)
            g root "kill -USR1 $old" > /dev/null
            if guest_wait_console ' session browser-restarted pid=' 60; then
                p "browser restart: the session goes on with the new one"
            else
                f "browser restart: the session goes on with the new one" "no browser-restarted line"
            fi
            sleep 3
            new=$(browser_pid)
            is "browser restart: it is another process, the one named on the console" "pid=$new" \
                "$(grep -o ' session browser-restarted pid=[0-9]*' "$C" | sed 's/.* //' | grep -vx "pid=$old")"
            is "browser restart: the old one is gone, the guest is not ending" \
                "$(g root "ls -d /proc/$old /proc/$new 2> /dev/null; ls /run/qtb/session/ready")$(grep -c ' init poweroff ' "$C")" \
                "/proc/$new
/run/qtb/session/ready0"
        fi
        mark_save browser-closed
        g root "kill -USR1 $(browser_pid)" > /dev/null
        if guest_wait_console ' init poweroff reason=session-exit status=0' 60; then
            p "browser exit: qtb-init powers off with the session's status"
        else
            f "browser exit: qtb-init powers off with the session's status" "no poweroff line"
        fi
        if wait_gone 60; then mark_save domain-gone; p "browser exit: the domain ends by itself"; else f "browser exit: the domain ends by itself" "still listed"; fi
        ;;
esac
[ "$XFAIL" = 0 ]
