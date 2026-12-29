# shellcheck shell=bash
# lib.sh -- assertions and scenario definitions shared by run-native.sh and
# run-qemu.sh. Sourced.
#
# A scenario is a small set of files laid over the test root:
#   /etc/qtb-test/scenario   how the stand-ins behave (see fakes/lib.sh)
#   /etc/qtb-test/qdb.txt    what "qubesdb-multiread /" prints
#   /etc/qtb/browser.cmd     the "browser" (tests/tprobe.c, xwin)
#   /etc/qtb/browser.env     those it restarts itself as, if it does
# scenario_files writes them; scenario_check reads the console log of the run.

PASSED=0; FAILED=0; FAILED_NAMES=()
ok() { PASSED=$((PASSED + 1)); echo "PASS $SC: $1"; }
bad() { FAILED=$((FAILED + 1)); FAILED_NAMES+=("$SC: $1"); echo "FAIL $SC: $1 :: $2"; }
is() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "got '$2', expected '$3'"; fi; }
has() { if grep -aEq -- "$2" "$LOG"; then ok "$1"; else bad "$1" "no line matches '$2'"; fi; }
hasnt() { if grep -aEq -- "$2" "$LOG"; then bad "$1" "a line matches '$2': $(grep -aE -- "$2" "$LOG" | head -2)"; else ok "$1"; fi; }
count() { is "$1" "$(grep -aEc -- "$2" "$LOG")" "$3"; }
# between DESC VALUE MIN MAX
between() {
    if [ "$2" -ge "$3" ] 2> /dev/null && [ "$2" -le "$4" ]; then ok "$1 ($2)"; else bad "$1" "'$2' is not in [$3, $4]"; fi
}
# ms_between ERE1 ERE2: milliseconds from the first qtb line matching the
# first expression to the first one matching the second ("none" if either is
# missing)
ms_between() {
    awk -v a="$1" -v b="$2" '
        $1 == "qtb" && $0 ~ a && x == "" { x = $2 }
        $1 == "qtb" && $0 ~ b && y == "" { y = $2 }
        END { if (x != "" && y != "") printf "%.0f\n", (y - x) * 1000; else print "none" }' "$LOG"
}
# clock_offset_us: by how much CLOCK_REALTIME was shifted against
# CLOCK_MONOTONIC between the stand-in qubesdb-daemon and the inspector, in
# microseconds. Both lines are exact to a few of them ("tprobe clock").
clock_offset_us() {
    awk '
        # awk numbers have 53 bits: seconds and nanoseconds apart
        function diff_ns(line,   a, r, m) {
            split(line, a, /[ =]/); split(a[4], r, "."); split(a[6], m, ".")
            seconds = r[1] - m[1]; ns = r[2] - m[2]
        }
        /^T clock-before realtime=/ { diff_ns($0); s0 = seconds; n0 = ns; before = 1 }
        /^T clock realtime=/ && before { diff_ns($0); printf "%.0f\n", (seconds - s0) * 1000000 + (ns - n0) / 1000; done = 1; exit }
        END { if (!done) print "none" }' "$LOG"
}
# order DESC ERE...: every expression matches and the first matches are in this order
order() {
    local desc="$1" prev=0 n re; shift
    for re in "$@"; do
        n=$(grep -aEn -- "$re" "$LOG" | head -1 | cut -d: -f1 || true)
        if [ -z "$n" ] || [ "$n" -le "$prev" ]; then
            bad "$desc" "'$re' is missing or out of order"; return
        fi
        prev=$n
    done
    ok "$desc"
}
summary() {
    echo "SUMMARY passed=$PASSED failed=$FAILED"
    if [ "$FAILED" != 0 ]; then printf '  failed: %s\n' "${FAILED_NAMES[@]}"; return 1; fi
}

# shellcheck disable=SC2034  # used by the runners
SCENARIOS_ALL=(normal debug guilate layouthang layoutgone qdbhang qdbfail guidies xdies restarts relaunch
               browserfails tcp tcplate tcpnocarrier)
TS='^qtb [0-9]+\.[0-9]{6}'

