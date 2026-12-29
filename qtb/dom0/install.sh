#!/bin/bash
# install.sh: install or update the qtb Tor Browser launcher in dom0 of
# Qubes OS R4.3.
#
# Run as the normal dom0 user (the one in group "qubes"); sudo is used only
# to write below /var/lib/qubes/vm-kernels, /etc/qubes/policy.d and
# /usr/local. Everything else goes through the qvm-* tools.
#
# The script is idempotent: every setting is read first and written only when
# it differs, so a second run changes nothing and says so. What it creates is
# marked (feature "qtb-managed" on the two qubes, a marker file in the kernel
# directory, a marker line in each installed file) so that uninstall.sh can
# remove exactly that. A qube or file with one of our names but without the
# marker is never touched.
#
# install.sh and uninstall.sh exclude each other with a lock (see take_lock),
# so two runs cannot interleave their changes.
#
# See NOTES.md for where each command used here was verified in the Qubes
# sources, and ../docs/install.md for the user-level description.

set -euo pipefail

TEMPLATE=qtb-template
DVM=qtb-dvm
TAG=qtb
MARK_FEATURE=qtb-managed
MARK_TEXT=qtb-managed-file
KERNEL_MARK=.qtb-managed
IMAGE_NAME=qtb-root.img
INFO_NAME=qtb-image.info
# The same limit as in qtb-launch, which reminds the user from then on.
IMAGE_MAX_DAYS=30

# Value of feature prohibit-start on the template. qubesd refuses to start a
# qube whose own feature is a non-empty string and shows the string as the
# rationale (QubesVM.start in qubes/vm/qubesvm.py). Printable ASCII only.
PROHIBIT_START='qtb image, runs only as a disposable of qtb-dvm'

# QTB_DESTDIR exists for the test-suite only: it relocates the system
# directories used below. The qubes themselves cannot be relocated.
DESTDIR=${QTB_DESTDIR:-}
KERNELS_DIR=$DESTDIR/var/lib/qubes/vm-kernels
POLICY_FILE=$DESTDIR/etc/qubes/policy.d/30-qtb.policy
# The policy daemon reads the files of both directories as one list, sorted
# by name (load_policy_dirs in qrexec/policy/parser.py).
POLICY_DIRS=("$DESTDIR/etc/qubes/policy.d" "$DESTDIR/run/qubes/policy.d")
BIN_DIR=$DESTDIR/usr/local/bin
DESKTOP_FILE=$DESTDIR/usr/local/share/applications/qtb-tor-browser.desktop
# /run/qubes is created at boot for group "qubes" (tmpfiles-qubes.conf of
# qubes-core-admin); the same file is named in uninstall.sh.
LOCK_FILE=$DESTDIR/run/qubes/qtb-install.lock

# How long to wait for qubesd to remove preloaded disposables.
POOL_WAIT_SECONDS=${QTB_POOL_WAIT:-90}
# How long to wait for the rest of an interrupted image import to end.
IMPORT_WAIT_SECONDS=${QTB_IMPORT_WAIT:-10}

usage() {
    cat <<'EOF'
usage: install.sh [options] DISTDIR

DISTDIR is the bundle made by the build (see docs/install.md):
  SHA256SUMS  qtb-root.img  qtb-image.info  vm-kernels/qtb-<version>/  dom0/

options:
  --torvm NAME     qube that runs Tor (default: sys-whonix)
  --net MODE       mux (default), qrexec or tcp; see DESIGN.md section 7
  --socks-port N   with --net tcp: SOCKS port of the Tor qube (default: 9150)
  --no-autostart   never start the Tor qube for a browser: the policy allows
                   the browser's calls only while the Tor qube is running
                   (default: filling the preload pool starts it)
  --memory MIB     memory of each disposable (default: 2000; at least 700,
                   below 800 with a warning)
  --preload N      number of browsers kept preloaded (default: 1; 0 disables)
  --screen WxH     monitor size given to the guest (default: from xrandr)
  --label LABEL    label of the qubes created (default: purple)
  --ready-timeout SECONDS
                   how long a browser qube may take until its window is ready
                   before it reports so anyway (1 to 86400; default: the
                   image's own, 45)
  --debug          set vm-config.qtb-debug=1 (verbose guest, see docs)
  --dry-run        show what would be changed, change nothing
  -h, --help       this text
EOF
}

die() {
    printf 'install.sh: %s\n' "$*" >&2
    exit 1
}

say() {
    printf '%s\n' "$*"
}

TORVM=sys-whonix
NET=mux
SOCKS_PORT=
AUTOSTART=1
MEMORY=2000
PRELOAD=1
SCREEN=
LABEL=purple
READY_TIMEOUT=
DEBUG=0
DRY_RUN=0
DIST=

while [ $# -gt 0 ]; do
    case $1 in
        --torvm | --net | --socks-port | --memory | --preload | --screen | --label | --ready-timeout)
            [ $# -ge 2 ] || die "$1 needs a value"
            case $1 in
                --torvm) TORVM=$2 ;;
                --net) NET=$2 ;;
                --socks-port) SOCKS_PORT=$2 ;;
                --memory) MEMORY=$2 ;;
                --preload) PRELOAD=$2 ;;
                --screen) SCREEN=$2 ;;
                --label) LABEL=$2 ;;
                --ready-timeout) READY_TIMEOUT=$2 ;;
            esac
            shift 2
            ;;
        --no-autostart)
            AUTOSTART=0
            shift
            ;;
        --debug)
            DEBUG=1
            shift
            ;;
        --dry-run)
            DRY_RUN=1
            shift
            ;;
        -h | --help)
            usage
            exit 0
            ;;
        -*)
            die "unknown option $1 (see --help)"
            ;;
        *)
            [ -z "$DIST" ] || die "more than one DISTDIR given"
            DIST=$1
            shift
            ;;
    esac
