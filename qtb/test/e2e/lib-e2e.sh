# shellcheck shell=dash
# lib-e2e.sh - dom0-side helpers for end-to-end GUI tests on the Xen bench.
#
# Sourced by a bench test script (busybox sh, see ../xen-harness/README.md,
# "--test"), which already has the bench's own helpers: qrun, mark_save,
# mark_get, guest_wait_console, bt, $GUEST_NAME, $GUEST_DOMID, $BLOG.
# Needs the dom0 layer "gui" (mk-dom0-layers.sh, "run.sh --dom0-layer").
#
#   e2e_xvfb_start [WxH]         dom0's "screen": Xvfb with shmoverride preloaded
#   e2e_xvfb_stop                stop it again
#   e2e_guid_start [XID]         start qubes-guid the way R4.3 starts it
#   e2e_guid_pid [XID]           pid of the connected daemon ("" if none)
#   e2e_guid_stop [XID]          SIGTERM it and wait until it is gone
#   e2e_guid_attach_errors       window dumps the X server could not map (from guid's log)
#   e2e_send_monitor_layout      what R4.3 does right after starting guid
#   e2e_wait_window NAME SECS [MIN_WxH [CONTENT [OUTFILE]]]
#                                CONTENT: KEYS,BUTTONS | colours:N | fill:RRGGBB,PERCENT
#   e2e_window_id NAME           X id of the first viewable window with that name
#   e2e_windows                  list of viewable top-level windows
#   e2e_shot NAME [WINDOW_NAME]  screenshot into the results ($BLOG/shots/NAME.ppm.gz)
#   e2e_focus NAME, e2e_key KEY..., e2e_click X Y [BUTTON], e2e_type TEXT
#   e2e_point_click X Y [BUTTON] a click as a hand makes it: move, rest, press, release
#   e2e_close NAME               what a window manager's close button does
#   e2e_wm_start                 a window manager on dom0's screen (layer "wm")
#   e2e_browser_windows          "id x y w h" of every browser window, without menus
#   e2e_stop_at_panic CONSOLE PIDFILE &
#                                end the test when the guest's kernel panics
#   e2e_popup [MIN_WxH]          "id x y w h" of the topmost override-redirect window
#                                (menus, panels), "" if there is none
#   e2e_wait_popup SECS [MIN_WxH [COLOURS]]
#                                wait for one with a picture and a size that has
#                                stopped changing; sets popup_id, popup_x, popup_y,
#                                popup_w, popup_h
#   e2e_pause, e2e_unpause       xl pause/unpause with recorded timestamps
#   e2e_guest_status             content of the agent's status file in the guest
#   e2e_since MARK T             seconds from a recorded mark to time T
#   e2e_result KEY VALUE         one "@@E2E key=value" line (console and file)
#   check NAME RC [DETAIL]       result line "check.NAME=ok" or "=FAIL (DETAIL)";
#                                failures are counted in $fails
#   wait_until SECS COMMAND...   retry COMMAND until it succeeds
#
# Times are dom0's CLOCK_MONOTONIC ("bt now"); marks are the bench's marks.
#
# How this differs from a real R4.3 dom0 is listed in README.md
# ("Deviations").

E2E_DISPLAY=:0
E2E_SHOTS=$BLOG/shots
E2E_RESULTS=$BLOG/e2e-results.txt
# Label "red" of a real system: colour, index and icon name as qubesd reports them.
: "${E2E_LABEL_COLOR:=0xcc0000}"
: "${E2E_LABEL_INDEX:=1}"
: "${E2E_LABEL_ICON:=appvm-red}"
# Lines for the "global" section of guid's configuration ("  name = value;"),
# i.e. what the gui-* features of the qube would add.  Empty by default.
: "${E2E_GUID_OPTIONS:=}"
# 1: run guid under tools/vchan-trace.so (logs the protocol handshake) and
# tools/crash-trace.so (backtrace if it dies of a fatal signal).
# E2E_GUID_TRACE_CALLS: how many transfers per direction the trace follows
# (default: the shim's own, enough for the handshake).
: "${E2E_GUID_TRACE:=0}"
: "${E2E_GUID_TRACE_CALLS:=}"
# Extra arguments for the X server.  The default is not cosmetic: without
# -dumbSched the X server runs its "smart scheduler", an interval timer that
# sends it SIGALRM, and the very first grant mapping of an X server process
# fails when such a signal is pending (README.md, "The first window of an X
# server").  Set it to "" to get the X server's default, as dom0's Xorg has.
: "${E2E_XVFB_ARGS=-dumbSched}"
# 1: run the X server under tools/mmap-trace.so (errno of failing mmap calls
# in xvfb.log).
: "${E2E_XVFB_TRACE:=0}"

