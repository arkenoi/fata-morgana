#!/bin/bash
# Tries the question about a server's key (the list in core-keys) on real Qubes. Run it in dom0 as your user, with the
# screen unlocked. Each part makes a server in a throwaway qube, connects to it in all ways, and takes everything out again.
#   lq-servers-try.sh try     remote desktops, core-rdp (liteqube main since PR 41)
#   lq-servers-try.sh vpn     the SSH VPN, core-vpn: install the branch claude/vpn-ssh-server-key (PR 96) with upgrade.sh first
#   lq-servers-try.sh back    takes everything out again, if one of them was stopped half way
# It answers the windows in dom0 itself and keeps a picture of each. Everything it shows is also in the folder $OUT.
# While it runs: core-rdp or core-vpn uses the throwaway qube as its network, so nothing else can reach the server, and a
# policy file answers for its SSH key and password. Qubes behind core-vpn have no network during "vpn". Another template for the server: TEMPLATE=name lq-servers-try.sh try
set -u
SRV=lq-try-server
OUT=/tmp/lq-servers-try
RDP=core-rdp ; [ "${1:-}" = vpn ] && RDP=core-vpn
[ "${1:-}" = back ] && [ -s "$OUT/started" ] && RDP="$(cat "$OUT/started")"   # the qube that connects
POLICY=/etc/qubes/policy.d/29-lq-servers-try.policy
FAILS=0
export DISPLAY="${DISPLAY:-:0}"
mkdir -p "$OUT"
say()  { echo "$(date +%T) $*" | tee -a "$OUT/log" ; }
want() { local WHAT="$1" ; shift ; if "$@" ; then say "PASS $WHAT" ; else say "FAIL $WHAT" ; FAILS=$((FAILS+1)) ; fi ; }
in_keys() { qvm-run --quiet --no-gui --autostart --pass-io core-keys "$1" ; }
in_srv() { qvm-run --quiet --no-gui --no-autostart --pass-io --user root "$SRV" "$1" </dev/null ; }

back() {
    qvm-shutdown --quiet --wait --timeout 30 "$RDP" 2>/dev/null
    if [ -e "$OUT/netvm" ] ; then qvm-prefs "$RDP" netvm "$(cat "$OUT/netvm")" && rm "$OUT/netvm" ; fi
    sudo rm -f "$POLICY"
    if [ -s "$OUT/known-servers" ] ; then in_keys 'cat >known-servers' <"$OUT/known-servers" && rm "$OUT/known-servers"
    elif [ -e "$OUT/started" ] ; then in_keys 'rm -f known-servers' </dev/null ; rm -f "$OUT/known-servers" ; fi
    rm -f "$OUT/started"
    # only a qube that this script has made
    if [ "$(qvm-features "$SRV" lq-servers-try 2>/dev/null)" = 1 ] ; then
        qvm-shutdown --quiet --wait --timeout 60 "$SRV" ; qvm-remove --quiet --force "$SRV"
    fi
    say "everything is taken out: $RDP uses $(qvm-prefs "$RDP" netvm) again"
}