done

[ -n "$DIST" ] || {
    usage >&2
    exit 2
}

# The Tor qube name ends up in a policy file and the others in qubesd
# requests: accept only what those can carry.
[[ $TORVM =~ ^[A-Za-z][A-Za-z0-9_-]{0,30}$ ]] || die "--torvm: not a qube name: $TORVM"
# The policy would otherwise allow the browser qubes to call into dom0, or
# into a qube that carries their own tag.
case $TORVM in
    dom0 | "$TEMPLATE" | "$DVM") die "--torvm: $TORVM cannot be the Tor qube" ;;
esac
[[ $LABEL =~ ^[a-z0-9_-]{1,32}$ ]] || die "--label: not a label name: $LABEL"
case $NET in
    mux | qrexec | tcp) ;;
    *) die "--net must be mux, qrexec or tcp" ;;
esac
if [ -n "$SOCKS_PORT" ]; then
    # Only mode tcp connects to a port; the other two reach a unix socket in
    # the Tor qube through qrexec.
    [ "$NET" = tcp ] || die "--socks-port only applies to --net tcp"
    if ! [[ $SOCKS_PORT =~ ^[1-9][0-9]{0,4}$ ]] || [ "$SOCKS_PORT" -gt 65535 ]; then
        die "--socks-port needs a port number from 1 to 65535"
    fi
fi
# The two limits are measurements (DESIGN.md section 2): 700 MiB was the
# smallest size that ran a session of several tabs without a visible cost,
# and 800 MiB is the smallest one recommended; at 600 MiB the browser spends
# its time reading its own pages back in.
if ! [[ $MEMORY =~ ^[1-9][0-9]{2,5}$ ]] || [ "$MEMORY" -lt 700 ]; then
    die "--memory needs a number of MiB, 700 or more (the browser does not work with less)"
fi
if [ "$MEMORY" -lt 800 ]; then
    printf 'install.sh: warning: %s\n' "--memory $MEMORY is little: with less than 800 MiB a browser with several tabs may become very slow" >&2
fi
[[ $PRELOAD =~ ^[0-9]{1,2}$ ]] || die "--preload needs a number from 0 to 99"
PRELOAD=$((10#$PRELOAD))
if [ -n "$READY_TIMEOUT" ]; then
    # The guest accepts the same range (QDB_READY_TIMEOUT_MAX in guest/init)
    # and would silently use its default for anything else.
    if ! [[ $READY_TIMEOUT =~ ^[1-9][0-9]{0,4}$ ]] || [ "$READY_TIMEOUT" -gt 86400 ]; then
        die "--ready-timeout needs a number of seconds from 1 to 86400"
    fi
fi
if [ -n "$SCREEN" ]; then
    [[ $SCREEN =~ ^[1-9][0-9]{2,4}x[1-9][0-9]{2,4}$ ]] || die "--screen needs WIDTHxHEIGHT, for example 1920x1080"
fi

CHANGES=0
POOL_ZEROED=0
POOL_PREVIOUS=
IMPORTING=0

# Run a command that changes the system, or only show it with --dry-run.
# It is printed the way a user could paste it.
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

# The request that tells qubesd an import has ended without success. The
# service behind "qvm-volume import" sends it when the copy fails; it cannot
# when it is killed itself. On an LVM or ZFS pool the half-written volume
# then stays, also over a reboot, and qubesd refuses every further import
# ("Import operation in progress"). ImportEnd with "fail" removes only that
# volume, never the one the template uses (import_data_end in
# qubes/storage/lvm.py, zfs.py, reflink.py, file.py). The socket is open to
# group "qubes", so no sudo is needed.
IMPORT_END=(qubesd-query -c /var/run/qubesd.internal.sock
    dom0 internal.vm.volume.ImportEnd "$TEMPLATE" root)

import_hint() {
    cat >&2 <<EOF
install.sh: the storage pool of $TEMPLATE may hold an unfinished import.
  If the next run says "Import operation in progress", make sure that no
  other install.sh or "qvm-volume import" is running, and type

      printf 'fail\\ninterrupted' | ${IMPORT_END[*]}

  The answer must contain "Data import failed: interrupted". Then run
  install.sh again ('After an interrupted run' in docs/install.md).
EOF
}

# Called when a run ends in the middle of the import. Not before the service
# itself is gone: if it still reported success after our "fail", a ZFS pool
# would already have dropped the old volume when it misses the new one.
#
# The import may also have been completed: bash runs the trap of a signal
# only after qvm-volume has ended. The "fail" then finds nothing to remove
# and does no harm, but the answers do not tell the two cases apart: a ZFS or
# file-reflink pool says "Data import failed" to any "fail". So the message
# claims neither, and the next run imports in any case (see the import).
abort_import() {
    local waited=0 answer
    say "install.sh: interrupted during the image import; making sure that nothing half-written stays behind" >&2
    while pgrep -f 'admin[.]vm[.]volume[.]Import' >/dev/null; do
        if [ "$waited" -ge "$IMPORT_WAIT_SECONDS" ]; then
            import_hint
            return
        fi
        sleep 1
        waited=$((waited + 1))
    done
    for waited in 1 2 3; do
        answer=$(printf 'fail\ninterrupted' | timeout 30 "${IMPORT_END[@]}" 2>&1 | tr '\0' '\n')
        case $answer in
            *"Data import failed"*)
                break
                ;;
            *"No import operation in progress"*)
                # The import had ended by itself, or qubesd is still busy
                # beginning it: look again.
                [ "$waited" = 3 ] || sleep 1
                ;;
            *)
                import_hint
                return
                ;;
        esac
    done
    say "install.sh: no half-written image is left; run install.sh again to finish the installation" >&2
}