e2e_now() { bt now; }

e2e_result() {
    echo "@@E2E $1=$2"
    echo "$1=$2" >> "$E2E_RESULTS"
}

fails=0
check() {
    if [ "$2" = 0 ]; then
        e2e_result "check.$1" ok
    else
        e2e_result "check.$1" "FAIL${3:+ ($3)}"
        fails=$((fails + 1))
    fi
}

# Retries every 0.2 s, for so long by the clock and not by counting, because
# one attempt can take seconds when it is a qrexec call.
wait_until() {
    local deadline
    deadline=$(awk -v now="$(e2e_now)" -v s="$1" 'BEGIN { printf "%.3f", now + s }')
    shift
    until "$@"; do
        awk -v now="$(e2e_now)" -v d="$deadline" 'BEGIN { exit !(now > d) }' && return 1
        usleep 200000
    done
}

# e2e_since MARK T -> seconds (3 decimals) from mark MARK to time T, or "n/a"
e2e_since() {
    awk -v a="$(mark_get "$1")" -v b="$2" 'BEGIN { if (a == "" || b == "") print "n/a"; else printf "%.3f", b - a }'
}

# Start the X server that stands in for dom0's screen and wait until it
# accepts connections and shmoverride has published its segment id.
# guid refuses to start without /var/run/qubes/shm.id.<display>: it maps the
# guest's window pages into the X server through that preloaded library.
e2e_xvfb_start() {
    local size="${1:-1920x1080}" i=0 n="${E2E_DISPLAY#:}" preload=/usr/lib64/qubes-gui-daemon/shmoverride.so
    mkdir -p /run/qubes /var/log/qubes /tmp/.X11-unix "$E2E_SHOTS"
    # The trace shim goes behind shmoverride, whose mmap calls the next one.
    [ "$E2E_XVFB_TRACE" = 1 ] && preload=$preload:/usr/lib/mmap-trace.so
    # -noreset: an X server without clients resets itself when the last one
    # leaves, which a test tool does all the time and a real desktop never.
    # $E2E_XVFB_ARGS is a list of words, on purpose.
    # shellcheck disable=SC2086
    LD_PRELOAD=$preload \
        Xvfb "$E2E_DISPLAY" -screen 0 "${size}x24" -nolisten tcp -noreset $E2E_XVFB_ARGS >> "$BLOG/xvfb.log" 2>&1 &
    E2E_XVFB_PID=$!
    export DISPLAY="$E2E_DISPLAY"
    while [ ! -S "/tmp/.X11-unix/X$n" ] || [ ! -e "/var/run/qubes/shm.id.$n" ]; do
        i=$((i + 1))
        if [ $i -gt 600 ] || ! kill -0 "$E2E_XVFB_PID" 2>/dev/null; then
            say "Xvfb did not come up:"; tail -20 "$BLOG/xvfb.log"
            return 1
        fi
        usleep 100000
    done
    mark_save xvfb-ready "pid=$E2E_XVFB_PID size=$size args=$E2E_XVFB_ARGS"
}

# Stop the X server started by e2e_xvfb_start (for tests that need a fresh one).
e2e_xvfb_stop() {
    local i=0
    kill "$E2E_XVFB_PID" || return 1
    while kill -0 "$E2E_XVFB_PID" 2>/dev/null; do
        i=$((i + 1)); [ $i -gt 200 ] && return 1
        usleep 50000
    done
    # shmoverride removes its id file when the server exits in an orderly way;
    # make sure, because e2e_xvfb_start waits for the new one to appear.
    rm -f "/var/run/qubes/shm.id.${E2E_DISPLAY#:}"
    mark_save xvfb-gone
}

