#!/bin/sh
# Installs the tor-qube side of qtb, checks an installation, or removes it.
#
#   install.sh [--mode system|appvm] [--root DIR]            install
#   install.sh --check [--mode ...] [--root DIR]             verify only
#   install.sh --uninstall [--mode ...] [--root DIR]         remove
#
# Run as root inside the qube that runs tor. In Whonix 18 the account "user"
# may not use sudo; run it from dom0 there:
#
#   qvm-run -u root --pass-io QUBE 'sh /home/user/.../torvm/install.sh'
#
#   --mode system  for a qube whose root file system persists: a template
#                  (Debian, Fedora, whonix-gateway) or a StandaloneVM.
#                  Everything goes to /usr/lib/qtb and /etc, with a systemd
#                  unit that repeats, before every start of tor, the two
#                  changes to files of other packages: the AppArmor rule
#                  and the torrc snippet.
#   --mode appvm   for an AppVM such as sys-whonix, where only /rw (and with
#                  it /usr/local) persists. Everything goes to /usr/local,
#                  and a boot hook in /rw/config/rc.local-early.d makes the
#                  same two changes at every boot, and again right before
#                  tor starts.
#   Without --mode the qube type is asked from qubesdb.
#   --root DIR     work on DIR instead of / and touch no running service
#                  (for tests and for looking at what would be installed).
#
# Installing twice changes nothing; removing takes out the files of both
# modes. See README.md for every file.
set -eu

# runuser, apparmor_parser: a shell that dom0 opened in the qube (qvm-run -u
# root) need not have the directories for them in its path.
PATH=${PATH:-/usr/bin:/bin}:/usr/local/sbin:/usr/sbin:/sbin
export PATH

here=$(cd "$(dirname "$0")" && pwd)
action=install
mode=
root=
sock=/run/tor/qtb-socks.sock

while [ $# -gt 0 ]; do
    case "$1" in
    --check) action=check ;;
    --uninstall) action=uninstall ;;
    --mode)
        mode=${2:?--mode needs a value}
        shift
        ;;
    --root)
        root=${2:?--root needs a directory}
        shift
        ;;
    *)
        sed -n '2,29s/^# \{0,1\}//p' "$0" >&2
        exit 2
        ;;
    esac
    shift
done

say() { echo "install.sh: $*"; }
die() {
    echo "install.sh: $*" >&2
    exit 1
}

if [ -z "$root" ] && [ "$(id -u)" != 0 ]; then
    die "must be run as root. Where sudo is refused (Whonix 18: account user is" \
        "not allowed to), from dom0: qvm-run -u root --pass-io QUBE 'sh $here/install.sh'"
fi

if [ -z "$mode" ]; then
    persistence=$(qubesdb-read /qubes-vm-persistence 2>/dev/null || true)
    case "$persistence" in
    full) mode=system ;;
    rw-only) mode=appvm ;;
    *) die "cannot tell the qube type (qubesdb says '$persistence');" \
        "give --mode system or --mode appvm" ;;
    esac
fi

# places MODE: where that mode keeps its files.
places() {
    case "$1" in
    system)
        lib=/usr/lib/qtb
        rpc=/etc/qubes-rpc
        rpcconf=/etc/qubes/rpc-config
        ;;
    appvm)
        lib=/usr/local/lib/qtb
        rpc=/usr/local/etc/qubes-rpc
        rpcconf=/usr/local/etc/qubes/rpc-config
        ;;
    *) die "unknown mode '$1'" ;;
    esac
}
places "$mode"
hook=/rw/config/rc.local-early.d/40_qtb.rc
# Mode system only: the unit that runs before tor, and the units of tor that
# start it (see systemd/qtb-tor-setup.service).
systemd_dir=/etc/systemd/system
repair=qtb-tor-setup.service
tor_units="tor.service tor@default.service"

# files MODE: lines "source in this directory, installed path, mode".
files() {
    places "$1"
    cat <<EOF
qtb-muxd $lib/qtb-muxd 0755
qtb-tor-setup $lib/qtb-tor-setup 0755
torrc.d/40_qtb.conf $lib/40_qtb.conf 0644
apparmor/qtb-tor $lib/apparmor-qtb-tor 0644
qubes-rpc/qtb.SocksMux $rpc/qtb.SocksMux 0755
rpc-config/qtb.Socks $rpcconf/qtb.Socks 0644
EOF
    if [ "$1" = system ]; then
        echo "systemd/$repair $systemd_dir/$repair 0644"
    fi
}

