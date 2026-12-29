# shellcheck shell=dash
# dom0 half of gui-smoke.sh: sourced by the bench (busybox sh) once the guest
# runs and qrexec is connected.  Parameters come from /bench/e2e.env:
#
#   E2E_VARIANT   main  agent starts Xorg at boot; a window exists before guid
#                 r43   release4.3 agent: Xorg starts when guid connects
#   E2E_PAUSE_S   how long the guest stays paused
#   E2E_SCREEN    size of dom0's screen (WxH)
#   E2E_SETTLE_S  r43 only: how long to wait for an X server that must not come
#   E2E_WINDOW_S  how long to wait for the window and its content after guid's start
#
# Every finding is one "@@E2E key=value" line (also in e2e-results.txt):
#   check.<name>=ok | FAIL (...)      t.<name>=<seconds, dom0 CLOCK_MONOTONIC>
# The steps are lettered as in README.md.
# shellcheck source=../lib-e2e.sh
. /bench/lib-e2e.sh
. /bench/e2e.env

PAT=qtb-pattern          # window title of the pattern client
TXT=qtb-text             # window title of the xmessage client
GEOM=800x600+100+80      # where guest/init puts the pattern window

guest_hash() {
    qrun user "DISPLAY=:0 qtb-xprobe hash -d -n $1" 2>/dev/null | sed -n 's/^hash=\([0-9a-f]*\) .*/\1/p'
}
dom0_hash() {
    qtb-xprobe hash -n "$1" | sed -n 's/^hash=\([0-9a-f]*\) .*/\1/p'
}
no_window() { [ -z "$(e2e_window_id "$PAT")" ]; }
status_is() { [ "$(e2e_guest_status)" = "$1" ]; }
same_hash() { [ "$(dom0_hash "$1")" = "$2" ]; }

e2e_result variant "$E2E_VARIANT"
e2e_xvfb_start "$E2E_SCREEN"; check xvfb $?
[ $fails = 0 ] || exit 1

# ---- (a) before any GUI daemon exists ---------------------------------------------------------
if [ "$E2E_VARIANT" = main ]; then
    guest_wait_console 'qtb [0-9.]* session ready' 300
    check a.client-painted $? "no 'session ready' on the guest console"
    st=$(e2e_guest_status); e2e_result a.status "$st"
    [ "$st" = started ]; check a.status-started $? "$st"
    qrun user "DISPLAY=:0 qtb-xprobe pattern -d -n $PAT 0,0" > "$BLOG/guest-pattern-a.txt" 2>&1
    check a.guest-window-content $? "$(cat "$BLOG/guest-pattern-a.txt")"
    wait_until 30 qrun user "DISPLAY=:0 qtb-xprobe hash -d -n $TXT" > /dev/null 2>&1
    gh_pat=$(guest_hash "$PAT"); gh_txt=$(guest_hash "$TXT")
    e2e_result a.guest-hash-pattern "$gh_pat"; e2e_result a.guest-hash-text "$gh_txt"
else
    # The release4.3 agent waits for the daemon before it starts Xorg.
    sleep "$E2E_SETTLE_S"
    xs=$(qrun root 'ls /tmp/.X11-unix 2>/dev/null | wc -l' 2>/dev/null | tr -d '\n')
    e2e_result a.guest-x-sockets "$xs"
    [ "$xs" = 0 ]; check a.no-xorg-before-guid $? "$xs"
    e2e_result a.status "$(e2e_guest_status)"
fi
[ -z "$(e2e_guid_pid)" ] && ! pidof qubes-guid > /dev/null; check a.no-guid $?
[ -z "$(e2e_windows)" ]; check a.dom0-screen-empty $? "$(e2e_windows | head -3)"
e2e_shot a-screen-before-guid

