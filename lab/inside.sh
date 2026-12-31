#!/bin/bash
# Runs in core-net. Its root disk is thrown away when the qube stops, so a restart of core-net always undoes this too.
LOG=/run/lq-wifi-try.log
FILES="/usr/lib/systemd/system/wpa_supplicant.service.d/30-liteqube.conf
/usr/lib/systemd/system/NetworkManager.service.d/30-liteqube.conf
/usr/lib/sysusers.d/liteqube-wpa.conf
/usr/share/dbus-1/system.d/liteqube-wpa.conf"
say() { echo "$(date +%T) $*" >>"$LOG" ; }

wifi() { nmcli -t -f type,device,state d | sed -n 's/^wifi:\([^:]*\):connected$/\1/p' | head -1 ; }
gateway() { ip -4 route show default dev "$1" | sed -n 's/.*via \([0-9.]*\).*/\1/p' | head -1 ; }
online() { # WiFi is connected and has an address and a router; waits up to $1 seconds
    local END=$(( $(date +%s) + $1 )) W
    while [ "$(date +%s)" -lt "$END" ] ; do
        W="$(wifi)"
        if [ -n "$W" ] && [ -n "$(gateway "$W")" ] ; then
            sleep 3 ; ip neigh flush dev "$W"
            # core-net has no ping. Whatever comes of this request, it needs the router's hardware address
            curl --silent --interface "$W" --max-time 3 --output /dev/null "http://$(gateway "$W")/"
            ip neigh show "$(gateway "$W")" dev "$W" | grep -q lladdr && return 0
        fi
        sleep 2
    done
    return 1
}
restart() { # "restart" and not "stop" and "start": it takes Liteqube's WiFi monitors along
    systemctl daemon-reload ; systemctl reload dbus ; systemctl reset-failed wpa_supplicant NetworkManager
    systemctl restart wpa_supplicant ; systemctl restart NetworkManager
}
undo() { # shellcheck disable=SC2086
    rm -f $FILES ; restart
}
state() {
    say "wpa_supplicant runs as: $(ps -o user= -C wpa_supplicant), limits: $(systemctl show -P DropInPaths wpa_supplicant NetworkManager | grep -c 30-liteqube)"
    say "WiFi: $(wifi), router answers: $(online 5 && echo yes || echo no)"
}
warnings() {
    journalctl -b --since "$1" -u wpa_supplicant -u NetworkManager -o cat --no-pager | \
        grep -i 'denied\|not permitted\|read-only\|<warn>\|<error>\|failed' | sort | uniq -c | sort -rn | head -30 >>"$LOG"
}

case "$1" in
    try)
        : >"$LOG" ; T="$(date '+%F %T')"
        if ! online 20 ; then say "RESULT: nothing changed, WiFi is not connected to begin with" ; exit 1 ; fi
        say "before:" ; state
        mount / -o rw,remount
        tar -x -C / -f /run/lq-wifi-try.tar && systemd-sysusers ; restart
        if online 90 ; then
            say "with the new limits:" ; state ; say "warnings:" ; warnings "$T"
            say "radio off and on" ; nmcli r wifi off ; sleep 5 ; nmcli r wifi on
            if online 90 ; then say "RESULT: works, the limits stay until core-net restarts" ; exit 0 ; fi
        fi
        say "WiFi stayed away, the log says:" ; warnings "$T" ; undo
        online 90 && say "RESULT: FAILED, went back, WiFi is there again" || say "RESULT: FAILED, went back, but WiFi is still away: restart core-net"
        ;;
    check) # after a suspend
        T="$(date -d '-5 minutes' '+%F %T')"
        if online 90 ; then say "RESULT: WiFi is back after the suspend" ; state
        else say "RESULT: WiFi is not back 90 seconds after the suspend" ; state ; warnings "$T" ; undo ; online 90 && say "went back, WiFi is there again" || say "went back, WiFi is still away: restart core-net" ; fi
        ;;
    back) undo ; online 90 ; say "RESULT: went back" ; state ;;
esac
