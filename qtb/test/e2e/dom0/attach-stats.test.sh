# shellcheck shell=dash
# dom0 half of "gui-smoke.sh --test attach-stats": how often does dom0's X
# server fail to map the first window dump of a window, and on which path?
#
# Background: in some gui-smoke runs guid logged
#     xcb_shm_attach_fd failed for window ... BadAccess
# for the window that existed before it connected, and that window stayed
# blank until the agent happened to send another dump.  This script produces
# many first dumps in one bench boot, on three paths:
#
#   fresh   guid connects to a guest whose window exists already, and dom0's
#           X server is a new process each time.  Sample 1 is what gui-smoke
#           measures (after the same pause); the others show whether the
#           failure belongs to the first attempt of a boot or to the first
#           attempt of an X server.
#   queued  no guid; a client creates, maps and paints a window; guid connects
#           and the agent works off the queued X events - what a preloaded
#           disposable does when it is handed out
#   live    guid is connected; a client creates, maps and paints a window -
#           what happens all day on a real system
#
# Parameters (/bench/e2e.env): E2E_STATS_N samples per path (default 8),
# E2E_STATS_FRESH samples of the first path (default E2E_STATS_N),
# E2E_STATS_SIZE of the queued/live windows (default 800x600), E2E_PAUSE_S
# (pause before the first connection), E2E_SCREEN, E2E_GUID_TRACE (with it
# guid's log shows the grant references of every dump: guid-*.log), and the
# X server settings of lib-e2e.sh as E2E_STATS_XVFB_ARGS / E2E_STATS_XVFB_TRACE.
# Results: "sample.<path>.<n>=ok|blank attach-errors=<k>", "stats.<path>=<ok>/<n> ok".
. /bench/e2e.env
: "${E2E_STATS_N:=8}"
: "${E2E_STATS_FRESH:=$E2E_STATS_N}"
: "${E2E_STATS_SIZE:=800x600}"
# Read by e2e_xvfb_start of lib-e2e.sh; unset means its default.
[ -z "${E2E_STATS_XVFB_ARGS+set}" ] || E2E_XVFB_ARGS=$E2E_STATS_XVFB_ARGS
# shellcheck disable=SC2034
E2E_XVFB_TRACE=${E2E_STATS_XVFB_TRACE:-0}
# Long enough to reach the dumps; read by e2e_guid_start of lib-e2e.sh.
# shellcheck disable=SC2034
E2E_GUID_TRACE_CALLS=4000
. /bench/lib-e2e.sh
POS=+1000+300        # clear of the two windows the guest starts by itself
WAIT=10              # seconds; a window that is going to show does so in 1-2 s here

status_is() { [ "$(e2e_guest_status)" = "$1" ]; }
wait_status() {
    local i=0
    until status_is "$1"; do i=$((i + 1)); [ $i -gt 40 ] && return 1; usleep 250000; done
}
# start_client NAME: returns when the client's window is mapped and painted.
start_client() {
    qrun user "DISPLAY=:0 qtb-pattern -g $E2E_STATS_SIZE$POS -t $1 -l /run/qtb-test/$1.log < /dev/null > /dev/null 2>&1 &
               echo \$! > /run/qtb-test/$1.pid
               until grep -q painted /run/qtb-test/$1.log 2>/dev/null; do usleep 50000; done"
}
stop_client() { qrun user "kill \$(cat /run/qtb-test/$1.pid)"; }
# sample PATH N WINDOW MIN_SIZE ERRORS_BEFORE: wait for the window's content and record the outcome.
sample() {
    local verdict=blank errors
    e2e_wait_window "$3" "$WAIT" "$4" 0,0 "$BLOG/watch-$1-$2.txt" && verdict=ok
    errors=$(( $(e2e_guid_attach_errors) - $5 ))
    e2e_result "sample.$1.$2" "$verdict attach-errors=$errors"
    eval "n_$1=\$(( n_$1 + 1 ))"
    [ "$verdict" = ok ] && eval "ok_$1=\$(( ok_$1 + 1 ))"
    return 0
}
n_fresh=0 ok_fresh=0 n_queued=0 ok_queued=0 n_live=0 ok_live=0

e2e_xvfb_start "$E2E_SCREEN" || exit 1
guest_wait_console 'qtb [0-9.]* session ready' 300 || exit 1
wait_status started || exit 1

# ---- fresh: the window guest/init started, a new X server for every connection -------------------
e2e_pause; sleep "$E2E_PAUSE_S"; e2e_unpause
i=0
while [ $i -lt "$E2E_STATS_FRESH" ]; do
    i=$((i + 1))
    e2e_guid_start
    sample fresh "$i" qtb-pattern 800x600 0
    e2e_guid_wait_connected "" 30
    cp "/var/log/qubes/guid.$GUEST_NAME.log" "$BLOG/guid-fresh-$i.log"
    e2e_guid_stop || break
    wait_status started || break
    e2e_xvfb_stop || break
    e2e_xvfb_start "$E2E_SCREEN" || break
done

# ---- queued: a new window appears while no guid is connected ---------------------------------------
i=0
while [ $i -lt "$E2E_STATS_N" ]; do
    i=$((i + 1))
    start_client "q$i"
    e2e_guid_start
    sample queued "$i" "q$i" "$E2E_STATS_SIZE" 0
    e2e_guid_wait_connected "" 30
    cp "/var/log/qubes/guid.$GUEST_NAME.log" "$BLOG/guid-queued-$i.log"
    stop_client "q$i"
    [ $i -lt "$E2E_STATS_N" ] || break
    e2e_guid_stop || break
    wait_status started || break
done

# ---- live: a new window appears while guid is connected --------------------------------------------
i=0
while [ $i -lt "$E2E_STATS_N" ] && [ -n "$(e2e_guid_pid)" ]; do
    i=$((i + 1))
    before=$(e2e_guid_attach_errors)
    start_client "l$i"
    sample live "$i" "l$i" "$E2E_STATS_SIZE" "$before"
    stop_client "l$i"
done
cp "/var/log/qubes/guid.$GUEST_NAME.log" "$BLOG/guid-live.log"

e2e_result stats.size "$E2E_STATS_SIZE"
e2e_result stats.xvfb-args "${E2E_XVFB_ARGS:-none}"
e2e_result stats.fresh-attach-errors "$(cat "$BLOG"/guid-fresh-*.log 2>/dev/null | grep -c 'xcb_shm_attach_fd failed')"
e2e_result stats.mmap-errors "$(grep -c '^mmap-trace' "$BLOG/xvfb.log")"
e2e_result stats.fresh "$ok_fresh/$n_fresh ok"
e2e_result stats.queued "$ok_queued/$n_queued ok"
e2e_result stats.live "$ok_live/$n_live ok"
qrun root 'cat /run/qtb/gui-agent.log' > "$BLOG/guest-gui-agent.log" 2>&1
qrun root 'cat /run/qtb/xorg/Xorg.0.log' > "$BLOG/guest-Xorg.0.log" 2>&1
e2e_result fails 0
