# shellcheck shell=dash
# Everyday use, seen and driven from dom0: "qtb-e2e.sh --scenario everyday".
# Sourced by qtb-e2e.test.sh in place of its two pages, after the browser's
# window has appeared in a pool hit; that script then closes the browser and
# checks the end. A window manager runs in dom0 (qtb-e2e.pre.sh). All input is
# real pointer and key events in dom0, which reach the browser through
# qubes-guid. The page is everyday.html: green as it is written, blue when its
# script has run.
#
# The places of buttons are those of Tor Browser 16.0 at 1400x900, relative to
# the window or menu they are in. If a release moves them, the step that uses
# them fails: every click is followed by a wait for its effect.
#
# lib-e2e.sh is there already, and must not be sourced again: it sets the count
# of failures to 0. The popup_* variables are set by its e2e_wait_popup; URL1,
# HOST1, on_console and the like by qtb-e2e.test.sh, which uses PAGE_CONTENT.
# shellcheck disable=SC2034,SC2154

WITH_SCRIPT=fill:0050a0,60
WITHOUT_SCRIPT=fill:00a040,60
CLIPBOARD=/run/qubes/qubes-clipboard.bin

# ---- helpers ---------------------------------------------------------------------------------------
window_count_is() { [ "$(e2e_browser_windows | wc -l)" = "$1" ]; }
no_popup() { [ -z "$(e2e_popup)" ]; }
has_focus() { [ "$(xdotool getwindowfocus 2>/dev/null)" = "$(($1))" ]; }
# Requests for the page itself, and reports of its script, that the stub has seen.
page_requests() { grep "\"target\": \"$HOST1:80\"" "$SOCKS_LOG" | grep -c '"first_bytes": "GET / '; }
script_reports() { grep -c '"first_bytes": "GET /script-ran?' "$SOCKS_LOG"; }
more_page_requests() { [ "$(page_requests)" -gt "$1" ]; }
more_script_reports() { [ "$(script_reports)" -gt "$1" ]; }
browser_runs() { ! on_console 'session browser-exit' && xl domid "$GUEST_NAME" > /dev/null 2>&1; }

