#!/bin/bash
# Inside core-print, as root
export LC_ALL=C ; W=/run/lq-print-try ; mkdir -p $W ; cd $W || exit 1
want() { local D="$1" ; shift ; if "$@" ; then echo "$(date +%T) PASS $D" ; else echo "$(date +%T) FAIL $D" ; FAILS=$((FAILS+1)) ; fi ; }
systemctl stop liteqube-print-monitor 2>/dev/null      # it would switch core-print off in the middle
for _ in $(seq 30) ; do systemctl -q is-active cups && break ; sleep 1 ; done
cat >usb.py <<'P'
#USBPRINTER
P
cat >net.py <<'P'
import socket
s = socket.create_server(('127.0.0.1', 9100))
while True:
    c = s.accept()[0]
    with c, open('socket', 'ab', 0) as f:
        while d := c.recv(65536): f.write(d)
P
python3 - <<'P'
text = b'BT /F1 40 Tf 72 400 Td (Liteqube) Tj ET'
parts = [b'<</Type/Catalog/Pages 2 0 R>>', b'<</Type/Pages/Kids[3 0 R]/Count 1>>',
         b'<</Type/Page/Parent 2 0 R/MediaBox[0 0 595 842]/Contents 4 0 R/Resources<</Font<</F1 5 0 R>>>>>>',
         b'<</Length %d>>stream\n%s\nendstream' % (len(text), text), b'<</Type/Font/Subtype/Type1/BaseFont/Helvetica>>']
pdf, at = b'%PDF-1.4\n', []
for n, p in enumerate(parts, 1): at.append(len(pdf)) ; pdf += b'%d 0 obj%s endobj\n' % (n, p)
end = b'xref\n0 6\n0000000000 65535 f \n' + b''.join(b'%010d 00000 n \n' % a for a in at)
open('page.pdf', 'wb').write(pdf + end + b'trailer<</Size 6/Root 1 0 R>>\nstartxref\n%d\n%%%%EOF\n' % len(pdf))
P
: >usb ; : >socket ; modprobe vhci_hcd ; python3 usb.py usb & A=$! ; python3 net.py & B=$! ; sleep 3
round() {
    FAILS=0 ; : >socket ; : >/var/log/cups/error_log ; truncate -s 0 usb ; echo "=== $1"
    want "CUPS runs" systemctl -q is-active cups ; want "ProtectSystem is $2" test "$(systemctl show cups -p ProtectSystem --value)" = "$2"
    URI="$(lpinfo -v | sed -n 's/^direct \(usb:\/\/Lab.*\)/\1/p' | head -1)" ; want "it sees the USB printer" test -n "$URI"
    for P in "usb ${URI:-usb://none}" "socket socket://127.0.0.1:9100" ; do set -- $P ; lpadmin -p "lq-$1" -v "$2" -E -m drv:///sample.drv/generpcl.ppd 2>/dev/null ; runuser -u user -- lp -s -d "lq-$1" "$PWD/page.pdf" ; done
    for _ in $(seq 60) ; do [ -z "$(lpstat -o)" ] && break ; sleep 1 ; done ; want "the jobs end" test -z "$(lpstat -o)"
    for P in usb socket ; do want "the $P printer gets the page" grep -qaP '\x1b(E|%-12345X|&|\*)' $P ; done
    cancel -a ; for P in usb socket ; do lpadmin -x lq-$P ; done
    [ "$FAILS" = 0 ] || { grep -v '^[DI] ' /var/log/cups/error_log | tail -20 ; journalctl -b -q -u cups --no-pager | tail -10 ; }
}
chmod 711 $W ; chmod 644 page.pdf
round "with the restrictions" strict ; R=$FAILS
if [ "$R" = 0 ] ; then echo "RESULT: works"
else
    # an empty file of the same name takes the restrictions away
    mkdir -p /run/systemd/system/cups.service.d ; : >/run/systemd/system/cups.service.d/30-liteqube.conf ; systemctl daemon-reload ; systemctl restart cups ; sleep 3
    round "without them, to compare" no ; [ "$FAILS" = 0 ] && echo "RESULT: FAILED, because of the restrictions" || echo "RESULT: FAILED, also without the restrictions"
fi
kill $A $B
