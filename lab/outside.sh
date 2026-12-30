#!/bin/bash
# Tries Liteqube's limits for wpa_supplicant and NetworkManager (liteqube PR 34 and claude/harden-networkmanager) on a
# real WiFi card. Run it in dom0 as your user:
#   lq-wifi-try.sh try       put them into the running core-net and test; goes back by itself if WiFi stays away
#   lq-wifi-try.sh suspend   then: sleep for a minute and see whether WiFi comes back; goes back if it does not
#   lq-wifi-try.sh back      take them out again
#   lq-wifi-try.sh log       show the log
# Nothing is written to debian-core or dom0. Restarting core-net undoes everything.
# WiFi is off for up to a minute at a time. The work runs inside core-net, so a lost connection to dom0 does no harm:
# connect again and use "log". Another network qube: NET=name lq-wifi-try.sh ...
set -u
NET="${NET:-core-net}"
in_net() { qvm-run --quiet --no-gui --no-autostart --pass-io --user root "${NET}" "$1" ; }

start() { # one job in core-net, on its own; then wait for its RESULT line
    in_net "systemctl reset-failed lq-wifi-try 2>/dev/null ; systemd-run --quiet --collect --unit=lq-wifi-try /bin/bash /run/lq-wifi-try.sh $1" </dev/null || exit 1
    for _ in $(seq 100) ; do
        sleep 4
        in_net "systemctl is-active --quiet lq-wifi-try" </dev/null || break
    done
    in_net "cat /run/lq-wifi-try.log" </dev/null
}

case "${1:-}" in
    try|back|suspend|log) ;;
    *) sed -n '2,12p' "$0" ; exit 1 ;;
esac
qvm-check --quiet --running "${NET}" 2>/dev/null || { echo "${NET} is not running" ; exit 1 ; }
in_net "systemctl is-active --quiet NetworkManager" </dev/null || { echo "${NET} has no running NetworkManager, nothing to try here" ; exit 1 ; }

case "$1" in
    try)
        sed '1,/^#INSIDE$/d;/^#FILES$/,$d' "$0" | in_net "cat >/run/lq-wifi-try.sh"
        sed '1,/^#FILES$/d' "$0" | base64 -d | in_net "cat >/run/lq-wifi-try.tar"
        start try ;;
    suspend)
        in_net "test -e /usr/lib/systemd/system/wpa_supplicant.service.d/30-liteqube.conf" </dev/null || { echo "run try first" ; exit 1 ; }
        # the clock wakes the machine
        sudo rtcwake -m no -s 60 >/dev/null || { echo "cannot set the alarm that wakes the machine, not going to sleep" ; exit 1 ; }
        echo "sleeping for a minute" ; T="$(date +%s)" ; systemctl suspend ; sleep 20
        [ "$(( $(date +%s) - T ))" -ge 45 ] || echo "note: it seems that the machine did not sleep"
        start check ;;
    back) start back ;;
    log) in_net "cat /run/lq-wifi-try.log" </dev/null ;;
esac
exit 0
