# dom0 side of guid-test.sh (busybox sh; sourced by the Xen harness after
# qrexec-agent connected).  Output as in bench-dom0.sh: "AGT| PASS|FAIL|INFO";
# the exit status is the number of failed checks.
#
# FLOOD_COUNT is prepended by guid-test.sh; qrun, guest_wait_console and
# GUEST_NAME come from the harness, e2e_* from test/e2e/lib-e2e.sh.
# shellcheck shell=dash
# Guest commands are single-quoted on purpose: they expand in the guest.
# shellcheck disable=SC2016
# Functions that wait_until calls by name look unreachable.
# shellcheck disable=SC2317
# shellcheck source=/dev/null
. /bench/lib-e2e.sh
fails=0
T=/usr/lib/qtb-test
LOG=/run/qtb/gui-agent.log
check() {  # NAME ERE TEXT
    if echo "$3" | grep -qE -- "$2"; then
        echo "AGT| PASS $1"
    else
        echo "AGT| FAIL $1: wanted /$2/, got: $3"
        fails=$((fails + 1))
    fi
}
info() { echo "AGT| INFO $*"; }
q() { qrun "$@" </dev/null 2>&1 | tr -d '\r'; }
# Size of the agent's log in bytes and its resident memory in kB.
figures() { q root 'echo $(stat -c %s '$LOG') $(sed -n "s/^VmRSS:[^0-9]*\([0-9]*\) kB/\1/p" /proc/$(pidof qubes-gui)/status)'; }
# flood WHAT COUNT: a few first, for what the agent allocates once.
flood() {
    q user "DISPLAY=:0 $T/xflood $1 50" > /dev/null
    before=$(figures)
    out=$(q user "DISPLAY=:0 $T/xflood $1 $2; echo rc=\$?" | tr '\n' ' ')
    after=$(figures)
    info "$1 x $2: log ${before% *} -> ${after% *} bytes, VmRSS ${before#* } -> ${after#* } kB; $out"
    check "$1: the client sent all it wanted and the agent followed" "count=$2 .* rc=0 " "$out"
    # A line of the agent's own is at most 200 bytes long; a leak of the
    # smallest block there is comes to 32 bytes each time.
    check "  the agent's log does not grow with it" '^flat$' \
        "$([ $((${after% *} - ${before% *})) -le 200 ] && echo flat || echo "grew by $((${after% *} - ${before% *})) bytes")"
    check "  nor does its memory" '^flat$' \
        "$([ $((${after#* } - ${before#* })) -le 128 ] && echo flat || echo "grew by $((${after#* } - ${before#* })) kB")"
}
no_agent() { [ -z "$(q root 'pidof qubes-gui')" ]; }

guest_wait_console 'agents-test init-idle' 600 || check "guest init finished" ok "it did not"

echo "== a GUI daemon connects"
e2e_xvfb_start 1920x1080
check "before: the agent waits, status 'started'" '^started$' "$(e2e_guest_status)"
e2e_guid_start
e2e_guid_wait_connected "" 120; check "qubes-guid is connected" '^0$' "$?"
connected() { [ "$(e2e_guest_status)" = connected ]; }
wait_until 60 connected; check "the agent's status is 'connected'" '^connected$' "$(e2e_guest_status)"

echo "== an X client repeats itself"
# An atom of 60000 bytes each time: 300 of them are 18 MB.
flood selection 300
flood toggle 300
flood net-wm-name "$FLOOD_COUNT"
flood wm-name "$FLOOD_COUNT"
flood xembed-info "$FLOOD_COUNT"
flood notify "$FLOOD_COUNT"
check "the daemon is still connected" '^connected$' "$(e2e_guest_status)"
[ -n "$(e2e_guid_pid)" ] && kill -0 "$(e2e_guid_pid)"; check "  and running" '^0$' "$?"
info "last lines of the agent's log: $(q root "tail -n 3 $LOG | cut -c 1-100" | tr '\n' '|')"

echo "== the X server dies while the daemon is connected"
q root 'kill -9 $(pidof Xorg)'
wait_until 60 no_agent; check "the GUI agent ends (qtb-init then powers the qube off)" '^0$' "$?"
info "what it said: $(q root "tail -n 2 $LOG | cut -c 1-100" | tr '\n' '|')"

echo "== the X server dies while the agent waits for a daemon"
# The daemon outlives its peer and would connect to the next one.
no_daemon() { ! pidof qubes-guid > /dev/null; }
# shellcheck disable=SC2046  # one argument per process
no_daemon || kill $(pidof qubes-guid)
wait_until 30 no_daemon; check "the daemon is stopped" '^0$' "$?"
# A second agent, started as PID 1 started the first.
q root 'rm -f /run/qubes/gui-agent.status; DISPLAY=:0 W=1920 H=1080 setsid /usr/bin/qubes-gui -d 0 > /run/qtb/gui-agent-2.log 2>&1 < /dev/null &'
started() { [ "$(e2e_guest_status)" = started ]; }
wait_until 120 started; check "a second agent has started its X server and waits" '^started$' "$(e2e_guest_status)"
q root 'kill -9 $(pidof Xorg)'
no_server() { [ -z "$(q root 'pidof Xorg')" ]; }
wait_until 20 no_server; check "  its X server is gone" '^0$' "$?"
if wait_until 20 no_agent; then
    info "the agent has noticed within 20 s: $(q root 'tail -n 1 /run/qtb/gui-agent-2.log' | cut -c 1-100)"
else
    info "the agent has not noticed within 20 s (status file: $(e2e_guest_status)): that qube ends through the browser, see guest/init"
fi

echo "AGT| RESULT fails=$fails"
exit "$fails"
