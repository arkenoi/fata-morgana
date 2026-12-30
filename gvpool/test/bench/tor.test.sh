# shellcheck shell=dash
# Runs in dom0 when the tor unikernel has connected its qrexec agent.
xl list
timeout 120 python3 -I /bench/tor-call.py "$GUEST_NAME" > "$BLOG/tor-call.txt" 2>&1
rc=$?
cat "$BLOG/tor-call.txt"
xenstore-ls /local/domain/0/backend/vif > "$BLOG/vif.txt" 2>&1
return $rc