# Id, place and size of the topmost browser window: win_id, win_x, win_y, win_w.
find_browser() {
    # shellcheck disable=SC2046  # five words
    set -- $(e2e_browser_windows | tail -1)
    [ $# = 5 ] || return 1
    win_id=$1 win_x=$2 win_y=$3 win_w=$4
}
# click_in_window DX DY [BUTTON]: a negative DX counts from the right edge.
click_in_window() {
    local x=$((win_x + $1))
    [ "$1" -ge 0 ] || x=$((x + win_w))
    e2e_point_click "$x" $((win_y + $2)) "${3:-1}"
}
# The pointer on a line of the menu found last, DX DY from its corner.
click_in_popup() { e2e_point_click $((popup_x + $1)) $((popup_y + $2)); }
# Wait until so much of the browser's window has a colour, and for how long.
window_shows() { qtb-xprobe watch -w "$win_id" -t "$2" -f "$1" >> "$BLOG/watch-everyday.txt" 2>&1; }

find_browser; check f.window-found $? "$(e2e_windows)"
has_focus "$win_id"; check f.window-has-the-focus $?

# ---- a page with a script, security level Standard -------------------------------------------------
PAGE_CONTENT=$WITH_SCRIPT
open_page f.page-standard "$URL1" "$HOST1"
wait_until 60 more_script_reports 0; check f.script-runs-at-standard $?

# ---- the application menu, and a second window from it ---------------------------------------------
first_id=$win_id
click_in_window -24 62; mark_save f.menu-clicked
e2e_wait_popup 120 200x300; check f.menu-shown $? "$(e2e_windows)"
e2e_result shot.f-menu "frame $popup_x,$popup_y,$popup_w,$popup_h"
e2e_shot f-menu; check f.menu-screenshot $?
click_in_popup 75 55            # New Private Window
wait_until 60 no_popup; check f.menu-gone-after-the-choice $? "$(e2e_popup)"
wait_until 120 window_count_is 2; check f.second-window-opened $? "$(e2e_browser_windows)"
second_id=$(e2e_browser_windows | sed -n "/^$first_id /!s/ .*//p")
qtb-xprobe watch -w "$second_id" -t 120 -c 40 > "$BLOG/watch-second-window.txt" 2>&1
check f.second-window-painted $? "$(tail -1 "$BLOG/watch-second-window.txt")"
has_focus "$second_id"; check f.second-window-has-the-focus $?
e2e_shot f-second-window; check f.second-window-screenshot $?
qtb-xprobe close -w "$second_id" > "$BLOG/close-second.txt" 2>&1; check f.second-window-close-sent $? "$(cat "$BLOG/close-second.txt")"
wait_until 60 window_count_is 1; check f.second-window-closed $? "$(e2e_browser_windows)"
wait_until 30 has_focus "$first_id"; check f.first-window-has-the-focus-again $?

# ---- the context menu ------------------------------------------------------------------------------
requests=$(page_requests) reports=$(script_reports)
click_in_window 700 800 3; mark_save f.context-menu-clicked
e2e_wait_popup 120 100x100; check f.context-menu-shown $? "$(e2e_windows)"
e2e_result shot.f-context-menu "frame $popup_x,$popup_y,$popup_w,$popup_h"
e2e_shot f-context-menu; check f.context-menu-screenshot $?
click_in_popup 82 20            # the third sign of the first line, Reload
wait_until 60 no_popup; check f.context-menu-gone-after-the-choice $? "$(e2e_popup)"
wait_until 120 more_page_requests "$requests"; check f.page-reloaded-from-the-menu $? "$(page_requests) requests"
wait_until 120 more_script_reports "$reports"; check f.script-runs-again $? "$(script_reports) reports"
window_shows "${WITH_SCRIPT#fill:}" 120; check f.page-visible-again $?

# ---- the Qubes clipboard, out of the qube ----------------------------------------------------------
click_in_window 700 800
e2e_key ctrl+a; sleep 2; e2e_key ctrl+c; sleep 3
copied_out() { grep -qxF 'To copy: grün, žluťoučký kůň, 日本語' "$CLIPBOARD" 2>/dev/null; }
e2e_key ctrl+shift+c; mark_save f.copied
wait_until 60 copied_out; check f.text-copied-out $? "$(head -c 200 "$CLIPBOARD" 2>&1 | tr '\n' ' ')"
[ "$(cat "$CLIPBOARD.source" 2>/dev/null)" = "$GUEST_NAME" ]; check f.clipboard-names-this-qube $? "$(cat "$CLIPBOARD.source" 2>&1)"

# ---- and into it -----------------------------------------------------------------------------------
# What the GUI daemon of another qube leaves behind when text is copied there.
printf 'Grüße, 你好' > "$CLIPBOARD"; printf 'work' > "$CLIPBOARD.source"
click_in_window 300 350         # the page's text field
e2e_key ctrl+shift+v; mark_save f.paste-asked
dom0_clipboard_empty() { [ ! -s "$CLIPBOARD" ]; }
wait_until 60 dom0_clipboard_empty; check f.dom0-clipboard-empty-after-the-paste $?
grep -qxF "policy.EvalSimple+qubes.ClipboardPaste dom0 keyword adminvm|work|$GUEST_NAME" "$BLOG/policy-asked.txt"
check f.policy-was-asked $? "$(cat "$BLOG/policy-asked.txt" 2>&1)"
sleep 3; e2e_key ctrl+v
pasted_in() { grep -q '"GET /typed?Gr%C3%BC%C3%9Fe%2C%20%E4%BD%A0%E5%A5%BD ' "$SOCKS_LOG"; }
wait_until 60 pasted_in; check f.text-pasted-in $? "$(grep -o 'GET /typed[^"]*' "$SOCKS_LOG" | tail -1)"
sleep 2; e2e_shot f-pasted; check f.pasted-screenshot $?

