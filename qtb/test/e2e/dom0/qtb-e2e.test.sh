# shellcheck shell=dash
# dom0 half of qtb-e2e.sh: one browser session of the real qtb image, seen
# and driven from dom0.  Sourced by the bench (busybox sh) as soon as the
# guest's qrexec agent has connected; dom0/qtb-e2e.pre.sh has run before the
# guest was created.  Parameters come from /bench/e2e.env:
#
#   E2E_SCENARIO  hit   a preloaded disposable: the browser starts with no GUI
#                       daemon anywhere, the guest is paused, resumed, and only
#                       then the daemon is started
#                 miss  a cold start: the daemon starts as soon as qrexec works
#                 everyday  a hit; what follows is in everyday.sh instead of the
#                       two pages
#   E2E_PAUSE_S   hit: how long the guest stays paused
#   E2E_AT_ONCE   hit: 1 = pause the moment the checkpoint has returned, as qubesd
#                 does; 0 = first look at the guest and at the closed gate
#   E2E_NET       mux | qrexec: what /vm-config/qtb-net says
#   E2E_LAYOUT    hit: keyboard layout set in dom0 during the pause, in the form
#                 of /keyboard-layout ("de++"); empty: stays "us++"
#   E2E_END       close (window manager's close button) | quit (Ctrl+Q) |
#                 shutdown (xl shutdown)
#   E2E_SCREEN    size of dom0's screen and of /vm-config/qtb-screen
#   E2E_READY_S   how long the browser may take to get ready
#   E2E_WINDOW_S  how long a window or a page may take to show up
#
# Every finding is one "@@E2E key=value" line (also in e2e-results.txt), see
# "check" in lib-e2e.sh; the letters are those of README.md.  Moments are
# marks on dom0's CLOCK_MONOTONIC (events.txt); tools/e2e-timeline.py puts
# them and the guest's console lines in one table.  A "shot.NAME=..." line
# tells qtb-e2e.sh what the picture NAME must show, to be checked pixel by
# pixel on the host: "content COLOURS X,Y,W,H [RRGGBB,PERCENT]" (so many
# colours, so much of it in one) or "frame X,Y,W,H" (a menu in guid's border).
# shellcheck source=../lib-e2e.sh
. /bench/lib-e2e.sh
. /bench/e2e.env

# For e2e_stop_at_panic, which qtb-e2e.pre.sh has started. The bench runs this
# script in a subshell, whose pid is not $$.
read -r test_pid _ < /proc/self/stat
echo "$test_pid" > /run/bench/e2e-test.pid

CONSOLE=/var/log/xen/console/guest-$GUEST_NAME.log
SOCKS_LOG=$BLOG/socks-stub.jsonl
TITLE='Tor Browser'
MIN_SIZE=1000x600
# The start page has about 80 colours on the grid that is looked at, a window
# that was mapped but never painted has one.  Most of the start page has the
# colour 2c0449, most of page.html is green.
START_CONTENT=colours:20
NEW_TAB_CONTENT=fill:2c0449,40
PAGE_CONTENT=fill:00a040,60
if [ -n "$E2E_LAYOUT" ]; then
    # Letters and signs that sit on other keys than on a us keyboard.
    URL1=http://zy-one.onion/ HOST1=zy-one.onion
else
    URL1=http://qtb-one.onion/ HOST1=qtb-one.onion
fi
URL2=http://qtb-two.onion/ HOST2=qtb-two.onion

on_console() { grep -q "qtb [0-9.]* $1" "$CONSOLE"; }
guest_log() { qrun root "cat /run/qtb/log/$1.log" 2>/dev/null; }
status_is() { [ "$(e2e_guest_status)" = "$1" ]; }
domain_gone() { ! xl domid "$GUEST_NAME" > /dev/null 2>&1; }
# Connections the SOCKS stub has finished / those that asked for a host.
stub_count() { wc -l < "$SOCKS_LOG"; }
stub_asked_for() { grep -q "\"target\": \"$1:80\"" "$SOCKS_LOG"; }
stub_username() { sed -n "s/.*\"target\": \"$1:80\", .*\"username\": \"\([^\"]*\)\".*/\1/p" "$SOCKS_LOG" | head -1; }
hash_of() { sed -n 's/^hash=\([0-9a-f]*\) .*/\1/p'; }
guest_window_hash() { qrun user "DISPLAY=:0 /tmp/qtb-xprobe hash -d -n '$TITLE'" 2>/dev/null | hash_of; }
# "session ready" is only its time limit on the emulated machine: the browser
# may still be painting.  At rest: two looks, 3 s apart, see the same picture.
guest_picture_at_rest() {
    guest_hash=$(guest_window_hash); sleep 3
    [ -n "$guest_hash" ] && [ "$(guest_window_hash)" = "$guest_hash" ]
}
dom0_window_hash() { qtb-xprobe hash -n "$TITLE" | hash_of; }
# Running services of the tor qube's side, by a word of their command line.
dom0_procs() {
    local p n=0
    for p in /proc/[0-9]*/cmdline; do
        tr '\0' ' ' < "$p" 2>/dev/null | grep -q -- "$1" && n=$((n + 1))
    done
    echo $n
}