# Whether systemd is what runs this system (and is not merely installed).
systemd_runs() { [ -z "$root" ] && [ -d /run/systemd/system ]; }

setup() {
    QTB_ROOT=$root "$root$lib/qtb-tor-setup" "$1" "$root$lib"
}

# The unit that runs tor here, if one is running.
tor_unit() {
    for unit in tor@default.service tor.service; do
        if systemctl is-active --quiet "$unit" 2>/dev/null; then
            echo "$unit"
            return 0
        fi
    done
    return 1
}

wait_for_socket() {
    tries=0
    while [ ! -S "$sock" ] && [ "$tries" -lt 50 ]; do
        sleep 0.2
        tries=$((tries + 1))
    done
    [ -S "$sock" ]
}

# The boot hook of mode appvm. /rw/usrlocal is what /usr/local is mounted
# from; the hook may run before that mount exists.
hook_text() {
    cat <<'EOF'
#!/bin/sh
# qtb: at every boot, before tor starts, let tor open the SOCKS listener
# for qtb browser qubes. Installed by qtb torvm/install.sh --mode appvm.
setup=/rw/usrlocal/lib/qtb/qtb-tor-setup

# Now, while the root file system of this boot is still new: the AppArmor
# rule and the torrc snippet are in place before anything reads them.
"$setup" enable /rw/usrlocal/lib/qtb
status=$?

# And once more right before tor starts: by then AppArmor has loaded its
# profiles, and Whonix has written the generated part of tor's
# configuration, so that tor can check the listener. A unit for this boot
# only, because nothing in /etc outlives a shutdown of this qube.
if command -v systemd-run >/dev/null 2>&1; then
    systemd-run --quiet --no-block --collect --unit=qtb-tor-setup-boot \
        --description='qtb: SOCKS listener of tor for qtb browser qubes' \
        --service-type=oneshot --property=TimeoutStartSec=60 \
        --property=After=apparmor.service \
        --property=After=anon-gw-anonymizer-config.service \
        --property=Before=tor.service \
        --property=Before=tor@default.service \
        "$setup" enable /rw/usrlocal/lib/qtb ||
        echo "qtb: could not queue the check before tor starts" >&2
fi
exit "$status"
EOF
}

write_hook() {
    mkdir -p "$root$(dirname "$hook")"
    hook_text >"$root$hook"
    chmod 0755 "$root$hook"
}

# Lets tor's units start the unit that runs before them. What "systemctl
# enable" would do with the unit's [Install] section, done by hand so that
# it is the same with --root.
link_repair() {
    for unit in $tor_units; do
        mkdir -p "$root$systemd_dir/$unit.wants"
        ln -sfn "../$repair" "$root$systemd_dir/$unit.wants/$repair"
    done
}

unlink_repair() {
    for unit in $tor_units; do
        rm -f "$root$systemd_dir/$unit.wants/$repair"
        rmdir "$root$systemd_dir/$unit.wants" 2>/dev/null || true
    done
}

# Takes out what enables the listener before tor starts, in either mode.
remove_repair() {
    rm -f "$root$hook"
    unlink_repair
    if systemd_runs; then
        systemctl daemon-reload || say "systemctl daemon-reload failed"
    fi
}

do_install() {
    files "$mode" | while read -r from to perm; do
        install -D -m "$perm" "$here/$from" "$root$to"
    done
    # The service "file" of qtb.Socks is tor's socket itself.
    ln -sfn "$sock" "$root$rpc/qtb.Socks"
    if [ "$mode" = appvm ]; then
        write_hook
    else
        link_repair
        if systemd_runs; then
            systemctl daemon-reload || say "systemctl daemon-reload failed"
        fi
    fi
    if ! setup enable; then
        die "files are installed, but the listener could not be enabled"
    fi
    if [ -n "$root" ]; then
        say "installed into $root (mode $mode); no service was touched"
        return 0
    fi
    if ! unit=$(tor_unit); then
        say "installed. tor is not running; the listener appears when it" \
            "starts. Then run: $0 --check"
        return 0
    fi
    # tor rereads its configuration on reload and exits if it cannot open
    # a listener. qtb-tor-setup has ruled out the known causes; should tor
    # stop anyway, the listener is taken out again and tor is restarted.
    systemctl reload "$unit" || true
    if wait_for_socket && systemctl is-active --quiet "$unit"; then
        say "installed; tor ($unit) has opened $sock"
        do_check
        return
    fi
    say "tor did not open $sock; taking the listener out again"
    # First the step that would put it back: before this very restart, or at
    # the next boot.
    remove_repair
    setup disable
    # systemd has started a tor that ends with an error again, up to five
    # times, and then refuses a start for a while.
    systemctl reset-failed "$unit" || true
    systemctl restart "$unit" || true
    if ! systemctl is-active --quiet "$unit"; then
        die "tor does NOT run, also without the listener of qtb, which is" \
            "taken out; see 'journalctl -u $unit'"
    fi
    die "the listener is NOT enabled, and nothing of qtb runs before tor" \
        "starts; tor runs as before. Why it did not open the socket:" \
        "'journalctl -u $unit'"
}

