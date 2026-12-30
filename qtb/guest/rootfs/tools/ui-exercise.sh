#!/bin/bash
# ui-exercise.sh URL - use the browser's dialogs, menus and pages once.
#
# Run by "tbrun.py --after" during a traced run, so that the files the
# browser and GTK read only while they are used end up in the trace and
# therefore in the image (steps/30-trace.sh), and to look for files that the
# pruned root lacks (tests/closure-check.sh).  URL is an address at which the
# canned SOCKS stub serves tools/ui-page.html.  Needs DISPLAY and QTB_WIN (the
# main window), and xdotool, xwd, ImageMagick and openbox; takes screenshots
# into QTB_OUT.  About four minutes.
#
# A dialog that does not open is not traced, and what it needs would be
# missing without a word.  So GTK's dialogs are looked for, and for one that
# is not there the script prints "no dialog NAME" ("dialogs_missing" in
# lib/common.sh finds it in the run's result).
set -euo pipefail
[ $# = 1 ] || { echo "usage: ui-exercise.sh URL" >&2; exit 2; }
URL=$1

shot() {   # shot NAME: what the screen shows now
    # xwd asks for every window on the screen, one after the other, and ends
    # with BadWindow when one of them, a menu or a notice, goes meanwhile.
    local i
    for i in 1 2 3 4 5; do
        ! xwd -root -silent -out "$QTB_OUT/last.xwd" || break
        [ "$i" != 5 ] || return 1
        sleep 0.3
    done
    convert "xwd:$QTB_OUT/last.xwd" "$QTB_OUT/ui-$1.png"
}

key() {
    xdotool key --clearmodifiers "$@"
    sleep 0.3
}

# With a window manager dialogs get the focus as they do on a desktop.
openbox >"$QTB_OUT/openbox.log" 2>&1 &
wm=$!
trap 'kill "$wm" 2>/dev/null || true' EXIT
sleep 1

main_window() {
    xdotool windowactivate --sync "$QTB_WIN"
    sleep 0.3
}

go() {   # go ADDRESS [SECONDS]: type an address
    main_window
    key ctrl+l
    xdotool type --delay 5 "$1"
    key Return
    sleep "${2:-3}"
}

dialog() {   # dialog NAME [KEY...]: photograph the dialog that is open now, then press the keys
    sleep 2
    shot "$1"
    shift
    [ $# = 0 ] || key "$@"
    sleep 1
}

gtk_dialog() {   # gtk_dialog NAME [KEY...]: the same for a dialog that must be a window of its own
    sleep 2
    [ "$(xdotool getactivewindow)" != "$QTB_WIN" ] || echo "no dialog $1"
    dialog "$@"
}

go "$URL" 6
shot page

# --- pointer shapes: over every box of the page's grid (9 across, 4 down)
for y in 0 1 2 3; do
    for x in 0 1 2 3 4 5 6 7 8; do
        xdotool mousemove $((50 + 100 * x)) $((110 + 40 * y))
        sleep 0.15
    done
done

# --- downloads: the "save as" file chooser for several types of file
# (first the browser's question what to do with the file, whose button works
# only after a second, then GTK's file chooser)
for k in t h g z b; do
    main_window
    key "alt+shift+$k"
    dialog "ask-$k" Return
    gtk_dialog "save-$k" Return
done

# --- file choosers: a folder with files of these types in it
main_window
key alt+shift+f
gtk_dialog upload Escape
key ctrl+o
gtk_dialog open Escape
main_window
xdotool mousemove 900 700 click 3          # context menu of the page
sleep 1.5
shot menu
key Escape
key ctrl+s
gtk_dialog save-page Escape

# --- form controls and questions
key alt+shift+c
gtk_dialog color Escape
key alt+shift+d
sleep 1
shot date
key Escape
key alt+shift+s
key space
sleep 1
shot select
key Escape
key alt+shift+a
for box in alert confirm prompt; do         # their buttons work only after a second
    dialog "$box" Return
done
key alt+shift+n
sleep 1.5
shot notification
key Escape
key alt+shift+m
sleep 2
shot microphone
key Escape
key alt+shift+o
sleep 2
shot fullscreen
key Escape
key alt+shift+e
key ctrl+a
xdotool type "wrold "
sleep 1
shot spelling
key alt+shift+w
sleep 2
shot window
key ctrl+w
main_window

# --- PDF viewer: a tab of its own; save from there
main_window
key alt+shift+v
sleep 5
shot pdf
key ctrl+s
gtk_dialog save-pdf Return
key ctrl+w
sleep 1

# --- printing: with GTK's own dialog, and to a file
main_window
key ctrl+p
sleep 5
shot print
# "Print using the system dialog..." cannot be reached with a fixed number of
# Tab keys.  The link is in one of two places: a profile that is new shows a
# line about the language above the page.
for y in 467 528; do
    xdotool mousemove --window "$QTB_WIN" 1115 "$y" click 1
    sleep 2.5
    ! xdotool search --onlyvisible --name '^Print$' >/dev/null 2>&1 || break
done
gtk_dialog print-system Escape
main_window
key ctrl+p
sleep 5
shot print-again
key Return                                  # "Save": to PDF, asks for a name
gtk_dialog print-save Return
sleep 2
key Escape
sleep 1

# --- menus and side windows
main_window
key F10
key Down
sleep 1
shot menubar
key Escape Escape
for combo in ctrl+shift+o ctrl+i ctrl+u ctrl+n ctrl+shift+y; do
    key "$combo"
    dialog "window-${combo//+/-}" ctrl+w
done
for combo in ctrl+f ctrl+h ctrl+b ctrl+shift+i F11; do
    main_window
    key "$combo"
    sleep 2.5
    shot "toggle-${combo//+/-}"
    key "$combo"
    sleep 1
done

# --- the browser's own pages
for page in preferences preferences#privacy preferences#connection preferences#general addons config support \
            downloads processes policies memory logins protections license rights buildconfig \
            networking webrtc certificate telemetry manual tor; do
    go "about:$page" 3
    shot "about-${page//\#/-}"
done
main_window
echo "session done"
