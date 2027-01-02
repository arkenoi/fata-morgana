#!/bin/bash
# Tries CUPS with its systemd restrictions (liteqube branch claude/harden-cups) in the real core-print. Run it in dom0 as your
# user, after upgrade.sh from that branch, on a system with 8.Print: lq-print-try.sh
# It needs no printer: inside core-print it makes a USB printer out of software, attached the way Qubes attaches USB
# devices, and a network printer, and prints a page on both. core-print is a disposable, so nothing of this stays.
set -u
Q="${Q:-core-print}" ; OUT=/tmp/lq-print-try.log
root() { qvm-run --quiet --no-gui --autostart --pass-io --user root "$Q" "$1" ; }
qvm-check --quiet "$Q" 2>/dev/null || { echo "RESULT: nothing done, there is no $Q" ; exit 1 ; }
qvm-check --quiet --running "$Q" 2>/dev/null && { echo "RESULT: nothing done, $Q is running: wait for its jobs and shut it down" ; exit 1 ; }
sed '1,/^#INSIDE$/d' "$0" | root 'cat >/run/lq-print-try.sh' || { echo "RESULT: nothing done, $Q does not start" ; exit 1 ; }
root 'bash /run/lq-print-try.sh' </dev/null 2>&1 | tee "$OUT"
qvm-shutdown --quiet --wait --timeout 60 "$Q"
grep -q '^RESULT' "$OUT" || echo "RESULT: FAILED, the test did not end, see $OUT"
exit 0
