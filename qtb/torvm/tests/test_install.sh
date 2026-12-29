#!/bin/bash
# Tests install.sh, uninstall.sh and qtb-tor-setup in throwaway roots that
# are laid out like the three kinds of tor qube:
#   debian   /etc/tor/torrc and Debian's AppArmor profile for tor
#   whonix   /etc/torrc.d included by a displaced torrc, the local AppArmor
#            additions a symlink (as config-package-dev makes them), AppVM
#   fedora   /etc/tor/torrc, no AppArmor
# For each: install, check, install again (nothing may change), compile the
# AppArmor profile, uninstall (the root must be as before), check must fail.
# Then:
#   edge_cases   files that are not as the installer would like them
#   blocks       marked blocks that were cut short, doubled or left open
#   verdicts     what is done with tor's verdict on the configuration, with
#                a program in tor's place
#   repair_unit  the unit that repeats the set-up before tor starts: what
#                its command does to a root that a package has reset, and
#                what systemd itself makes of the unit
#   boot_hook    the same for the boot hook of mode appvm
#   both_modes   uninstalling what the other mode installed
#
# No service is touched: with --root the scripts only write files, and
# systemd is only asked to read units and to plan, never to start anything.
# What this cannot show is listed in ../README.md.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
torvm=$(dirname "$here")
: "${QTB_BUILD:=$HOME/.cache/qtb-build}"
: "${QTB_REFS:=}"
work=$QTB_BUILD/net/test/install
rm -rf "$work"
mkdir -p "$work"
fails=0
skips=0

ok() { echo "ok   $*"; }
bad() {
    echo "FAIL $*"
    fails=$((fails + 1))
}
skip() {
    echo "skip $*"
    skips=$((skips + 1))
}

# Everything about a tree that an installer could change.
snapshot() {
    (cd "$1" && find . -printf '%p %y %m %l\n' | sort &&
        find . -type f -print0 | sort -z | xargs -0 sha256sum)
}

# The same without directories: those the installer created may stay.
files_of() { snapshot "$1" | grep -v ' d '; }

