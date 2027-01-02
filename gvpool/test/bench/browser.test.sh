# shellcheck shell=dash
# Runs in dom0 when the backend qube is up: Tor Browser through the proxies.
# Scenario browser: one; browser2: a second one that eats all its memory.
. /bench/gvp-lib.sh
SITE=one$(printf '%053d' 0 | tr 0 a).onion
HOG=hog$(printf '%053d' 0 | tr 0 a).onion
open_site() {
    xdotool windowactivate --sync "$1"; sleep 2
    e2e_key ctrl+l; sleep 3
    e2e_type "http://$2/"; sleep 1
    e2e_key Return
}

get_ready
memory_now waiting
if [ -n "${GVP_GROWN:-}" ]; then { sleep "${GVP_GROW_AFTER:-0}"; set_mib "$GVP_GROWN"; } & fi
# GVP_OPEN_ONLY: what dom0 sees until the window is there, five times a second
trace() {
    local now old="" n=0 log
    while :; do
        log=$(cat /var/log/qubes/guid.gvp-proxy-1.log "$BLOG/guid-stdio.log" 2> /dev/null)
        now=$(qtb-xprobe list -m 1x1)
        if [ "$now" != "$old" ] || [ "$(echo "$log" | wc -l)" != "$n" ]; then
            echo "== $(e2e_now) windows: $now"
            echo "$log" | tail -n "+$((n + 1))"
            old=$now n=$(echo "$log" | wc -l)
        fi
        usleep 200000
    done
}
if [ -n "${GVP_OPEN_ONLY:-}" ]; then
    export E2E_GUID_DEBUG=1
    trace > "$BLOG/trace.txt" 2>&1 & tracer=$!
fi
hand_out gvp-proxy-1; check window-1 $?
memory_now opened
if [ -n "${GVP_OPEN_ONLY:-}" ]; then
    kill "$tracer"
    { sed 's/^/trace: /' "$BLOG/trace.txt" | head -150
    for q in "$BACKEND" gvp-proxy-1; do sed "s/^/log $q: /" "$(console "$q")" | tail -40; done; } > "$BLOG/open.txt"
    summary; return
fi
w1=$window
[ -n "$w1" ] || { xl dmesg | tail -20; return 1; }
sleep 5
e2e_shot start "" ; e2e_result size.1 "$(size_of "$w1")"
[ "$(calls qtb.SocksMux)" = 1 ]; check tor-after-handout $? "$(calls qtb.SocksMux) calls"
open_site "$w1" "$SITE"
wait_until "$GVP_WAIT" named "$w1" 'Page one'; check page-1 $? "$(name_of "$w1")"
grep -q "$SITE:80 GET" "$BLOG/socks.log"; check page-1-through-tor $?
sleep 5; e2e_shot page
memory_now page

# A link for another qube, which is dom0 here. The menu, the add-on's program
# and the proxy's limit of 5 s after a key are slow and short in this machine.
# The click is made as a hand makes it. One that came together with the pointer
# opened no menu: the pictures of that run show the link's address at the foot
# of the window, as under a pointer, and no menu 15 s and 2 minutes later.
printf '#!/bin/sh\nread -r url\necho "$url" >> /run/bench/link.txt\n' > /etc/qubes-rpc/qubes.OpenURL
chmod 0755 /etc/qubes-rpc/qubes.OpenURL
# shellcheck disable=SC2046
set -- $(e2e_browser_windows | grep "^$w1 ")
xdotool windowactivate --sync "$w1"; sleep 1
opened() { e2e_key Shift_L; [ -s /run/bench/link.txt ]; }
# The next session starts at the same time. On a slow runner the menu then takes
# longer than usual, and a key that comes before it is lost.
for patience in 15 60; do
    e2e_point_click $(($2 + 100)) $(($3 + 463)) 3
    sleep $patience; e2e_shot "link-menu-$patience"
    e2e_key a
    ! wait_until 90 opened || break
    e2e_key Escape; sleep 5
done
[ "$(cat /run/bench/link.txt)" = 'https://target.example.org/a%20b?x=1&y=2#z' ]; check link-goes-out $? "$(cat /run/bench/link.txt)"
[ "$(calls qubes.OpenURL)" = 1 ]; check asked-once $? "$(calls qubes.OpenURL) calls"
sleep 5; e2e_shot link-sent

xdotool windowsize "$w1" 1100 700
wait_until 60 sized "$w1" '1100 700'; check resize-window $? "$(size_of "$w1")"
sleep 15; e2e_shot resized

if [ "$GVP_SCENARIO" = browser2 ]; then
    wait_until "$GVP_READY" says "$BACKEND" 'session 2 ready'; check session-2-waits $?
    [ "$(calls qtb.SocksMux)" = 1 ]; check no-tor-for-session-2 $?
    hand_out gvp-proxy-2; check window-2 $?
    w2=$window
    sleep 5; e2e_shot two-browsers
    qrun root 'head -99 /sys/fs/cgroup/gvpool/session-*/memory.current /sys/fs/cgroup/gvpool/session-*/memory.max; free -m' \
        > "$BLOG/memory-two.txt" 2>&1 < /dev/null
    # a page that wants all memory there is
    open_site "$w2" "$HOG"
    over() { says "$BACKEND" 'session [0-9]* over'; }
    wait_until "$GVP_WAIT" over; check hog-ends-its-session $?
    wait_until 60 gone gvp-proxy-2; check proxy-2-ends-with-it $?
    qrun root 'dmesg | grep -i -A3 "oom\|killed" | tail -20; free -m' > "$BLOG/memory-hog.txt" 2>&1 < /dev/null
    open_site "$w1" "two${SITE#one}"
    wait_until "$GVP_WAIT" named "$w1" 'Page two'; check browser-1-unharmed $? "$(name_of "$w1")"
    sleep 5; e2e_shot after-hog
fi

qtb-xprobe close -w "$w1"
wait_until "$GVP_WAIT" gone gvp-proxy-1; check proxy-1-ends-with-browser $?
all_over
summary