# Start qubes-guid for the guest with the command line that R4.3's
# qvm-start-daemon builds for a PVH qube (qubesadmin/tools/qvm_start_daemon.py,
# common_guid_args + start_gui_for_vm), in the background as it does
# (create_subprocess_exec without waiting).  Records the mark "guid-start"
# immediately before the process is created.
#   $1  xid (default: the bench guest)
# E2E_GUID_DEBUG=1 gives "-v -v" (a qube with debug=True) instead of "-q".
e2e_guid_start() {
    local xid="${1:-$GUEST_DOMID}" conf verbosity=-q preload=""
    conf=/var/run/qubes/guid-conf.$xid
    printf '# Auto-generated file, do not edit!\n\nglobal: {\n%s}\n' \
        "${E2E_GUID_OPTIONS:+$E2E_GUID_OPTIONS
}" > "$conf"
    [ "${E2E_GUID_DEBUG:-0}" = 1 ] && verbosity="-v -v"
    [ "$E2E_GUID_TRACE" = 1 ] && preload=/usr/lib/vchan-trace.so:/usr/lib/crash-trace.so
    mark_save guid-start "xid=$xid"
    # $verbosity is one or two words and the preload prefix may be empty, on purpose.
    # shellcheck disable=SC2086
    ${preload:+env LD_PRELOAD=$preload ${E2E_GUID_TRACE_CALLS:+VCHAN_TRACE_CALLS=$E2E_GUID_TRACE_CALLS}} /usr/bin/qubes-guid -N "$GUEST_NAME" -c "$E2E_LABEL_COLOR" \
        -i "/usr/share/icons/hicolor/128x128/devices/$E2E_LABEL_ICON.png" -l "$E2E_LABEL_INDEX" \
        $verbosity -C "$conf" -d "$xid" >> "$BLOG/guid-stdio.log" 2>&1 &
}

# How many window dumps of the guest the X server could not map so far, as
# logged by the running (or last) guid.  Such a window stays blank until the
# agent sends the next dump; see README.md, "The first window of an X server".
e2e_guid_attach_errors() {
    # grep -c prints the count itself; its status only says whether it is 0.
    grep -c 'xcb_shm_attach_fd failed' "/var/log/qubes/guid.$GUEST_NAME.log" 2>/dev/null || true
}

# guid forks; the daemon writes its pid file once it is connected to the agent.
e2e_guid_pid() {
    cat "/var/run/qubes/guid-running.${1:-$GUEST_DOMID}" 2>/dev/null
}

# Wait up to $2 seconds (default 60) for the pid file of a connected guid.
e2e_guid_wait_connected() {
    local xid="${1:-$GUEST_DOMID}" i=0 max=$(( ${2:-60} * 20 ))
    while [ -z "$(e2e_guid_pid "$xid")" ]; do
        i=$((i + 1)); [ $i -gt $max ] && return 1
        usleep 50000
    done
    mark_save guid-connected "pid=$(e2e_guid_pid "$xid")"
}

e2e_guid_stop() {
    local xid="${1:-$GUEST_DOMID}" pid i=0
    pid=$(e2e_guid_pid "$xid")
    [ -n "$pid" ] || { say "no running guid for xid $xid"; return 1; }
    mark_save guid-kill "pid=$pid"
    kill "$pid"
    while kill -0 "$pid" 2>/dev/null; do
        i=$((i + 1)); [ $i -gt 200 ] && return 1
        usleep 50000
    done
    mark_save guid-gone
}

