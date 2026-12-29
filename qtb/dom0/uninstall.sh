#!/bin/bash
# uninstall.sh: remove what install.sh created in dom0, and nothing else.
#
# Every object is checked for the marker install.sh left on it (feature
# "qtb-managed" on the qubes, a marker file in kernel directories, a marker
# line in installed files). Anything with one of our names but without the
# marker is reported and left alone.

set -euo pipefail

TEMPLATE=qtb-template
DVM=qtb-dvm
MARK_FEATURE=qtb-managed
MARK_TEXT=qtb-managed-file
KERNEL_MARK=.qtb-managed

# QTB_DESTDIR exists for the test-suite only, as in install.sh.
DESTDIR=${QTB_DESTDIR:-}
KERNELS_DIR=$DESTDIR/var/lib/qubes/vm-kernels
FILES=(
    "$DESTDIR/etc/qubes/policy.d/30-qtb.policy"
    "$DESTDIR/usr/local/bin/qtb-launch"
    "$DESTDIR/usr/local/bin/qtb-bench"
    "$DESTDIR/usr/local/share/applications/qtb-tor-browser.desktop"
)
POOL_WAIT_SECONDS=${QTB_POOL_WAIT:-90}
# The lock install.sh takes; see take_lock there.
LOCK_FILE=$DESTDIR/run/qubes/qtb-install.lock

usage() {
    cat <<'EOF'
usage: uninstall.sh [--force] [--dry-run]

Removes the qubes qtb-dvm and qtb-template, the qtb kernel directories, the
qrexec policy file, the launcher, the benchmark tool and the menu entry.

  --force     kill Tor Browser disposables that are still running, and
              qtb-dvm or qtb-template if one of them was started
  --dry-run   show what would be removed, remove nothing
EOF
}

die() {
    printf 'uninstall.sh: %s\n' "$*" >&2
    exit 1
}

say() {
    printf '%s\n' "$*"
}

FORCE=0
DRY_RUN=0
while [ $# -gt 0 ]; do
    case $1 in
        --force) FORCE=1 ;;
        --dry-run) DRY_RUN=1 ;;
        -h | --help)
            usage
            exit 0
            ;;
        *) die "unknown argument $1 (see --help)" ;;
    esac
    shift
done

CHANGES=0
SKIPPED=0

run() {
    local text
    CHANGES=$((CHANGES + 1))
    printf -v text '%q ' "$@"
    if [ "$DRY_RUN" = 1 ]; then
        printf '  would run: %s\n' "${text% }"
    else
        printf '  run: %s\n' "${text% }"
        "$@"
    fi
}

skip() {
    SKIPPED=$((SKIPPED + 1))
    say "  left alone: $*"
}

qube_exists() {
    qvm-check --quiet "$1" >/dev/null 2>&1
}

feature_get() {
    qvm-features "$1" "$2" 2>/dev/null
}

is_managed() {
    [ "$(feature_get "$1" "$MARK_FEATURE" || true)" = 1 ]
}

dvm_disposables() {
    qvm-ls --raw-data --fields NAME,CLASS,TEMPLATE |
        awk -F'|' -v dvm="$DVM" '$2 == "DispVM" && $3 == dvm { print $1 }'
}

# Those that are not waiting in the preload pool. Status 1 when the qubes
# cannot be listed.
dvm_disposables_in_use() {
    local queue name all
    all=$(dvm_disposables) || return 1
    queue=" $(feature_get "$DVM" preload-dispvm || true) "
    while IFS= read -r name; do
        [ -n "$name" ] || continue
        case $queue in
            *" $name "*) ;;
            *) printf '%s\n' "$name" ;;
        esac
    done <<<"$all"
}

# dvm_named_by PROPERTY: the qubes in which that property is $DVM, one per
# line. $DVM itself does not count (qubesd allows that), nor does a disposable
# of $DVM, which is gone before $DVM is removed: it opens things in $DVM by
# default.
dvm_named_by() {
    qvm-ls --raw-data --fields "NAME,CLASS,TEMPLATE,${1^^}" |
        awk -F'|' -v dvm="$DVM" '$4 == dvm && $1 != dvm && !($2 == "DispVM" && $3 == dvm) { print $1 }'
}

# Qubes based on $TEMPLATE other than our own $DVM, one per line: a copy of
# qtb-dvm, for example, made with qvm-clone.
template_users() {
    local ours=
    if is_managed "$DVM"; then
        ours=$DVM
    fi
    qvm-ls --raw-data --fields NAME,TEMPLATE |
        awk -F'|' -v template="$TEMPLATE" -v ours="$ours" '$2 == template && $1 != ours { print $1 }'
}

# Names of the kernel directories that will be removed, one per line.
our_kernels() {
    local dir
    for dir in "$KERNELS_DIR"/qtb-*/; do
        if [ -e "$dir$KERNEL_MARK" ]; then
            basename -- "$dir"
        fi
    done
}