# Waits for the window of liteqube.ConfirmServer, keeps a picture, answers yes, no or ok, and waits until it is closed
answer() {
    python3 - "$1" "$OUT/$2" "$3" <<'PY'
import ctypes, os, shutil, subprocess, sys, time
what, picture, job = sys.argv[1:]      # job: lq-remote. When it has ended, no window will come
x, t = ctypes.CDLL('libX11.so.6'), ctypes.CDLL('libXtst.so.6')
P, W = ctypes.c_void_p, ctypes.c_ulong
x.XOpenDisplay.restype = P ; x.XDefaultRootWindow.restype = W ; x.XDefaultRootWindow.argtypes = [P]
x.XQueryTree.argtypes = [P, W, P, P, P, P] ; x.XFetchName.argtypes = [P, W, P] ; x.XFree.argtypes = [P]
x.XSync.argtypes = [P, ctypes.c_int] ; x.XRaiseWindow.argtypes = [P, W] ; x.XSetInputFocus.argtypes = [P, W, ctypes.c_int, W]
x.XKeysymToKeycode.argtypes = [P, W] ; x.XKeysymToKeycode.restype = ctypes.c_ubyte ; x.XStringToKeysym.restype = W
t.XTestFakeKeyEvent.argtypes = [P, ctypes.c_uint, ctypes.c_int, W]
HANDLER = ctypes.CFUNCTYPE(ctypes.c_int, P, P) ; ignore = HANDLER(lambda d, e: 0) ; x.XSetErrorHandler(ignore)
d = x.XOpenDisplay(None)
def find(w):
    name = ctypes.c_char_p()
    if x.XFetchName(d, w, ctypes.byref(name)) and name.value == b'Server key': return w
    r, p, kids, n = W(), W(), ctypes.POINTER(W)(), ctypes.c_uint()
    if not x.XQueryTree(d, w, ctypes.byref(r), ctypes.byref(p), ctypes.byref(kids), ctypes.byref(n)): return None
    return next((f for f in (find(kids[i]) for i in range(n.value)) if f), None)
def key(name):
    c = x.XKeysymToKeycode(d, x.XStringToKeysym(name.encode()))
    for down in (1, 0): t.XTestFakeKeyEvent(d, c, down, 0) ; x.XSync(d, 0) ; time.sleep(.1)
root = x.XDefaultRootWindow(d)
for _ in range(180):
    w = find(root)
    if w: break
    if not os.path.exists('/proc/' + job): sys.exit('no window, lq-remote has ended')
    time.sleep(.5)
else: sys.exit('no window in 90 seconds')
time.sleep(2)
for tool in (['xfce4-screenshooter', '-f', '-s', picture], ['import', '-window', 'root', picture]):
    if shutil.which(tool[0]): subprocess.run(tool, timeout=20, stderr=subprocess.DEVNULL) ; break
x.XRaiseWindow(d, w) ; x.XSetInputFocus(d, w, 1, 0) ; x.XSync(d, 0) ; time.sleep(1)
if what == 'yes': key('Tab')     # "No" has the focus
key('Return')
for _ in range(10):
    time.sleep(.5)
    if find(root) != w: break         # the next window may get the same number, so this is no proof
PY
}