# ---- (b) pause, wait, unpause, then start the GUI daemon ----------------------------------------
qrun root qtb-clock > "$BLOG/clock-guest-before-pause.txt" 2>&1
e2e_pause; check b.pause $?
qtb-clock > "$BLOG/clock-dom0-paused.txt"
sleep "$E2E_PAUSE_S"
xl list > "$BLOG/xl-list-paused.txt" 2>&1
grep -q "^$GUEST_NAME .*--p---" "$BLOG/xl-list-paused.txt"; check b.state-paused $?
# The watcher must already be polling when the guest resumes.
e2e_wait_window "$PAT" "$E2E_WINDOW_S" 800x600 0,0 "$BLOG/watch-first.txt" &
watcher=$!
sleep 1
qtb-clock > "$BLOG/clock-dom0-unpause.txt"
e2e_unpause; check b.unpause $?
e2e_guid_start

# ---- (c) the window appears, with its content, without any action in the guest ------------------
wait $watcher; check c.window-shown $? "$(tail -1 "$BLOG/watch-first.txt")"
sed 's/^/dom0:   /' "$BLOG/watch-first.txt"
t_map=$(e2e_field "$BLOG/watch-first.txt" mapped t)
t_ok=$(e2e_field "$BLOG/watch-first.txt" content-ok t)
geom=$(e2e_field "$BLOG/watch-first.txt" mapped geometry)
e2e_result c.geometry "$geom"
[ "$geom" = "$GEOM" ]; check c.geometry $? "$geom"
e2e_result t.pause_length "$(t_between paused unpause-issued)"
e2e_result t.unpause_call "$(t_between unpause-issued unpaused)"
e2e_result t.unpause_to_guid_start "$(t_between unpause-issued guid-start)"
e2e_result t.unpause_to_mapped "$(e2e_since unpause-issued "$t_map")"
e2e_result t.unpause_to_content "$(e2e_since unpause-issued "$t_ok")"
e2e_result t.guid_to_mapped "$(e2e_since guid-start "$t_map")"
e2e_result t.guid_to_content "$(e2e_since guid-start "$t_ok")"
e2e_guid_wait_connected "" 60; check c.guid-pidfile $?
# A dump the X server could not map leaves the window blank (README.md,
# "The first window of an X server"); reported separately so that the cause of a blank window
# is visible in the summary.
ae=$(e2e_guid_attach_errors); e2e_result c.attach-errors "$ae"
[ "$ae" = 0 ]; check c.no-attach-error $? "$ae window dump(s) not mapped by the X server"
e2e_shot c-screen
e2e_shot c-pattern "$PAT"
e2e_windows > "$BLOG/windows-c.txt"; sed 's/^/dom0:   /' "$BLOG/windows-c.txt"
if [ "$E2E_VARIANT" = main ]; then
    dh=$(dom0_hash "$PAT"); e2e_result c.dom0-hash-pattern "$dh"
    [ -n "$dh" ] && [ "$dh" = "$gh_pat" ]; check c.pattern-pixels-identical $? "dom0 $dh guest $gh_pat"
    # The text window is announced after the pattern window; give it a moment.
    wait_until 30 same_hash "$TXT" "$gh_txt"
    check c.text-pixels-identical $? "dom0 $(dom0_hash "$TXT") guest $gh_txt"
    e2e_shot c-text "$TXT"
fi

# ---- (e) status file ------------------------------------------------------------------------------
st=$(e2e_guest_status); e2e_result e.status-after-connect "$st"
if [ "$E2E_VARIANT" = main ]; then [ "$st" = connected ]; check e.status-connected $? "$st"; fi
# R4.3 sends the monitor layout as soon as it has started guid; here it is
# sent after the measurement so that it cannot disturb it.
e2e_send_monitor_layout