do_uninstall() {
    # The files of both modes: the qube may have been set up in the other
    # one, by hand or because qubesdb was asked then and not now, and what
    # stayed behind would keep the listener and the services.
    found=
    for m in system appvm; do
        places "$m"
        if [ -x "$root$lib/qtb-tor-setup" ]; then
            setup disable
            found="$found $m"
        fi
    done
    for m in system appvm; do
        places "$m"
        rm -f "$root$rpc/qtb.Socks"
        files "$m" | while read -r _ to _; do
            rm -f "$root$to"
        done
        rm -f "$root$lib/sessions"      # made by hand, see qubes-rpc/qtb.SocksMux
        rmdir "$root$lib" 2>/dev/null || true
    done
    places "$mode"
    remove_repair
    if [ -z "$root" ] && unit=$(tor_unit); then
        systemctl reload "$unit" || true
    fi
    say "removed (found installed:${found:- nothing})"
    case "$mode,$found" in
    appvm,*system*)
        say "the files of mode system came from this qube's template and" \
            "are back after a restart: remove them there as well"
        ;;
    esac
}

do_check() {
    bad=0
    note() {
        echo "  $1: $2"
        if [ "$1" = FAIL ]; then bad=1; fi
    }
    while read -r from to perm; do
        if ! cmp -s "$here/$from" "$root$to"; then
            note FAIL "$to is missing or differs from $from"
        elif [ "$(stat -c %a "$root$to")" != "${perm#0}" ]; then
            note FAIL "$to has mode $(stat -c %a "$root$to"), not $perm"
        else
            note ok "$to"
        fi
    done <<EOF
$(files "$mode")
EOF
    if [ "$(readlink "$root$rpc/qtb.Socks" 2>/dev/null)" = "$sock" ]; then
        note ok "$rpc/qtb.Socks -> $sock"
    else
        note FAIL "$rpc/qtb.Socks is not a symlink to $sock"
    fi
    if [ "$mode" = appvm ]; then
        if ! hook_text | cmp -s - "$root$hook"; then
            note FAIL "$hook is missing or not the one of this version"
        elif [ ! -x "$root$hook" ]; then
            note FAIL "$hook is not executable"
        else
            note ok "$hook"
        fi
    else
        for unit in $tor_units; do
            link=$systemd_dir/$unit.wants/$repair
            if [ "$(readlink "$root$link" 2>/dev/null)" = "../$repair" ]; then
                note ok "$link"
            else
                note FAIL "$link is missing: $repair does not run before $unit"
            fi
        done
    fi
    if [ -x "$root$lib/qtb-tor-setup" ] && setup status >/dev/null; then
        note ok "torrc snippet and AppArmor rule are in place"
    else
        note FAIL "torrc snippet or AppArmor rule missing: run install.sh"
    fi
    if [ -z "$root" ]; then
        if [ -S "$sock" ]; then
            note ok "$sock exists: $(stat -c '%A %U:%G' "$sock")"
            # Like the qrexec agent would connect, but as a user that is
            # neither root nor tor's own: only "world writable" lets it in.
            if runuser -u nobody -- "$root$lib/qtb-muxd" --probe \
                --socks "$sock" >/dev/null 2>&1; then
                note ok "tor answers SOCKS5 with username/password on it"
            else
                note FAIL "no SOCKS5 answer on $sock for user nobody"
            fi
        else
            note FAIL "$sock does not exist: tor has not opened the listener"
        fi
    fi
    if [ "$bad" = 0 ]; then
        say "check passed (mode $mode)"
    else
        say "check FAILED (mode $mode)"
    fi
    return "$bad"
}

case "$action" in
install) do_install ;;
uninstall) do_uninstall ;;
check) do_check ;;
esac
