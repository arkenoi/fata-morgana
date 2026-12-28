# shellcheck shell=bash disable=SC2034
# For install.sh and uninstall.sh: names of everything they make in dom0.
BACKEND=gvp-backend
DVM=gvp-dvm
TAG=gvp-proxy
MARK=gvpool-managed                 # feature of the qubes made here
FILE_MARK=gvpool-managed-file       # in every file written here
DESTDIR=${GVP_DESTDIR:-}            # for tests
KERNEL_DIR=$DESTDIR/var/lib/qubes/vm-kernels/gvp-proxy
POLICY=$DESTDIR/etc/qubes/policy.d/30-gvpool.policy
BIN=$DESTDIR/usr/local/bin
MENU=$DESTDIR/usr/local/share/applications/gvpool-tor-browser.desktop
AUTOSTART=$DESTDIR/etc/xdg/autostart/gvpool-manager.desktop

die() { echo "${0##*/}: $*" >&2; exit 1; }
run() { printf '  %s\n' "$*"; "$@"; }
exists() { qvm-check --quiet "$1" > /dev/null 2>&1; }
managed() { [ "$(qvm-features "$1" "$MARK" 2> /dev/null)" = 1 ]; }
proxies() { qvm-ls --raw-data --fields NAME | grep -E '^gvp-proxy-[0-9]+$' || true; }
klass() { qvm-ls --raw-data --fields NAME,CLASS | awk -F'|' -v n="$1" '$1 == n { print $2 }'; }

running() { qvm-check --quiet --running "$1" > /dev/null 2>&1; }
# stop_all QUBE...: ends the manager and these qubes, with all browsers.
stop_all() {
    local name
    if [[ " $* " == *" $BACKEND "* ]] && running "$BACKEND" && [ "$YES" = 0 ]; then
        read -r -p "This closes all Tor Browsers of the pool. Go on? [y/N] " name || true
        [ "$name" = y ] || die "nothing changed"
    fi
    pkill -u "$(id -u)" -f '^/usr/bin/python3 /usr/local/bin/gvpool-manager' || true
    for name in "$@"; do
        if running "$name"; then run qvm-kill "$name"; fi
    done
}
