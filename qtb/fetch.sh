#!/bin/bash
# fetch.sh -- download everything build.sh needs of other people's sources
# into $QTB_DL and $QTB_REFS, and verify it. As an ordinary user: nothing here
# needs root, and nothing that is downloaded is executed or unpacked.
#
#   ./fetch.sh        fetch what is missing, check what is there
#
# What it fetches, and what each thing is checked against. The versions, hashes,
# fingerprints and commits are read from the files that the build itself obeys:
#
#   linux-VERSION.tar.xz, .tar.sign       cdn.kernel.org
#       the SHA-256 and the key named in kernel/build.sh
#   gnupg/pubring.kbx                     openpgpkey.torproject.org
#       the Tor Browser signing key, from the Tor Project's web key directory:
#       the fingerprint in guest/rootfs/steps/20-tb-install.sh; no other key
#       gets into the file
#   tor-browser-linux-x86_64-VERSION.tar.xz, .asc   dist.torproject.org
#       a signature by that key; the version is QTB_TB_VERSION, by default the
#       one in guest/rootfs/lib/common.sh. Old versions leave that server;
#       then it is looked for on archive.torproject.org, with a warning
#   the clones of the Qubes sources, below $QTB_REFS    github.com/QubesOS
#       the commits of guest/agents/sources.txt with the signed tags that vouch
#       for them, verified by guest/agents/sources.sh
#
# It can be run again at any time. What is there and passes its check is kept
# and not fetched again. A download that broke off is continued. It has the
# name FILE.part until it is complete and has passed its check, so a file
# without that ending is a good one. If the continued file fails its check, it
# is fetched once more from the start. A clone at another commit gets the
# pinned one checked out; git refuses that if it would overwrite changes of
# yours, and commits of yours stay on their branch.
#
# The build checks everything again before it uses it. It also downloads by
# itself: Debian packages (steps chroot and pool) and SecureDrop's list of
# onion names (step seed).
#
# Environment:
#   QTB_BUILD, QTB_DL, QTB_REFS, QTB_QUBES_PINS, QTB_TB_VERSION  as for build.sh
#   https_proxy     as curl and git understand it
#   Other places to download from. What counts is the check, not the place:
#   QTB_KERNEL_URL       [https://cdn.kernel.org/pub/linux/kernel]
#   QTB_TOR_URL          [https://dist.torproject.org/torbrowser]
#   QTB_TOR_ARCHIVE_URL  [https://archive.torproject.org/tor-package-archive/torbrowser]
#   QTB_TOR_KEY_URL      [address of torbrowser@torproject.org in the web key
#                        directory]
#   QTB_QUBES_URL        [https://github.com/QubesOS]
#
# Exit status 0 only if everything is there and verified. What fails does not
# keep the rest from being fetched; the last lines name it.
set -euo pipefail