# kernel_users KERNEL...: qubes that run one of these kernels and are not
# removed here, as "name (kernel)", one per line.
kernel_users() {
    local ours=' ' name
    for name in "$TEMPLATE" "$DVM"; do
        if is_managed "$name"; then
            ours+="$name "
        fi
    done
    qvm-ls --raw-data --fields NAME,CLASS,TEMPLATE,KERNEL |
        awk -F'|' -v kernels=" $* " -v ours="$ours" '
            index(kernels, " " $4 " ") && !index(ours, " " $1 " ") &&
                !($2 == "DispVM" && index(ours, " " $3 " ")) { print $1 " (" $4 ")" }'
}

in_use_message() {
    printf 'Tor Browser disposables are running (%s); close them or use --force (which also removes one that is halted, left over from an interrupted launch)' "$1"
}

# A reason why the removal cannot be completed. Found before anything is
# changed: a removal that qubesd refuses half-way would leave the pool off.
# With --dry-run it is shown and the listing goes on.
stop_or_show() {
    [ "$DRY_RUN" = 1 ] || die "$*"
    say "  would stop here: $*"
}

# Wait until a command prints nothing, or give up.
wait_until_empty() {
    local what=$1 waited=0
    shift
    while [ -n "$("$@" || true)" ]; do
        [ "$waited" -lt "$POOL_WAIT_SECONDS" ] || die "$what still there after $POOL_WAIT_SECONDS s"
        sleep 1
        waited=$((waited + 1))
    done
}

# What is left of the preload pool: the list qubesd keeps in the feature,
# and those qubes of $PRELOADED that still exist. qubesd takes a discarded
# preload off the list at once and kills and removes it in the background
# (remove_preload_excess in qubes/vm/mix/dvmtemplate.py), so the list alone
# is empty too early.
PRELOADED=()
pool_remains() {
    local name
    feature_get "$DVM" preload-dispvm || true
    for name in "${PRELOADED[@]}"; do
        if qube_exists "$name"; then
            printf '%s\n' "$name"
        fi
    done
}

command -v qvm-check >/dev/null || die "qvm-check not found: this must run in dom0 of Qubes OS"

# Not while an installer or another uninstaller is at work. A dry run only
# reads. The empty lock file stays: it lives in /run and is gone after a
# reboot, and removing it here would let a third run lock a new file while a
# second still holds this one.
if [ "$DRY_RUN" = 0 ]; then
    if [ ! -e "$LOCK_FILE" ]; then
        : 2>/dev/null >"$LOCK_FILE" ||
            die "cannot create $LOCK_FILE (is this dom0, and are you in group qubes?)"
    fi
    exec {LOCK_FD}<"$LOCK_FILE" || die "cannot open $LOCK_FILE"
    flock --nonblock "$LOCK_FD" ||
        die "an install.sh or another uninstall.sh is running (lock $LOCK_FILE is held); wait for it to finish"
fi

# Without qubesd every qube looks as if it did not exist, and what is left to
# do would be to remove the kernel and the policy from under those that do.
qube_exists dom0 || die "qubesd does not answer (see: systemctl status qubesd); nothing was removed"

# What would stop the removal of $TEMPLATE, before $DVM is gone.
if qube_exists "$TEMPLATE" && is_managed "$TEMPLATE"; then
    users=$(template_users | tr '\n' ' ') || die "cannot list the qubes (qvm-ls failed)"
    [ -z "$users" ] ||
        stop_or_show "other qubes are based on $TEMPLATE: ${users% }; remove them first"
    if [ "$FORCE" = 0 ] && qvm-check --quiet --running "$TEMPLATE" >/dev/null 2>&1; then
        stop_or_show "$TEMPLATE is running; shut it down or use --force"
    fi
fi

# Nothing in Qubes protects a kernel that a qube uses: with the directory gone
# the qube does not start any more.
mapfile -t kernels < <(our_kernels)
if [ "${#kernels[@]}" -gt 0 ]; then
    default_kernel=$(qubes-prefs default_kernel 2>/dev/null || true)
    case " ${kernels[*]} " in
        *" ${default_kernel:-none} "*)
            stop_or_show "$default_kernel is the default_kernel of this system; set another one first: qubes-prefs default_kernel KERNEL (installed are the directories in $KERNELS_DIR)"
            ;;
        *)
            users=$(kernel_users "${kernels[@]}" | paste -sd, | sed 's/,/, /g') || die "cannot list the qubes (qvm-ls failed)"
            [ -z "$users" ] ||
                stop_or_show "other qubes use a kernel that would be removed: $users; go back to the system's for each: qvm-prefs --default QUBE kernel"
            ;;
    esac
fi

say "Disposable template $DVM"
if ! qube_exists "$DVM"; then
    say "  not present"
elif ! is_managed "$DVM"; then
    skip "$DVM exists but was not created by qtb"
