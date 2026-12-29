#!/bin/sh
# inroot-tests.sh -- tests of qtb-session, qtb-ready, the logger stub, the
# RPC services and the poweroff helper against a real X server (Xvfb), and of
# the distribution of qtb-init's clock offset.
# Runs inside the test root (see run-native.sh, native-enter.sh "run" mode) as
# root and PID 1 of its own namespaces; installed as /usr/lib/qtb-test/. Prints
# one PASS or FAIL line per check and a summary; exit status 1 if any failed.
T=/usr/lib/qtb-test
S=/run/qtb/session
L=/run/s.log
# What qtb-init creates when the GUI agent is ready for X clients.
M=/run/qtb/gui-started
PASSED=0; FAILED=0

ok() { PASSED=$((PASSED + 1)); echo "PASS $1"; }
bad() { FAILED=$((FAILED + 1)); echo "FAIL $1 :: $2"; }
is() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "got '$2', expected '$3'"; fi; }
between() { if [ "$2" -ge "$3" ] && [ "$2" -le "$4" ]; then ok "$1 ($2)"; else bad "$1" "$2 not in [$3, $4]"; fi; }
dump() { tr '\n' '|' < "$1"; }
has() { if grep -Eq -- "$3" "$2"; then ok "$1"; else bad "$1" "nothing matches '$3' in: $(dump "$2")"; fi; }
hasnt() { if grep -Eq -- "$3" "$2"; then bad "$1" "'$3' matches in: $(dump "$2")"; else ok "$1"; fi; }
exists() { if [ -e "$2" ]; then ok "$1"; else bad "$1" "$2 does not exist"; fi; }
absent() { if [ -e "$2" ]; then bad "$1" "$2 exists"; else ok "$1"; fi; }
# order DESC FILE ERE...: each expression matches, first matches in this order
order() {
    desc=$1; file=$2; shift 2; prev=0
    for re in "$@"; do
        n=$(grep -En -- "$re" "$file" | head -1 | cut -d: -f1)
        if [ -z "$n" ] || [ "$n" -le "$prev" ]; then
            bad "$desc" "'$re' missing or out of order in: $(dump "$file")"; return
        fi
        prev=$n
    done
    ok "$desc"
}
# val FILE EVENT KEY: value of KEY on the first line of that event
val() { sed -n "s/^qtb [0-9.]* $2 .*$3=\([^ ]*\).*/\1/p" "$1" | head -1; }
stamp_ms() { sed -n "s/^qtb \([0-9]*\)\.\([0-9]\{3\}\)[0-9]* $2.*/\1\2/p" "$1" | head -1; }
now_ms() { "$T/tprobe" clock | sed 's/.*monotonic=\([0-9]*\)\.\([0-9]\{3\}\).*/\1\2/'; }
as_user() { "$T/tprobe" as 1000 1000 - "$@"; }
# What a session leaves behind (the tests' own files included).
clean() {
    rm -f /run/qtb/session/ready /run/qtb/session/failed /run/qtb/session/browser-id \
        /run/qtb/session/hook-x-ready
}

start_x() {
    "$T/tprobe" as 990 990 - /usr/bin/Xvfb :0 -screen 0 1280x800x24 -nolisten tcp -ac -noreset \
        > /run/xvfb.log 2>&1 &
    XPID=$!
    i=0
    while [ ! -S /tmp/.X11-unix/X0 ]; do
        i=$((i + 1))
        [ "$i" -gt 100 ] && { bad "X server starts" "$(dump /run/xvfb.log)"; exit 1; }
        usleep 100000
    done
}
stop_x() { kill "$XPID"; wait "$XPID" 2> /dev/null; rm -f /tmp/.X11-unix/X0 /tmp/.X0-lock; }