# ---- (d) input ---------------------------------------------------------------------------------
xdotool mousemove 500 380
e2e_focus "$PAT"; check d.focus $?
sleep 1
mark_save key-sent
e2e_key a
e2e_wait_window "$PAT" 60 800x600 1,0 "$BLOG/watch-key.txt"; check d.key-visible $? "$(tail -1 "$BLOG/watch-key.txt")"
e2e_result t.key_to_visible "$(e2e_since key-sent "$(e2e_field "$BLOG/watch-key.txt" content-ok t)")"
mark_save click-sent
e2e_click 500 380
e2e_wait_window "$PAT" 60 800x600 1,1 "$BLOG/watch-click.txt"; check d.click-visible $? "$(tail -1 "$BLOG/watch-click.txt")"
e2e_result t.click_to_visible "$(e2e_since click-sent "$(e2e_field "$BLOG/watch-click.txt" content-ok t)")"
qrun user 'cat /run/qtb-test/pattern.log' > "$BLOG/guest-pattern-log.txt" 2>&1
grep -q ' key n=1 .*keysym=0x61 ' "$BLOG/guest-pattern-log.txt"; check d.key-in-client-log $?
grep -q ' button n=1 button=1 x=400 y=300' "$BLOG/guest-pattern-log.txt"; check d.click-in-client-log $?
e2e_result d.client-key-events "$(grep -c ' key n=' "$BLOG/guest-pattern-log.txt")"
e2e_result d.client-button-events "$(grep -c ' button n=' "$BLOG/guest-pattern-log.txt")"
e2e_shot d-pattern-after-input "$PAT"

# ---- (e) kill the daemon, start it again -------------------------------------------------------
e2e_guid_stop; check e.guid-stopped $?
wait_until 20 no_window; check e.window-gone $?
if [ "$E2E_VARIANT" = main ]; then
    wait_until 30 status_is started; check e.status-back-to-started $? "$(e2e_guest_status)"
fi
e2e_shot e-screen-after-kill
e2e_wait_window "$PAT" "$E2E_WINDOW_S" 800x600 1,1 "$BLOG/watch-again.txt" &
watcher=$!
sleep 1
mark_save guid-restart
e2e_guid_start
wait $watcher; check e.window-shown-again $? "$(tail -1 "$BLOG/watch-again.txt")"
e2e_result t.restart_guid_to_mapped "$(e2e_since guid-restart "$(e2e_field "$BLOG/watch-again.txt" mapped t)")"
e2e_result t.restart_guid_to_content "$(e2e_since guid-restart "$(e2e_field "$BLOG/watch-again.txt" content-ok t)")"
e2e_result e.attach-errors "$(e2e_guid_attach_errors)"
if [ "$E2E_VARIANT" = main ]; then
    wait_until 30 status_is connected; check e.status-connected-again $? "$(e2e_guest_status)"
fi
e2e_shot e-screen-after-restart

# ---- (f) what the guest's clocks did, and the logs ----------------------------------------------
qrun root qtb-clock > "$BLOG/clock-guest-end.txt" 2>&1
qtb-clock > "$BLOG/clock-dom0-end.txt"
qrun root 'cat /run/qtb-test/clock.log' > "$BLOG/guest-clock.log" 2>&1
qrun root 'cat /run/qtb/gui-agent.log' > "$BLOG/guest-gui-agent.log" 2>&1
qrun root 'cat /run/qtb/xorg/Xorg.0.log' > "$BLOG/guest-Xorg.0.log" 2>&1
qrun root 'cat /run/qtb/xorg.conf; ps; cat /run/qtb-test/monitor-layout 2>/dev/null' > "$BLOG/guest-state.txt" 2>&1
cp /var/run/qubes/guid-conf.* "$BLOG/" 2>/dev/null
# The rig promises python3 in dom0 for tests in which dom0 plays another qube.
python3 -c 'import asyncio, hashlib, json, socket, ssl, subprocess; print("ok")' > "$BLOG/dom0-python.txt" 2>&1
check rig.dom0-python $? "$(tail -1 "$BLOG/dom0-python.txt")"

e2e_result fails "$fails"
[ "$fails" = 0 ]