# scenario_files NAME DIR
scenario_files() {
    local name="$1" dir="$2" seed after="" extra="" gui="" browser="-b 300" next="" net=""
    local id=/run/qtb/session/browser-id
    seed="$(head -c 64 /dev/urandom | base64 -w0)"
    case "$name" in
        normal) gui=$'GUI_CONNECT=3\nGUI_FLAP=1'; after=activation
                net=$'qubes-ip = 10.137.0.50\nqubes-gateway = 10.137.0.9' ;;
        debug) gui="GUI_CONNECT=1"; extra="vm-config/qtb-debug = 1"; after=poweroff-helper ;;
        # The agent is ready for clients 3 s after the X server is; dom0's
        # keyboard layout has changed since boot.
        guilate) gui=$'GUI_STARTED_DELAY=3\nGUI_CONNECT=1\nQDB_LAYOUT_NOW=de+nodeadkeys+'; after=activation
                 extra="vm-config/qtb-ready-timeout = 600" ;;
        layouthang) gui=$'GUI_CONNECT=1\nQDB_READ_MODE=hang'; after=activation ;;
        layoutgone) gui=$'GUI_CONNECT=1\nQDB_READ_MODE=absent'; after=activation
                    extra="vm-config/qtb-ready-timeout = 0" ;;
        qdbhang) gui="QDB_MODE=hang"; after=sigint ;;
        qdbfail) gui="QDB_MODE=fail"; after=sigterm ;;
        guidies) gui="GUI_DIE_AFTER=3"; after=none ;;
        # The X server dies while no GUI daemon is there: the agent does not
        # notice, the browser does.
        xdies) gui=$'GUI_DIE_AFTER=1\nGUI_STAYS=1'; browser="-b 300 -q"; after=none ;;
        # QEMU only (run-qemu.sh): "qtb.debug qtb.prefetch=0" on the kernel
        # command line, and a kernel that seems to lack the sysctls.
        reduced) ;;
        restarts) gui=$'AGENT_DIE_AFTER=2\nSOCKS_DIE_AFTER=1'; after=restarts ;;
        # The browser restarts itself twice, as after a change of the
        # security level, before it is closed.
        relaunch) next="-W 1000 -H 700 -b 300 -o $id|-W 900 -H 600 -o $id -x 5"; after=relaunch ;;
        browserfails) browser="-n -l 500 -x 3"; after=none ;;
        tcp) after=uplink ;;
        tcplate) after=uplink-absent ;;
        tcpnocarrier) after=uplink-nocarrier ;;
        *) echo "unknown scenario $name" >&2; return 1 ;;
    esac
    case "$name" in tcp*)
        net=$'qubes-ip = 10.137.0.50\nqubes-gateway = 10.137.0.9\nvm-config/qtb-net = tcp\nvm-config/qtb-socks-port = 9050' ;;
    esac
    mkdir -p "$dir/etc/qtb-test" "$dir/etc/qtb"
    printf '%s\nAFTER_INSPECT=%s\n' "$gui" "${after:-end}" > "$dir/etc/qtb-test/scenario"
    # The real output format, with things a parser must cope with: keys the
    # guest has no business with, a value containing " = " and an escape, a
    # repeated key, a line that is no entry.
    cat > "$dir/etc/qtb-test/qdb.txt" <<EOT
name = disp4242
default-user = user
qubes-gui-domain-xid = 7
qubes-random-seed = $seed
keyboard-layout = us++
qubes-secret-thing = must-not-appear
vm-config/qtb-screen = 1280x800
vm-config/other-key = a = b \\x0a end
vm-config/qtb-screen = 640x480
this is not an entry
$net
$extra
EOT
    # shellcheck disable=SC2086  # $browser is a list of words
    printf '%s\n' /opt/tor-browser/Browser /usr/lib/qtb-test/tprobe xwin -W 1000 -H 700 \
        -o "$id" $browser > "$dir/etc/qtb/browser.cmd"
    rm -f "$dir/etc/qtb/browser.env"   # native runs use one root for all scenarios
    [ -z "$next" ] || printf 'QTB_TEST_NEXT=%s\n' "$next" > "$dir/etc/qtb/browser.env"
}

# The identity line of a root daemon started by qtb-init: own session, cwd /,
# stdin /dev/null, no_new_privs. $1: where its stderr goes (stdout of the
# reporting helper is a pipe of the stand-in's shell).
root_daemon() {
    printf '%s' "uid=0 euid=0 gid=0 egid=0 groups=[^ ]* nnp=1 pid=[0-9]+ ppid=([0-9]+) pgid=\\1 sid=\\1 umask=022 cwd=/ fd0=/dev/null fd1=[^ ]+ fd2=$1 "
}