SRC=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
QTB_BUILD=${QTB_BUILD:-$HOME/.cache/qtb-build}
QTB_DL=${QTB_DL:-$QTB_BUILD/dl}
QTB_REFS=${QTB_REFS:-$QTB_BUILD/refs}
QTB_QUBES_PINS=${QTB_QUBES_PINS:-$SRC/guest/agents/sources.txt}
QTB_KERNEL_URL=${QTB_KERNEL_URL:-https://cdn.kernel.org/pub/linux/kernel}
QTB_TOR_URL=${QTB_TOR_URL:-https://dist.torproject.org/torbrowser}
QTB_TOR_ARCHIVE_URL=${QTB_TOR_ARCHIVE_URL:-https://archive.torproject.org/tor-package-archive/torbrowser}
# The long word is the hash of "torbrowser" by which web key directories file
# their keys (draft-koch-openpgp-webkey-service, z-base-32 of the SHA-1).
QTB_TOR_KEY_URL=${QTB_TOR_KEY_URL:-https://openpgpkey.torproject.org/.well-known/openpgpkey/torproject.org/hu/kounek7zrdx745qydx6p59t9mqjpuhdf?l=torbrowser}
QTB_QUBES_URL=${QTB_QUBES_URL:-https://github.com/QubesOS}

say() { printf '%s\n' "$*"; }
die() { printf 'fetch.sh: %s\n' "$*" >&2; exit 1; }

if [ $# -gt 0 ]; then
    case $1 in
    -h | --help) sed -n '2,/^set -euo/{/^set -euo/d;s/^# \{0,1\}//;p}' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) die "unknown argument $1 (see --help)" ;;
    esac
fi

missing=()
for pair in curl:curl git:git gpg:gpg gpgv:gpgv xz:xz-utils sha256sum:coreutils; do
    command -v "${pair%%:*}" > /dev/null || missing+=("${pair#*:}")
done
[ ${#missing[@]} = 0 ] || die "missing on this machine, try: apt-get install --no-install-recommends ca-certificates ${missing[*]}"
[ "$(id -u)" != 0 ] || say "note: fetch.sh does not need root; an ordinary user is the better choice"

# ---- what to fetch: from the files that pin it -----------------------------------------
# pinned WHAT FILE SED-EXPRESSION: the one line that the expression prints
pinned() {
    local value
    value=$(sed -n "$3" "$SRC/$2") || return 1
    [[ -n $value && $value != *$'\n'* ]] || die "cannot read $1 from $2"
    printf '%s' "$value"
}
KERNEL_SHA256=$(pinned "the hash of the kernel archive" kernel/build.sh 's/^KSRC_SHA256=.*:-\([0-9a-f]\{64\}\)}"$/\1/p')
KERNEL_KEY_FPR=$(pinned "the fingerprint of the kernel's key" kernel/build.sh 's/^KSRC_KEY_FPR=\([0-9A-F]\{40\}\)$/\1/p')
# shellcheck disable=SC2016  # $HERE stands in the file like that
KERNEL_KEY=$SRC/kernel/$(pinned "the file of the kernel's key" kernel/build.sh 's/^KSRC_KEY="$HERE\/\(.*\)"$/\1/p')
KERNEL_VERSION=$(pinned "the kernel's version" kernel/build.sh 's/^KSRC_TARBALL=.*\/linux-\([0-9][0-9.]*\)\.tar\.xz}}"$/\1/p')
TB_KEY_FPR=$(pinned "the fingerprint of the Tor Browser key" guest/rootfs/steps/20-tb-install.sh 's/^TB_KEY_FPR=\([0-9A-F]\{40\}\)$/\1/p')

mkdir -p "$QTB_DL" "$QTB_REFS" || die "cannot create $QTB_DL and $QTB_REFS"
for dir in "$QTB_DL" "$QTB_REFS"; do
    [ -w "$dir" ] || die "cannot write to $dir (made by a build that ran as root?)"
done
QTB_DL=$(cd "$QTB_DL" && pwd)
QTB_REFS=$(cd "$QTB_REFS" && pwd)
export QTB_BUILD QTB_DL QTB_REFS QTB_QUBES_PINS
# A repository that is not there is an error, not a question for a password.
export GIT_TERMINAL_PROMPT=0
# shellcheck disable=SC2016  # expanded by the inner shell
{ read -r TB_VERSION && read -r TB_TARBALL; } < <("$BASH" -c \
    '. "$1" && printf "%s\n" "$QTB_TB_VERSION" "$TB_TARBALL"' sh "$SRC/guest/rootfs/lib/common.sh") ||
    die "cannot read the version of Tor Browser from guest/rootfs/lib/common.sh"

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

# ---- downloading ------------------------------------------------------------------------
size() { stat -c %s "$1" 2> /dev/null || echo 0; }

progress=(--silent --show-error)
[ ! -t 2 ] || progress=(--progress-bar)
# get URL FILE [CURL OPTION...]: status as curl's; the HTTP status in $http.
# https is not enforced, for the sake of a mirror in the local network: the
# addresses above ask for it, and a redirection may only lead there.
get() {
    local url=$1 file=$2 status=0
    shift 2
    http=$(curl "${progress[@]}" --fail --location --proto-redir '=https' --connect-timeout 30 \
        --speed-limit 1024 --speed-time 60 --retry 3 --write-out '%{http_code}' "$@" --output "$file" "$url") || status=$?
    return "$status"
}

# complete URL FILE: make FILE the whole of what is at URL, beginning after
# what it has already. Goes on for as long as each attempt brings something.
complete() {
    local url=$1 file=$2 before status
    while :; do
        before=$(size "$file")
        status=0
        get "$url" "$file" --continue-at - || status=$?
        case $status in
        0) return 0 ;;
        # The server cannot continue (33), or the file is longer than its (36).
        33 | 36)
            [ "$before" -gt 0 ] || return "$status"
            say "    cannot be continued, starting again"
            rm -f "$file"
            ;;
        # Broken off, timed out, connection lost.
        18 | 28 | 35 | 52 | 55 | 56 | 92)
            [ "$(size "$file")" -gt "$before" ] || return "$status"
            say "    broke off after $(size "$file") bytes, continuing"
            ;;
        *) return "$status" ;;
        esac
    done
}

# archive URL FILE CHECK ARG...: make FILE what is at URL. "CHECK ARG... PATH"
# decides whether a file is good.
archive() {
    local url=$1 file=$2 part=$2.part
    shift 2
    if [ -f "$file" ]; then
        # Only its signature was missing or bad.
        ! "$@" "$file" || return 0
        say "  $(basename "$file") is there but fails its check: taking it for an incomplete download"
        mv "$file" "$part" || return 1
    fi
    if [ -s "$part" ]; then
        say "  continuing $url after $(size "$part") bytes"
        complete "$url" "$part" || { failed_download "$url" $?; return 1; }
        if "$@" "$part"; then
            mv "$part" "$file"
            return
        fi
        say "  the continued file fails its check, fetching it again from the start"
    fi
    rm -f "$part"
    say "  fetching $url"
    complete "$url" "$part" || { failed_download "$url" $?; return 1; }
    "$@" "$part" || {
        rm -f "$part"
        die "what $url has is not the file that is wanted here; it was deleted"
    }
    mv "$part" "$file"
}
failed_download() {   # failed_download URL STATUS
    [ "$http" = 000 ] || say "  the server's answer: HTTP $http"
    say "  could not fetch $1 (curl status $2)"
}

# signature URL FILE: a detached signature; status as curl's. Something else
# in its place (the page of a hotel's network, say) must not make a good
# archive look bad.
signature() {
    get "$1" "$2" || return
    grep -q -- '^-----BEGIN PGP SIGNATURE-----' "$2" || die "what $1 has is not a signature"
}

fetched() {   # fetched FILE...
    local file
    for file in "$@"; do
        printf '  %s %10d  %s\n' "$(sha256sum < "$file" | cut -d' ' -f1)" "$(size "$file")" "$file"
    done
}

# signed_by FINGERPRINT KEYRING SIGNATURE FILE: is this a good signature of FILE
# ("-": standard input) by a subkey of, or the primary key FINGERPRINT? The
# same question as kernel/build.sh and 20-tb-install.sh ask.
signed_by() {
    local status
    status=$(gpgv --homedir "$TMP" --keyring "$2" --status-fd 1 "$3" "$4" 2> /dev/null) || return 1
    grep -q "^\[GNUPG:\] VALIDSIG .* $1\$" <<< "$status"
}

# ---- the kernel ---------------------------------------------------------------------------
kernel_good() {   # kernel_good SIGNATURE ARCHIVE
    [ "$(sha256sum < "$2" | cut -d' ' -f1)" = "$KERNEL_SHA256" ] &&
        xz -dc "$2" 2> /dev/null | signed_by "$KERNEL_KEY_FPR" "$TMP/kernel.gpg" "$1" -
}
fetch_kernel() {
    local file=$QTB_DL/linux-$KERNEL_VERSION.tar.xz sign=$QTB_DL/linux-$KERNEL_VERSION.tar.sign
    local url=$QTB_KERNEL_URL/v${KERNEL_VERSION%%.*}.x/linux-$KERNEL_VERSION.tar
    gpg --homedir "$TMP" --batch --quiet --dearmor < "$KERNEL_KEY" > "$TMP/kernel.gpg" || die "cannot read $KERNEL_KEY"
    if [ -f "$file" ] && [ -f "$sign" ] && kernel_good "$sign" "$file"; then
        say "  there already"
    else
        say "  fetching $url.sign"
        signature "$url.sign" "$TMP/kernel.sign" || { failed_download "$url.sign" $?; return 1; }
        archive "$url.xz" "$file" kernel_good "$TMP/kernel.sign" || return 1
        install -m 0644 "$TMP/kernel.sign" "$sign" || return 1
    fi
    say "  SHA-256 as pinned in kernel/build.sh, signature by $KERNEL_KEY_FPR"
    fetched "$file" "$sign"
}

# ---- Tor Browser ----------------------------------------------------------------------------
primary_keys() { awk -F: '$1 == "pub" { p = 1 } $1 == "fpr" && p { print $10; p = 0 }'; }
# make_keybox FILE: the wanted key out of FILE, and nothing else, as
# $TMP/browser/pubring.kbx. gpg makes it, twice: importing leaves out what the
# owner of the key has not signed.
make_keybox() {
    local home=$TMP/browser
    rm -rf "$home" "$home.all"
    mkdir -m 0700 "$home" "$home.all" || return 1
    gpg --homedir "$home.all" --batch --quiet --no-autostart --import "$1" 2> /dev/null || return 1
    gpg --homedir "$home.all" --batch --quiet --no-autostart --export "$TB_KEY_FPR" > "$home.key" 2> /dev/null || return 1
    [ -s "$home.key" ] || return 1
    gpg --homedir "$home" --batch --quiet --no-autostart --import "$home.key" 2> /dev/null || return 1
    [ "$(gpg --homedir "$home" --batch --with-colons --no-autostart --list-keys 2> /dev/null | primary_keys)" = "$TB_KEY_FPR" ]
}
fetch_browser() {
    local name file=$TB_TARBALL keybox=$QTB_DL/gnupg/pubring.kbx url=$QTB_TOR_URL status=0
    name=$(basename "$TB_TARBALL")
    if [ -f "$file" ] && [ -f "$file.asc" ] && [ -f "$keybox" ] && signed_by "$TB_KEY_FPR" "$keybox" "$file.asc" "$file"; then
        say "  there already"
    else
        # The key with it: a new release may be signed by a new subkey.
        say "  fetching $QTB_TOR_KEY_URL"
        get "$QTB_TOR_KEY_URL" "$TMP/browser.pub" || { failed_download "$QTB_TOR_KEY_URL" $?; return 1; }
        make_keybox "$TMP/browser.pub" || die "what $QTB_TOR_KEY_URL has is not the key $TB_KEY_FPR"
        say "  fetching $url/$TB_VERSION/$name.asc"
        signature "$url/$TB_VERSION/$name.asc" "$TMP/browser.asc" || status=$?
        if [ "$status" = 37 ] || [ "$http" = 404 ]; then
            say "  WARNING: Tor Browser $TB_VERSION is not at $url (any more)."
            say "    That server keeps the current releases only, so this one is outdated, unless the"
            say "    version is a mistake. An outdated browser has published security holes. Look for the"
            say "    current version on https://www.torproject.org/download/, set QTB_TB_VERSION in"
            say "    guest/rootfs/lib/common.sh and run fetch.sh again (docs/install.md, section 8)."
            url=$QTB_TOR_ARCHIVE_URL status=0
            say "  trying the archive: $url/$TB_VERSION/$name.asc"
            signature "$url/$TB_VERSION/$name.asc" "$TMP/browser.asc" || status=$?
        fi
        [ "$status" = 0 ] || { failed_download "$url/$TB_VERSION/$name.asc" "$status"; return 1; }
        archive "$url/$TB_VERSION/$name" "$file" signed_by "$TB_KEY_FPR" "$TMP/browser/pubring.kbx" "$TMP/browser.asc" || return 1
        { mkdir -p "$QTB_DL/gnupg" &&
            install -m 0644 "$TMP/browser/pubring.kbx" "$keybox" &&
            install -m 0644 "$TMP/browser.asc" "$file.asc"; } || return 1
    fi
    say "  signature by $TB_KEY_FPR"
    fetched "$file" "$file.asc" "$keybox"
}

# ---- the Qubes sources ------------------------------------------------------------------------
# fetch_clone NAME CLONE COMMIT VOUCHER
fetch_clone() {
    local name=$1 dir=$QTB_REFS/$2 commit=$3 tag='' ref=$3 url=$QTB_QUBES_URL/$1 shallow=()
    at() { [ "$(git -C "$dir" rev-parse --verify --quiet "$1^{commit}")" = "$commit" ]; }   # at WHAT: is it the commit?
    if [[ $4 = tag:* ]]; then
        tag=refs/tags/${4#tag:}
        ref=+$tag:$tag
    fi
    if [ -e "$dir" ]; then
        [ -e "$dir/.git" ] || die "$dir is there, but it is not a git clone"
        if at HEAD && { [ -z "$tag" ] || at "$tag"; }; then
            say "  $dir: there already"
            return
        fi
    else
        # The one commit is all that the build reads. A clone that has more
        # keeps it, so this is for new ones only. "git fetch" cannot continue
        # what broke off; the next run begins again.
        dir=$dir.part shallow=(--depth 1)
        rm -rf "$dir"
        { mkdir -p "$(dirname "$dir")" && git init --quiet "$dir" && git -C "$dir" remote add origin "$url"; } ||
            die "cannot create a clone in $dir"
    fi
    if ! at "$commit" || { [ -n "$tag" ] && ! at "$tag"; }; then
        say "  fetching $url, ${tag:+${tag#refs/tags/}, }commit $commit"
        git -C "$dir" fetch --quiet --no-tags "${shallow[@]}" "$url" "$ref" || die "$name: cannot fetch ${ref#*:} from $url"
    fi
    say "  checking out $commit in $QTB_REFS/$2"
    git -C "$dir" checkout --quiet --detach "$commit" -- ||
        die "$name: cannot check out commit $commit; the files in $dir are as they were"
    [ "$dir" = "$QTB_REFS/$2" ] || mv "$dir" "$QTB_REFS/$2"
}
fetch_sources() {
    local name clone _ commit voucher status=0
    while read -r name clone _ commit voucher _; do
        case $name in '' | '#'*) continue ;; esac
        (fetch_clone "$name" "$clone" "$commit" "$voucher" < /dev/null) || status=1
    done < "$QTB_QUBES_PINS"
    [ "$status" = 0 ] || return 1
    say "  verified by guest/agents/sources.sh:"
    # In a build directory of its own: the real one may belong to root.
    QTB_BUILD=$TMP/build "$SRC/guest/agents/sources.sh" check > "$TMP/sources" || return 1
    sed 's/^/  /' "$TMP/sources"
}

# ---- all of it -------------------------------------------------------------------------------
# Each part in a subshell, so that one that gives up does not stop the others.
# "set -e" is not in force in there: every command's status is looked at.
failed=()
say "== Linux $KERNEL_VERSION"
(fetch_kernel) || failed+=("Linux $KERNEL_VERSION")
say "== Tor Browser $TB_VERSION"
(fetch_browser) || failed+=("Tor Browser $TB_VERSION")
say "== Qubes sources, from $QTB_QUBES_PINS"
(fetch_sources) || failed+=("Qubes sources")
if [ ${#failed[@]} -gt 0 ]; then
    printf 'fetch.sh: NOT complete: %s\n' "${failed[@]}" >&2
    echo "fetch.sh: run it again to go on where it stopped" >&2
    exit 1
fi
say "All sources are in $QTB_DL and $QTB_REFS. Next:"
printf '    sudo QTB_BUILD=%q' "$QTB_BUILD"
[ "$QTB_DL" = "$QTB_BUILD/dl" ] || printf ' QTB_DL=%q' "$QTB_DL"
[ "$QTB_REFS" = "$QTB_BUILD/refs" ] || printf ' QTB_REFS=%q' "$QTB_REFS"
printf ' ./build.sh --check\n'
