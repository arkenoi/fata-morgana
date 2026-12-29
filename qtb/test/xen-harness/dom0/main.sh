#!/bin/sh
# Bench driver, run by /init in dom0 once xenstored/xenconsoled are up.
. /bench/lib.sh
[ -f /bench/run.env ] && . /bench/run.env

say "xl list (before guest):"
xl list 2>&1 | sed 's/^/dom0:   /'
xl info 2>&1 | grep -E 'xen_version|virt_caps|total_memory|free_memory|nr_cpus|xen_commandline' | sed 's/^/dom0:   /'
mark_save toolstack-ok

rc=0
if [ -x /bench/pre.sh ]; then
    say "running the script that comes before the guest (--pre)"
    mark_save pre-start
    . /bench/pre.sh; prc=$?
    mark_save pre-end "rc=$prc"
    [ $prc = 0 ] || { say "--pre script failed ($prc)"; rc=1; }
fi

if [ $rc != 0 ] || [ "${NO_GUEST:-0}" = 1 ]; then
    say "not creating a guest"
else
    guest_start; grc=$?
    [ $grc = 0 ] || { say "guest_start failed ($grc)"; rc=1; }
fi

if [ $rc != 0 ]; then
    say "guest did not start; skipping the test script"
elif [ -x /bench/test.sh ]; then
    say "running test script"
    mark_save test-start
    ( . /bench/test.sh ); trc=$?
    mark_save test-end "rc=$trc"
    [ $trc = 0 ] || rc=1
fi

if [ "${NO_GUEST:-0}" != 1 ]; then
    if [ "${LINGER:-0}" -gt 0 ]; then
        say "lingering ${LINGER}s with the guest running"
        sleep "$LINGER"
    fi
    guest_timing_summary
fi
sleep 1          # let "bt follow" flush the last console lines
bench_collect
exit $rc