else
    # qubesd removes no qube that a setting refers to (on_domain_pre_deleted
    # in qubes/app.py), and only a halted one.
    for property in default_dispvm:default-dvm management_dispvm:default-mgmt-dvm; do
        usual=${property#*:}
        property=${property%:*}
        if [ "$(qubes-prefs "$property" 2>/dev/null || true)" = "$DVM" ]; then
            stop_or_show "$DVM is the $property of this system; set another one first, for example: qubes-prefs $property $usual"
            continue            # the qubes that follow the system name it, too
        fi
        named_by=$(dvm_named_by "$property" | tr '\n' ' ') || die "cannot list the qubes (qvm-ls failed)"
        [ -z "$named_by" ] ||
            stop_or_show "$DVM is the $property of: ${named_by% }; go back to the system's for each: qvm-prefs --default QUBE $property"
    done
    dvm_running=0
    if qvm-check --quiet --running "$DVM" >/dev/null 2>&1; then
        dvm_running=1
        [ "$FORCE" = 1 ] ||
            stop_or_show "$DVM itself is running (qtb never starts it); shut it down (qvm-shutdown --wait $DVM) or use --force"
    fi
    if [ "$FORCE" = 0 ]; then
        in_use=$(dvm_disposables_in_use | tr '\n' ' ') || die "cannot list the qubes (qvm-ls failed)"
        [ -z "$in_use" ] || stop_or_show "$(in_use_message "${in_use% }")"
    fi
    # Preloaded disposables go away when the pool size is set to 0; whatever
    # is left after that has a window on the user's screen: with --force, or
    # when it was opened since the check above.
    if [ -n "$(feature_get "$DVM" preload-dispvm-max || true)" ]; then
        read -ra PRELOADED <<<"$(feature_get "$DVM" preload-dispvm || true)"
        run qvm-features "$DVM" preload-dispvm-max 0
        if [ "$DRY_RUN" = 0 ]; then
            wait_until_empty "preloaded disposables of $DVM" pool_remains
        fi
    fi
    # Not through a process substitution: a failing qvm-ls must not read as
    # "no disposables".
    listing=$(dvm_disposables) || die "cannot list the qubes (qvm-ls failed)"
    running=()
    if [ -n "$listing" ]; then
        mapfile -t running <<<"$listing"
    fi
    if [ "${#running[@]}" -gt 0 ] && [ "$DRY_RUN" = 1 ] && [ "$FORCE" = 0 ]; then
        # In a dry run the pool was not emptied, so these may be preloads.
        say "  disposables present now: ${running[*]}"
    elif [ "${#running[@]}" -gt 0 ]; then
        [ "$FORCE" = 1 ] ||
            die "$(in_use_message "${running[*]}")"
        for vm in "${running[@]}"; do
            if qvm-check --quiet --running "$vm" >/dev/null 2>&1; then
                # It may have ended by itself since it was listed.
                run qvm-kill "$vm" || ! qube_exists "$vm" || die "cannot kill $vm"
            elif qube_exists "$vm"; then
                # Created and never started, by a launch that was interrupted
                # between its two requests: qvm-kill does nothing to a halted
                # qube and nothing else removes it.
                run qvm-remove --force "$vm"
            fi
        done
        if [ "$DRY_RUN" = 0 ]; then
            wait_until_empty "disposables of $DVM" dvm_disposables
        fi
    fi
    if [ "$dvm_running" = 1 ] && [ "$FORCE" = 1 ]; then
        run qvm-kill "$DVM"
    fi
    run qvm-remove --force "$DVM"
fi

say "Template $TEMPLATE"
if ! qube_exists "$TEMPLATE"; then
    say "  not present"
elif ! is_managed "$TEMPLATE"; then
    skip "$TEMPLATE exists but was not created by qtb"
else
    if [ "$FORCE" = 1 ] && qvm-check --quiet --running "$TEMPLATE" >/dev/null 2>&1; then
        run qvm-kill "$TEMPLATE"
    fi
    run qvm-remove --force "$TEMPLATE"
fi

# Again: it may have gone away since, and then "not present" was no answer.
qube_exists dom0 || die "qubesd does not answer any more; the kernel and the files were not removed, run uninstall.sh again"

say "Kernel directories"
shopt -s nullglob
for dir in "$KERNELS_DIR"/qtb-*/; do
    dir=${dir%/}
    if [ -e "$dir/$KERNEL_MARK" ]; then
        run sudo rm -rf -- "$dir"
    else
        skip "$dir was not installed by qtb"
    fi
done
shopt -u nullglob

say "Files"
for file in "${FILES[@]}"; do
    if [ ! -e "$file" ]; then
        continue
    fi
    if grep -q -e "$MARK_TEXT" -e "X-Qtb-Managed=true" -- "$file"; then
        run sudo rm -f -- "$file"
    else
        skip "$file was not installed by qtb"
    fi
done

say ""
if [ "$CHANGES" = 0 ]; then
    say "Nothing to remove: qtb is not installed."
elif [ "$DRY_RUN" = 1 ]; then
    say "Dry run: $CHANGES command(s) would be run; nothing was removed."
else
    say "Done: $CHANGES command(s) run."
fi
if [ "$SKIPPED" -gt 0 ]; then
    say "$SKIPPED object(s) with a qtb name were not created by qtb and were left alone."
fi
