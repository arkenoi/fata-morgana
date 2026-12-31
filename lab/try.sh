# The laptop script's part for core-net: works, "check" after a suspend, going back, and going back by itself.
# Sourced by wifi.sh.
# core-net has no ping
command -v curl ; chmod -x "$(readlink -f "$(command -v ping)")"
bash /share/lab/build.sh "$LQ" /tmp/lab/lq-wifi-try.sh
sed '1,/^#INSIDE$/d;/^#FILES$/,$d' lq-wifi-try.sh >/run/lq-wifi-try.sh
sed '1,/^#FILES$/d' lq-wifi-try.sh | base64 -d >/run/lq-wifi-try.tar
# turning the radio off stops the simulated access point too: start it again
( B=0 ; while sleep 1 ; do
    if rfkill list | grep -q 'Soft blocked: yes' ; then B=1 ; elif [ "$B" = 1 ] ; then B=0 ; sleep 1 ; ap_start psk ; fi
done ) & W=$!
ap_start psk ; systemctl restart NetworkManager ; nmcli c modify psk connection.autoconnect yes ; seen lab-psk ; nmcli -w 30 c up psk
job() { systemd-run --quiet --collect --wait --unit=lq-wifi-try /bin/bash /run/lq-wifi-try.sh "$1" ; tail -n "$2" /run/lq-wifi-try.log ; }
user() { ps -o user= -C wpa_supplicant ; }
job try 40 ; want "try works" grep -q 'RESULT: works' /run/lq-wifi-try.log ; want "limits are in" test "$(user)" != root
: >/run/lq-wifi-try.log ; job check 5 ; want "check works" grep -q 'RESULT: WiFi is back' /run/lq-wifi-try.log
job back 5 ; want "back works" test "$(user)" = root
# a drop-in that cannot work
mkdir t ; tar -x -C t -f /run/lq-wifi-try.tar ; sed -i 's/^RestrictAddressFamilies=.*/RestrictAddressFamilies=AF_UNIX/' t/usr/lib/systemd/system/wpa_supplicant.service.d/30-liteqube.conf
( cd t && find usr -type f | tar -c -T - -f /run/lq-wifi-try.tar )
job try 40 ; want "goes back by itself" grep -q 'RESULT: FAILED, went back, WiFi is there again' /run/lq-wifi-try.log ; want "limits are out" test "$(user)" = root
kill $W ; echo "failures: $FAILS" ; exit "$FAILS"
