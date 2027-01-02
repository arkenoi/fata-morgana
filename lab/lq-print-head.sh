#!/bin/bash
# Tries CUPS with its systemd restrictions (liteqube PR 101, which must be installed) in the real core-print. Run it in dom0 as
# your user, on a system with 8.Print: lq-print-try.sh
# It needs no printer: inside core-print it makes a USB printer out of software, attached the way Qubes attaches USB
# devices, and a network printer, and prints a page on both. core-print is a disposable, so nothing of this stays. It touches no other qube.
set -u
# only there while whole44.sh has Liteqube installed: it guards the qubes that are not Liteqube's
[ -d "$HOME/lq-whole/bin" ] && PATH="$HOME/lq-whole/bin:$PATH"
Q="${Q:-core-print}" ; OUT=/tmp/lq-print-try.log
root() { qvm-run --quiet --no-gui --autostart --pass-io --user root "$Q" "$1" ; }
qvm-check --quiet "$Q" 2>/dev/null || { echo "RESULT: nothing done, there is no $Q" ; exit 1 ; }
# it switches itself off five minutes after the last document
for _ in $(seq 80) ; do qvm-check --quiet --running "$Q" 2>/dev/null || break ; sleep 5 ; done
qvm-check --quiet --running "$Q" 2>/dev/null && { echo "RESULT: nothing done, $Q is still running: shut it down when it has printed everything" ; exit 1 ; }
sed '1,/^#INSIDE$/d' "$0" | root 'cat >/run/lq-print-try.sh' || { echo "RESULT: nothing done, $Q does not start" ; exit 1 ; }
root 'bash /run/lq-print-try.sh' </dev/null 2>&1 | tee "$OUT"
qvm-shutdown --quiet --wait --timeout 60 "$Q"
grep -q '^RESULT' "$OUT" || echo "RESULT: FAILED, the test did not end, see $OUT"
exit 0