# browser ARGV...: what qtb-session will run
browser() { printf '%s\n' /opt/tor-browser/Browser "$@" > /etc/qtb/browser.cmd; }
xwin() { browser "$T/tprobe" xwin -o "$S/browser-id" "$@"; }
# next OPTIONS...: the browsers that follow the first by restarts, one string
# of xwin options each; without any, no more restarts
next() { (IFS='|'; echo "QTB_TEST_NEXT=$*") > /etc/qtb/browser.env; [ $# -gt 0 ] || rm /etc/qtb/browser.env; }
lines() { grep -Ec -- "$2" "$1"; }
session() { clean; as_user /usr/lib/qtb/qtb-session 2> "$L"; RC=$?; }

rm -f /etc/qtb/browser.env /run/qtb/debug

echo "== qtb-session =="
start_x
ok "X server (Xvfb as uid 990) is up"
touch "$M"

# 1. the normal course
cat > /etc/qtb/browser.env <<'EOT'
# a comment
QTB_TEST_EXTRA=1
PATH=/usr/bin:/bin:/extra
EOT
xwin -W 1000 -H 700 -b 600 -l 2500
session
is "normal: exit status is the browser's (0)" "$RC" 0
order "normal: milestone lines in order" "$L" '^qtb [0-9]+\.[0-9]{6} session x-ready w=1280 h=800$' \
    '^qtb [0-9]+\.[0-9]{6} session browser-exec pid=[0-9]+$' \
    '^qtb [0-9]+\.[0-9]{6} session window-mapped id=0x[0-9a-f]+ w=1000 h=700$' \
    '^qtb [0-9]+\.[0-9]{6} session ready quiesced=1 ms_since_map=[0-9]+$' \
    '^qtb [0-9]+\.[0-9]{6} session browser-exit status=0 ready=1$'
exists "normal: ready file" "$S/ready"
absent "normal: no failed file" "$S/failed"
is "normal: ready file owner and mode" "$(stat -c '%u:%g %a' "$S/ready")" "1000:1000 644"
# 600 ms busy, i.e. into the third interval of 250 ms, then four quiet ones
between "normal: ready comes after the CPU burn plus four quiet intervals (ms)" "$(val "$L" 'session ready' ms_since_map)" 1600 3000
has "browser: uid, gid, no groups" "$S/browser-id" '^uid=1000 euid=1000 gid=1000 egid=1000 groups=none '
has "browser: own process group" "$S/browser-id" ' pid=([0-9]+) ppid=[0-9]+ pgid=\1 '
has "browser: working directory" "$S/browser-id" ' cwd=/opt/tor-browser/Browser '
has "browser: stdio is /dev/null" "$S/browser-id" ' fd0=/dev/null fd1=/dev/null fd2=/dev/null '
for e in HOME=/home/user USER=user LOGNAME=user DISPLAY=:0 TOR_PROVIDER=none \
    TOR_SOCKS_IPC_PATH=/run/qtb/socks/socks.sock DBUS_SESSION_BUS_ADDRESS=disabled: QTB_TEST_EXTRA=1 \
    PATH=/usr/bin:/bin:/extra; do
    has "browser: environment has $e" "$S/browser-id" "\[$e\]"
done
is "browser: environment has exactly 9 variables" "$(sed 's/.* env=//' "$S/browser-id" | tr -cd '[' | wc -c)" 9
has "hook on-x-ready ran as the user with DISPLAY" "$S/hook-x-ready" '^uid=1000 .*\[DISPLAY=:0\]'
hasnt "hook on-x-ready does not get the browser-only variables" "$S/hook-x-ready" 'TOR_PROVIDER'
rm -f /etc/qtb/browser.env

# 2. exit status and signal
xwin -l 2200 -x 7
session
is "status: browser exit status 7 is passed on" "$RC" 7
has "status: logged" "$L" 'session browser-exit status=7 ready=1$'
xwin -l 2200 -k 15
session
is "signal: browser killed by SIGTERM gives 143" "$RC" 143
has "signal: logged" "$L" 'session browser-exit signal=15 ready=1$'

# 3. failures before readiness
xwin -n -l 300 -x 5
session
is "no window: exit status" "$RC" 5
exists "no window: failed file" "$S/failed"
absent "no window: no ready file" "$S/ready"
hasnt "no window: no window-mapped line" "$L" 'window-mapped'
has "no window: logged" "$L" 'session browser-exit status=5 ready=0$'
xwin -b 1000 -l 0
session
exists "exit while still busy: failed file" "$S/failed"
absent "exit while still busy: no ready file" "$S/ready"
has "exit while still busy: window was seen" "$L" 'session window-mapped '
xwin -W 150 -H 80 -l 800
session
hasnt "small window (150x80) is not the browser window" "$L" 'window-mapped'
exists "small window: failed file" "$S/failed"
browser /nonexistent/browser
session
is "missing browser binary: exit status 127" "$RC" 127
exists "missing browser binary: failed file" "$S/failed"
rm -f /etc/qtb/browser.cmd
session
is "no browser.cmd: default ./firefox.real in /opt/tor-browser/Browser is run" "$RC" 2
echo /only-one-line > /etc/qtb/browser.cmd
session
is "invalid browser.cmd: exit status 1" "$RC" 1
has "invalid browser.cmd: logged" "$L" 'session error what=browser-cmd-invalid'
exists "invalid browser.cmd: failed file" "$S/failed"

# 4. a window that starts small and grows
xwin -g 700 -W 900 -H 600 -l 1200
session
has "grow: detected at its final size" "$L" 'session window-mapped id=0x[0-9a-f]+ w=900 h=600$'
between "grow: detected only after it grew (ms after browser-exec)" \
    $(($(stamp_ms "$L" 'session window-mapped') - $(stamp_ms "$L" 'session browser-exec'))) 700 2500

# 5. windows that exist before the browser do not count
"$T/tprobe" xwin -W 900 -H 700 &
OLD=$!
usleep 300000
xwin -n -l 500
session
hasnt "pre-existing window is ignored" "$L" 'window-mapped'
kill "$OLD"; wait "$OLD" 2> /dev/null

# 6. a real Xlib/Xt client as the browser
browser /usr/bin/xeyes -geometry 400x300
clean
as_user /usr/lib/qtb/qtb-session 2> "$L" &
SPID=$!
i=0
until [ -e "$S/ready" ] || [ "$i" -gt 100 ]; do i=$((i + 1)); usleep 100000; done
exists "xeyes: ready file" "$S/ready"
has "xeyes: window detected with its real size" "$L" 'session window-mapped id=0x[0-9a-f]+ w=400 h=300$'
has "xeyes: quiescent" "$L" 'session ready quiesced=1 '
killall xeyes
wait "$SPID"
is "xeyes: session ends with 128+SIGTERM when the client is killed" "$?" 143

# 7. the 20 s cap when the browser never becomes quiet
xwin -b 23000 -l 500
session
has "cap: ready without quiescence" "$L" 'session ready quiesced=0 '
between "cap: at 20 s (ms)" "$(val "$L" 'session ready' ms_since_map)" 20000 21500

# A silence in the middle of the start, as the browser has one between
# painting its window and starting content processes in advance from a timer:
# 100 ms busy, 900 ms silent (three whole intervals), 300 ms busy.
xwin -b 100 -p 900 -B 300 -l 2500
session
has "gap: quiescent" "$L" 'session ready quiesced=1 '
between "gap: a silence of 0.9 s does not end the start, ready comes after the work that follows (ms)" \
    "$(val "$L" 'session ready' ms_since_map)" 2200 3500

# 7b. Restarts from inside the browser: the process forks, the copy executes
# the same file without arguments, the old process exits with status 0. What
# else the browser leaves behind is not taken for the new one and not waited
# for.
HELPERS="-h content:20000 -h task:20000 -h other:20000 -h session:20000"
# shellcheck disable=SC2086  # a list of options
xwin -l 1500 $HELPERS
next "-W 700 -H 500 -o $S/second-id -l 1000 -x 4"
t0=$(now_ms); session
is "restart: the exit status is the new browser's (4)" "$RC" 4
order "restart: the session goes on with the new browser" "$L" ' session browser-exec pid=' \
    ' session window-mapped id=0x[0-9a-f]+ w=800 h=600$' ' session ready quiesced=1 ' \
    " session browser-restarted pid=$(sed 's/.* pid=\([0-9]*\) .*/\1/' "$S/second-id")\$" \
    ' session browser-exit status=4 ready=1$'
is "restart: once, not for the processes left behind" "$(lines "$L" 'browser-restarted')" 1
is "restart after ready: ready is not said again" "$(lines "$L" ' session (ready|window-mapped) ')" 2
is "restart: the new browser is in the old one's process group and a child of the session" \
    "$(sed 's/.* ppid=\([0-9]*\) pgid=\([0-9]*\) .*/\1 \2/' "$S/second-id")" \
    "$(sed 's/.* ppid=\([0-9]*\) pgid=\([0-9]*\) .*/\1 \2/' "$S/browser-id")"
has "restart: the new browser has stdio on /dev/null" "$S/second-id" ' fd0=/dev/null fd1=/dev/null fd2=/dev/null '
between "restart: the end does not wait for processes the browsers left behind, which live 20 s (ms)" \
    $(($(now_ms) - t0)) 2500 6000

# Without a restart the same processes are no reason to go on. The debug line
# says what the look for a successor cost.
touch /run/qtb/debug
# shellcheck disable=SC2086
xwin -l 1500 $HELPERS
next
session
is "close with helpers left: status 0" "$RC" 0
hasnt "close with helpers left: none of them is taken for a new browser" "$L" 'browser-restarted'
between "close with helpers left: time spent looking for a successor (microseconds)" "$(val "$L" 'session no-successor' us)" 0 100000
xwin -l 1500
session
between "plain close: time spent looking for a successor (microseconds)" "$(val "$L" 'session no-successor' us)" 0 100000
# A copy of the browser that never executes anything could be the new one:
# this is waited for, but not for ever.
xwin -l 1500 -h copy:20000
session
is "close with an undecided copy: status 0" "$RC" 0
hasnt "close with an undecided copy: it is not taken for a new browser" "$L" 'browser-restarted'
between "close with an undecided copy: given up after 1 s (microseconds)" "$(val "$L" 'session no-successor' us)" 1000000 1300000
rm -f /run/qtb/debug

# The new browser is slow to execute; it fails to.
xwin -l 1500 -e 500
next "-l 200 -x 6"
session
is "slow execve(): the new browser is waited for" "$RC" 6
is "slow execve(): one restart" "$(lines "$L" 'browser-restarted')" 1
xwin -l 1500 -e 300 -E
session
is "failed execve(): the session ends with the old browser's status" "$RC" 0
hasnt "failed execve(): no restart" "$L" 'browser-restarted'

# Several in a row, and one that is gone at once.
xwin -l 1500
next "-l 100" "-l 100" "-l 100 -x 5"
session
is "three restarts in a row: status of the last browser" "$RC" 5
is "three restarts in a row: three lines" "$(lines "$L" 'browser-restarted')" 3
has "three restarts in a row: end" "$L" 'session browser-exit status=5 ready=1$'
# The order of the kernel's work at a process's end, on which
# adopt_successor() relies, 200 times. Each browser lives for milliseconds:
# some are gone before the session has looked, and then it must find the next.
xwin -l 1500
# shellcheck disable=SC2046  # one word per browser
next $(i=0; while [ "$i" -lt 199 ]; do echo -nl0; i=$((i + 1)); done) "-n -l 500 -x 9"
session
is "200 restarts without a pause: the session lasts until the last browser's end" "$RC" 9
# (How many it sees depends on the machine's load: 46 to 90 here.)
between "200 restarts without a pause: a good number of them seen" "$(lines "$L" 'browser-restarted')" 10 200

# Another status than 0, or a signal, is the end whatever is left behind.
xwin -l 1500 -x 3
next "-l 20000"
session
is "restart with status 3: that is the end" "$RC" 3
hasnt "restart with status 3: no new browser" "$L" 'browser-restarted'
xwin -l 1500 -k 11
session
is "restart, then killed by a signal: that is the end" "$RC" 139
hasnt "restart, then killed by a signal: no new browser" "$L" 'browser-restarted'
killall tprobe

# Before the session is ready: readiness is that of the new browser.
xwin -n -l 300
next "-l 1500"
session
is "restart before any window: status 0" "$RC" 0
order "restart before any window: the new browser's window makes it ready" "$L" ' session browser-restarted ' \
    ' session window-mapped ' ' session ready quiesced=1 ' ' session browser-exit status=0 ready=1$'
exists "restart before any window: ready file" "$S/ready"
absent "restart before any window: no failed file" "$S/failed"
# The new browser takes 1.6 s, longer than the quiet second, until it shows a
# window; the old one's is gone by then.
xwin -W 640 -H 480 -l 500
next "-d 1600 -W 900 -H 700 -b 300 -l 1800"
session
is "restart while waiting for quiet: status 0" "$RC" 0
order "restart while waiting for quiet: ready only with the new browser's window" "$L" \
    ' session window-mapped id=0x[0-9a-f]+ w=640 h=480$' ' session browser-restarted ' \
    ' session window-mapped id=0x[0-9a-f]+ w=900 h=700$' ' session ready quiesced=1 ' ' session browser-exit status=0 ready=1$'
between "restart while waiting for quiet: quiet time counted from the new window (ms)" "$(val "$L" 'session ready' ms_since_map)" 1200 2500
# The old browser closes its window and then takes 1.6 s to end.
xwin -W 640 -H 480 -l 500 -u 1600
next "-W 900 -H 700 -l 1500"
session
order "window closed, restart later: not ready in between" "$L" \
    ' session window-mapped id=0x[0-9a-f]+ w=640 h=480$' ' session browser-restarted ' \
    ' session window-mapped id=0x[0-9a-f]+ w=900 h=700$' ' session ready quiesced=1 '
# The new browser fails before it is ready.
xwin -W 640 -H 480 -l 500
next "-n -l 200 -x 12"
session
is "restart while waiting for quiet, new browser fails: its status" "$RC" 12
exists "restart while waiting for quiet, new browser fails: failed file" "$S/failed"
absent "restart while waiting for quiet, new browser fails: no ready file" "$S/ready"

# Orphans are reaped, not collected.
xwin -l 1500 -h content:1800 -h task:1800
next "-l 2500"
clean
as_user /usr/lib/qtb/qtb-session 2> "$L" &
SPID=$!
usleep 3000000
# three of them: two helpers and the copy one of them makes
is "orphans: those that ended have been reaped" \
    "$(for s in /proc/[0-9]*/stat; do sed -n "s/.*) \(Z\) $(pidof qtb-session) .*/\1/p" "$s" 2> /dev/null; done)" ""
wait "$SPID"
is "orphans: the session ends with the browser" "$?" 0
next

# 8. the GUI agent becomes ready after the session started. The X server
# accepts clients all the time: that is the race, a browser started now
# would map a window the agent never hears of.
rm -f "$M"
xwin -l 2200
clean
as_user /usr/lib/qtb/qtb-session 2> "$L" &
SPID=$!
usleep 1500000
hasnt "late agent: no X connection before the agent is ready" "$L" 'x-ready'
hasnt "late agent: the browser is not started before the agent is ready" "$L" 'browser-exec'
absent "late agent: the browser was not executed" "$S/browser-id"
t0=$(now_ms); touch "$M"
wait "$SPID"
is "late agent: session completes once the marker exists" "$?" 0
has "late agent: ready" "$L" 'session ready '
between "late agent: X connection right after the marker (ms)" $(($(stamp_ms "$L" 'session x-ready') - t0)) 0 500
exists "late agent: the browser ran afterwards" "$S/browser-id"

# 9. agent ready, but no X server answers: give up after 10 s
stop_x
xwin -l 1000
t0=$(now_ms); session
is "no X server: exit status 1" "$RC" 1
has "no X server: logged" "$L" 'session error what=x-server-timeout ms=10000 errno=[0-9]+$'
exists "no X server: failed file" "$S/failed"
absent "no X server: the browser was not executed" "$S/browser-id"
between "no X server: after 10 s (ms)" $(($(now_ms) - t0)) 10000 11500
start_x

echo "== qtb-ready =="
R=/usr/lib/qtb/qtb-ready
W=/etc/qubes-rpc/qubes.WaitForRunningSystem
# qdb LINE...: the snapshot as qtb-init leaves it (moved into place)
qdb() { printf '%s\n' "$@" > /run/qtb/qdb.new; mv /run/qtb/qdb.new /run/qtb/qdb; }
# timed MIN MAX DESC COMMAND...: exit status 0 and the time taken (ms)
timed() {
    min=$1; max=$2; desc=$3; shift 3
    t0=$(now_ms); "$@"; rc=$?
    is "$desc: 0" "$rc" 0
    between "$desc: time (ms)" $(($(now_ms) - t0)) "$min" "$max"
}
rm -f /run/qtb/qdb
clean; touch "$S/ready"
as_user "$R"; is "ready file: 0" "$?" 0
clean; touch "$S/failed"
as_user "$R"; is "failed file: 1" "$?" 1
clean
timed 1000 2000 "timeout with the gui-started marker" as_user "$R" 1
t0=$(now_ms); ( usleep 700000; touch "$S/ready" ) & as_user "$R" 30; rc=$?
is "blocks until the ready file appears: 0" "$rc" 0
between "returns right after the file appears (ms; file at 700)" $(($(now_ms) - t0)) 700 1100
clean
( usleep 500000; touch "$S/failed" ) & as_user "$R" 30
is "blocks until the failed file appears: 1" "$?" 1
for a in abc -1 +1 ' 1' 1x 86401 ''; do
    as_user "$R" "$a" 2> /dev/null; is "bad argument '$a': 2" "$?" 2
done
as_user "$R" 1 2 2> /dev/null; is "two arguments: 2" "$?" 2
clean
timeout 3 "$T/tprobe" as 1000 1000 - "$W" 1
is "as a service the caller's argument is not a timeout (still waiting after 3 s)" "$?" 143
touch "$S/ready"
as_user /etc/qubes-rpc/qubes.WaitForSession garbage; is "qubes.WaitForSession with ready file: 0" "$?" 0
clean
# The X socket is no sign of a GUI agent that is ready, and the marker is
# enough without the socket.
rm -f "$M"
as_user "$R" 1; is "timeout without the marker, X server running: 1" "$?" 1
stop_x
touch "$M"
as_user "$R" 1; is "timeout with the marker, no X socket: 0" "$?" 0

# /vm-config/qtb-ready-timeout, as found in the snapshot
qdb qubes-gui-domain-xid=0 vm-config/qtb-ready-timeout=2
timed 2000 3000 "configured timeout (2 s), no argument" as_user "$R"
timed 2000 3000 "configured timeout applies to the service, whatever its argument" as_user "$W" 30
timed 1000 2000 "the argument wins over the configured timeout" as_user "$R" 1
qdb /vm-config/qtb-ready-timeout=1
timed 1000 2000 "key with a leading slash is accepted" as_user "$R"
for v in 0 86401 2x -3 ''; do
    qdb "vm-config/qtb-ready-timeout=$v"
    timeout 3 "$T/tprobe" as 1000 1000 - "$R"
    is "configured value '$v' is refused: the default applies (still waiting after 3 s)" "$?" 143
done
# dom0 may call the service before qtb-init has written the snapshot
rm -f /run/qtb/qdb
( usleep 500000; qdb vm-config/qtb-ready-timeout=2 ) &
timed 2000 3000 "snapshot written after the start: timeout counted from the start" as_user "$R"
qdb vm-config/qtb-ready-timeout=600
( usleep 700000; touch "$S/ready" ) &
timed 700 1100 "long configured timeout: returns when the ready file appears" as_user "$R"
clean
rm -f /run/qtb/qdb "$M"

echo "== logger =="
: > /dev/kmsg
printf 'one\ntwo\n' | /usr/bin/logger -t svc-dom0; is "no debug: exit 0" "$?" 0
is "no debug: nothing written" "$(wc -c < /dev/kmsg)" 0
touch /run/qtb/debug
printf 'one\ntwo \033[31m\nlast-without-newline' | /usr/bin/logger -t 'svc dom0'
has "debug: line 1 in the kernel log format" /dev/kmsg '^<6>qtb-log svc_dom0: one$'
has "debug: control characters replaced" /dev/kmsg '^<6>qtb-log svc_dom0: two \?\[31m$'
has "debug: unterminated last line kept" /dev/kmsg '^<6>qtb-log svc_dom0: last-without-newline$'
head -c 3000000 /dev/zero | /usr/bin/logger -t big; is "3 MB without a newline is consumed: exit 0" "$?" 0
rm -f /run/qtb/debug

echo "== RPC services =="
for s in SuspendPre SuspendPost SuspendPreAll SuspendPostAll; do
    "/etc/qubes-rpc/qubes.$s"; is "qubes.$s: 0" "$?" 0
done
/etc/qubes-rpc/qubes.VMShell < /dev/null; is "qubes.VMShell without debug: 126" "$?" 126
/etc/qubes-rpc/qubes.VMRootShell < /dev/null; is "qubes.VMRootShell without debug: 126" "$?" 126
touch /run/qtb/debug
# shellcheck disable=SC2016  # the text is a script for the shell under test
is "qubes.VMShell in debug mode is a shell" "$(echo 'echo shell-$((40 + 2))' | /etc/qubes-rpc/qubes.VMShell)" shell-42
rm -f /run/qtb/debug
"$T/tprobe" argv0 qubes.Unknown /usr/lib/qtb/qtb-rpc; is "unknown service name: 64" "$?" 64
/etc/qubes-rpc/qubes.WaitForNetworkUplink; is "WaitForNetworkUplink without /run/qtb/qdb: 1" "$?" 1
echo vm-config/qtb-net=mux > /run/qtb/qdb
/etc/qubes-rpc/qubes.WaitForNetworkUplink; is "WaitForNetworkUplink in mode mux: 0" "$?" 0
echo /vm-config/qtb-net=mux > /run/qtb/qdb
/etc/qubes-rpc/qubes.WaitForNetworkUplink; is "WaitForNetworkUplink, key with a leading slash: 0" "$?" 0

echo "== poweroff helper, init =="
"$T/tprobe" argv0 /sbin/modprobe /sbin/poweroff; is "poweroff refuses to act as another helper: 1" "$?" 1
has "refusal is logged" /dev/console '^qtb [0-9.]+ init warn what=usermode-helper-refused name=modprobe$'
/sbin/init 2> /run/init.err; is "qtb-init refuses to run unless it is PID 1: 1" "$?" 1
has "and says so" /run/init.err 'must be run as PID 1'

"$T/unit-offset" > /run/offset.out 2>&1; is "clock offset: unit test ran to its end" "$?" 0
while read -r verdict text; do
    if [ "$verdict" = PASS ]; then ok "$text"; else bad "$text" "see the line itself"; fi
done < /run/offset.out

echo "SUMMARY passed=$PASSED failed=$FAILED"
[ "$FAILED" = 0 ]
