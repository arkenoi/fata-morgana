# shellcheck shell=dash
# Runs in dom0 before the backend qube is created: a screen with a window
# manager and, played by dom0, the tor qube.
. /bench/lib-e2e.sh
. /bench/gvp.env
e2e_xvfb_start "$GVP_SCREEN" || return 1
e2e_wm_start || { tail -5 "$BLOG/openbox.log"; return 1; }
mkdir -p /run/tor
: > "$BLOG/socks.log"
python3 -I /bench/socks.py /run/tor/qtb-socks.sock "$BLOG/socks.log" > "$BLOG/socks.err" 2>&1 &
wait_until 60 test -S /run/tor/qtb-socks.sock || { cat "$BLOG/socks.err"; return 1; }