# Where the watched window was when it showed its content, as X,Y,W,H.
rect_of() { e2e_field "$1" content-ok geometry | sed 's/^\([0-9]*\)x\([0-9]*\)+\(-*[0-9]*\)+\(-*[0-9]*\)$/\3,\4,\1,\2/'; }

# open_page NAME URL HOST: type an address, wait for the page and for the
# stub's record of the request.  The window must not show the page already.
open_page() {
    local name="$1" url="$2" host="$3" out="$BLOG/watch-$1.txt"
    e2e_focus "$TITLE"; check "$name.focus" $?
    e2e_key ctrl+l
    mark_save "$name-typed"
    e2e_type "$url"
    e2e_key Return
    mark_save "$name-return"
    e2e_wait_window "$TITLE" "$E2E_WINDOW_S" "$MIN_SIZE" "$PAGE_CONTENT" "$out"
    check "$name.page-visible" $? "$(tail -1 "$out")"
    e2e_result "t.$name-return_to_page_visible" "$(e2e_since "$name-return" "$(e2e_field "$out" content-ok t)")"
    wait_until 60 stub_asked_for "$host"; check "$name.request-reached-the-stub" $? "no request for $host in $(stub_count) records"
    e2e_result "shot.$name-screen" "content 100 $(rect_of "$out") ${PAGE_CONTENT#fill:}"
    e2e_shot "$name-screen"; check "$name.screenshot" $?
}

# qtb-socks as it came up: its filter, and in mode mux its call to the tor qube.
check_socks_start() {
    guest_log qtb-socks > "$BLOG/qtb-socks-before.log"
    grep -q 'sandbox seccomp=on' "$BLOG/qtb-socks-before.log"; check b.socks-filter-on $?
    if [ "$E2E_NET" = mux ]; then
        grep -q ' socks mux-up ' "$BLOG/qtb-socks-before.log"; check b.mux-call-established $? "$(tail -1 "$BLOG/qtb-socks-before.log")"
        [ "$(dom0_procs /usr/lib/qtb/qtb-muxd)" = 1 ]; check b.one-muxd-in-dom0 $? "$(dom0_procs /usr/lib/qtb/qtb-muxd)"
    fi
}

