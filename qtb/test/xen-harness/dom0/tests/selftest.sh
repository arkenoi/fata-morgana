# shellcheck shell=dash
# Bench self-test, sourced by /bench/main.sh in dom0 after guest_start.
# This is the "working qrexec" proof: every check prints @@CHECK PASS|FAIL.
#
# Guest: the bench's own busybox guest (mk-guest-initramfs.sh).

fail=0
check() {   # check NAME ERE TEXT
    if printf '%s\n' "$3" | grep -qE "$2"; then
        echo "@@CHECK PASS $1"
    else
        echo "@@CHECK FAIL $1 (wanted /$2/)"
        fail=1
    fi
}
show() { printf '%s\n' "$2" | sed "s/^/$1| /"; }

say "xl list (guest running):"
xl list 2>&1 | sed 's/^/dom0:   /'

# --- 1. raw vchan (Qubes libvchan-xen on top of libxenvchan) ------------------
if [ "$VCHAN_PING" = 1 ]; then
    guest_wait_console 'guest-vchan-ping-(ok|FAILED)' 120
    out=$(cat $BLOG/vchan-ping-server.log 2>/dev/null)
    show "VCHAN-SERVER(dom0)" "$out"
    check vchan-server-saw-3-pings 'server answered pong 2 HELLO-VCHAN' "$out"
    out=$(grep -E 'vchan-ping' "/var/log/xen/console/guest-$GUEST_NAME.log")
    check vchan-client-ok 'vchan-ping: OK \(3 round trips\)' "$out"
fi

# --- 2. qubesdb -----------------------------------------------------------------
out=$(qubesdb-read -d "$GUEST_NAME" /name 2>&1)
check qubesdb-dom0-read "^$GUEST_NAME\$" "$out"
out=$(qrun root 'qubesdb-read /name; qubesdb-read /default-user; qubesdb-list /' </dev/null 2>&1)
show "QDB(guest)" "$out"
check qubesdb-guest-read "^$GUEST_NAME\$" "$out"
check qubesdb-guest-default-user "^$DEFAULT_USER\$" "$out"

# --- 3. qrexec dom0 -> guest -----------------------------------------------------
mark_save qrexec-first-call
out=$(qrexec-client -d "$GUEST_NAME" 'root:echo hello-from-guest; id' </dev/null 2>&1); rc=$?
mark_save qrexec-first-call-done
show "QREXEC(root)" "$out"
check qrexec-root-echo '^hello-from-guest$' "$out"
check qrexec-root-id 'uid=0\(root\)' "$out"
check qrexec-root-rc '^0$' "$rc"

out=$(qrexec-client -d "$GUEST_NAME" 'user:id; echo HOME=$HOME; pwd' </dev/null 2>&1); rc=$?
show "QREXEC(user)" "$out"
check qrexec-user-id 'uid=1000\(user\)' "$out"
check qrexec-user-home '^HOME=/home/user$' "$out"

out=$(qrexec-client -d "$GUEST_NAME" 'DEFAULT:id -un' </dev/null 2>&1)
show "QREXEC(DEFAULT)" "$out"
check qrexec-default-user-substitution "^$DEFAULT_USER\$" "$out"

qrexec-client -d "$GUEST_NAME" 'root:exit 42' </dev/null >/dev/null 2>&1; rc=$?
check qrexec-exit-code-propagation '^42$' "$rc"

out=$(echo stdin-payload-from-dom0 | qrexec-client -d "$GUEST_NAME" 'DEFAULT:QUBESRPC test.GuestEcho+myarg dom0' 2>&1); rc=$?
show "QREXEC(rpc)" "$out"
check qrexec-rpc-service 'guest-test.GuestEcho: service=test.GuestEcho\+myarg from=dom0 arg=myarg uid=1000' "$out"
check qrexec-rpc-stdin '^stdin-payload-from-dom0$' "$out"

# 1 MiB through the data vchan, checksum compared on both sides
sum_local=$(head -c 1048576 /dev/zero | tr '\0' 'x' | md5sum | cut -d' ' -f1)
out=$(head -c 1048576 /dev/zero | tr '\0' 'x' | qrexec-client -d "$GUEST_NAME" 'user:md5sum | cut -d" " -f1' 2>&1)
check qrexec-1MiB-stdin "^$sum_local\$" "$out"

# --- 4. guest -> dom0 (through the ALLOW-ALL policy stub) --------------------------
out=$(qrexec-client -d "$GUEST_NAME" 'user:echo payload-from-guest | qrexec-client-vm dom0 test.Echo+foo; echo client-vm-rc=$?' </dev/null 2>&1)
show "QREXEC(guest->dom0)" "$out"
check qrexec-guest-to-dom0-service 'dom0-test.Echo: service=test.Echo\+foo from='"$GUEST_NAME"' arg=foo' "$out"
check qrexec-guest-to-dom0-data '^payload-from-guest$' "$out"
check qrexec-guest-to-dom0-rc '^client-vm-rc=0$' "$out"
show "POLICY-STUB" "$(cat /var/log/qubes/policy-stub.log 2>/dev/null)"

# --- 5. round-trip latency (TCG: only meaningful relative to other TCG runs) ----
i=0
while [ $i -lt 5 ]; do
    a=$(bt now); qrexec-client -d "$GUEST_NAME" 'root:true' </dev/null >/dev/null 2>&1; b=$(bt now)
    echo "@@TIMING qrexec-client 'root:true' round trip #$i: $(awk -v a="$a" -v b="$b" 'BEGIN{printf "%.1f", (b-a)*1000}') ms"
    i=$((i + 1))
done

show "QREXEC-DAEMON-LOG" "$(cat "/var/log/qubes/qrexec.$GUEST_NAME.log" 2>/dev/null | tail -20)"
[ $fail = 0 ] && echo "@@SELFTEST PASS" || echo "@@SELFTEST FAIL"
exit $fail