# ---- the security level: shield, Settings, Safest, restart -------------------------------------------
settings_open() { e2e_windows | grep -q ' name=Settings'; }
click_in_window -96 62
e2e_wait_popup 120 200x150 5; check f.shield-panel-shown $? "$(e2e_windows)"
click_in_popup $((popup_w - 62)) $((popup_h - 32))              # Settings...
wait_until 120 settings_open; check f.settings-opened $? "$(e2e_windows)"
window_shows fbfbfe,45 120; check f.settings-painted $?
sleep 10                        # it scrolls to the level, and shows it off
click_in_window 429 758         # Change security level: the page behind the dialog is dimmed
window_shows 7d7d7f,40 60; check f.level-dialog-shown $?
sleep 2; click_in_window 443 562; sleep 5                       # Safest
e2e_shot f-security-level; check f.level-screenshot $?
click_in_window 891 704         # Save and restart: a question, dimmed once more
window_shows 3e3e3f,40 60; check f.restart-question-shown $?
sleep 2; click_in_window 799 590; mark_save f.restart-confirmed  # Restart Tor Browser
wait_until 180 on_console 'session browser-restarted pid='; check f.browser-restarted $? "$(tail -3 "$CONSOLE")"
wait_until 60 window_count_is 0; check f.old-window-gone $? "$(e2e_browser_windows)"
e2e_wait_window "$TITLE" "$E2E_WINDOW_S" "$MIN_SIZE" "$START_CONTENT" "$BLOG/watch-restarted.txt"
check f.new-window-shown-with-content $? "$(tail -1 "$BLOG/watch-restarted.txt")"
browser_runs && [ "$(xl domid "$GUEST_NAME")" = "$GUEST_DOMID" ]; check f.qube-lives-on $? "$(xl list 2>&1 | tail -1)"
errors=$(e2e_guid_attach_errors); [ "$errors" = 0 ]; check f.no-attach-error $? "$errors"
find_browser; check f.new-window-found $? "$(e2e_windows)"
wait_until 60 has_focus "$win_id"; check f.new-window-has-the-focus $?
# 1 is Safest, 4 is Standard (the profile is new: at Standard nothing is written).
prefs=/opt/tor-browser/Browser/TorBrowser/Data/Browser/profile.default/prefs.js
level=$(qrun user "grep -o 'security_level.security_slider\", [0-9]*' $prefs" 2>/dev/null)
[ "$level" = 'security_level.security_slider", 1' ]; check f.level-is-safest $? "$level"

# ---- the same page at Safest -----------------------------------------------------------------------
reports=$(script_reports) requests=$(page_requests)
PAGE_CONTENT=$WITHOUT_SCRIPT
open_page f.page-safest "$URL1" "$HOST1"
more_page_requests "$requests"; check f.page-was-requested-anew $? "$(page_requests) requests"
sleep 20                        # at Standard the report came with the page
[ "$(script_reports)" = "$reports" ]; check f.script-does-not-run-at-safest $? "$(script_reports) reports, $reports before"
window_shows "${WITHOUT_SCRIPT#fill:}" 5; check f.page-still-without-script $?
# The shield says so too (for people: the picture).
click_in_window -96 62
e2e_wait_popup 120 200x150 5; check f.shield-panel-at-safest $? "$(e2e_windows)"
e2e_result shot.f-safest "frame $popup_x,$popup_y,$popup_w,$popup_h"
e2e_shot f-safest; check f.safest-screenshot $?
e2e_key Escape
wait_until 60 no_popup; check f.shield-panel-closed $?
guest_log qtb-socks > "$BLOG/qtb-socks-after.log"
! grep -q ' mux-down ' "$BLOG/qtb-socks-after.log"; check f.one-mux-session-throughout $? "$(grep -c ' mux-down ' "$BLOG/qtb-socks-after.log") sessions lost"