# R4.3 sends the monitor layout over qrexec right after it has started guid
# (send_monitor_layout(startup=True)): service qubes.SetMonitorLayout, one
# line "W H X Y" per monitor on stdin.  Guests without the service answer
# with an error, which R4.3 logs and ignores; so does this.
e2e_send_monitor_layout() {
    local layout
    layout=$(xrandr -q | sed -n 's/^[^ ]* connected \(primary \)\{0,1\}\([0-9]*\)x\([0-9]*\)+\([0-9]*\)+\([0-9]*\).*/\2 \3 \4 \5/p')
    # Xvfb has one output and no physical size; fall back to the screen size.
    [ -n "$layout" ] || layout="$(xdpyinfo | sed -n 's/^ *dimensions: *\([0-9]*\)x\([0-9]*\) .*/\1 \2 0 0/p')"
    mark_save monitor-layout-send "$layout"
    if echo "$layout" | qrexec-client -d "$GUEST_NAME" "$DEFAULT_USER:QUBESRPC qubes.SetMonitorLayout dom0" \
            > "$BLOG/set-monitor-layout.log" 2>&1; then
        mark_save monitor-layout-done
    else
        mark_save monitor-layout-FAILED "rc=$?"
    fi
}

e2e_windows() { qtb-xprobe list; }

e2e_window_id() {
    qtb-xprobe list | sed -n "s/^id=\(0x[0-9a-f]*\) .* name=.*$1.*/\1/p" | head -1
}

# Wait for a viewable window whose name contains NAME, optionally of a
# minimum size and until it shows the qtb-pattern image for the given
# counters.  Prints qtb-xprobe's lines ("mapped t=...", "content-ok t=...");
# with OUTFILE they go there instead, so the call can run in the background
# across an unpause.  For windows that do not show the pattern the fourth
# argument can be "colours:N" (at least N different colours on a grid of
# sample points) or "fill:RRGGBB,PERCENT" (so much of it in one colour).
e2e_wait_window() {
    local name="$1" secs="$2" min="${3:-1x1}" content="${4:-}" out="${5:-}"
    set -- watch -n "$name" -m "$min" -t "$secs"
    case "$content" in
        "") ;;
        colours:*) set -- "$@" -c "${content#colours:}" ;;
        fill:*) set -- "$@" -f "${content#fill:}" ;;
        *) set -- "$@" -p "$content" ;;
    esac
    if [ -n "$out" ]; then qtb-xprobe "$@" > "$out" 2>&1; else qtb-xprobe "$@"; fi
}

# e2e_field FILE LINE KEY -> value of KEY= on the first line starting with LINE
e2e_field() {
    sed -n "s/^$2\( .*\)\{0,1\} $3=\([^ ]*\).*/\2/p" "$1" | head -1
}

# Screenshot into the results directory, gzip-compressed PPM (the results
# disk holds 64 MiB; a full-HD PPM is 6 MiB, but compresses very well).
# Without WINDOW_NAME: the whole screen.
e2e_shot() {
    local f="$E2E_SHOTS/$1.ppm"
    mkdir -p "$E2E_SHOTS"
    if [ -n "${2:-}" ]; then qtb-xprobe shot -n "$2" "$f"; else qtb-xprobe shot "$f"; fi || return 1
    gzip -f "$f"
}

# Input goes through the X server as real device events (XTEST), like the
# user's keyboard and mouse; guid sees nothing different from a real dom0.
# There is no window manager on the bench, so nothing gives a window the
# focus when it is clicked: e2e_focus does what the window manager would.
e2e_focus() {
    local id
    id=$(e2e_window_id "$1")
    [ -n "$id" ] || return 1
    xdotool windowfocus "$id"
}
e2e_key() { xdotool key "$@"; }
e2e_type() { xdotool type "$1"; }
e2e_close() { qtb-xprobe close -n "$1"; }
e2e_click() { xdotool mousemove "$1" "$2" click "${3:-1}"; }
# The emulated browser needs more than a second to notice that the pointer has
# arrived, and some of its buttons lose a click that begins before that (in
# Settings: pointer rested 1 s, pressed 0.2 s: 0 of 2 clicks counted; rested
# 4 s: 3 of 3).
e2e_point_click() {
    xdotool mousemove $(($1 - 9)) $(($2 - 5)); usleep 300000
    xdotool mousemove "$1" "$2"; sleep 4
    xdotool mousedown "${3:-1}"; usleep 200000
    xdotool mouseup "${3:-1}"
}