clean_up() {
    local status=$?
    # From here on nothing may end this script early: neither a second
    # Ctrl-C nor a failing write to a terminal or pipe that is gone.
    trap '' INT TERM HUP PIPE
    set +e
    # A signal can arrive while stderr leads into a file (see the import).
    exec 2>&"$STDERR_FD"
    if [ "$IMPORTING" = 1 ]; then
        abort_import
    fi
    if [ "$status" != 0 ] && [ "$DRY_RUN" = 0 ] && [ "$POOL_ZEROED" = 1 ] && [ -n "$POOL_PREVIOUS" ]; then
        say "install.sh: failed; setting preload-dispvm-max of $DVM back to $POOL_PREVIOUS" >&2
        qvm-features "$DVM" preload-dispvm-max "$POOL_PREVIOUS"
    fi
    rm -rf -- "${WORKDIR:-}"
    exit "$status"
}

# One installer or uninstaller at a time: both read the state of the qubes
# first and change it afterwards, and both switch the preload pool off and on.
# flock(1) on a descriptor that stays open for the life of this shell; the
# kernel drops the lock when the last process holding the descriptor ends,
# so a killed run leaves no stale lock (the empty file stays until reboot).
# The file is opened for reading: that is enough for flock and works when
# another member of group "qubes" created it.
take_lock() {
    if [ ! -e "$LOCK_FILE" ]; then
        : 2>/dev/null >"$LOCK_FILE" ||
            die "cannot create $LOCK_FILE (is this dom0, and are you in group qubes?)"
    fi
    exec {LOCK_FD}<"$LOCK_FILE" || die "cannot open $LOCK_FILE"
    flock --nonblock "$LOCK_FD" ||
        die "another install.sh or uninstall.sh is running (lock $LOCK_FILE is held); wait for it to finish"
}

WORKDIR=$(mktemp -d)
exec {STDERR_FD}>&2
trap clean_up EXIT
# bash runs the EXIT trap after a fatal signal with the status of the last
# command, usually 0: without these an interrupted run would leave the pool
# switched off.
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

# ---------------------------------------------------------------- bundle ----

say "Checking the bundle in $DIST"
[ -d "$DIST" ] || die "not a directory: $DIST"
DIST=$(cd -- "$DIST" && pwd)
[ -f "$DIST/SHA256SUMS" ] || die "$DIST/SHA256SUMS is missing"