# ---- B, second part: two sites through the open gate --------------------------------------------------
two_pages() {
    # What the browser asked for by itself, as "count host:port".
    e2e_result b.requests-before-the-first-address "$(sed -n 's/.*"target": "\([^"]*\)".*/\1/p' "$SOCKS_LOG" | sort | uniq -c | tr -s ' \n' ' ')"
    open_page b.page1 "$URL1" "$HOST1"
    wait_until 30 stub_asked_for qtb-third-party.onion; check b.third-party-image-requested $?
    # While something is loading and after: what runs qrexec-client-vm, and how.
    qrun root 'for p in $(pidof qrexec-client-vm); do
        tr "\0" " " < /proc/$p/cmdline; echo
        grep -E "^(Uid|Gid|Groups|NoNewPrivs|Seccomp):" /proc/$p/status
    done' > "$BLOG/qrexec-client-vm.txt" 2>&1
    if [ "$E2E_NET" = mux ]; then
        grep -q '/usr/bin/qrexec-client-vm --use-stdin-socket @default qtb.SocksMux' "$BLOG/qrexec-client-vm.txt"
        check b.client-has-the-socket-option $?
        grep -q '^Seccomp:.*2' "$BLOG/qrexec-client-vm.txt" && ! grep -q '^Seccomp:.*0' "$BLOG/qrexec-client-vm.txt"
        check b.client-runs-under-the-filter $? "$(grep Seccomp: "$BLOG/qrexec-client-vm.txt")"
    else
        # One call per connection: when the server has closed them all, no client
        # may be left (that is what --use-stdin-socket is for).
        no_client() { [ -z "$(qrun root 'pidof qrexec-client-vm' 2>/dev/null)" ]; }
        wait_until 60 no_client; check b.finished-calls-are-gone $? "$(cat "$BLOG/qrexec-client-vm.txt")"
    fi
    # The second page looks like the first: it can only be waited for when the
    # first is out of sight.
    e2e_key ctrl+t
    e2e_wait_window "$TITLE" "$E2E_WINDOW_S" "$MIN_SIZE" "$NEW_TAB_CONTENT" "$BLOG/watch-new-tab.txt"
    check b.new-tab-shown $? "$(tail -1 "$BLOG/watch-new-tab.txt")"
    open_page b.page2 "$URL2" "$HOST2"
    user1=$(stub_username "$HOST1") user2=$(stub_username "$HOST2")
    e2e_result b.socks-username1 "$user1"; e2e_result b.socks-username2 "$user2"
    e2e_result b.socks-username-third-party "$(stub_username qtb-third-party.onion)"
    [ -n "$user1" ] && [ -n "$user2" ] && [ "$user1" != "$user2" ]; check b.each-site-has-its-own-credentials $?
    [ "$(stub_username qtb-third-party.onion)" = "$user1" ]; check b.third-party-under-the-first-party $?
    case "$user1" in "$HOST1":*) true ;; *) false ;; esac; check b.username-names-the-first-party $? "$user1"
    guest_log qtb-socks > "$BLOG/qtb-socks-after.log"
    refused=$(sed -n 's/.* gate-open refused_before=\([0-9]*\).*/\1/p' "$BLOG/qtb-socks-after.log")
    e2e_result b.refused-while-closed "$refused"
    if [ "$E2E_SCENARIO" = hit ]; then
        # The attempt made above, if any, does not count: the browser's own.
        [ "${refused:-0}" -gt $((1 - E2E_AT_ONCE)) ]; check b.browser-tried-while-the-gate-was-closed $? "refused_before=$refused"
    fi
    if [ "$E2E_NET" = mux ]; then
        ! grep -q ' mux-down ' "$BLOG/qtb-socks-after.log"; check b.one-mux-session-throughout $? "$(grep -c ' mux-down ' "$BLOG/qtb-socks-after.log") sessions lost"
    fi
    e2e_result b.policy-queries "$(grep -c ' qtb.Socks' /var/log/qubes/policy-stub.log)"
}

# ---- A. up to the point where the guest would be paused, or is handed out -----------------------
e2e_result scenario "$E2E_SCENARIO"
EVERYDAY=0
[ "$E2E_SCENARIO" != everyday ] || { EVERYDAY=1; E2E_SCENARIO=hit; }
e2e_result a.xid "$GUEST_DOMID"
if [ "$E2E_SCENARIO" = hit ]; then
    # What qubesd does for a preloaded disposable once qrexec works.
    mark_save wfrs-called
    {
        qrexec-client -d "$GUEST_NAME" "$DEFAULT_USER:QUBESRPC qubes.WaitForRunningSystem dom0" < /dev/null
        rc=$?
        mark_save wfrs-returned "rc=$rc"
        # What the console showed at that moment decides whether it waited.
        if on_console 'session ready '; then ready=yes; else ready=no; fi
        echo "$rc $ready" > /run/bench/wfrs
    } &
    wfrs=$!
    guest_wait_console 'qtb [0-9.]* session window-mapped' "$E2E_READY_S"
    check a.browser-mapped-its-window $? "no 'session window-mapped' on the console"
    wait $wfrs
    read -r rc ready < /run/bench/wfrs
    check a.checkpoint-returned-0 "$rc" "status $rc"
    [ "$ready" = yes ]; check a.checkpoint-after-session-ready $?