# scenario_check NAME WHERE   (WHERE: native or qemu; LOG is the console log)
scenario_check() {
    local name="$1" where="$2" e agent_out=/run/qtb/log/qrexec-agent.log gui_out=/run/qtb/log/qubes-gui.log bad_lines
    local slack=1 offset
    SC="$where/$name"
    # Upper bounds on times: the emulated machine gets five times as long.
    [ "$where" = qemu ] && slack=5
    # In debug mode the daemons write to the console. The agent is started
    # before qubesdb is read, so a debug flag from there comes too late for it;
    # the one on the kernel command line (QEMU runs) does not.
    [ "$name" = debug ] && gui_out=/dev/console
    case "$where/$name" in qemu/debug | qemu/reduced) agent_out=/dev/console ;; esac

    bad_lines=$(grep -a '^qtb ' "$LOG" | grep -avEc "$TS (init|session|rpc) [a-z0-9-]+( [a-z_0-9]+=[^ ]*)*\$" || true)
    is "every qtb line has the specified format" "$bad_lines" 0
    has "first line of init" "$TS init start\$"
    has "agent started as root, own session, output to its log" \
        "^T id qrexec-agent $(root_daemon "$agent_out").*\\[PATH=/usr/sbin:/usr/bin:/sbin:/bin\\]"
    has "agent: told that there is no fork server" "^T id qrexec-agent .* args=\\[--no-fork-server\\]\$"
    order "agent is started before the overlays, qubesdb and the GUI agent" \
        "$TS init start\$" "$TS init qrexec-agent-started pid=[0-9]+\$" "^T id qubesdb-daemon " \
        "$TS init gui-agent-started "
    if [ "$where" = native ]; then
        has "clock offset: skipped without CAP_SYS_TIME (native runs must not touch the clock)" \
            "$TS init warn what=clock-offset-skipped errno=1\$"
    elif [ "$name" != browserfails ]; then
        # Not there: the machine powers off while the inspector still starts,
        # and whether it gets to its first line is a matter of luck.
        offset=$(clock_offset_us)
        between "clock offset: within +-1 s (microseconds)" "$offset" -1000050 1000050
    fi

    case "$name" in
    qdbhang)
        has "timeout is logged with what timed out" "$TS init warn what=timeout waiting=qubesdb-daemon ms=30000 using=defaults\$"
        hasnt "no qubesdb-synced line" " init qubesdb-synced"
        has "GUI agent started with the defaults" "$TS init gui-agent-started pid=[0-9]+ xid=0 w=1920 h=1080\$"
        has "session still becomes ready" "$TS session ready "
        has "no qdb file" "^T stat /run/qtb/qdb absent\$"
        order "SIGINT to PID 1 (what the kernel sends for ctrl-alt-del): power-off, with the signal as the reason" \
            "^T sigint-sent\$" "$TS init poweroff reason=signal-2\$"
        return ;;
    qdbfail)
        has "failure is logged" "$TS init warn what=qubesdb-daemon-failed status=0x100 using=defaults\$"
        has "the daemon's own message is quoted" "$TS init log src=qubesdb-daemon text=open_logfile:_Read-only_file_system\$"
        has "GUI agent started with the defaults" "$TS init gui-agent-started pid=[0-9]+ xid=0 w=1920 h=1080\$"
        has "session still becomes ready" "$TS session ready "
        order "SIGTERM to PID 1: power-off, with the signal as the reason" "^T sigterm-sent\$" \
            "$TS init poweroff reason=signal-15\$"
        return ;;
    browserfails)
        has "session reports the failure" "$TS session browser-exit status=3 ready=0\$"
        has "power-off with the browser's status" "$TS init poweroff reason=session-exit status=3\$"
        has "the daemons' last log lines are shown for an abnormal end" "$TS init log src=qtb-socks text=T_id_qtb-socks"
        return ;;
    guidies)
        has "session was ready" "$TS session ready "
        order "power-off when the GUI agent (X server) dies" "^T gui killing-x\$" \
            "$TS init log src=qubes-gui text=x_server_gone\$" \
            "$TS init poweroff reason=gui-agent-exit status=1\$"
        return ;;
    xdies)
        order "X server dies while the GUI agent waits for a daemon: the browser's end powers off" \
            "$TS session ready " "^T gui killing-x\$" \
            "$TS session browser-exit status=1 ready=1\$" "$TS init poweroff reason=session-exit status=1\$"
        hasnt "  the agent had not ended" "what=child-exit name=qubes-gui"
        return ;;
    reduced)
        for e in fs/protected_symlinks fs/protected_hardlinks fs/protected_regular fs/protected_fifos \
                 kernel/kptr_restrict kernel/dmesg_restrict net/core/bpf_jit_harden; do
            count "debug: a sysctl the kernel does not have is mentioned once: $e" "$TS init sysctl-missing name=$e\$" 1
        done
        hasnt "  and is no reason for a warning" "what=sysctl-failed"
        order "  nor for anything else: the start goes on" "$TS init sysctl-missing " \
            "$TS init qrexec-agent-started " "$TS session ready "
        has "qtb.prefetch=0: said in debug mode" "$TS init prefetch-off\$"
        hasnt "qtb.prefetch=0: no warmer" " init prefetch-(done|skipped)"
        return ;;
    esac

    # ---- scenarios in which everything starts and the inspector reports ----
    has "qubesdb-daemon run as root with argument 0" "^T id qubesdb-daemon uid=0 .* args=\\[0\\]\$"
    order "milestones in the specified order" "$TS init start\$" "$TS init qrexec-agent-started " \
        "$TS init qubesdb-synced ms=[0-9]+\$" "$TS init gui-agent-started pid=[0-9]+ xid=7 w=1280 h=800\$" \
        "$TS init gui-started\$" \
        "$TS session x-ready w=1280 h=800\$" "$TS session browser-exec pid=[0-9]+\$" \
        "$TS session window-mapped id=0x[0-9a-f]+ w=1000 h=700\$" "$TS session ready quiesced=1 "
    order "the session connects to the X server only when the GUI agent is ready for clients" \
        "^T gui x-accepting\$" "^T gui writing-started browser-ran=0\$" "$TS init gui-started\$" \
        "$TS session x-ready " "$TS session browser-exec "
    count "exactly one gui-started line" " init gui-started\$" 1
    has "marker /run/qtb/gui-started root 0644" "^T stat /run/qtb/gui-started 0:0 644\$"
    has "browser user cannot create or change the marker" "^T try user-makes-marker rc=[1-9]"
    has "inspector saw the ready file" "^T inspect ready-file-seen\$"
    has "inspector finished" "^T inspect done\$"

    has "qubes-gui: root, -d <xid from qubesdb>" "^T id qubes-gui $(root_daemon "$gui_out").* args=\\[-d 7\\]\$"
    for e in W=1280 H=800 DISPLAY=:0; do
        has "qubes-gui: $e in the environment" "^T id qubes-gui .*\\[$e\\]"
    done
    has "qtb-socks: uid 991, gid 991, groups qubes and qtbx, no_new_privs" \
        "T id qtb-socks uid=991 euid=991 gid=991 egid=991 groups=98,990 nnp=1 .* cwd=/ fd0=/dev/null "
    has "qtb-socks: the gate is closed when it starts, the gate's directory exists" \
        "T socks-start n=1 gate=closed gate-dir=0:0:755\$"
    has "browser: uid 1000, gid 1000, no groups, no_new_privs" \
        "^T id browser-id uid=1000 euid=1000 gid=1000 egid=1000 groups=none nnp=1 "
    has "hook on-x-ready: as the user" "^T id hook-x-ready uid=1000 euid=1000 gid=1000 egid=1000 groups=none nnp=1 .*\\[DISPLAY=:0\\]"
    has "X server (started by the stand-in agent as qtbx) accepted" "$TS session x-ready "

    has "mount /proc" "^T mount proc /proc proc rw,nosuid,nodev,noexec"
    has "mount /sys" "^T mount sysfs /sys sysfs rw,nosuid,nodev,noexec"
    has "mount /dev/pts" "^T mount devpts /dev/pts devpts rw,nosuid,noexec,.*mode=620,ptmxmode=666"
    has "mount /run: tmpfs nosuid,nodev, 16 MiB" "^T mount tmpfs /run tmpfs rw,nosuid,nodev,.*size=16384k,.*mode=755"
    has "mount /tmp: tmpfs nosuid,nodev, size limit" "^T mount tmpfs /tmp tmpfs rw,nosuid,nodev,.*size=[0-9]+k"
    has "mount /dev/shm: tmpfs nosuid,nodev, size limit" "^T mount tmpfs /dev/shm tmpfs rw,nosuid,nodev,.*size=[0-9]+k"
    has "mount /run/qtb/ovl: own tmpfs, size limit, 0700" "^T mount tmpfs /run/qtb/ovl tmpfs rw,nosuid,nodev,.*size=[0-9]+k,.*mode=700"
    has "overlay on the Tor Browser data directory" \
        "^T mount overlay /opt/tor-browser/Browser/TorBrowser/Data overlay rw,nosuid,nodev,.*lowerdir=/opt/tor-browser/Browser/TorBrowser/Data,upperdir=/run/qtb/ovl/data/upper,workdir=/run/qtb/ovl/data/work"
    has "overlay on /home/user" \
        "^T mount overlay /home/user overlay rw,nosuid,nodev,.*lowerdir=/home/user,upperdir=/run/qtb/ovl/home/upper,workdir=/run/qtb/ovl/home/work"

    has "/tmp 1777 root" "^T stat /tmp 0:0 1777\$"
    has "/dev/shm 1777 root" "^T stat /dev/shm 0:0 1777\$"
    has "/tmp/.X11-unix 1777 root" "^T stat /tmp/.X11-unix 0:0 1777\$"
    has "/run/qubes root:qubes 0750" "^T stat /run/qubes 0:98 750\$"
    has "/run/qtb root 0755" "^T stat /run/qtb 0:0 755\$"
    has "/run/qtb/session owned by the browser user" "^T stat /run/qtb/session 1000:1000 755\$"
    has "/run/qtb/socks owned by qtbnet" "^T stat /run/qtb/socks 991:991 755\$"
    has "/run/qtb/ovl root 0700" "^T stat /run/qtb/ovl 0:0 700\$"
    has "/run/qtb/log root 0700" "^T stat /run/qtb/log 0:0 700\$"
    has "/run/qtb/xorg owned by qtbx, 0750 (as qubes-run-xorg leaves it)" "^T stat /run/qtb/xorg 990:0 750\$"
    has "/run/qtb/qdb root 0644" "^T stat /run/qtb/qdb 0:0 644\$"
    has "merged data directory keeps owner and mode of the lower one" "^T stat /opt/tor-browser/Browser/TorBrowser/Data 1000:1000 755\$"
    has "merged /home/user keeps owner and mode of the lower one" "^T stat /home/user 1000:1000 700\$"
    if [ "$where" = native ]; then
        for e in evtchn hypercall privcmd xenbus; do
            has "/dev/xen/$e root:qubes 0660" "^T stat /dev/xen/$e 0:98 660\$"
        done
        has "/dev/xen/gntalloc root:qtbx 0660" "^T stat /dev/xen/gntalloc 0:990 660\$"
        has "/dev/xen/gntdev root only" "^T stat /dev/xen/gntdev 0:0 600\$"
        has "a node qtb-init does not know is closed to everybody but root" "^T stat /dev/xen/future-node 0:0 600\$"
        has "group qubes can open /dev/xen/evtchn" "^T try net-xen rc=0 out=ok \$"
        has "qtbnet (groups qubes, qtbx) can open what a vchan server needs, and no more" \
            "^T try net-xen-all rc=0 out=evtchn gntalloc hypercall privcmd xenbus \\. \$"
        has "group qubes alone does not open the grant allocator" \
            "^T try qubes-xen-all rc=0 out=evtchn hypercall privcmd xenbus \\. \$"
        has "the X server's identity (qtbx, no groups) can open gntalloc and nothing else" \
            "^T try x-xen-all rc=0 out=gntalloc \\. \$"
        has "browser user cannot open any Xen device" "^T try user-xen-all rc=0 out=\\. \$"
    else
        has "missing /dev/xen is reported (plain QEMU is not Xen)" "$TS init warn what=no-dev-xen errno=2\$"
    fi

    has "overlay: the seed is readable" "^T try data-read rc=0 out=seed-data \$"
    has "overlay: the browser user can create a file in the profile" "^T try data-create rc=0 out=new \$"
    has "overlay: ... modify a seed file" "^T try data-modify rc=0 out=changed \$"
    has "overlay: ... remove a seed file" "^T try data-remove rc=0 out=created large seed \$"
    has "overlay: ... write in /home/user" "^T try home-create rc=0 out=new seed-home \$"
    has "overlay: the changes are in the tmpfs upper directories" "^T try ovl-upper-has rc=0 out=.*created.*created"
    has "browser user cannot open the gate" "^T try user-opens-gate rc=[1-9]"
    has "browser user cannot create or change the debug marker (the shell services depend on it)" \
        "^T try user-makes-debug rc=[1-9]"
    has "browser user can write in /run/qtb/session" "^T try user-session-dir rc=0 out=ok \$"
    has "mount /run/qtb/session: the browser user's own tmpfs, noexec, 1 MiB, 256 inodes" \
        "^T mount tmpfs /run/qtb/session tmpfs rw,nosuid,nodev,noexec,.*size=1024k,nr_inodes=256,mode=755,uid=1000,gid=1000"
    has "mount /run/qtb/log: own tmpfs, 4 MiB, 256 inodes, 0700" \
        "^T mount tmpfs /run/qtb/log tmpfs rw,nosuid,nodev,noexec,.*size=4096k,nr_inodes=256,mode=700"
    has "mount /run/qtb/xorg: the X server's own tmpfs, 4 MiB, 256 inodes, 0750" \
        "^T mount tmpfs /run/qtb/xorg tmpfs rw,nosuid,nodev,noexec,.*size=4096k,nr_inodes=256,mode=750,uid=990"
    has "mount /run/qtb/socks: qtbnet's own tmpfs, 1 MiB, 256 inodes" \
        "^T mount tmpfs /run/qtb/socks tmpfs rw,nosuid,nodev,noexec,.*size=1024k,nr_inodes=256,mode=755,uid=991,gid=991"
    # Probed in these scenarios only (see the inspector). Every bound less
    # the pages of the few files already there.
    case "$name" in restarts | tcp | tcplate | tcpnocarrier)
        has "browser user filling /run/qtb/session: stops at that directory's bound" \
            "^T try user-fills-session rc=0 out=10[0-4][0-9]{4} \$"
        has "a daemon log that grows without end: stops at its directory's bound" \
            "^T try log-fills rc=0 out=4[01][0-9]{5} \$"
        has "the X server filling /run/qtb/xorg: stops at that directory's bound" \
            "^T try x-fills-xorg rc=0 out=4[01][0-9]{5} \$"
        has "qtbnet filling /run/qtb/socks: stops at that directory's bound" \
            "^T try net-fills-socks rc=0 out=10[0-4][0-9]{4} \$"
        has "  /run has room for root while all four are full" "^T try run-while-all-full rc=0 out=run-writable \$"
        has "  the number of files there is bounded too" "^T try user-many-files rc=0 out=2[0-5][0-9] \$" ;;
    esac
    has "browser user cannot look at the descriptors of qtb-session, which runs under its uid" \
        "^T try user-session-fds rc=[1-9][0-9]* out=.*Permission denied"
    has "  nor take the console, qtb-session's stderr, from it" \
        "^T try user-takes-console rc=111 out=.*pidfd_getfd: Operation not permitted"
    hasnt "  nothing was written through a taken descriptor" "^T taken descriptor"
    has "browser: started with stdio and no other descriptor (3 is its own X connection)" "^T fds browser 0 1 2 3 \$"
    has "browser user cannot enter /run/qubes" "^T try user-run-qubes rc=[1-9]"
    has "browser user cannot open /dev/xen/privcmd" "^T try user-xen rc=[1-9]"
    has "browser user cannot see the overlay upper directories" "^T try user-ovl-upper rc=[1-9]"
    has "browser user cannot read the daemon logs" "^T try user-log-dir rc=[1-9]"
    has "qtbnet (group qubes) can enter /run/qubes" "^T try net-run-qubes rc=0 out=ok \$"
    has "the X server's identity cannot enter /run/qubes" "^T try x-run-qubes rc=[1-9]"

    # The probe reads the snapshot when the inspection gets to it, which on
    # a slow machine can be after the activation rewrote the layout.
    case "$name" in
        guilate) e='keyboard-layout=(us\+\+|de\+nodeadkeys\+) ' ;;
        layoutgone) e='(keyboard-layout=us\+\+ )?' ;;
        *) e='keyboard-layout=us\+\+ ' ;;
    esac
    has "qdb file: wanted keys without a leading slash, first value of a repeated key, value with ' = ' kept" \
        "^T try user-qdb rc=0 out=qubes-gui-domain-xid=7 ${e}vm-config/qtb-screen=1280x800 vm-config/other-key=a = b \\\\x0a end "
    hasnt "qdb file: no key outside the list" "^T try user-qdb .*(qubes-secret-thing|[= ]name=|default-user)"
    hasnt "qdb file: the random seed is not in it" "^T try user-qdb .*random-seed"
    has "the seed key is removed from qubesdb afterwards, as root" "^T qubesdb-rm args=\\[/qubes-random-seed\\] uid=0\$"
    hasnt "the seed was accepted" " init warn what=(bad-random-seed|no-random-seed|seed-credit-failed)"
    # Depends on the kernel (CONFIG_TMPFS_XATTR), so the check is that the
    # warning is there exactly when the operation fails.
    has "overlay: a change of mode leaves the content intact" "^T try ovl-chmod rc=0 out=600:262144 intact \$"
    hasnt "overlay: the kernel refused none of the mount options" "what=overlay-features-refused"
    if grep -aq '^T try ovl-rmdir-mkdir rc=0 ' "$LOG"; then
        hasnt "a seed directory can be removed and re-created: no warning about xattrs" "what=tmpfs-without-xattr"
        count "both overlays are mounted with redirect_dir=on and metacopy=on" \
            "^T mount overlay .*,redirect_dir=on,.*metacopy=on" 2
        has "a seed directory can be renamed" "^T try ovl-rename-dir rc=0 out=file-in-lower "
        has "metacopy: a change of mode copies no data to the tmpfs" "^T try ovl-chmod-upper rc=0 out=262144:0 \$"
    else
        has "a seed directory cannot be removed (tmpfs without xattrs): qtb-init warned about it" \
            "$TS init warn what=tmpfs-without-xattr errno=95 effect=overlay-cannot-remove-image-directories\$"
        hasnt "tmpfs without xattrs: the overlays are mounted without redirect_dir and metacopy" \
            "^T mount overlay .*(redirect_dir=on|metacopy=on)"
        has "tmpfs without xattrs: a change of mode copies the file up" "^T try ovl-chmod-upper rc=0 out=262144:[1-9][0-9]* \$"
    fi
    if [ "$where" = qemu ]; then
        # On the build machine they would be the build machine's.
        has "sysctls: all set when the first program starts" \
            "^T sysctl-at-agent-start fs/protected_symlinks=1 fs/protected_hardlinks=1 fs/protected_regular=2 fs/protected_fifos=2 kernel/kptr_restrict=2 kernel/dmesg_restrict=1 net/core/bpf_jit_harden=2 \$"
        has "sysctls: root does not write into a file the browser user planted in /tmp" \
            "^T try root-into-planted rc=[1-9][0-9]* out=.*Permission denied"
        has "  whose owner can" "^T try user-plants rc=0 out=ok \$"
        has "sysctls: the browser user cannot read the kernel log" "^T try user-dmesg rc=[1-9][0-9]* out=.*not permitted"
    fi
    hasnt "sysctls: none refused, none missing outside debug mode" " init (warn what=sysctl-failed|sysctl-missing) "
    has "hostname" "^T hostname host\$"
    if [ "$where" = native ]; then
        has "descriptor limit: failure to raise it is reported (no CAP_SYS_RESOURCE in the build container)" \
            "$TS init warn what=nofile-limit-failed errno=1\$"
    else
        has "descriptor limits" "^T nofile soft=1024 hard=524288\$"
    fi
    has "loopback is up" "^T lo flags=0x[0-9a-f]*[13579bdf]\$"
    has "no zombies left by PID 1" "^T zombies-of-pid1 0\$"

    case "$name" in
    normal)
        has "mode mux with a netvm attached: warning" "$TS init warn what=netvm-attached-but-unused mode=mux\$"
        has "qtb-socks: arguments for mode mux" "T id qtb-socks .* args=\\[-m mux\\]\$"
        hasnt "mode mux: eth0 is not configured" "^T net addr .*10\\.137\\.0\\.50"
        has "gate is closed while preloaded (no GUI daemon yet)" "^T stat /run/qtb/activated absent\$"
        order "activation follows 'connected' in the status file, after readiness" "$TS session ready " \
            "^T gui writing-connected\$" "$TS init activated\$"
        has "gate file root 0644" "^T gate 0:0 644\$"
        has "hook on-activated: as the user, with DISPLAY" "^T id hook-activated uid=1000 euid=1000 gid=1000 egid=1000 groups=none nnp=1 .*\\[DISPLAY=:0\\]"
        order "activation is sticky over a GUI daemon disconnect" "^T gui writing-started-again\$" \
            "^T gate-after-disconnect 0:0 644\$" "^T status-file started\$"
        count "exactly one activated line" " init activated\$" 1
        order "activation: the gate is opened before qubesdb is asked for the keyboard layout" \
            "$TS init activated\$" "^T qubesdb-read args=\\[/keyboard-layout\\] uid=0\$"
        count "activation: qubesdb is asked once" "^T qubesdb-read " 1
        hasnt "layout unchanged: no keyboard-layout line outside debug mode" " init keyboard-layout "
        has "layout unchanged: the snapshot is as written at boot, root 0644" \
            "^T qdb-after-activation 0:0 644 qubes-gui-domain-xid=7 keyboard-layout=us\\+\\+ vm-config/qtb-screen=1280x800 vm-config/other-key=a = b \\\\x0a end qubes-ip=10.137.0.50 qubes-gateway=10.137.0.9 \$"
        has "layout unchanged: the hook finds the boot value" "^T hook-activated-qdb .*keyboard-layout=us\\+\\+ "
        has "activation leaves no other file in /run/qtb" "^T run-qtb-names activated gui-started log ovl qdb session socks xorg \$"
        has "no zombies left by PID 1 after activation" "^T zombies-after-activation 0\$"
        order "power-off when the browser exits, with its status" "^T ending browser\$" \
            "$TS session browser-exit status=0 ready=1\$" "$TS init poweroff reason=session-exit status=0\$"
        hasnt "no error lines" " (init|session) error "
        [ "$where" = qemu ] && has "logger stub is silent outside debug mode" "^T kmsg 0\$"
        ;;
    debug)
        has "debug marker exists" "^T stat /run/qtb/debug 0:0 644\$"
        has "debug: verbose lines" "$TS init debug-on\$"
        has "debug: seed credited, 512 bits" "$TS init seed-credited bits=512\$"
        # The qubesdb flag arrives at step 6; only the kernel command line
        # switches debugging on before the warmer is started.
        # That command line also has words that contain "qtb.prefetch=0".
        [ "$where" = qemu ] && has "debug: prefetch read the listed files, skipped the missing one" \
            "$TS init prefetch-done files=2 missing=1 bytes=[0-9]+ ms=[0-9]+\$"
        has "debug: qtb-socks gets -v" "T id qtb-socks .* args=\\[-m mux -v\\]\$"
        # Like the warmer, the overlays come before the flag from qubesdb.
        if [ "$where" = qemu ]; then
            if grep -aq '^T try ovl-rmdir-mkdir rc=0 ' "$LOG"; then e=on; else e=off; fi
            count "debug: what each overlay was mounted with" \
                "$TS init overlay name=(data|home) redirect_dir=$e metacopy=$e\$" 2
        fi
        has "debug: the session says how long it waited for the GUI agent" \
            "$TS session gui-agent-ready waited_ms=[0-9]+\$"
        order "debug: an unchanged keyboard layout is reported at activation" "$TS init activated\$" \
            "$TS init keyboard-layout changed=0 ms=[0-9]+\$"
        has "debug: session-started line" "$TS init session-started pid=[0-9]+ net=mux\$"
        if [ "$where" = qemu ]; then
            has "clock offset applied" "$TS init clock-offset-applied\$"
            has "logger stub writes to the kernel log in debug mode" "^T kmsg 1\$"
        fi
        order "power-off through /sbin/poweroff (what 'xl shutdown' makes the kernel run)" \
            "^T calling /sbin/poweroff\$" "$TS init poweroff reason=helper-poweroff\$"
        ;;
    guilate)
        between "late agent: X connection at least 3 s after the GUI agent was started (ms)" \
            "$(ms_between ' init gui-agent-started ' ' session x-ready ')" 3000 $((60000 * slack))
        between "late agent: X connection right after qtb-init passed the news on (ms)" \
            "$(ms_between ' init gui-started$' ' session x-ready ')" 0 $((1000 * slack))
        order "activation: gate, then the layout from qubesdb" "$TS init activated\$" \
            "^T qubesdb-read args=\\[/keyboard-layout\\] uid=0\$" \
            "$TS init keyboard-layout changed=1 value=de\\+nodeadkeys\\+ ms=[0-9]+\$"
        has "layout changed: the hook finds the new value in the snapshot" \
            "^T hook-activated-qdb qubes-gui-domain-xid=7 keyboard-layout=de\\+nodeadkeys\\+ vm-config/qtb-screen=1280x800 "
        has "layout changed: snapshot has the new value, everything else as at boot, root 0644" \
            "^T qdb-after-activation 0:0 644 qubes-gui-domain-xid=7 keyboard-layout=de\\+nodeadkeys\\+ vm-config/qtb-screen=1280x800 vm-config/other-key=a = b \\\\x0a end vm-config/qtb-ready-timeout=600 \$"
        has "activation leaves no other file in /run/qtb" "^T run-qtb-names activated gui-started log ovl qdb session socks xorg \$"
        has "hook on-activated ran as the user" "^T id hook-activated uid=1000 euid=1000 gid=1000 egid=1000 groups=none nnp=1 "
        hasnt "a valid qtb-ready-timeout: no warning" "bad-qtb-ready-timeout"
        hasnt "no error lines" " (init|session) error "
        ;;
    layouthang)
        order "qubesdb does not answer at activation: gate first, then a warning" "$TS init activated\$" \
            "^T qubesdb-read args=\\[/keyboard-layout\\] uid=0\$" \
            "$TS init warn what=timeout waiting=qubesdb-read using=boot-keyboard-layout\$"
        between "qubesdb does not answer: PID 1 waits 2 s, not longer (ms)" \
            "$(ms_between ' init activated$' ' init warn what=timeout waiting=qubesdb-read ')" 2000 $((6000 * slack))
        has "qubesdb does not answer: the hook runs all the same" "^T id hook-activated uid=1000 "
        has "qubesdb does not answer: the snapshot stays as written at boot" \
            "^T qdb-after-activation 0:0 644 qubes-gui-domain-xid=7 keyboard-layout=us\\+\\+ vm-config/qtb-screen=1280x800 vm-config/other-key=a = b \\\\x0a end \$"
        has "qubesdb does not answer: the killed reader is not left as a zombie" "^T zombies-after-activation 0\$"
        ;;
    layoutgone)
        has "no keyboard layout in qubesdb any more: reported" "$TS init keyboard-layout changed=1 value= ms=[0-9]+\$"
        has "no keyboard layout in qubesdb any more: the key leaves the snapshot, the rest stays" \
            "^T qdb-after-activation 0:0 644 qubes-gui-domain-xid=7 vm-config/qtb-screen=1280x800 vm-config/other-key=a = b \\\\x0a end vm-config/qtb-ready-timeout=0 \$"
        has "a qtb-ready-timeout outside 1..86400 is reported" "$TS init warn what=bad-qtb-ready-timeout using=default\$"
        ;;
    restarts)
        order "qrexec-agent is restarted when it dies" "^T agent-dying\$" \
            "$TS init warn what=child-exit name=qrexec-agent status=9\$" \
            "$TS init restart name=qrexec-agent attempt=1\$" "^T agent-start n=2\$"
        order "qtb-socks is restarted when it dies" "$TS init warn what=child-exit name=qtb-socks status=3\$" \
            "$TS init restart name=qtb-socks attempt=1\$" "^T log2 qtb-socks.log T socks-start n=2 "
        order "another usermode helper name is refused, the guest keeps running" \
            "$TS init warn what=usermode-helper-refused name=modprobe\$" "^T bad-helper rc=1\$" \
            "$TS init poweroff reason=session-exit status=0\$"
        ;;
    relaunch)
        order "the browser restarts itself, twice: the guest goes on with each new one and ends with the last" \
            "$TS session ready " "^T relaunch 2\$" "$TS session browser-restarted pid=[0-9]+\$" \
            "^T id browser-2 uid=1000 " "^T relaunch 3\$" "^T id browser-3 uid=1000 " "^T ending browser\$" \
            "$TS session browser-exit status=5 ready=1\$" "$TS init poweroff reason=session-exit status=5\$"
        is "  and names the right process each time" \
            "$(grep -aoE ' session browser-restarted pid=[0-9]+$' "$LOG" | grep -o '[0-9]*$' | tr '\n' ' ')" \
            "$(grep -aE '^T id browser-[23] ' "$LOG" | sed 's/.* pid=\([0-9]*\) .*/\1/' | tr '\n' ' ')"
        count "  each new browser has the identity and the limits of the first" \
            "^T id browser-[23] uid=1000 euid=1000 gid=1000 egid=1000 groups=none nnp=1 " 2
        count "  readiness is reported once" " session ready " 1
        has "  its marker stays" "^T relaunch-ready-file 1000:1000 [0-9]+\$"
        has "  nothing is left of the old browsers" "^T zombies-after-relaunch 0\$"
        ;;
    tcp)
        has "qtb-socks: arguments for mode tcp" "T id qtb-socks .* args=\\[-m tcp -H 10.137.0.9 -P 9050\\]\$"
        has "boot: address /32 on eth0" "^T net addr .*inet 10\\.137\\.0\\.50/32 .*eth0"
        has "boot: host route to the gateway only" "^T net route 10\\.137\\.0\\.9 dev eth0 scope link *\\|\$"
        has "boot: permanent neighbour entry for the gateway" "^T net neigh 10\\.137\\.0\\.9 dev eth0 lladdr fe:ff:ff:ff:ff:ff .*PERMANENT"
        hasnt "mode tcp: no warning about an unused netvm" "netvm-attached-but-unused"
        has "uplink service: interface re-attached 1 s after the call -> 0" "^T uplink mode=up rc=0 seconds=[1-3]\$"
        has "uplink service: reports to the console" "$TS rpc net-uplink result=ok ms=[0-9]+\$"
        has "uplink service: new interface has the address" "^T uplink addr .*inet 10\\.137\\.0\\.50/32 .*eth0"
        has "uplink service: route" "^T uplink route 10\\.137\\.0\\.9 dev eth0 scope link *\\|\$"
        has "uplink service: neighbour" "^T uplink neigh 10\\.137\\.0\\.9 dev eth0 lladdr fe:ff:ff:ff:ff:ff .*PERMANENT"
        ;;
    tcplate)
        order "no eth0 at boot: PID 1 does not wait, a helper does" \
            "$TS init warn what=uplink-not-present-yet action=background-wait\$" "$TS session x-ready "
        count "helper and service call both give up below dom0's 10 s" "$TS rpc net-uplink result=timeout what=no-interface\$" 2
        has "uplink service: no interface -> 3 after 8 s" "^T uplink mode=absent rc=3 seconds=(8|9)\$"
        ;;
    tcpnocarrier)
        has "uplink service: interface without carrier -> 3 after 8 s" "^T uplink mode=nocarrier rc=3 seconds=(8|9)\$"
        has "uplink service: says why" "$TS rpc net-uplink result=timeout what=no-carrier\$"
        ;;
    esac
    case "$name" in guilate | layouthang | layoutgone | restarts | tcp | tcplate | tcpnocarrier)
        has "power-off when the browser exits" "$TS init poweroff reason=session-exit status=0\$" ;;
    esac
}