# Exactly one kernel directory; its name is the kernel name in Qubes.
shopt -s nullglob
kernel_dirs=("$DIST"/vm-kernels/qtb-*/)
shopt -u nullglob
[ "${#kernel_dirs[@]}" = 1 ] || die "expected exactly one directory $DIST/vm-kernels/qtb-*, found ${#kernel_dirs[@]}"
KERNEL_SRC=${kernel_dirs[0]%/}
KERNEL=${KERNEL_SRC##*/}
[[ $KERNEL =~ ^qtb-[A-Za-z0-9._-]{1,40}$ ]] || die "unusable kernel directory name: $KERNEL"
KERNEL_FILES=(vmlinuz default-kernelopts-common.txt default-kernelopts-nopci.txt)
DOM0_FILES=(qtb-launch qtb-bench 30-qtb.policy.in qtb-tor-browser.desktop)

# Every file that gets installed must be listed in SHA256SUMS: a file that is
# present but not listed would otherwise be installed unchecked.
required=("$IMAGE_NAME" "$INFO_NAME")
for f in "${KERNEL_FILES[@]}"; do required+=("vm-kernels/$KERNEL/$f"); done
for f in "${DOM0_FILES[@]}"; do required+=("dom0/$f"); done
for f in "${required[@]}"; do
    [ -f "$DIST/$f" ] || die "missing in the bundle: $f"
    grep -q -E "^[0-9a-f]{64} [ *]$(printf '%s' "$f" | sed 's/[.]/[.]/g')\$" "$DIST/SHA256SUMS" ||
        die "$f is not listed in SHA256SUMS"
done
(cd -- "$DIST" && sha256sum --check --strict --quiet SHA256SUMS) ||
    die "checksum verification failed; copy the bundle again"
SUMS_HASH=$(sha256sum <"$DIST/SHA256SUMS")
SUMS_HASH=${SUMS_HASH%% *}
IMAGE_HASH=$(awk -v name="$IMAGE_NAME" '$2 == name || $2 == "*" name { print $1 }' "$DIST/SHA256SUMS")
[[ $IMAGE_HASH =~ ^[0-9a-f]{64}$ ]] || die "cannot read the hash of $IMAGE_NAME from SHA256SUMS"
say "  all files match SHA256SUMS"
say "  sha256 of SHA256SUMS: $SUMS_HASH"
say "  (compare this value with the one printed where the bundle was built)"

# Which browser is in the image and when it was built (mkdist.sh reads both
# from the image). Shown to the user and stored for qtb-launch.
IMAGE_BROWSER=$(sed -n 's/^browser //p' "$DIST/$INFO_NAME")
IMAGE_DATE=$(sed -n 's/^date //p' "$DIST/$INFO_NAME")
[[ $IMAGE_BROWSER =~ ^[0-9][0-9a-z.]{0,30}$ ]] || die "$INFO_NAME names no Tor Browser version"
if ! [[ $IMAGE_DATE =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || ! image_time=$(date -u -d "$IMAGE_DATE" +%s); then
    die "$INFO_NAME names no date"
fi
image_days=$((($(date +%s) - image_time) / 86400))
say "  Tor Browser $IMAGE_BROWSER, built on $IMAGE_DATE"
if [ "$image_days" -gt "$IMAGE_MAX_DAYS" ]; then
    printf 'install.sh: warning: %s\n' "the browser in this image is $image_days days old and does not update itself; unless there is no newer Tor Browser, build a new image" >&2
fi

IMAGE_SIZE=$(stat -c %s -- "$DIST/$IMAGE_NAME")
if [ "$IMAGE_SIZE" -le 0 ] || [ $((IMAGE_SIZE % 512)) != 0 ]; then
    die "$IMAGE_NAME has a size of $IMAGE_SIZE bytes, not a positive multiple of 512"
fi

# With feature no-default-kernelopts Qubes passes "kernelopts" and nothing
# else, so the two files of the kernel directory are joined here.
KERNELOPTS=$(cat -- "$KERNEL_SRC/default-kernelopts-common.txt" "$KERNEL_SRC/default-kernelopts-nopci.txt" | tr -s ' \t\r\n' ' ')
KERNELOPTS=${KERNELOPTS# }
KERNELOPTS=${KERNELOPTS% }
[ -n "$KERNELOPTS" ] || die "the kernel directory has empty default-kernelopts files"
[ "${#KERNELOPTS}" -le 512 ] || die "kernel options are ${#KERNELOPTS} characters long, Qubes allows 512"
[[ $KERNELOPTS =~ ^[\ -~]+$ ]] || die "kernel options contain non-ASCII characters"

# --------------------------------------------------------------- helpers ----

qube_exists() {
    qvm-check --quiet "$1" >/dev/null 2>&1
}

# Value of a feature; status 1 when it is not set.
feature_get() {
    qvm-features "$1" "$2" 2>/dev/null
}

is_managed() {
    [ "$(feature_get "$1" "$MARK_FEATURE" || true)" = 1 ]
}

# Names of all disposables based on $DVM, one per line.
dvm_disposables() {
    qvm-ls --raw-data --fields NAME,CLASS,TEMPLATE |
        awk -F'|' -v dvm="$DVM" '$2 == "DispVM" && $3 == dvm { print $1 }'
}

# Disposables of $DVM that are not waiting in the preload pool: those have a
# browser window on the user's screen. Status 1 when the qubes cannot be
# listed, so that a failing qvm-ls is not taken for "none".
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

# Those of the given qubes that still exist, one per line.
still_existing() {
    local name
    for name in "$@"; do
        if qube_exists "$name"; then
            printf '%s\n' "$name"
        fi
    done
}

# Before a change that preloaded disposables would not pick up, empty the
# pool. qubesd refreshes preloads after property changes by itself but not
# after feature changes; doing it here for both keeps one code path.
#
# qubesd takes the disposables off the list (feature preload-dispvm) at once
# and kills and removes them in the background (remove_preload_excess in
# qubes/vm/mix/dvmtemplate.py), so an empty list is not enough: the qubes
# that were on it must be gone as well.
QUIESCED=0
quiesce_pool() {
    local current waited=0 left name
    local -a queue=()
    local -A members=()
    [ "$QUIESCED" = 0 ] || return 0
    QUIESCED=1
    [ "$DVM_EXISTED" = 1 ] || return 0
    current=$(feature_get "$DVM" preload-dispvm-max || true)
    if [[ $current =~ ^[0-9]+$ ]] && [ "$current" -gt 0 ]; then
        say "Emptying the preload pool of $DVM before changing it"
        POOL_PREVIOUS=$current
        read -ra queue <<<"$(feature_get "$DVM" preload-dispvm || true)"
        run qvm-features "$DVM" preload-dispvm-max 0
        POOL_ZEROED=1
        [ "$DRY_RUN" = 0 ] || return 0
        while :; do
            # Also on later rounds: one may have been added between our
            # reading of the list and our writing of the size.
            for name in "${queue[@]}"; do
                members[$name]=1
            done
            read -ra queue <<<"$(feature_get "$DVM" preload-dispvm || true)"
            left=$(still_existing "${!members[@]}" | tr '\n' ' ')
            if [ "${#queue[@]}" = 0 ] && [ -z "$left" ]; then
                break
            fi
            [ "$waited" -lt "$POOL_WAIT_SECONDS" ] ||
                die "preloaded disposables of $DVM are still there after $POOL_WAIT_SECONDS s (${queue[*]:-${left% }})"
            sleep 1
            waited=$((waited + 1))
        done
    fi
}

# Properties of a qube as printed by "qvm-prefs VM": name, then "D" for a
# default or "-" for an explicit value, then the value. One call per qube
# instead of one per property.
declare -A PREF_FLAG PREF_VALUE
load_prefs() {
    local vm=$1 name flag value listing
    listing=$(qvm-prefs "$vm") || die "cannot read the properties of $vm"
    while read -r name flag value; do
        [ -n "$name" ] || continue
        PREF_FLAG[$vm/$name]=$flag
        PREF_VALUE[$vm/$name]=$value
    done <<<"$listing"
}

# Make a property an explicit setting with the given value. A default that
# happens to have the right value is not enough: defaults follow global
# settings, and netvm following a changed default would be a leak.
ensure_pref() {
    local vm=$1 prop=$2 want=$3 shown=$3
    # A new qube got its label from qvm-create.
    if [ "${NEW_QUBE[$vm]:-0}" = 1 ] && [ "$prop" = label ]; then
        return 0
    fi
    # qvm-prefs prints "None" for an empty qube reference.
    [ -n "$want" ] || shown=None
    if [ "${PREF_FLAG[$vm/$prop]:-}" = "-" ] && [ "${PREF_VALUE[$vm/$prop]:-}" = "$shown" ]; then
        return 0
    fi
    quiesce_pool
    run qvm-prefs "$vm" "$prop" "$want"
}

ensure_feature() {
    local vm=$1 feature=$2 want=$3 have
    if [ "${NEW_QUBE[$vm]:-0}" = 0 ] && have=$(feature_get "$vm" "$feature") && [ "$have" = "$want" ]; then
        return 0
    fi
    # Bookkeeping, and the two features that only matter to the template
    # itself: a disposable copies the features of $DVM, not of $TEMPLATE.
    case $feature in
        "$MARK_FEATURE" | preload-dispvm-max | qtb-image-* | prohibit-start | skip-update) ;;
        *) quiesce_pool ;;
    esac
    run qvm-features "$vm" "$feature" "$want"
}

ensure_no_feature() {
    local vm=$1 feature=$2
    if [ "${NEW_QUBE[$vm]:-0}" = 1 ] || ! feature_get "$vm" "$feature" >/dev/null; then
        return 0
    fi
    quiesce_pool
    run qvm-features --unset "$vm" "$feature"
}

# Bytes free in the storage pool that will take the root image; nothing when
# that cannot be read (not every pool driver reports a size).
pool_free_bytes() {
    local pool
    if [ "$TEMPLATE_EXISTED" = 1 ]; then
        pool=$(qvm-volume info "$TEMPLATE:root" pool 2>/dev/null) || return 0
    else
        pool=$(qubes-prefs default_pool_root 2>/dev/null) || return 0
    fi
    [ -n "$pool" ] || return 0
    qvm-pool info "$pool" 2>/dev/null | awk '
        $1 == "size" && $2 ~ /^[0-9]+$/ { size = $2 }
        $1 == "usage" && $2 ~ /^[0-9]+$/ { usage = $2 }
        END { if (size != "" && usage != "") printf "%.0f\n", size - usage }' || return 0
}

# Lines of policy files that the policy daemon reads before ours and that
# can match a call of a browser qube: "FILE:LINE: text". The third word of a
# rule is the caller; a browser qube is a DispVM of $DVM, named disp<number>,
# with several tags. An include or compat line can stand for any rule.
earlier_policy_lines() {
    local dir file name
    local LC_ALL=C # the parser sorts by character code
    for dir in "${POLICY_DIRS[@]}"; do
        for file in "$dir"/*.policy; do
            name=${file##*/}
            [ -f "$file" ] || continue
            [[ $name < ${POLICY_FILE##*/} ]] || continue
            awk -v name="$file" -v dvm="$DVM" '
                /^[ \t]*(#|$)/ { next }
                $1 ~ /^!/ || $3 == "*" || $3 == "@anyvm" || $3 == "@type:DispVM" ||
                $3 ~ /^@tag:/ || $3 ~ /^@dispvm:@tag:/ || $3 == "@dispvm:" dvm ||
                $3 ~ /^disp[0-9]+$/ {
                    $1 = $1
                    print name ":" FNR ": " $0
                }' "$file" 2>/dev/null || printf '%s: cannot be read\n' "$file"
        done
    done
}

# Install a file below a system directory when its content differs; extra
# arguments go to install(1). Refuses to replace a file that this installer
# did not write.
ensure_file() {
    local source=$1 target=$2
    shift 2
    if [ -e "$target" ]; then
        if cmp -s -- "$source" "$target"; then
            return 0
        fi
        grep -q -e "$MARK_TEXT" -e "X-Qtb-Managed=true" -- "$target" ||
            die "$target exists and was not installed by qtb; move it away first"
    fi
    run sudo install -D "$@" -- "$source" "$target"
}

# ------------------------------------------------------------- preflight ----

command -v qvm-check >/dev/null || die "qvm-check not found: this must run in dom0 of Qubes OS"
# A dry run only reads, and reports the state of the moment it looked.
if [ "$DRY_RUN" = 0 ]; then
    take_lock
fi
qube_exists "$TORVM" || die "the Tor qube '$TORVM' does not exist (see --torvm)"

# qvm-create and the marker feature are two requests; a run that ends between
# them leaves a qube that neither script touches any more.
UNMARKED_HINT="(it has no feature $MARK_FEATURE; if an interrupted install.sh left it, see 'After an interrupted run' in docs/install.md)"
declare -A NEW_QUBE
TEMPLATE_EXISTED=0
DVM_EXISTED=0
if qube_exists "$TEMPLATE"; then
    TEMPLATE_EXISTED=1
    is_managed "$TEMPLATE" || die "a qube named $TEMPLATE exists and was not created by qtb $UNMARKED_HINT"
fi
if qube_exists "$DVM"; then
    DVM_EXISTED=1
    is_managed "$DVM" || die "a qube named $DVM exists and was not created by qtb $UNMARKED_HINT"
    [ "$TEMPLATE_EXISTED" = 1 ] || die "$DVM exists without $TEMPLATE; run uninstall.sh first"
fi

# qubesd has a preload pool of its own for the default disposable template,
# with its size in a feature of dom0. When that feature is set and the
# template is $DVM, it ignores the size set here and would give Tor Browsers
# to every qube that asks for a disposable (is_global_preload_set in
# qubes/vm/mix/dvmtemplate.py).
if [ "$DVM_EXISTED" = 1 ] && [ "$(qubes-prefs default_dispvm 2>/dev/null || true)" = "$DVM" ]; then
    global=$(feature_get dom0 preload-dispvm-max || true)
    [ -z "$global" ] ||
        die "$DVM is the default disposable template of this system, and dom0 has the feature preload-dispvm-max=$global: Qubes then uses that number for $DVM and ignores the one install.sh sets. Change the first setting (qubes-prefs default_dispvm default-dvm) or the second (qvm-features --unset dom0 preload-dispvm-max), then run install.sh again"
    printf 'install.sh: warning: %s\n' "$DVM is the default disposable template of this system: every qube that opens something in a new disposable gets a Tor Browser qube, which cannot open it. To change that: qubes-prefs default_dispvm default-dvm" >&2
fi

if [ "$NET" = tcp ]; then
    load_prefs "$TORVM"
    [ "${PREF_VALUE[$TORVM/provides_network]:-}" = True ] ||
        die "--net tcp needs a Tor qube with provides_network=True; $TORVM has not"
fi

if [ -z "$SCREEN" ]; then
    # The primary output if there is one, else the first connected one.
    SCREEN=$(xrandr --current 2>/dev/null | awk '
        / connected / {
            for (i = 3; i <= NF; i++)
                if ($i ~ /^[0-9]+x[0-9]+\+[0-9]+\+[0-9]+$/) {
                    split($i, part, "+")
                    if ($0 ~ / connected primary /) primary = part[1]
                    else if (first == "") first = part[1]
                }
        }
        END { print (primary != "") ? primary : first }') || SCREEN=
    if [[ $SCREEN =~ ^[1-9][0-9]{2,4}x[1-9][0-9]{2,4}$ ]]; then
        say "Screen size from xrandr: $SCREEN"
    else
        SCREEN=1920x1080
        say "Could not read the screen size from xrandr; using $SCREEN (see --screen)"
    fi
fi

need_kernel=0
for f in "${KERNEL_FILES[@]}"; do
    cmp -s -- "$KERNEL_SRC/$f" "$KERNELS_DIR/$KERNEL/$f" || need_kernel=1
done
if [ -d "$KERNELS_DIR/$KERNEL" ] && [ ! -e "$KERNELS_DIR/$KERNEL/$KERNEL_MARK" ]; then
    die "$KERNELS_DIR/$KERNEL exists and was not installed by qtb"
fi
need_image=1
if [ "$TEMPLATE_EXISTED" = 1 ] && [ "$(feature_get "$TEMPLATE" qtb-image-sha256 || true)" = "$IMAGE_HASH" ]; then
    need_image=0
fi

# Replacing the kernel or the root image under a running browser is refused
# before anything is changed.
if [ "$DVM_EXISTED" = 1 ] && { [ "$need_image" = 1 ] || [ "$need_kernel" = 1 ]; }; then
    in_use=$(dvm_disposables_in_use | tr '\n' ' ') ||
        die "cannot list the qubes (qvm-ls failed); not updating the image or kernel"
    [ -z "$in_use" ] ||
        die "Tor Browser disposables are running (${in_use% }); close them before updating the image or kernel (one that qvm-ls shows as Halted is left over from an interrupted launch: qvm-remove it)"
fi
if [ "$DVM_EXISTED" = 1 ] && { [ "$need_image" = 1 ] || [ "$need_kernel" = 1 ]; } &&
    qvm-check --quiet --running "$DVM" >/dev/null 2>&1; then
    die "$DVM itself is running (qtb never starts it); shut it down before updating the image or kernel: qvm-shutdown --wait $DVM"
fi
if [ "$TEMPLATE_EXISTED" = 1 ] && [ "$need_image" = 1 ] && qvm-check --quiet --running "$TEMPLATE" >/dev/null 2>&1; then
    die "$TEMPLATE is running; shut it down before updating the image"
fi

# The import writes a new volume next to the old one, which Qubes keeps as a
# revision. A thin pool that fills up damages the qubes in it, so some space
# has to be left over. A dry run says so and goes on.
SPARE_BYTES=$((1024 * 1048576))
if [ "$need_image" = 1 ]; then
    free=$(pool_free_bytes)
    if [ -z "$free" ]; then
        say "Could not read how much space is free for the root image ($((IMAGE_SIZE / 1048576)) MiB); not checked"
    elif [ "$free" -lt $((IMAGE_SIZE + SPARE_BYTES)) ]; then
        message="the storage pool for the root image has $((free / 1048576)) MiB free; the import needs $((IMAGE_SIZE / 1048576)) MiB and should leave $((SPARE_BYTES / 1048576)) MiB: remove qubes or old revisions first"
        [ "$DRY_RUN" = 1 ] || die "$message"
        say "This would stop here: $message"
    fi
fi

# ---------------------------------------------------------------- kernel ----

say "Kernel $KERNEL"
# The marker first: a directory without it is refused by the next run and
# left alone by uninstall.sh, which an interrupted run must not cause.
if [ ! -e "$KERNELS_DIR/$KERNEL/$KERNEL_MARK" ]; then
    run sudo install -D -m 0644 -- /dev/null "$KERNELS_DIR/$KERNEL/$KERNEL_MARK"
fi
if [ "$need_kernel" = 1 ]; then
    quiesce_pool
    for f in "${KERNEL_FILES[@]}"; do
        run sudo install -D -m 0644 -- "$KERNEL_SRC/$f" "$KERNELS_DIR/$KERNEL/$f"
    done
fi

# -------------------------------------------------------------- template ----

say "Template $TEMPLATE"
if [ "$TEMPLATE_EXISTED" = 0 ]; then
    run qvm-create --class TemplateVM --label "$LABEL" "$TEMPLATE"
    NEW_QUBE[$TEMPLATE]=1
fi
# The marker first, so that an interrupted installation can be removed again.
ensure_feature "$TEMPLATE" "$MARK_FEATURE" 1
# The image starts a browser in whatever qube boots it. The template is only
# the holder of the root volume: nobody may start it, and Qubes Update must
# not try to (qubes-vm-update and the updater skip a template with either
# feature). Neither reaches $DVM or the disposables, and neither is in the
# way of "qvm-volume import" below, which needs the template halted.
ensure_feature "$TEMPLATE" prohibit-start "$PROHIBIT_START"
ensure_feature "$TEMPLATE" skip-update 1
if [ "$TEMPLATE_EXISTED" = 1 ] || [ "$DRY_RUN" = 0 ]; then
    load_prefs "$TEMPLATE"
fi
ensure_pref "$TEMPLATE" label "$LABEL"
ensure_pref "$TEMPLATE" virt_mode pvh
ensure_pref "$TEMPLATE" kernel "$KERNEL"
ensure_pref "$TEMPLATE" kernelopts "$KERNELOPTS"
ensure_pref "$TEMPLATE" memory "$MEMORY"
ensure_pref "$TEMPLATE" maxmem 0
ensure_pref "$TEMPLATE" vcpus 2
ensure_pref "$TEMPLATE" netvm ""
ensure_pref "$TEMPLATE" audiovm ""
ensure_feature "$TEMPLATE" no-default-kernelopts 1
ensure_feature "$TEMPLATE" qrexec 1
ensure_feature "$TEMPLATE" gui 1
ensure_feature "$TEMPLATE" supported-rpc.qubes.WaitForRunningSystem 1
ensure_feature "$TEMPLATE" supported-rpc.qubes.WaitForSession 1
ensure_feature "$TEMPLATE" supported-rpc.qubes.SetMonitorLayout 1

if [ "$need_image" = 1 ]; then
    quiesce_pool
    if [ "$DRY_RUN" = 0 ] && [ "$DVM_EXISTED" = 1 ]; then
        # Again, now that the pool is empty: nothing may be left.
        left=$(dvm_disposables | tr '\n' ' ') ||
            die "cannot list the qubes (qvm-ls failed); not replacing the image"
        [ -z "$left" ] || die "disposables of $DVM still exist (${left% }); not replacing the image"
    fi
    say "Root image ($((IMAGE_SIZE / 1048576)) MiB, sha256 $IMAGE_HASH)"
    # Until the import has succeeded and is recorded below, nobody knows for
    # sure what the volume holds: with the old hash still there, going back
    # to the old bundle after an interruption would find nothing to do.
    ensure_no_feature "$TEMPLATE" qtb-image-sha256
    # Creates a root volume of exactly the size of the file and fills it. A
    # dry run begins no import, so it must not end one either.
    [ "$DRY_RUN" = 1 ] || IMPORTING=1
    if ! run qvm-volume import "$TEMPLATE:root" "$DIST/$IMAGE_NAME" 2>"$WORKDIR/import.log"; then
        cat -- "$WORKDIR/import.log" >&2
        if grep -q 'Import operation in progress' "$WORKDIR/import.log"; then
            # Not begun: an earlier one was killed and is still in the pool,
            # or somebody else is importing. Not ours to end unasked.
            IMPORTING=0
            import_hint
        elif grep -q 'Data import failed' "$WORKDIR/import.log"; then
            IMPORTING=0 # the service has ended it itself
        fi
        die "the root image was not imported"
    fi
    IMPORTING=0
    run qvm-features "$TEMPLATE" qtb-image-sha256 "$IMAGE_HASH"
fi

# ------------------------------------------------- disposable template ------

say "Disposable template $DVM"
if [ "$DVM_EXISTED" = 0 ]; then
    run qvm-create --class AppVM --template "$TEMPLATE" --label "$LABEL" "$DVM"
    NEW_QUBE[$DVM]=1
fi
ensure_feature "$DVM" "$MARK_FEATURE" 1
# For qtb-launch, which reminds the user when the image is old.
ensure_feature "$DVM" qtb-image-browser "$IMAGE_BROWSER"
ensure_feature "$DVM" qtb-image-date "$IMAGE_DATE"
if [ "$DVM_EXISTED" = 1 ] || [ "$DRY_RUN" = 0 ]; then
    load_prefs "$DVM"
fi
ensure_pref "$DVM" label "$LABEL"
ensure_pref "$DVM" template_for_dispvms True
if [ "$NET" = tcp ]; then
    ensure_pref "$DVM" netvm "$TORVM"
else
    ensure_pref "$DVM" netvm ""
fi
ensure_pref "$DVM" audiovm ""
# vm-config.* features reach the guest as /vm-config/* in qubesdb. Only a
# qube's own features are exported, and a disposable copies those of its
# disposable template, hence here and not on the template.
ensure_feature "$DVM" vm-config.qtb-screen "$SCREEN"
ensure_feature "$DVM" vm-config.qtb-net "$NET"
if [ -n "$SOCKS_PORT" ]; then
    ensure_feature "$DVM" vm-config.qtb-socks-port "$SOCKS_PORT"
else
    ensure_no_feature "$DVM" vm-config.qtb-socks-port
fi
if [ -n "$READY_TIMEOUT" ]; then
    ensure_feature "$DVM" vm-config.qtb-ready-timeout "$READY_TIMEOUT"
else
    ensure_no_feature "$DVM" vm-config.qtb-ready-timeout
fi
if [ "$DEBUG" = 1 ]; then
    ensure_feature "$DVM" vm-config.qtb-debug 1
else
    ensure_no_feature "$DVM" vm-config.qtb-debug
fi
if [ "${NEW_QUBE[$DVM]:-0}" = 1 ] || ! qvm-tags "$DVM" list "$TAG" >/dev/null 2>&1; then
    quiesce_pool
    run qvm-tags "$DVM" add "$TAG"
fi

# ------------------------------------------------------- files in dom0 ------

say "Policy, launcher and menu entry"
# An allow line starts its target when that is not running, unless it says
# autostart=no: then the call is refused instead (qrexec/policy/parser.py).
ALLOW_OPTIONS=
if [ "$AUTOSTART" = 0 ]; then
    ALLOW_OPTIONS=' autostart=no'
fi
sed -e "s/@TORVM@/$TORVM/g" -e "s/@ALLOW_OPTIONS@/$ALLOW_OPTIONS/g" \
    "$DIST/dom0/30-qtb.policy.in" >"$WORKDIR/30-qtb.policy"
if command -v qubes-policy-lint >/dev/null; then
    qubes-policy-lint "$WORKDIR/30-qtb.policy" || die "the generated policy does not pass qubes-policy-lint"
fi
if ! cmp -s -- "$WORKDIR/30-qtb.policy" "$POLICY_FILE"; then
    # A preloaded browser may already hold a connection to the old Tor qube.
    quiesce_pool
fi
# Mode and group as for the files Qubes ships there (rw for group qubes).
ensure_file "$WORKDIR/30-qtb.policy" "$POLICY_FILE" -m 0664 -g qubes
ensure_file "$DIST/dom0/qtb-launch" "$BIN_DIR/qtb-launch" -m 0755
ensure_file "$DIST/dom0/qtb-bench" "$BIN_DIR/qtb-bench" -m 0755
ensure_file "$DIST/dom0/qtb-tor-browser.desktop" "$DESKTOP_FILE" -m 0644

# kernel_in_use KERNEL: true, with the users' names on stdout, when a qube
# that is not ours has this kernel, when it is the system's default, or when
# that cannot be found out. Nothing in Qubes protects such a directory, and
# without it the qube does not start. (Ours have the new kernel by now.)
kernel_in_use() {
    local list
    if [ "$(qubes-prefs default_kernel 2>/dev/null || true)" = "$1" ]; then
        echo "the system's default_kernel"
        return 0
    fi
    list=$(qvm-ls --raw-data --fields NAME,CLASS,TEMPLATE,KERNEL) || {
        echo "unknown, qvm-ls failed"
        return 0
    }
    list=$(awk -F'|' -v kernel="$1" -v template="$TEMPLATE" -v dvm="$DVM" '
        $4 == kernel && $1 != template && $1 != dvm &&
            !($2 == "DispVM" && $3 == dvm) { print $1 }' <<<"$list" | paste -sd,)
    [ -n "$list" ] || return 1
    echo "${list//,/, }"
}

# Kernel directories of earlier versions, unless somebody else uses them.
shopt -s nullglob
for old in "$KERNELS_DIR"/qtb-*/; do
    old=${old%/}
    if [ "${old##*/}" != "$KERNEL" ] && [ -e "$old/$KERNEL_MARK" ]; then
        if users=$(kernel_in_use "${old##*/}"); then
            say "Keeping the previous kernel ${old##*/}, still in use: $users"
        else
            say "Removing the previous kernel ${old##*/}"
            run sudo rm -rf -- "$old"
        fi
    fi
done
shopt -u nullglob

# ------------------------------------------------------------------ pool ----

# Last, because setting this feature makes qubesd start preloading at once.
say "Preload pool"
if [ "$POOL_ZEROED" = 1 ] || [ "${NEW_QUBE[$DVM]:-0}" = 1 ] ||
    [ "$(feature_get "$DVM" preload-dispvm-max || true)" != "$PRELOAD" ]; then
    run qvm-features "$DVM" preload-dispvm-max "$PRELOAD"
    POOL_ZEROED=0
elif [ "$PRELOAD" -gt 0 ] && [ -z "$(feature_get "$DVM" preload-dispvm || true)" ]; then
    # qubesd fills the pool when dom0 starts, after a launch, and when the
    # size changes. A pool that is empty for another reason stays empty, and
    # writing the same size again is not a change.
    say "The pool is empty; switching it off and on makes qubesd fill it"
    POOL_PREVIOUS=$PRELOAD
    POOL_ZEROED=1
    run qvm-features "$DVM" preload-dispvm-max 0
    run qvm-features "$DVM" preload-dispvm-max "$PRELOAD"
    POOL_ZEROED=0
fi

say ""
if [ "$CHANGES" = 0 ]; then
    say "Nothing to change: qtb is already installed with these settings."
elif [ "$DRY_RUN" = 1 ]; then
    say "Dry run: $CHANGES command(s) would be run; nothing was changed."
else
    say "Done: $CHANGES command(s) run."
    say "  qubes:    $TEMPLATE (template), $DVM (disposable template, tag $TAG)"
    say "  kernel:   $KERNELS_DIR/$KERNEL"
    if [ "$AUTOSTART" = 1 ]; then
        say "  policy:   $POLICY_FILE (Tor qube: $TORVM, started when the pool fills)"
    else
        say "  policy:   $POLICY_FILE (Tor qube: $TORVM, never started by qtb)"
    fi
    say "  launcher: $BIN_DIR/qtb-launch, menu entry 'Tor Browser (disposable)'"
    say "  browser:  Tor Browser $IMAGE_BROWSER, built on $IMAGE_DATE"
    say "  network:  $NET${SOCKS_PORT:+ (port $SOCKS_PORT)}   memory: $MEMORY MiB   screen: $SCREEN   preloaded: $PRELOAD"
    if [ "$PRELOAD" -gt 0 ]; then
        say "The first preloaded browser is starting now; 'qtb-bench status' shows when it is ready."
    fi
fi

if [ "$NET" = tcp ]; then
    say ""
    say "With --net tcp every browser qube is connected to $TORVM as its network"
    say "qube. What it can reach there besides the SOCKS port, and whether anything"
    say "leaves past tor, is decided by the firewall of $TORVM, not by qtb."
fi

earlier=$(earlier_policy_lines)
if [ -n "$earlier" ]; then
    say ""
    say "Policy files that are read before ${POLICY_FILE##*/} have lines that can match a"
    say "browser qube. The first line that matches decides, so check that you mean"
    say "these for the browsers too:"
    say "$earlier" | sed 's/^/  /'
fi

if [ "$DRY_RUN" = 0 ]; then
    say ""
    say "IMPORTANT: nothing updates this browser. Tor Browser $IMAGE_BROWSER and its add-ons"
    say "do not update themselves in this image, and Qubes Update leaves it out."
    say "After every Tor Browser release, build a new image and run install.sh with"
    say "it (docs/install.md, section 8). qtb-launch shows a reminder when the"
    say "browser is more than $IMAGE_MAX_DAYS days old."
fi
