# shellcheck shell=dash
# Runs in dom0 before the guest of qtb-e2e.sh is created ("run.sh --pre"):
# what a real machine has before anybody clicks, namely a screen and, played
# by dom0 here, the tor qube.
#
# The tor qube's half is the one of torvm/ (qtb-muxd and both service files,
# put in place by qtb-e2e.sh), in front of a SOCKS server that is not tor:
# docs/tb-probe/tools/socks5_logger.py logs what each connection asks for
# and answers every plain HTTP request with dom0/page.html.
. /bench/lib-e2e.sh
. /bench/e2e.env

SOCKS_LOG=$BLOG/socks-stub.jsonl       # one line per finished connection
STUB_OUT=$BLOG/socks-stub.out

e2e_xvfb_start "$E2E_SCREEN" || return 1
if [ "$E2E_SCENARIO" = everyday ]; then
    e2e_wm_start || { tail -5 "$BLOG/openbox.log"; return 1; }
    # Whom guid asks when something is pasted into a qube.
    mkdir -p /etc/qubes-rpc
    python3 /bench/policy-stub.py /etc/qubes-rpc/policy.EvalSimple "$BLOG/policy-asked.txt" > "$BLOG/policy-stub.out" 2>&1 &
fi

mkdir -p /run/tor /etc/qubes-rpc
# As torvm/install.sh makes it: qrexec connects a call to a socket it finds
# under the service's name.
ln -s /run/tor/qtb-socks.sock /etc/qubes-rpc/qtb.Socks || return 1
: > "$SOCKS_LOG"
python3 /bench/socks5_logger.py --unix /run/tor/qtb-socks.sock --mode canned \
    --page /bench/page.html --log "$SOCKS_LOG" > "$STUB_OUT" 2>&1 &
STUB_PID=$!
stub_listens() { grep -q 'listening' "$STUB_OUT"; }
wait_until 60 stub_listens || { tail -5 "$STUB_OUT"; return 1; }
mark_save socks-stub-ready "pid=$STUB_PID"
e2e_stop_at_panic "/var/log/xen/console/guest-$GUEST_NAME.log" /run/bench/e2e-test.pid &