fi
if [ "$E2E_SCENARIO" = hit ] && [ "$E2E_AT_ONCE" = 0 ]; then
    st=$(e2e_guest_status); [ "$st" = started ]; check a.gui-agent-started $? "$st"
    [ -z "$(e2e_guid_pid)" ] && ! pidof qubes-guid > /dev/null; check a.no-gui-daemon $?
    others=$(e2e_windows | grep -v ' name=Openbox$')
    [ -z "$others" ]; check a.dom0-screen-empty $? "$others"
    # The picture as the guest has it, to compare with what dom0 shows.  The
    # probe is not part of the image; it runs as the browser's user.
    qrun user 'cat > /tmp/qtb-xprobe && chmod 755 /tmp/qtb-xprobe' < /usr/bin/qtb-xprobe
    check a.probe-copied $?
    wait_until 90 guest_picture_at_rest; check a.guest-picture-at-rest $? "it went on changing for 90 s"
    mark_save guest-picture-at-rest
    e2e_result a.guest-window-hash "$guest_hash"

    # ---- B, first part: the gate before anybody has asked for a browser --------------------------
    check_socks_start
    grep -q 'gate=closed' "$BLOG/qtb-socks-before.log" && ! grep -q ' gate-open ' "$BLOG/qtb-socks-before.log"
    check b.gate-closed $?
    # An attempt of our own as the browser's user, so that a closed gate is
    # seen even if the browser itself has not tried yet: the connection is
    # accepted and ends without an answer to the SOCKS greeting.
    qrun user 'cat > /tmp/qtb-sockstry && chmod 755 /tmp/qtb-sockstry' < /usr/bin/qtb-sockstry
    answer=$(qrun user '/tmp/qtb-sockstry /run/qtb/socks/socks.sock' 2>&1 | tr -d '\n')
    e2e_result b.answer-through-the-closed-gate "$answer"
    case "$answer" in "sockstry connect=ok received=0 end=eof" | "sockstry connect=ok received=0 end=reset") true ;; *) false ;; esac
    check b.gated-connection-gets-nothing $? "$answer"
    [ "$(stub_count)" = 0 ]; check b.nothing-reached-the-stub $? "$(stub_count) connections"

    qrun root 'cat /proc/meminfo; ps -o pid,user,vsz,rss,comm' > "$BLOG/guest-memory-before-pause.txt" 2>&1
fi

# ---- A. pause, wait, resume ------------------------------------------------------------------------
if [ "$E2E_SCENARIO" = hit ]; then
    e2e_pause; check a.pause $?
    if [ -n "$E2E_LAYOUT" ]; then
        # The user changes the layout: dom0's own X server and, through
        # qubesd, the key of every running qube.
        setxkbmap "${E2E_LAYOUT%%+*}"; check a.dom0-layout-set $?
        qubesdb-write -d "$GUEST_NAME" /keyboard-layout "$E2E_LAYOUT"; check a.layout-written $?
    fi
    sleep "$E2E_PAUSE_S"
    xl list > "$BLOG/xl-list-paused.txt" 2>&1
    grep -q "^$GUEST_NAME .*--p---" "$BLOG/xl-list-paused.txt"; check a.state-paused $?
fi

# ---- A and C. the GUI daemon starts, the window appears ------------------------------------------
# On a cold start this is the first thing the script does.  The watcher must
# already be polling when the guest resumes.
e2e_wait_window "$TITLE" "$E2E_WINDOW_S" "$MIN_SIZE" "$START_CONTENT" "$BLOG/watch-first.txt" &
watcher=$!
if [ "$E2E_SCENARIO" = hit ]; then
    sleep 1
    e2e_unpause; check a.unpause $?
fi
e2e_guid_start
# R4.3 sends the layout at once, without waiting for the daemon.
e2e_send_monitor_layout &
layout_call=$!
wait $watcher; check a.window-shown-with-content $? "$(tail -1 "$BLOG/watch-first.txt")"
wait $layout_call
sed 's/^/dom0:   /' "$BLOG/watch-first.txt"
e2e_result a.geometry "$(e2e_field "$BLOG/watch-first.txt" content-ok geometry)"
e2e_result shot.a-screen "content 100 $(rect_of "$BLOG/watch-first.txt")"
[ "$E2E_SCENARIO" = miss ] || e2e_result t.pause_length "$(t_between paused unpause-issued)"
e2e_guid_wait_connected "" 60; check a.gui-daemon-connected $?
[ -n "$(mark_get monitor-layout-done)" ]; check a.monitor-layout-accepted $? "$(tail -2 "$BLOG/set-monitor-layout.log")"
guest_wait_console 'qtb [0-9.]* init activated' 60; check a.activated-logged $?
st=$(e2e_guest_status); [ "$st" = connected ]; check a.gui-agent-connected $? "$st"
errors=$(e2e_guid_attach_errors); e2e_result a.attach-errors "$errors"
[ "$errors" = 0 ]; check a.no-attach-error $? "$errors window dump(s) not mapped by the X server"
if [ "$E2E_SCENARIO" = hit ]; then
    # A window manager gives the window the focus, and the address bar shows it.
    if [ "$E2E_AT_ONCE$EVERYDAY" = 00 ]; then
        same_picture() { [ "$(dom0_window_hash)" = "$guest_hash" ]; }
        wait_until 20 same_picture
        check a.pixels-as-before-the-pause $? "dom0 $(dom0_window_hash) guest $guest_hash"
    fi
    if [ -n "$E2E_LAYOUT" ]; then
        on_console "init keyboard-layout changed=1 value=$E2E_LAYOUT"; check e.layout-change-logged $?
        # The hook's record of what it loaded, "de,us|<variants>|<options>".
        layout_applied() { [ "$(qrun user 'cat /run/qtb/session/keymap' 2>/dev/null | cut -d, -f1)" = "${E2E_LAYOUT%%+*}" ]; }
        wait_until 60 layout_applied; check e.layout-applied $? "$(qrun user 'cat /run/qtb/session/keymap' 2>&1)"
    fi
