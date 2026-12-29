#!/bin/bash
# Sets gvpool up in dom0 of Qubes OS R4.3, or changes an existing setup.
#
#   ./install.sh --template NAME --tor NAME [options]
#
#   --template NAME    template in which backend/install.sh has been run
#   --tor NAME         tor qube with the service qtb.SocksMux: qtb's torvm part,
#                      or the unikernel of qubes-mirage-tor
#   --tor-control      it answers control connections too (that unikernel does,
#                      qtb's part does not): the browser shows its circuits
#   --sessions N       browsers that can exist at once, open and waiting [3]
#   --waiting N        of them kept ready and waiting [1]
#   --session-mib M    memory limit of one browser, MiB [1500]
#   --proxy-mib M      memory of one proxy qube [64; more than 1920x1080: 128]
#   --yes              close browsers that are open without asking
#
# Run as the normal user; sudo is used for files outside of the home
# directory. It can be repeated: qubes are set to what is asked for, and
# everything runs with it after the next start of the qubes. It never touches
# a qube or file with one of its names that it has not made itself.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
. "$HERE/lib.sh"
YES=0 TEMPLATE='' TOR='' SESSIONS=3 WAITING=1 SESSION_MIB=1500 PROXY_MIB='' TOR_CONTROL=0
while [ $# -gt 0 ]; do
    case $1 in
        --yes) YES=1; shift; continue ;;
        --tor-control) TOR_CONTROL=1; shift; continue ;;
        --template) TEMPLATE=${2-} ;;
        --tor) TOR=${2-} ;;
        --sessions) SESSIONS=${2-} ;;
        --waiting) WAITING=${2-} ;;
        --session-mib) SESSION_MIB=${2-} ;;
        --proxy-mib) PROXY_MIB=${2-} ;;
        *) sed -n '2,20s/^# \{0,1\}//p' "$0"; [ "$1" = --help ] && exit 0; exit 2 ;;
    esac
    [ $# -ge 2 ] || die "$1 needs a value"
    shift 2
done
for n in "$SESSIONS" "$WAITING" "$SESSION_MIB" "${PROXY_MIB:-64}"; do
    [[ $n =~ ^[1-9][0-9]{0,5}$ ]] || die "not a number: $n"
done
[ "$SESSIONS" -le 30 ] || die "more than 30 sessions are not supported"
[ "$WAITING" -le "$SESSIONS" ] || die "--waiting is larger than --sessions"
if [ -z "$TEMPLATE" ] || [ -z "$TOR" ]; then die "--template and --tor are needed (see --help)"; fi
[ "$(id -u)" != 0 ] || [ -n "$DESTDIR" ] || die "run as the normal user, not as root"
command -v qvm-prefs > /dev/null || die "this is not dom0 of Qubes OS"
for q in "$TEMPLATE" "$TOR"; do
    exists "$q" || die "there is no qube $q"
done
[ "$(klass "$TEMPLATE")" = TemplateVM ] || die "$TEMPLATE is no template"
mapfile -t PROXIES < <(proxies)
for q in "$DVM" "$BACKEND" "${PROXIES[@]}"; do
    if exists "$q" && ! managed "$q"; then
        die "there is a qube $q that was not made by this script"
    fi
done
for f in "$POLICY" "$BIN/gvpool-manager" "$BIN/gvpool-launch" "$MENU" "$AUTOSTART"; do
    if [ -e "$f" ] && ! grep -q "$FILE_MARK" "$f"; then
        die "there is a file $f that was not made by this script"
    fi
done
(cd "$HERE" && sha256sum --quiet -c SHA256SUMS) || die "the bundle is damaged"

if [ -z "$PROXY_MIB" ]; then
    # A proxy holds one picture as large as all screens together.
    PIXELS=$(xrandr -q | sed -n 's/^Screen 0: .*current \([0-9]*\) x \([0-9]*\),.*/\1 * \2/p')
    PROXY_MIB=64
    if [ $((${PIXELS:-0})) -gt $((1920 * 1080)) ]; then PROXY_MIB=128; fi
fi
# gvpoold keeps 700 MiB for the rest of the qube and refuses to start when
# the sessions do not fit in what is left; the kernel takes its part before.
MEMORY=$(((700 + SESSIONS * SESSION_MIB) * 103 / 100 + 100))

# set VM PROPERTY VALUE
# A default is made explicit even where it is right: defaults follow others.
PREFS='' PREFS_OF=''
set_pref() {
    local want=$3
    case $2 in netvm | audiovm) want=${3:-None} ;; esac
    if [ "$PREFS_OF" != "$1" ]; then
        PREFS=$(qvm-prefs "$1")     # "name  D|-  value"
        PREFS_OF=$1
    fi
    if ! grep -qE "^$2 +- +$want *\$" <<< "$PREFS"; then
        run qvm-prefs "$1" "$2" "$3"
    fi
}
# set_feature VM NAME VALUE
set_feature() {
    local have
    if ! have=$(qvm-features "$1" "$2" 2> /dev/null) || [ "$have" != "$3" ]; then
        run qvm-features "$1" "$2" "$3"
    fi
}
# make CLASS NAME [option...]
make() {
    local class=$1 name=$2
    shift 2
    if ! exists "$name"; then
        run qvm-create --class "$class" "$@" --label red "$name"
        run qvm-features "$name" "$MARK" 1
    fi
}
# put FILE TARGET MODE
put() {
    if ! cmp -s "$1" "$2"; then
        run sudo install -D -m "$3" "$1" "$2"
    fi
}

