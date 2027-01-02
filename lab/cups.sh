#!/bin/bash
# CUPS in Debian 13, first as Debian ships it, then with Liteqube's limits: USB, socket, LPD and driverless printers
. /share/lab/ref ; cd /root
export DEBIAN_FRONTEND=noninteractive LC_ALL=C ; FAILS=0
want() { local D="$1" ; shift ; if "$@" ; then echo "PASS $D" ; else echo "FAIL $D" ; FAILS=$((FAILS+1)) ; tail -5 /var/log/cups/error_log | sed 's/^/     /' ; fi ; }
apt-get -qy install cups cups-ipp-utils ghostscript python3 dbus strace apparmor-utils >/dev/null 2>&1 || echo "FAIL apt"
apt-cache show cups cups-filters cups-core-drivers | grep -E '^(Package|Depends|Recommends)' ; apt-get -qy purge cups-browsed avahi-daemon >/dev/null 2>&1
dpkg --add-architecture i386 ; apt-get -q update >/dev/null ; apt-get download busybox-static:i386 >/dev/null 2>&1 ; dpkg-deb -x busybox-static*i386.deb b32 ; install b32/bin/busybox /usr/local/bin/busybox32 2>/dev/null || install b32/usr/bin/busybox /usr/local/bin/busybox32
systemctl cat cups.service cups.socket ; aa-status 2>/dev/null | grep -iE 'profiles are|cups' ; cupsd -v 2>/dev/null ; dpkg -l | awk '/cups|ghostscript|poppler/{print $2,$3}'
modprobe vhci_hcd || { apt-get -qy install linux-image-amd64 >/dev/null 2>&1 ; find /lib/modules -name 'vhci*' ; echo "FAIL no vhci_hcd in $(uname -r)" ; }
mkdir -p /run/lab ; cat >/run/lab/servers.py <<'P'
import socket, sys, threading
def serve(port, name, ack):
    s = socket.create_server(('127.0.0.1', port))
    while True: threading.Thread(target=one, args=(s.accept()[0], name, ack)).start()
def one(c, name, ack):
        with c, open('/run/lab/' + name, 'ab', 0) as f:
            if ack: print('lpd from', c.getpeername(), flush=True)
            while d := c.recv(65536):
                f.write(d)
                if ack: c.sendall(b'\0')
            if ack: print('lpd end', flush=True)