# Stops core-rdp, and waits until it is really off, also when it was switching itself off already
off() {
    qvm-shutdown --quiet --wait --timeout 60 "$RDP" 2>/dev/null
    for _ in $(seq 60) ; do qvm-check --quiet --running "$RDP" 2>/dev/null || return ; sleep 1 ; done
    say "$RDP is still running after a minute"
}
# connect NAME ANSWERS ARGUMENTS: lq-remote with ARGUMENTS, giving the ANSWERS (as "yes no ok") to the windows.
# It starts with core-rdp switched off, except when NAME ends with "-now"
connect() {
    local NAME="$1" ANSWERS="$2" N=0 A JOB ; shift 2
    CLIENT=no ; ANSWERED=yes
    [ "$NAME" = "${NAME%-now}" ] && off
    lq-remote "$@" >>"$OUT/lq-remote.log" 2>&1 & JOB=$!
    for A in $ANSWERS ; do
        N=$((N+1)) ; answer "$A" "$NAME-$N.png" "$JOB" 2>>"$OUT/log" || ANSWERED=no
    done
    for _ in $(seq 90) ; do
        sleep 1
        if qvm-run --quiet --no-gui --no-autostart --pass-io "$RDP" "pgrep -x xfreerdp3" </dev/null >/dev/null 2>&1 ; then
            # still there after 5 seconds: it is connected
            sleep 5 ; qvm-run --quiet --no-gui --no-autostart --pass-io "$RDP" "pgrep -x xfreerdp3" </dev/null >/dev/null 2>&1 && CLIENT=yes
            break
        fi
        kill -0 "$JOB" 2>/dev/null || break
    done
    qvm-run --quiet --no-gui --no-autostart "$RDP" "pkill -x xfreerdp3" </dev/null >/dev/null 2>&1
    # a window that nobody expected must not stay for the next check
    pkill -f '^zenity.*--title=Server key' && say "closed a window that was left over from $NAME" && ANSWERED=no
    sleep 1 ; kill "$JOB" 2>/dev/null ; wait "$JOB" 2>/dev/null
}
# vpn NAME ANSWERS SECONDS: the SSH VPN to the server, giving the ANSWERS to the windows. Waits until it is up or has ended
UNIT=""
in_vpn() { qvm-run --quiet --no-gui --no-autostart --pass-io --user root "$RDP" "$1" </dev/null 2>/dev/null ; }
vpn() {
    local NAME="$1" A N=0
    CLIENT=no ; ANSWERED=yes ; STATE=""
    off ; lq-vpn ssh "try:$IP:22" >>"$OUT/lq-remote.log" 2>&1
    for A in $2 ; do N=$((N+1)) ; answer "$A" "$NAME-$N.png" $$ 2>>"$OUT/log" || ANSWERED=no ; done
    for _ in $(seq 60) ; do
        sleep 1
        in_vpn 'nft list table ip liteqube-vpn' >/dev/null && CLIENT=yes && break
        STATE="$(in_vpn "systemctl show -p SubState --value '$UNIT'")"
        case "$STATE" in failed|auto-restart) break ;; esac
    done
    pkill -f '^zenity.*--title=Server key' && say "closed a window that was left over from $NAME" && ANSWERED=no
    say "$NAME: connected $CLIENT, windows as expected $ANSWERED, service $STATE"
}
# a page that only the server itself can open, so it comes through the tunnel or not at all
page() { in_vpn "curl -s -m 10 http://$IP:8081/hostname" | grep -qx "$SRV" ; }
nopage() { ! page ; }
state() { [ "$STATE" = "$1" ] ; }
connected() { [ "$CLIENT" = yes ] && [ "$ANSWERED" = yes ] ; }
refused()   { [ "$CLIENT" = no ] && [ "$ANSWERED" = yes ] ; }
remembers() { [ "$(in_keys 'cat known-servers' </dev/null 2>/dev/null | grep -c "^$1 ")" = "$2" ] ; }
listed() { in_keys 'cat known-servers' </dev/null 2>/dev/null | grep -qxF "$1" ; }

case "${1:-}" in
    back) back ; exit 0 ;;
    try) TOOL=lq-remote ; PART=6.RDP ;;
    vpn) TOOL=lq-vpn ; PART="4.VPN, for SSH" ;;
    *) sed -n '2,11p' "$0" ; exit 1 ;;
esac