# openbox, with its own defaults: puts a frame around windows, places new ones
# and gives them the focus.
e2e_wm_runs() { xprop -root _NET_SUPPORTING_WM_CHECK 2>/dev/null | grep -q 'window id'; }
e2e_wm_start() {
    HOME=/root XDG_CONFIG_DIRS=/etc/xdg openbox >> "$BLOG/openbox.log" 2>&1 &
    wait_until 60 e2e_wm_runs
}

# qtb-xprobe's list as "id x y w h", for windows with the override flag $1 whose
# name contains $2, of at least the size $3.  The lowest window comes first.
e2e_list_windows() {
    qtb-xprobe list -m "${3:-1x1}" |
        sed -n "s/^id=\(0x[0-9a-f]*\) geometry=\([0-9]*\)x\([0-9]*\)+\(-*[0-9]*\)+\(-*[0-9]*\) override=$1 name=.*$2.*/\1 \4 \5 \2 \3/p"
}
e2e_browser_windows() { e2e_list_windows 0 'Tor Browser' 1000x600; }
e2e_popup() { e2e_list_windows 1 '' "${1:-60x60}" | tail -1; }
e2e_popup_is_there() { [ -n "$(e2e_popup "$1")" ]; }
# shellcheck disable=SC2034  # popup_*: for the caller
e2e_wait_popup() {
    local secs="$1" min="${2:-60x60}" colours="${3:-4}"
    popup_id="" popup_x="" popup_y="" popup_w="" popup_h=""
    wait_until "$secs" e2e_popup_is_there "$min" || return 1
    # shellcheck disable=SC2046  # five words
    set -- $(e2e_popup "$min")
    [ $# = 5 ] || return 1
    qtb-xprobe watch -w "$1" -t "$secs" -c "$colours" > /dev/null || return 1
    # A menu may grow by a few pixels after it was mapped.
    until [ "$popup_id $popup_x $popup_y $popup_w $popup_h" = "$*" ]; do
        popup_id=$1 popup_x=$2 popup_y=$3 popup_w=$4 popup_h=$5
        sleep 2
        # shellcheck disable=SC2046
        set -- $(e2e_popup "$min")
        [ $# = 5 ] || return 1
    done
}

# Pause and unpause record marks before and after the xl call, because the
# call itself takes long on the emulated machine.
e2e_pause() {
    mark_save pause-issued
    xl pause "$GUEST_NAME" || return 1
    mark_save paused
}
e2e_unpause() {
    mark_save unpause-issued
    xl unpause "$GUEST_NAME" || return 1
    mark_save unpaused
}

# e2e_stop_at_panic CONSOLE PIDFILE, to be started in the background: ends the
# test when the guest's kernel panics.  Nothing answers after that, and each of
# the checks that are left would wait for its whole limit.  Waits for the panic
# in the console file CONSOLE, records a failed check and ends the shell whose
# pid is in PIDFILE; if there is none, the bench is still waiting for the
# guest's qrexec agent, and that is ended.  The bench then collects the logs as
# after any other test.  Looks every 2 s: a fork is slow on the emulated machine.
e2e_stop_at_panic() {
    until grep -q 'Kernel panic' "$1" 2>/dev/null; do sleep 2; done
    mark_save guest-kernel-panic
    sleep 1                         # the line may not be complete yet
    e2e_result check.guest-kernel "FAIL ($(sed -n 's/.*\(Kernel panic.*\)/\1/p' "$1" | tr -d '\r' | head -1))"
    if [ -s "$2" ]; then
        kill "$(cat "$2")"
    else
        # shellcheck disable=SC2046  # one word for each process
        kill $(pidof qrexec-daemon)
    fi
}

e2e_guest_status() {
    qrun root 'cat /run/qubes/gui-agent.status 2>/dev/null || echo none' 2>/dev/null | tr -d '\n'
}