# make_root KIND [DIR]
make_root() {
    local kind=$1 root=${2:-$work/$1}
    mkdir -p "$root/etc/tor" "$root/etc/qubes-rpc" "$root/rw/config"
    case "$kind" in
    debian)
        cp /etc/tor/torrc "$root/etc/tor/torrc"
        cp -a /etc/apparmor.d "$root/etc/apparmor.d"
        ;;
    whonix)
        cp -a /etc/apparmor.d "$root/etc/apparmor.d"
        mkdir -p "$root/etc/torrc.d"
        if [ -n "$QTB_REFS" ] && [ -d "$QTB_REFS/anon-gw-anonymizer-config" ]; then
            local ref=$QTB_REFS/anon-gw-anonymizer-config
            cp "$ref/etc/tor/torrc.anondist" "$root/etc/tor/"
            cp "$ref"/etc/torrc.d/*.conf "$root/etc/torrc.d/"
            cp "$ref/etc/apparmor.d/local/system_tor.anondist" \
                "$root/etc/apparmor.d/local/"
        else
            echo '%include /etc/torrc.d/*.conf' >"$root/etc/tor/torrc.anondist"
            : >"$root/etc/apparmor.d/local/system_tor.anondist"
        fi
        ln -s torrc.anondist "$root/etc/tor/torrc"
        rm -f "$root/etc/apparmor.d/local/system_tor"
        ln -s system_tor.anondist "$root/etc/apparmor.d/local/system_tor"
        ;;
    fedora)
        printf '%s\n' 'ControlSocket /run/tor/control' \
            'SocksPort 9050' >"$root/etc/tor/torrc"
        ;;
    esac
}

unit_dir=etc/systemd/system
unit=qtb-tor-setup.service

layout_ok() {
    local root=$2 tor_unit
    if [ "$1" = whonix ]; then
        # In /etc/torrc.d, which torrc includes; nothing written into
        # torrc; programs under /usr/local; the boot hook; and nothing in
        # /etc/systemd, which an AppVM loses at shutdown.
        [ -f "$root/etc/torrc.d/40_qtb.conf" ] &&
            ! grep -q qtb "$root/etc/tor/torrc.anondist" &&
            [ -x "$root/rw/config/rc.local-early.d/40_qtb.rc" ] &&
            [ -x "$root/usr/local/lib/qtb/qtb-muxd" ] &&
            [ -L "$root/usr/local/etc/qubes-rpc/qtb.Socks" ] &&
            [ ! -e "$root/$unit_dir" ]
    else
        grep -qx '%include /etc/tor/qtb-socks.torrc' "$root/etc/tor/torrc" &&
            sed 's/^SocksPort /+SocksPort /' "$torvm/torrc.d/40_qtb.conf" |
            cmp -s - "$root/etc/tor/qtb-socks.torrc" &&
            [ -x "$root/usr/lib/qtb/qtb-muxd" ] &&
            [ "$(readlink "$root/etc/qubes-rpc/qtb.Socks")" = \
                /run/tor/qtb-socks.sock ] &&
            [ ! -e "$root/rw/config/rc.local-early.d/40_qtb.rc" ] &&
            cmp -s "$torvm/systemd/$unit" "$root/$unit_dir/$unit" || return 1
        # The unit, and a link to it from each unit that may run tor: the
        # link exists (-e follows it) only if it leads to the unit.
        for tor_unit in tor.service tor@default.service; do
            [ -L "$root/$unit_dir/$tor_unit.wants/$unit" ] &&
                [ -e "$root/$unit_dir/$tor_unit.wants/$unit" ] || return 1
        done
    fi
}

profile_has_rule() {
    local text
    text=$(apparmor_parser -Q -K -p --base "$1/etc/apparmor.d" \
        "$1/etc/apparmor.d/system_tor" 2>/dev/null) || return 1
    grep -qF '/{,var/}run/tor/qtb-socks.sock w,' <<<"$text"
}

run_case() {
    local kind=$1 mode=$2 root=$work/$1 before after
    make_root "$kind"
    before=$(snapshot "$root")

    if "$torvm/install.sh" --check --mode "$mode" --root "$root" >/dev/null; then
        bad "$kind: check passes before anything is installed"
    else
        ok "$kind: check fails before install"
    fi

    "$torvm/install.sh" --mode "$mode" --root "$root" >"$work/$kind.log" 2>&1 ||
        bad "$kind: install failed, see $work/$kind.log"
    after=$(snapshot "$root")
    if "$torvm/install.sh" --check --mode "$mode" --root "$root" \
        >>"$work/$kind.log" 2>&1; then
        ok "$kind: install, then check passes"
    else
        bad "$kind: check fails after install, see $work/$kind.log"
    fi

    "$torvm/install.sh" --mode "$mode" --root "$root" >>"$work/$kind.log" 2>&1
    if [ "$(snapshot "$root")" = "$after" ]; then
        ok "$kind: second install changes nothing"
    else
        bad "$kind: second install changed the tree"
    fi

    # The snippet is where this kind of system includes it from.
    if layout_ok "$kind" "$root"; then
        ok "$kind: files, torrc snippet and unit or hook are where this layout needs them"
    else
        bad "$kind: wrong layout"
    fi

    if [ -d "$root/etc/apparmor.d" ]; then
        if profile_has_rule "$root" &&
            apparmor_parser -Q -K --base "$root/etc/apparmor.d" \
                "$root/etc/apparmor.d/system_tor"; then
            ok "$kind: AppArmor profile compiles and contains the socket rule"
        else
            bad "$kind: AppArmor profile is broken or lacks the rule"
        fi
        # Someone (a package upgrade) resets the local additions: the
        # check must notice, and enabling again must repair it.
        : >"$(cd "$root/etc/apparmor.d/local" && readlink -f system_tor)"
        if "$torvm/install.sh" --check --mode "$mode" --root "$root" >/dev/null; then
            bad "$kind: check passes without the AppArmor rule"
        else
            ok "$kind: check notices a missing AppArmor rule"
        fi
        "$torvm/install.sh" --mode "$mode" --root "$root" >/dev/null
        if profile_has_rule "$root"; then
            ok "$kind: reinstall restores the rule"
        else
            bad "$kind: reinstall did not restore the rule"
        fi
        # In the whonix root that file had content before; put it back so
        # that the comparison after uninstall is with the original.
        if [ "$kind" = whonix ] &&
            [ -d "$QTB_REFS/anon-gw-anonymizer-config" ]; then
            cp "$QTB_REFS/anon-gw-anonymizer-config/etc/apparmor.d/local/system_tor.anondist" \
                "$root/etc/apparmor.d/local/system_tor.anondist"
            "$torvm/install.sh" --mode "$mode" --root "$root" >/dev/null
        fi
    fi

    "$torvm/uninstall.sh" --mode "$mode" --root "$root" >>"$work/$kind.log" 2>&1
    "$torvm/uninstall.sh" --mode "$mode" --root "$root" >>"$work/$kind.log" 2>&1 ||
        bad "$kind: second uninstall failed"
    # Directories the installer created may stay; files and links may not.
    if diff <(echo "$before" | grep -v ' d ') \
        <(files_of "$root") >"$work/$kind.diff"; then
        ok "$kind: uninstall leaves every file as it was"
    else
        bad "$kind: uninstall left differences, see $work/$kind.diff"
    fi
    if "$torvm/install.sh" --check --mode "$mode" --root "$root" >/dev/null; then
        bad "$kind: check passes after uninstall"
    else
        ok "$kind: check fails after uninstall"
    fi
}

# Files that are not as the installer would like them.
edge_cases() {
    local root torrc src before

    # A torrc whose last line has no newline: the marked block must still
    # be found again (second install, check, uninstall), and that last line
    # must stay a line of its own.
    root=$work/nonewline
    torrc=$root/etc/tor/torrc
    mkdir -p "$root/etc/tor" "$root/etc/qubes-rpc"
    printf 'ControlSocket /run/tor/control\nSocksPort 9050' >"$torrc"
    "$torvm/install.sh" --mode system --root "$root" >"$work/edge.log" 2>&1
    before=$(snapshot "$root")
    "$torvm/install.sh" --mode system --root "$root" >>"$work/edge.log" 2>&1
    if [ "$(snapshot "$root")" = "$before" ] &&
        [ "$(grep -cxF '# BEGIN qtb' "$torrc")" = 1 ] &&
        grep -qxF 'SocksPort 9050' "$torrc" &&
        "$torvm/install.sh" --check --mode system --root "$root" >/dev/null; then
        ok "torrc without a final newline: one block, found again"
    else
        bad "torrc without a final newline: see $torrc"
    fi
    "$torvm/uninstall.sh" --mode system --root "$root" >>"$work/edge.log" 2>&1
    if [ "$(cat "$torrc")" = "$(printf 'ControlSocket /run/tor/control\nSocksPort 9050')" ]; then
        ok "torrc without a final newline: uninstall leaves the two lines"
    else
        bad "torrc without a final newline: uninstall left $(wc -l <"$torrc") lines"
    fi

    # The end line of the block was deleted by hand and the user's own
    # lines follow: uninstall must not delete to the end of the file.
    root=$work/noend
    torrc=$root/etc/tor/torrc
    mkdir -p "$root/etc/tor" "$root/etc/qubes-rpc"
    echo 'SocksPort 9050' >"$torrc"
    "$torvm/install.sh" --mode system --root "$root" >>"$work/edge.log" 2>&1
    sed -i '/^# END qtb$/d' "$torrc"
    echo 'UseBridges 1' >>"$torrc"
    "$torvm/uninstall.sh" --mode system --root "$root" >>"$work/edge.log" 2>&1
    if [ "$(cat "$torrc")" = "$(printf 'SocksPort 9050\nUseBridges 1')" ]; then
        ok "block without its end line: only qtb's lines are removed"
    else
        bad "block without its end line: torrc is now: $(tr '\n' '|' <"$torrc")"
    fi

    # The AppArmor rule cannot be added (its source is missing): the torrc
    # snippet must then not be enabled, or tor would exit at its next start.
    root=$work/norule
    src=$work/norule-src
    mkdir -p "$root/etc/tor" "$root/etc/apparmor.d/local" "$src"
    cp /etc/apparmor.d/system_tor "$root/etc/apparmor.d/system_tor"
    echo 'SocksPort 9050' >"$root/etc/tor/torrc"
    cp "$torvm/torrc.d/40_qtb.conf" "$src/40_qtb.conf"
    if QTB_ROOT=$root "$torvm/qtb-tor-setup" enable "$src" \
        >>"$work/edge.log" 2>&1; then
        bad "enable reports success without the AppArmor rule"
    elif grep -q qtb "$root/etc/tor/torrc" ||
        [ -e "$root/etc/tor/qtb-socks.torrc" ]; then
        bad "the torrc snippet was enabled without the AppArmor rule"
    else
        ok "no AppArmor rule, no torrc snippet"
    fi
}

# count LINE FILE: how often FILE has exactly that line.
count() { grep -cxF -- "$1" "$2" || true; }

# A block counts only with its begin line and, after it, its end line.
blocks() {
    local root torrc rules log=$work/blocks.log
    local include='%include /etc/tor/qtb-socks.torrc'
    local user_rule='/var/lib/tor-extra/** r,'

    # Writing the block into torrc was cut short after the %include line.
    root=$work/cut-torrc
    torrc=$root/etc/tor/torrc
    mkdir -p "$root/etc/tor" "$root/etc/qubes-rpc"
    printf '%s\n' 'SocksPort 9050' '# BEGIN qtb' "$include" >"$torrc"
    "$torvm/install.sh" --mode system --root "$root" >"$log" 2>&1 || true
    if [ "$(cat "$torrc")" = "$(printf '%s\n' 'SocksPort 9050' \
        '# BEGIN qtb' "$include" '# END qtb')" ]; then
        ok "torrc block that was cut short: completed, not doubled"
    else
        bad "torrc block that was cut short: torrc is now: $(tr '\n' '|' <"$torrc")"
    fi

    # The same in the AppArmor additions, cut short before the rule: tor
    # would be told about a socket it may not create.
    root=$work/cut-rule
    rules=$root/etc/apparmor.d/local/system_tor
    make_root debian "$root"
    printf '%s\n' "$user_rule" '# BEGIN qtb' >"$rules"
    "$torvm/install.sh" --mode system --root "$root" >>"$log" 2>&1 || true
    if profile_has_rule "$root" && grep -qxF -- "$user_rule" "$rules" &&
        [ "$(count '# BEGIN qtb' "$rules")" = 1 ] &&
        [ "$(count '# END qtb' "$rules")" = 1 ]; then
        ok "AppArmor block that was cut short: the rule is written, once"
    else
        bad "AppArmor block that was cut short: see $rules"
    fi

    # Later the block loses everything but its first line: neither check
    # nor status may call that a rule.
    printf '%s\n' "$user_rule" '# BEGIN qtb' >"$rules"
    if "$torvm/install.sh" --check --mode system --root "$root" >/dev/null; then
        bad "check passes with a block that has no end line and no rule"
    else
        ok "check notices a block that has only its begin line"
    fi

    # The two marker lines in the wrong order are not a block either.
    printf '%s\n' '# END qtb' "$user_rule" '# BEGIN qtb' >"$rules"
    "$torvm/install.sh" --mode system --root "$root" >>"$log" 2>&1 || true
    if profile_has_rule "$root" &&
        [ "$(sed -n '1p' "$rules")" = "$user_rule" ] &&
        [ "$(count '# BEGIN qtb' "$rules")" = 1 ] &&
        [ "$(count '# END qtb' "$rules")" = 1 ]; then
        ok "end line before begin line: replaced by one complete block"
    else
        bad "end line before begin line: see $rules"
    fi

    # Two blocks, the second without its end line, and the user's lines
    # between and after them: removing must not take the file's tail.
    root=$work/open-block
    torrc=$root/etc/tor/torrc
    mkdir -p "$root/etc/tor" "$root/etc/qubes-rpc"
    echo 'SocksPort 9050' >"$torrc"
    "$torvm/install.sh" --mode system --root "$root" >>"$log" 2>&1
    printf '%s\n' 'UseBridges 1' '# BEGIN qtb' "$include" \
        'ClientOnly 1' >>"$torrc"
    "$torvm/uninstall.sh" --mode system --root "$root" >>"$log" 2>&1
    if [ "$(cat "$torrc")" = "$(printf '%s\n' 'SocksPort 9050' \
        'UseBridges 1' 'ClientOnly 1')" ]; then
        ok "a complete and an open block: both removed, the user's lines stay"
    else
        bad "a complete and an open block: torrc is now: $(tr '\n' '|' <"$torrc")"
    fi
}

# What is done with tor's verdict on the whole configuration. A program
# stands in for tor: it writes down how it was called and answers as the
# file "verdict" says ("listener": refused only with qtb's listener in it).
verdicts() {
    local root=$work/verdict fake=$work/fake-tor log=$work/verdict.log
    local torrc=$root/etc/tor/torrc calls=$work/fake-tor.calls
    local plain='-f /etc/tor/torrc --RunAsDaemon 0 --verify-config --hush'
    local debian=/usr/share/tor/tor-service-defaults-torrc
    local fedora=/usr/share/tor/defaults-torrc
    cat >"$fake" <<END
#!/bin/sh
case "\$*" in *" --dump-config short")
    echo "\$*" >"$calls.dump"
    cat "$work/dump.say"
    exit 0
    ;;
esac
echo "\$*" >>"$calls"
case \$(cat "$work/verdict.say") in
accept) exit 0 ;;
listener)
    if grep -qsxF '%include /etc/tor/qtb-socks.torrc' \\
        "\$QTB_ROOT/etc/tor/torrc" || [ -e "\$QTB_ROOT/etc/torrc.d/40_qtb.conf" ]; then
        echo "fake tor: no listener wanted here"
        exit 1
    fi
    exit 0
    ;;
esac
echo "fake tor: a file this configuration includes is missing"
exit 1
END
    chmod +x "$fake"
    # install ROOT MODE: with the program above in tor's place.
    install_with() {
        : >"$calls"
        QTB_TOR_VERIFY=$fake "$torvm/install.sh" --mode "$2" --root "$1" \
            >"$log" 2>&1
    }
    enabled() { grep -qx '%include /etc/tor/qtb-socks.torrc' "$torrc"; }

    mkdir -p "$root/etc/tor" "$root/etc/qubes-rpc"
    echo 'SocksPort 9050' >"$torrc"

    local own='SocksPort unix:/run/tor/qtb-socks.sock WorldWritable'
    printf 'SocksPort 9050\n%s\n' "$own" >"$work/dump.say"
    echo accept >"$work/verdict.say"
    if install_with "$root" system && enabled &&
        [ "$(cat "$calls")" = "$plain" ]; then
        ok "tor accepts: enabled after one question, asked like tor's unit asks"
    else
        bad "tor accepts: see $log and $calls"
    fi

    # Debian's and Whonix's unit, and Fedora's, each name a file of
    # defaults; tor must be asked with the one that is there.
    mkdir -p "$root/usr/share/tor"
    : >"$root$fedora"
    install_with "$root" system || true
    if [ "$(cat "$calls")" = "--defaults-torrc $fedora $plain" ]; then
        ok "Fedora's defaults-torrc is part of the question"
    else
        bad "Fedora's defaults-torrc: tor was asked: $(cat "$calls")"
    fi
    rm "$root$fedora"
    : >"$root$debian"
    install_with "$root" system || true
    if [ "$(cat "$calls")" = "--defaults-torrc $debian $plain" ]; then
        ok "Debian's tor-service-defaults-torrc is part of the question"
    else
        bad "Debian's defaults: tor was asked: $(cat "$calls")"
    fi
    # Without a SocksPort of the system's or the user's, qtb's line would end
    # tor's built-in port 9050.
    local snippet=$root/etc/tor/qtb-socks.torrc
    if [ "$(cat "$calls.dump")" != \
        "--defaults-torrc $debian -f /etc/tor/torrc --RunAsDaemon 0 --dump-config short" ]; then
        bad "tor's listeners: tor was asked: $(cat "$calls.dump")"
    elif grep -q 9050 "$snippet"; then
        bad "tor has a listener of its own, yet the snippet adds port 9050"
    else
        echo "$own" >"$work/dump.say"
        install_with "$root" system || true
        install_with "$root" system || true
        if [ "$(grep -cx '+SocksPort 9050' "$snippet")" = 1 ]; then
            ok "port 9050 is named, once, only where no other SocksPort is set"
        else
            bad "no other SocksPort is set, and the snippet does not name 9050 once"
        fi
    fi
    rm "$root$debian"
    "$torvm/uninstall.sh" --mode system --root "$root" >>"$log" 2>&1

    echo listener >"$work/verdict.say"
    if install_with "$root" system; then
        bad "tor refuses the listener, yet install reports success"
    elif enabled || [ -e "$root/etc/tor/qtb-socks.torrc" ] ||
        [ "$(cat "$torrc")" != 'SocksPort 9050' ]; then
        bad "tor refuses the listener, yet it is in the configuration"
    elif [ "$(wc -l <"$calls")" = 2 ] && grep -q 'NOT enabled' "$log"; then
        ok "tor refuses only with the listener: taken out, install fails"
    else
        bad "tor refuses only with the listener: see $log and $calls"
    fi

    # Refused with and without: the listener is not the reason. So it is in
    # a Whonix template and early in the boot of a Whonix gateway, where a
    # file that tor's configuration includes is written later.
    echo refuse >"$work/verdict.say"
    if install_with "$root" system && enabled &&
        [ "$(wc -l <"$calls")" = 2 ] &&
        grep -q 'could not be checked' "$log" &&
        "$torvm/install.sh" --check --mode system --root "$root" >/dev/null; then
        ok "tor refuses with and without the listener: it stays, with a notice"
    else
        bad "tor refuses with and without the listener: see $log and $calls"
    fi
    # The question is asked again by the next run (the one before tor
    # starts), and a clear answer then counts.
    echo listener >"$work/verdict.say"
    if QTB_ROOT=$root QTB_TOR_VERIFY=$fake "$root/usr/lib/qtb/qtb-tor-setup" \
        enable "$root/usr/lib/qtb" >>"$log" 2>&1; then
        bad "a later refusal of the listener is not acted on"
    elif enabled; then
        bad "a later refusal leaves the listener in the configuration"
    else
        ok "a later run that gets a clear refusal takes the listener out"
    fi

    # The same decision where the snippet is a file in /etc/torrc.d.
    root=$work/verdict-whonix
    make_root whonix "$root"
    echo refuse >"$work/verdict.say"
    if install_with "$root" appvm && [ -f "$root/etc/torrc.d/40_qtb.conf" ]; then
        ok "whonix layout, refused either way: the snippet stays"
    else
        bad "whonix layout, refused either way: see $log"
    fi
    echo listener >"$work/verdict.say"
    if ! install_with "$root" appvm && [ ! -e "$root/etc/torrc.d/40_qtb.conf" ]; then
        ok "whonix layout, refused with the listener only: the snippet goes"
    else
        bad "whonix layout, refused with the listener only: see $log"
    fi
}

# in_section FILE UNIT TEXT: whether UNIT's part of what "systemd --test"
# printed into FILE has a line with TEXT. One program and no pipe: with
# pipefail, a reader that stops at the first match fails the writer.
in_section() {
    awk -v head="-> Unit $2:" -v text="$3" '
        index($0, "-> Unit ") { inside = (index($0, head) > 0) }
        inside && index($0, text) { found = 1 }
        END { exit !found }' "$1"
}

# plan UNIT ROOT: what the systemd of this machine would do to start UNIT
# with the unit files of ROOT in front of the packaged ones. It only reads
# and plans ("--test"), refuses to do that as root, and has to get through
# directories only root may enter: hence the one capability.
plan() {
    (cd / && setpriv --reuid 65534 --regid 65534 --clear-groups \
        --inh-caps +dac_read_search --ambient-caps +dac_read_search -- \
        env SYSTEMD_UNIT_PATH="$2/$unit_dir:/usr/lib/systemd/system" \
        /lib/systemd/systemd --test --system --unit="$1" --no-pager)
}

# The unit of mode system that runs "qtb-tor-setup enable" before tor.
repair_unit() {
    local root=$work/unit log=$work/unit.log rules before command
    local prog action dir tor_unit dump verify out
    make_root debian "$root"
    "$torvm/install.sh" --mode system --root "$root" >"$log" 2>&1
    rules=$root/etc/apparmor.d/local/system_tor

    # The unit's command, with its two paths taken into the root.
    command=$(sed -n 's/^ExecStart=//p' "$root/$unit_dir/$unit")
    read -r prog action dir <<<"$command"
    run_unit() { QTB_ROOT=$root "$root$prog" "$action" "$root$dir" >>"$log" 2>&1; }
    if [ "$command" = '/usr/lib/qtb/qtb-tor-setup enable /usr/lib/qtb' ] &&
        [ -x "$root$prog" ] && [ -d "$root$dir" ]; then
        ok "the unit runs the installed qtb-tor-setup"
    else
        bad "the unit's command is '$command'"
    fi

    # A package puts its own copy of the AppArmor additions back.
    : >"$rules"
    if run_unit && profile_has_rule "$root" &&
        "$torvm/install.sh" --check --mode system --root "$root" >/dev/null; then
        ok "the unit's command restores the AppArmor rule"
    else
        bad "the unit's command did not restore the AppArmor rule"
    fi
    before=$(snapshot "$root")
    if run_unit && run_unit && [ "$(snapshot "$root")" = "$before" ]; then
        ok "the unit's command changes nothing when nothing is missing"
    else
        bad "the unit's command changed a root that was complete"
    fi
    # The same for the other file: torrc as packaged, the snippet gone.
    cp /etc/tor/torrc "$root/etc/tor/torrc"
    rm "$root/etc/tor/qtb-socks.torrc"
    if run_unit && [ "$(snapshot "$root")" = "$before" ]; then
        ok "the unit's command restores the torrc snippet"
    else
        bad "the unit's command did not restore the torrc snippet"
    fi
    # The rule cannot be restored (its text is gone): then tor must not be
    # told about the socket either, and the command must say that it failed.
    mv "$root$dir/apparmor-qtb-tor" "$work/unit-rule.saved"
    : >"$rules"
    if run_unit; then
        bad "the unit's command reports success without the AppArmor rule"
    elif grep -q qtb "$root/etc/tor/torrc" || [ -e "$root/etc/tor/qtb-socks.torrc" ]; then
        bad "no AppArmor rule, but tor is still told to open the socket"
    else
        ok "no AppArmor rule: the unit's command takes the listener out and fails"
    fi
    mv "$work/unit-rule.saved" "$root$dir/apparmor-qtb-tor"
    run_unit || bad "the unit's command does not recover"

    # systemd's own reading of the unit file. It wants the targets that
    # every unit is ordered after, so the check gets a root that also has
    # this machine's packaged units.
    if command -v systemd-analyze >/dev/null && [ -d /usr/lib/systemd/system ]; then
        verify=$work/unit-verify
        cp -a "$root" "$verify"
        mkdir -p "$verify/usr/lib/systemd"
        cp -a /usr/lib/systemd/system "$verify/usr/lib/systemd/system"
        if out=$(systemd-analyze verify --root="$verify" "$unit" 2>&1) &&
            [ -z "$out" ]; then
            ok "systemd-analyze verify: nothing to say about $unit"
        else
            bad "systemd-analyze verify: $out"
        fi
    else
        skip "systemd-analyze verify: no systemd-analyze on this machine"
    fi

    # systemd's own plan for starting tor, with the units of this machine's
    # tor package: the unit is started, and tor only after it.
    if [ -x /lib/systemd/systemd ] && command -v setpriv >/dev/null &&
        [ -f /usr/lib/systemd/system/tor@default.service ]; then
        for tor_unit in tor@default.service tor.service; do
            dump=$work/plan-$tor_unit.txt
            if ! plan "$tor_unit" "$root" >"$dump" 2>"$dump.err"; then
                bad "systemd --test failed for $tor_unit, see $dump.err"
            elif grep -qi cycle "$dump.err"; then
                bad "starting $tor_unit: ordering cycle, see $dump.err"
            elif in_section "$dump" "$unit" "Action: $unit -> start" &&
                in_section "$dump" "$tor_unit" "Wants: $unit" &&
                in_section "$dump" "$tor_unit" "After: $unit"; then
                ok "systemd's plan to start $tor_unit: $unit is started first"
            else
                bad "systemd's plan to start $tor_unit lacks $unit, see $dump"
            fi
        done
        dump=$work/plan-tor@default.service.txt
        if in_section "$dump" "$unit" 'After: apparmor.service' &&
            in_section "$dump" "$unit" 'RemainAfterExit: no'; then
            ok "the unit comes after apparmor.service and runs at every start"
        else
            bad "the unit's ordering or RemainAfterExit, see $dump"
        fi
        "$torvm/uninstall.sh" --mode system --root "$root" >>"$log" 2>&1
        dump=$work/plan-after-uninstall.txt
        if ! plan tor@default.service "$root" >"$dump" 2>"$dump.err"; then
            bad "systemd --test failed after uninstall, see $dump.err"
        elif in_section "$dump" "$unit" "-> Unit"; then
            bad "after uninstall systemd still knows $unit"
        elif in_section "$dump" tor@default.service "-> Unit"; then
            ok "after uninstall systemd's plan to start tor has no $unit"
        else
            bad "after uninstall: no plan for tor either, see $dump"
        fi
    else
        skip "systemd's plan: needs systemd, setpriv and the tor package's units"
    fi
}

# The boot hook of mode appvm.
boot_hook() {
    local root=$work/hook log=$work/hook.log hook calls=$work/hook.calls
    local bin=$work/hook-bin status out
    make_root whonix "$root"
    "$torvm/install.sh" --mode appvm --root "$root" >"$log" 2>&1
    hook=$root/rw/config/rc.local-early.d/40_qtb.rc
    if sh -n "$hook" && shellcheck "$hook"; then
        ok "boot hook: valid shell, shellcheck is content"
    else
        bad "boot hook: not valid shell"
    fi

    # The hook of an earlier version only made the changes early in boot.
    printf '%s\n' '#!/bin/sh' \
        'exec /rw/usrlocal/lib/qtb/qtb-tor-setup enable /rw/usrlocal/lib/qtb' \
        >"$hook"
    if "$torvm/install.sh" --check --mode appvm --root "$root" >/dev/null; then
        bad "check passes with the boot hook of an earlier version"
    else
        ok "check notices the boot hook of an earlier version"
    fi
    "$torvm/install.sh" --mode appvm --root "$root" >>"$log" 2>&1
    "$torvm/install.sh" --check --mode appvm --root "$root" >/dev/null ||
        bad "reinstall did not replace the boot hook"

    # Run it with a stand-in for systemd-run. It names qtb-tor-setup by a
    # path under /rw, which only a qube has: that call fails here, and its
    # status must be the hook's.
    if [ -e /rw/usrlocal/lib/qtb ]; then
        skip "boot hook run: this machine has /rw/usrlocal/lib/qtb"
        return
    fi
    mkdir -p "$bin"
    printf '%s\n' '#!/bin/sh' "printf '%s\\n' \"\$@\" >'$calls'" >"$bin/systemd-run"
    chmod +x "$bin/systemd-run"
    status=0
    PATH=$bin:$PATH sh "$hook" >>"$log" 2>&1 || status=$?
    if [ "$status" = 127 ] && diff - "$calls" >>"$log" <<'END'; then
--quiet
--no-block
--collect
--unit=qtb-tor-setup-boot
--description=qtb: SOCKS listener of tor for qtb browser qubes
--service-type=oneshot
--property=TimeoutStartSec=60
--property=After=apparmor.service
--property=After=anon-gw-anonymizer-config.service
--property=Before=tor.service
--property=Before=tor@default.service
/rw/usrlocal/lib/qtb/qtb-tor-setup
enable
/rw/usrlocal/lib/qtb
END
        ok "boot hook: makes the changes, then queues them again before tor"
    else
        bad "boot hook: status $status, see $log"
    fi

    # The real systemd-run must know every option. Without a systemd to
    # talk to it gets no further than that, which is all this asks.
    if [ -d /run/systemd/system ]; then
        skip "systemd-run options: a systemd runs here and would start the unit"
    elif ! command -v systemd-run >/dev/null; then
        skip "systemd-run options: no systemd-run on this machine"
    else
        out=$(xargs -d '\n' -a "$calls" systemd-run 2>&1) && status=0 || status=$?
        if [ "$status" != 0 ] &&
            ! grep -qiE 'unrecognized|invalid|unknown|usage' <<<"$out"; then
            ok "systemd-run knows the hook's options (and then finds no systemd)"
        else
            bad "systemd-run: status $status: $out"
        fi
    fi
}

# Uninstalling removes what either mode installed.
both_modes() {
    local root=$work/both log=$work/both.log before
    make_root whonix "$root"
    before=$(files_of "$root")
    "$torvm/install.sh" --mode system --root "$root" >"$log" 2>&1
    "$torvm/install.sh" --mode appvm --root "$root" >>"$log" 2>&1
    "$torvm/uninstall.sh" --mode appvm --root "$root" >"$log.out" 2>&1
    if [ "$(files_of "$root")" = "$before" ] && grep -q template "$log.out"; then
        ok "both modes installed: one uninstall removes both, and says whose files they were"
    else
        bad "both modes installed: see $log.out and $root"
    fi
    "$torvm/install.sh" --mode appvm --root "$root" >>"$log" 2>&1
    "$torvm/uninstall.sh" --mode system --root "$root" >>"$log" 2>&1
    if [ "$(files_of "$root")" = "$before" ]; then
        ok "installed as appvm, uninstalled as system: nothing is left"
    else
        bad "installed as appvm, uninstalled as system: see $root"
    fi
}

# as_dom0_starts_it: Whonix 18 gives account "user" no sudo, so the scripts
# are started from dom0 as root, with sh and maybe a path without the sbin
# directories. apparmor_parser is there: not finding it would leave tor with
# a listener its loaded profile does not allow.
as_dom0_starts_it() {
    local root=$work/dom0-started message
    make_root whonix "$root"
    # shellcheck disable=SC2016  # expanded by the stand-in
    printf '%s\n' '#!/bin/sh' "echo \"\$PATH\" >>$root/paths" >"$root/tor"
    chmod 755 "$root/tor"
    if env -i PATH=/usr/bin:/bin QTB_TOR_VERIFY="$root/tor" \
        sh "$torvm/install.sh" --root "$root" --mode appvm >"$root/log" 2>&1 &&
        # Once from install.sh and once from qtb-tor-setup, which also runs
        # without it.
        grep -qx '/usr/bin:/bin.*:/usr/sbin:.*:/usr/sbin:.*' "$root/paths"; then
        ok "started with a short path: both scripts add the sbin directories"
    else
        bad "started with a short path: '$(sort -u "$root/paths")', see $root/log"
    fi
    if env -i PATH=/usr/bin:/bin sh "$torvm/uninstall.sh" --root "$root" --mode appvm \
        >>"$root/log" 2>&1; then
        ok "uninstall.sh runs with sh"
    else
        bad "uninstall.sh with sh: see $root/log"
    fi
    if [ "$(id -u)" = 0 ]; then
        cp -r "$torvm" "$root/copy"
        chmod -R a+rX "$root/copy"
        message=$(cd / && setpriv --reuid 65534 --regid 65534 --clear-groups \
            sh -s <"$torvm/install.sh" 2>&1) &&
            message="exit status 0: $message"
        case $message in
        *"must be run as root"*"qvm-run -u root --pass-io"*)
            ok "not root: refused, with the way through dom0" ;;
        *) bad "not root: $message" ;;
        esac
    else
        skip "not root: this test runs as an ordinary user itself"
    fi
}

run_case debian system
run_case whonix appvm
run_case fedora system
edge_cases
blocks
verdicts
repair_unit
boot_hook
both_modes
as_dom0_starts_it

# The service wrapper must not hand the caller's argument to qtb-muxd.
if grep -v '^ *#' "$torvm/qubes-rpc/qtb.SocksMux" | grep -q '[$][@*1-9]'; then
    bad "qtb.SocksMux uses its arguments"
else
    ok "qtb.SocksMux ignores its arguments"
fi

# It starts qtb-muxd without an option, and with --verbose only while root's
# marker file exists. Run from a copy that looks below $svc instead of /.
svc=$work/service
mkdir -p "$svc/lib"
sed -e "s#/usr/local/lib/qtb#$svc/lib#" -e "s#/run/qtb-muxd.verbose#$svc/verbose#" \
    "$torvm/qubes-rpc/qtb.SocksMux" >"$svc/service"
# shellcheck disable=SC2016  # expanded by the stand-in
printf '%s\n' '#!/bin/sh' 'echo "$# $*"' >"$svc/lib/qtb-muxd"
chmod 755 "$svc/lib/qtb-muxd"
quiet=$(sh "$svc/service" argument-of-the-caller)
: >"$svc/verbose"
loud=$(sh "$svc/service" argument-of-the-caller)
if [ "$quiet" = "0 " ] && [ "$loud" = "1 --verbose" ]; then
    ok "qtb.SocksMux logs every session only on request"
else
    bad "qtb.SocksMux: quiet '$quiet', verbose '$loud'"
fi

if shellcheck "$torvm/install.sh" "$torvm/uninstall.sh" \
    "$torvm/qtb-tor-setup" "$torvm/qubes-rpc/qtb.SocksMux" "$here"/*.sh; then
    ok "shellcheck"
else
    bad "shellcheck"
fi

echo "$fails failed, $skips skipped"
[ "$fails" = 0 ]