stop_all "${PROXIES[@]}" "$BACKEND"

echo "Files"
put "$HERE/vm-kernels/gvp-proxy/vmlinuz" "$KERNEL_DIR/vmlinuz" 0644
WORK=$(mktemp)
trap 'rm -f "$WORK"' EXIT
sed "s/@TORVM@/$TOR/" "$HERE/30-gvpool.policy.in" > "$WORK"
put "$WORK" "$POLICY" 0664
put "$HERE/gvpool-manager" "$BIN/gvpool-manager" 0755
put "$HERE/gvpool-launch" "$BIN/gvpool-launch" 0755
put "$HERE/gvpool-tor-browser.desktop" "$MENU" 0644

echo "Backend: $SESSIONS sessions of $SESSION_MIB MiB, $MEMORY MiB in all"
make AppVM "$DVM" --template "$TEMPLATE"
set_pref "$DVM" template "$TEMPLATE"
set_pref "$DVM" template_for_dispvms True
set_pref "$DVM" netvm ''
set_pref "$DVM" audiovm ''
make DispVM "$BACKEND" --template "$DVM"
set_pref "$BACKEND" netvm ''
set_pref "$BACKEND" audiovm ''
set_pref "$BACKEND" maxmem 0            # no ballooning: the sum above holds
set_pref "$BACKEND" memory "$MEMORY"
set_pref "$BACKEND" vcpus 4
set_pref "$BACKEND" include_in_backups False
set_feature "$BACKEND" gui ''
set_feature "$BACKEND" vm-config.gvp-pool "$WAITING"
set_feature "$BACKEND" vm-config.gvp-session-mib "$SESSION_MIB"
set_feature "$BACKEND" vm-config.gvp-tor-control "$TOR_CONTROL"

echo "Proxies: $SESSIONS with $PROXY_MIB MiB each"
for ((i = 1; i <= SESSIONS; i++)); do
    p=gvp-proxy-$i
    make StandaloneVM "$p"
    set_pref "$p" netvm ''
    set_pref "$p" audiovm ''
    set_pref "$p" virt_mode pvh
    set_pref "$p" kernel gvp-proxy
    set_pref "$p" kernelopts ''
    set_pref "$p" maxmem 0
    set_pref "$p" memory "$PROXY_MIB"
    set_pref "$p" vcpus 1
    set_pref "$p" include_in_backups False
    set_feature "$p" no-default-kernelopts 1
    set_feature "$p" gui ''             # only gvpool-manager starts qubes-guid
    set_feature "$p" no-monitor-layout 1
    set_feature "$p" skip-update 1
    # last: with the tag the manager uses it, and the policy applies
    qvm-tags "$p" list "$TAG" > /dev/null 2>&1 || run qvm-tags "$p" add "$TAG"
done
for p in "${PROXIES[@]}"; do
    if [ "${p##*-}" -gt "$SESSIONS" ]; then run qvm-remove --force "$p"; fi
done
put "$HERE/gvpool-manager.desktop" "$AUTOSTART" 0644
echo "Done. The manager starts with your next login; to start it now:"
echo "  (systemd-cat -t gvpool-manager gvpool-manager &)"