: >"$OUT/log" ; : >"$OUT/lq-remote.log"
PATH="$HOME/bin:$PATH"
qvm-check --quiet "$RDP" 2>/dev/null && [ -x /etc/qubes-rpc/liteqube.ConfirmServer ] && command -v $TOOL >/dev/null || { say "RESULT: nothing done, install the branch with $PART first" ; exit 1 ; }
for RULE in "KnownServer * $RDP core-keys" "ConfirmServer * core-keys dom0" ; do
    cat /etc/qubes/policy.d/*.policy | awk '{ $1 = $1 } 1' | grep -qxF "liteqube.$RULE allow" || { say "RESULT: nothing done, there is no policy rule: liteqube.$RULE allow" ; exit 1 ; }
done
python3 -c 'import ctypes ; ctypes.CDLL("libXtst.so.6")' 2>/dev/null || { say "RESULT: nothing done, dom0 has no libXtst to answer the windows with" ; exit 1 ; }
[ ! -e "$OUT/started" ] || { say "RESULT: nothing done, the last run is still in place: lq-servers-try.sh back" ; exit 1 ; }
qvm-check --quiet "$SRV" 2>/dev/null && { say "RESULT: nothing done, there is a qube $SRV already" ; exit 1 ; }
TEMPLATE="${TEMPLATE:-$(qvm-ls --raw-list --class TemplateVM | grep '^debian-1[0-9]' | sort -V | tail -1)}"
[ -n "$TEMPLATE" ] || { say "RESULT: nothing done, no Debian template found, set TEMPLATE" ; exit 1 ; }

trap 'back' EXIT ; trap 'exit 1' INT TERM
echo "$RDP" >"$OUT/started" ; qvm-prefs "$RDP" netvm >"$OUT/netvm"
in_keys 'cat known-servers 2>/dev/null' </dev/null >"$OUT/known-servers" ; in_keys 'rm -f known-servers' </dev/null

say "making $SRV from $TEMPLATE, network $(cat "$OUT/netvm")"
qvm-create --class AppVM --template "$TEMPLATE" --label red --property netvm="$(cat "$OUT/netvm")" --property provides_network=True --property memory=600 --property maxmem=1500 "$SRV" || exit 1
qvm-features "$SRV" lq-servers-try 1
qvm-start --quiet "$SRV" || exit 1
in_srv 'export DEBIAN_FRONTEND=noninteractive ; apt-get update -q && apt-get install -yq --no-install-recommends openssh-server xrdp openssl' >"$OUT/apt.log" 2>&1 || { say "RESULT: the server's packages could not be installed, see $OUT/apt.log" ; exit 1 ; }
# an account without a password; the key of core-keys is used if there is one
KEY="$(qvm-run --quiet --autostart --no-gui --pass-io core-keys 'cat /home/user/.ssh/*.pub' </dev/null 2>/dev/null | grep '^ssh-\|^ecdsa-' | head -5)"
[ -n "$KEY" ] && say "login with the key of core-keys" || say "core-keys has no SSH key, login without one"
echo "$KEY" | qvm-run --quiet --no-gui --no-autostart --pass-io --user root "$SRV" 'useradd -m -s /bin/bash try ; mkdir -p /home/try/.ssh ; cat >/home/try/.ssh/authorized_keys ; chown -R try /home/try ; chmod -R go= /home/try/.ssh'
[ -n "$KEY" ] || in_srv 'passwd -d try ; printf "PermitEmptyPasswords yes\n" >/etc/ssh/sshd_config.d/try.conf'
in_srv 'systemctl restart ssh xrdp ; nft add rule ip qubes custom-input tcp dport "{ 22, 3389 }" accept ; sleep 2 ; ss -Hntl | grep -c ":22 \|:3389 "' >>"$OUT/log" 2>&1
printf '%s\n' "liteqube.SplitSSH * $RDP core-keys allow" "liteqube.SplitPassword * $RDP @anyvm deny notify=no" "liteqube.SplitPassword * $RDP dom0 deny notify=no" | sudo tee "$POLICY" >/dev/null
qvm-shutdown --quiet --wait --timeout 30 "$RDP" 2>/dev/null
qvm-prefs "$RDP" netvm "$SRV" || exit 1
IP="$(qvm-prefs "$SRV" ip)"
FP_RDP="$(in_srv 'openssl x509 -in /etc/xrdp/cert.pem -noout -fingerprint -sha256' | cut -d= -f2 | tr -d ':\r\n' | tr A-F a-f)"
FP_SSH="$(in_srv 'ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub' | cut -d' ' -f2)"

finish() { if [ "$FAILS" = 0 ] ; then say "RESULT: works, pictures of the windows are in $OUT" ; else say "RESULT: $FAILS FAILED, see $OUT" ; fi ; }
if [ "$1" = vpn ] ; then
    UNIT="liteqube-vpn@ssh:try:$IP:22.service"
    in_srv "systemd-run --quiet --unit lq-try-page -p WorkingDirectory=/etc python3 -m http.server -b $IP 8081"
    say "=== SSH VPN"
    vpn vpn-no no ;        want "a no does not connect" refused ; want "and systemd does not try again" state failed ; want "and is not remembered" remembers ssh 0
    want "without the VPN the page can't be reached" nopage
    vpn vpn-yes yes ;      want "a yes connects" connected ; want "the page comes through the tunnel" page ; want "the server's own fingerprint is remembered" listed "ssh $IP:22 $FP_SSH"
    qvm-shutdown --quiet --wait --timeout 60 core-keys 2>/dev/null
    vpn vpn-again "" ;     want "again, after a restart of core-keys, without a question" connected ; want "the page comes through the tunnel again" page
    in_srv 'rm /etc/ssh/ssh_host_* ; ssh-keygen -qA ; systemctl restart ssh'
    vpn vpn-changed ok ;   want "another key is refused, with a window" refused ; want "and systemd does not try again" state failed
    in_srv 'systemctl stop ssh.socket ssh'
    vpn vpn-away "" ;      want "a server that is away: no connection" refused ; want "and systemd tries again later" state auto-restart
    finish ; exit 0
fi
say "=== RDP"
connect rdp-no no rdp "try@$IP" ;       want "a no does not connect" refused ;             want "and is not remembered" remembers rdp 0
connect rdp-yes yes rdp "try@$IP" ;     want "a yes connects" connected ;                  want "the server's own fingerprint is remembered" listed "rdp $IP:3389 $FP_RDP"
qvm-shutdown --quiet --wait --timeout 60 core-keys 2>/dev/null
connect rdp-again "" rdp "try@$IP" ;    want "again, after a restart of core-keys, without a question" connected
connect rdp-now "" rdp "try@$IP" ;      want "again, right after closing the desktop" connected
for _ in $(seq 30) ; do
    case "$(qvm-run --quiet --no-gui --no-autostart --pass-io "$RDP" 'systemctl is-system-running' </dev/null 2>/dev/null)" in ''|stopping) break ;; esac ; sleep 1
done
connect rdp-down-now "" rdp "try@$IP" ; want "again, while $RDP is switching itself off" connected
want "core-keys has not quarantined its list" in_keys '! ls /rw/QUARANTINE 2>/dev/null | grep -q known-servers' </dev/null
say "=== RDP through SSH"
connect ssh-yes "yes yes" rdp-ssh "try@$IP:22" localhost:3389 ; want "two questions, then it connects" connected ; want "the server's own SSH fingerprint is remembered" listed "ssh $IP:22 $FP_SSH"
connect ssh-again "" rdp-ssh "try@$IP:22" localhost:3389 ;      want "again, without a question" connected
say "=== the server gets other keys"
in_srv 'cd /etc/xrdp && rm -f cert.pem key.pem && openssl req -x509 -newkey rsa:2048 -nodes -subj /CN=other -keyout key.pem -out cert.pem -days 30 2>/dev/null ; chown root:xrdp key.pem ; chmod 640 key.pem ; rm /etc/ssh/ssh_host_* ; ssh-keygen -qA ; systemctl restart xrdp ssh'
connect rdp-changed ok rdp "try@$IP" ;  want "another certificate is refused, with a window" refused
connect ssh-changed ok rdp-ssh "try@$IP:22" localhost:3389 ; want "another SSH key is refused, with a window" refused
say "=== the command that the window shows"
timeout 60 qvm-run --no-gui core-keys "sed -i \"/^rdp $IP:3389 /d\" known-servers" </dev/null >/dev/null 2>&1 ; want "it ends by itself" test $? = 0
connect rdp-new yes rdp "try@$IP" ;     want "after it, a new question, and a yes connects" connected
in_srv 'systemctl stop xrdp ssh'
connect rdp-away "" rdp "try@$IP" ;     want "a server that is away: no connection" refused
finish