threading.Thread(target=serve, args=(9100, 'socket', 0)).start() ; serve(515, 'lpd', 1)
P
python3 /run/lab/servers.py >/run/lab/servers.log 2>&1 & mkdir -p /run/lab/ipp ; useradd -m ippe ; chown ippe /run/lab/ipp
runuser -u ippe -- /usr/sbin/ippeveprinter -h 2>&1 | head -3
runuser -u ippe -- env PATH=/usr/sbin:/usr/bin ippeveprinter -v -k -d /run/lab/ipp -r off -p 8631 -n localhost -f application/pdf,image/pwg-raster lab >/run/lab/ipp.log 2>&1 &
python3 /share/lab/usbprinter.py /run/lab/usb & sleep 3 ; cat /sys/kernel/debug/usb/devices 2>/dev/null | grep -i lab
# a page to print, as in core-print: cups' folders are bind mounts
printf '%%!PS\n/Helvetica findfont 40 scalefont setfont 72 400 moveto (Liteqube) show showpage\n' | ps2pdf - /home/ippe/page.pdf ; ls -l /home/ippe/page.pdf
systemctl stop cups.socket cups.path cups ; for X in cache spool ; do cp -a /var/$X/cups /srv/$X ; mount --bind /srv/$X /var/$X/cups ; done
empty() { : >/run/lab/usb ; : >/run/lab/socket ; : >/run/lab/lpd ; rm -f /run/lab/ipp/* ; }
waitjobs() { for _ in $(seq 40) ; do [ -z "$(lpstat -o)" ] && return ; sleep 1 ; done ; lpstat -t ; return 1 ; }
round() {
    echo "=== $1" ; empty ; : >/var/log/cups/error_log ; systemctl restart cups.socket cups ; sleep 2
    want "cupsd runs" systemctl -q is-active cups ; echo "apparmor: $(cat /proc/$(pidof cupsd)/attr/current)"
    want "the USB printer is in the list" sh -c 'lpinfo -v | grep -q "^direct usb://Lab/Printer"'
    URI=$(lpinfo -v | sed -n 's/^direct \(usb:.*\)/\1/p' | head -1)
    for P in "usb $URI" "socket socket://127.0.0.1:9100" "lpd lpd://127.0.0.1/q" ; do set -- $P ; lpadmin -p $1 -v "$2" -E -m drv:///sample.drv/generpcl.ppd 2>/dev/null ; done
    lpadmin -p ipp -v ipp://localhost:8631/ipp/print -E -m everywhere ; lpstat -v
    for P in usb socket lpd ipp ; do lp -s -d $P /home/ippe/page.pdf ; done ; waitjobs ; want "all jobs end" test -z "$(lpstat -o)"
    for P in usb socket lpd ; do want "$P printer got PCL ($(stat -c %s /run/lab/$P) bytes)" grep -qaP '\x1b(E|%-12345X|&|\*)' /run/lab/$P ; done
    want "driverless printer got the page" sh -c 'ls -l /run/lab/ipp | grep -q "lab\|pdf\|ras\|[0-9]-"' ; ls -l /run/lab/ipp
    lpadmin -d socket ; want "the default printer can be changed" sh -c 'lpstat -d | grep -q socket'
    lpadmin -p socket -v socket://127.0.0.1:9 ; lp -s -d socket /home/ippe/page.pdf ; sleep 4 ; cancel -a ; sleep 3 ; want "a job to a printer that is away can be cancelled" test -z "$(lpstat -o)"
    grep -E '^[EW]' /var/log/cups/error_log | sort | uniq -c | head -20 ; journalctl -b -q -k --since "-3min" | grep -iE 'apparmor="DENIED"|audit.*syscall' | head
    echo "lpd server:" ; cat /run/lab/servers.log ; : >/run/lab/servers.log ; grep -a 'lpd\|Job.*reserv' /var/log/cups/error_log | tail -30
    want "restart" systemctl restart cups ; want "printers are still there" sh -c 'lpstat -v | grep -q usb'
}
# does cupsd survive a change of its settings?
settings() {
    systemctl restart cups ; sleep 2 ; local N=$(systemctl show cups -p NRestarts --value) S="$(date '+%F %T')"
    for A in --no-debug-logging --debug-logging --share-printers --no-share-printers ; do cupsctl $A ; echo "cupsctl $A: $?" ; sleep 5 ; done
    echo "settings, $1: restarts $N -> $(systemctl show cups -p NRestarts --value)" ; journalctl -q --no-pager --since "$S" | grep -iv 'apparmor=' | tail -25
}
probe() {
    { systemctl cat cups.service | sed '/^ExecStart\|^Type=\|^Restart\|^ExecReload/d' ; printf '[Service]\nType=oneshot\nExecStart=/bin/bash /share/lab/cupsprobe.sh\nStandardOutput=append:/run/lab/probe\nStandardError=append:/run/lab/probe\n' ; } >/run/systemd/system/cupsprobe.service
    : >/run/lab/probe ; systemctl daemon-reload ; systemctl start cupsprobe ; sort -u /run/lab/probe | grep . ; }
probe ; cupsctl --debug-logging ; settings "Debian" ; round "Debian" ; for P in usb socket lpd ipp ; do lpadmin -x $P ; done
( cd /share/liteqube/8.Print/default/debian-core/lib/systemd/system && install -D -m 644 cups.service.d/30-liteqube.conf /usr/lib/systemd/system/cups.service.d/30-liteqube.conf )
systemctl daemon-reload ; systemd-analyze verify cups.service ; systemd-analyze security cups.service | tail -1
probe ; settings "limits" ; round "Liteqube's limits" ; probe >/dev/null
want "a 32-bit program runs inside" grep -q 'CAN    run a 32-bit' /run/lab/probe
for P in usb socket lpd ipp ; do lpadmin -x $P ; done ; pkill -f servers.py ; pkill -f usbprinter.py ; sleep 2 ; cupsctl --no-debug-logging ; useradd -m user
bash /share/lab/build-print.sh /root/lq-print-try.sh ; sed '1,/^#INSIDE$/d' /root/lq-print-try.sh >/run/lq-print-try.sh
echo "=== laptop script" ; bash /run/lq-print-try.sh 2>&1 | tee /run/lab/o ; want "the laptop script works" grep -q '^RESULT: works' /run/lab/o
sleep 2 ; sed -i 's/^DeviceAllow=.*//' /usr/lib/systemd/system/cups.service.d/30-liteqube.conf ; systemctl daemon-reload ; systemctl restart cups ; sleep 2
bash /run/lq-print-try.sh 2>&1 | tee /run/lab/o ; want "and notices restrictions that break USB" grep -q '^RESULT: FAILED, because of' /run/lab/o
rm -r /run/systemd/system/cups.service.d ; python3 /run/lab/servers.py >/run/lab/servers.log 2>&1 & sleep 1
( python3 /share/lab/usbprinter.py /run/lab/usb & ) ; sleep 3
rm /usr/lib/systemd/system/cups.service.d/30-liteqube.conf ; systemctl daemon-reload ; for P in usb socket lpd ipp ; do lpadmin -x $P ; done ; round "Debian again"
echo "failures: $FAILS" ; exit "$FAILS"