else
    guest_wait_console 'qtb [0-9.]* session ready' "$E2E_READY_S"; check c.session-ready $?
fi
[ -e "$BLOG/qtb-socks-before.log" ] || check_socks_start
e2e_shot a-screen; check a.screenshot $?
e2e_windows > "$BLOG/windows-a.txt"; sed 's/^/dom0:   /' "$BLOG/windows-a.txt"

# ---- B, second part (through the open gate), or everyday use -----------------------------------------
if [ "$EVERYDAY" = 1 ]; then
    . /bench/everyday.sh
else
    two_pages
fi

# ---- the guest's own records, while it still exists ------------------------------------------------
for name in qrexec-agent qubesdb-daemon qubes-gui; do guest_log $name > "$BLOG/guest-$name.log"; done
qrun root 'cat /run/qtb/xorg/Xorg.0.log' > "$BLOG/guest-Xorg.0.log" 2>&1
qrun root 'dmesg' > "$BLOG/guest-dmesg.txt" 2>&1
qrun root 'cat /run/qtb/qdb; ls -l /run/qtb; cat /proc/meminfo; ps -o pid,user,vsz,rss,args; df -k; DISPLAY=:0 xrandr 2>/dev/null' > "$BLOG/guest-state.txt" 2>&1

# ---- D. end of the session -------------------------------------------------------------------------
guid_pid=$(e2e_guid_pid)
mark_save end-issued "$E2E_END"
case "$E2E_END" in
    close) e2e_close "$TITLE" > "$BLOG/close.txt" 2>&1; check d.close-request-sent $? "$(cat "$BLOG/close.txt")"; reason=session-exit ;;
    quit)
        # With more than one tab open the browser asks before it obeys
        # (upstream default, browser.warnOnQuitShortcut); Return says yes.
        before=$(dom0_window_hash)
        question_shown() { [ "$(dom0_window_hash)" != "$before" ]; }
        e2e_focus "$TITLE"; e2e_key ctrl+q; check d.quit-key-sent $?
        wait_until 60 question_shown; check d.quit-question-shown $?
        sleep 5
        e2e_shot d-quit-question
        e2e_key Return
        reason=session-exit
        ;;
    shutdown) xl shutdown "$GUEST_NAME"; check d.shutdown-requested $?; reason=helper-poweroff ;;
esac
wait_until 180 domain_gone; check d.domain-gone $? "$(xl list 2>&1 | tail -1)"
mark_save domain-gone
on_console "init poweroff reason=$reason"; check d.poweroff-reason $? "$(grep poweroff "$CONSOLE")"
e2e_result d.poweroff-line "$(grep -o 'init poweroff .*' "$CONSOLE" | tr -d '\r' | head -1)"
e2e_result t.end_to_domain_gone "$(t_between end-issued domain-gone)"
guid_gone() { ! kill -0 "$guid_pid" 2>/dev/null; }
wait_until 30 guid_gone; check d.gui-daemon-ended $?
no_muxd() { [ "$(dom0_procs /usr/lib/qtb/qtb-muxd)" = 0 ]; }
wait_until 30 no_muxd; check d.muxd-ended $?
cp /var/run/qubes/guid-conf.* "$BLOG/" 2>/dev/null

e2e_result fails "$fails"
[ "$fails" = 0 ]
