#!/bin/bash
# The Qubes sources of this component: the pinned commits (sources.txt) and
# the signatures that vouch for them. README.md, "Sources and signatures".
#
#   ./sources.sh check        verify everything; one line per source on stdout
#   ./sources.sh export DIR   the same, and write each source to DIR/<name>
#   ./sources.sh current      no check: print what the clones have checked out,
#                             in the form of sources.txt
#
#   QTB_QUBES_PINS=FILE       use FILE instead of sources.txt, to build other
#                             commits
#
# A clone below $QTB_REFS has to have the pinned commit checked out. It is only
# read: tag and commit are fetched from it into an empty repository in
# $QTB_BUILD/agents/git, where git computes the name of every object from its
# content. A tag the clone does not have (a shallow one, or one made without
# tags) is fetched from github.com/QubesOS. Needs git and gpg.
set -euo pipefail
# shellcheck source-path=SCRIPTDIR source=lib.sh
. "$(dirname "$0")/lib.sh"

: "${QTB_QUBES_PINS:=$AG_SRC/sources.txt}"
ORIGIN=https://github.com/QubesOS
KEYS=$AG_SRC/keys

# The Qubes Master Signing Key, and the developers whose signature counts:
# fingerprint of the primary key and file in keys/.
MASTER_KEY="427F11FD0FAA4B080123F01CDDFA1A3E36879494 qubes-master-key.asc"
DEVELOPER_KEYS=(
    "0064428F455451B3EBE78A7F063938BA42CFA724 marmarek-qubes-code-signing-keys.asc"
)

usage() { sed -n '2,/^set -euo/{/^set -euo/d;s/^# \{0,1\}//;p}' "$0" >&2; exit 2; }

# pins: the lines of the pin file as "name|clone|branch|commit|voucher"
pins() {
    local name clone branch commit voucher rest
    while read -r name clone branch commit voucher rest; do
        case $name in '' | '#'*) continue ;; esac
        [[ $name =~ ^[a-z0-9-]+$ && $clone =~ ^[A-Za-z0-9_-]+(/[A-Za-z0-9_-]+)*$ &&
           $commit =~ ^[0-9a-f]{40}$ && $voucher =~ ^(tag:[A-Za-z0-9][A-Za-z0-9._-]*|commit|unsigned)$ && -z $rest ]] ||
            die "$QTB_QUBES_PINS: not a line of the form \"name clone branch commit voucher\": $name $clone $branch $commit $voucher $rest"
        printf '%s|%s|%s|%s|%s\n' "$name" "$clone" "$branch" "$commit" "$voucher"
    done < "$QTB_QUBES_PINS"
}

# own ARG...: git on the repository made here, without the settings of the
# user or the machine (another gpg.program would decide what is verified)
own() {
    GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_COUNT=0 \
        git --git-dir="$REPO" -c gpg.format=openpgp -c gpg.program=gpg "$@"
}

# import_key FINGERPRINT FILE: the file must hold this one key and no other
import_key() {
    local found
    found=$(gpg --batch --quiet --with-colons --show-keys "$KEYS/$2" | awk -F: '$1 == "pub" { p = 1 } $1 == "fpr" && p { print $10; p = 0 }')
    [ "$found" = "$1" ] || die "keys/$2 is not the key $1 (found: ${found:-none})"
    # Public keys only: no agent is needed, and the gpg package does not bring
    # one. Without the option an import fails on a machine that has none.
    gpg --batch --quiet --no-autostart --import "$KEYS/$2"
}

# import_keys: a keyring of the shipped keys and nothing else. Each
# developer's key has to be certified by the master key.
import_keys() {
    local fpr file master=${MASTER_KEY% *}
    export GNUPGHOME="$TMP/gnupg"
    mkdir -m 0700 "$GNUPGHOME"
    # shellcheck disable=SC2086  # two words
    import_key $MASTER_KEY
    for entry in "${DEVELOPER_KEYS[@]}"; do
        read -r fpr file <<< "$entry"
        import_key "$fpr" "$file"
        # "sig:!:" is a certification whose signature gpg has verified,
        # "rev:!:" the withdrawal of one; field 13 is the full fingerprint of
        # the key that made it, field 6 the time. The later one counts.
        gpg --batch --quiet --with-colons --check-sigs "$fpr" |
            awk -F: -v m="$master" '$2 == "!" && $13 == m && $6 > at[$1] { at[$1] = $6 }
                END { exit !(at["sig"] + 0 > at["rev"] + 0) }' ||
            die "keys/$file is not certified by the Qubes Master Signing Key"
    done
}

# signer KIND OBJECT: verify the signature of a tag or commit; print the
# fingerprint of the developer who made it, fail if it is nobody known here.
signer() {
    local status fpr
    # git exits with 0 only for a good signature; which key made it is read
    # from gpg's status lines. An object with more than one signature is not
    # something Qubes developers make.
    status=$(own "verify-$1" --raw "$2" 2>&1) || { printf '%s\n' "$status" >&2; return 1; }
    if [ "$(grep -c '^\[GNUPG:\] NEWSIG' <<< "$status")" != 1 ] ||
        [ "$(grep -c '^\[GNUPG:\] GOODSIG ' <<< "$status")" != 1 ]; then
        printf '%s\n' "$status" >&2
        return 1
    fi
    fpr=$(awk '$1 == "[GNUPG:]" && $2 == "VALIDSIG" { print $NF }' <<< "$status")
    for entry in "${DEVELOPER_KEYS[@]}"; do
        [ "${entry% *}" != "$fpr" ] || { printf '%s' "$fpr"; return 0; }
    done
    echo "signed by $fpr, which is not one of the developers' keys" >&2
    return 1
}

# fetch NAME CLONE VOUCHER: make $REPO, with the voucher's tag or else the
# clone's HEAD as refs/qtb/pinned.
fetch() {
    local name="$1" from="file://$QTB_REFS/$2" ref=HEAD
    rm -rf "$REPO"
    git init --quiet --bare "$REPO"
    if [[ $3 = tag:* ]]; then
        ref=refs/tags/${3#tag:}
        if [ -z "$(git ls-remote "$from" "$ref")" ]; then
            log "$name: the clone has no tag ${3#tag:}, fetching it from $ORIGIN/$name"
            from=$ORIGIN/$name
        fi
    fi
    git --git-dir="$REPO" fetch --quiet --no-tags --depth 1 "$from" "+$ref:refs/qtb/pinned" ||
        die "$name: cannot fetch $ref from $from"
}

verify() {
    local name="$1" clone="$2" branch="$3" commit="$4" voucher="$5" head got by tag
    [ -e "$QTB_REFS/$clone/.git" ] || die "missing reference clone $QTB_REFS/$clone"
    head=$(git -C "$QTB_REFS/$clone" rev-parse HEAD)
    [ "$head" = "$commit" ] || die "$name: the clone $QTB_REFS/$clone is at commit $head,
    the pinned one is $commit.
    Check that one out, or see \"Building other commits\" in guest/agents/README.md."
    REPO=$AG_BUILD/git/$name.git
    fetch "$name" "$clone" "$voucher"
    got=$(own rev-parse "refs/qtb/pinned^{commit}")
    [ "$got" = "$commit" ] || die "$name: $voucher is on commit $got, the pinned one is $commit"
    case $voucher in
    tag:*)
        # What is signed is the name inside the tag, not the one it is filed
        # under.
        tag=${voucher#tag:}
        [ "$(own cat-file tag refs/qtb/pinned | sed -n '1,/^$/s/^tag //p')" = "$tag" ] ||
            die "$name: the tag filed as $tag has another name"
        by=$(signer tag refs/qtb/pinned) || die "$name: no valid signature of a Qubes developer on tag $tag"
        by="signed tag $tag $by" ;;
    commit)
        by=$(signer commit "$commit") || die "$name: no valid signature of a Qubes developer on commit $commit"
        by="signed commit $by" ;;
    unsigned)
        by="NOT VERIFIED (pinned as unsigned)"
        log "WARNING: $name: nobody vouches for commit $commit, $QTB_QUBES_PINS says to use it all the same" ;;
    esac
    printf '%-24s %-10s version %-8s commit %s  %s\n' "$name" "$branch" "$(own show "$commit:version")" "$commit" "$by"
}

current() {
    local name clone branch commit voucher tag
    while IFS='|' read -r name clone branch commit voucher; do
        commit=$(git -C "$QTB_REFS/$clone" rev-parse HEAD)
        tag=$(git -C "$QTB_REFS/$clone" tag --points-at HEAD | head -n 1)
        printf '%-23s %-31s %-11s %s  %s\n' "$name" "$clone" "$branch" "$commit" "${tag:+tag:}${tag:-commit}"
    done <<< "$PINS"
}

case "${1:-}" in
    check | current) [ $# = 1 ] || usage ;;
    export) [ $# = 2 ] || usage ;;
    *) usage ;;
esac
[ -r "$QTB_QUBES_PINS" ] || die "cannot read $QTB_QUBES_PINS"
PINS=$(pins)
[ -n "$PINS" ] || die "$QTB_QUBES_PINS lists no sources"
if [ "$1" = current ]; then current; exit; fi

for tool in git gpg; do command -v "$tool" > /dev/null || die "$tool not found"; done
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
import_keys
mkdir -p "$AG_BUILD/git"
while IFS='|' read -r name clone branch commit voucher; do
    verify "$name" "$clone" "$branch" "$commit" "$voucher"
    [ "$1" = export ] || continue
    mkdir -p "$2/$name"
    own archive --format=tar "$commit" | tar -x -C "$2/$name"
done <<< "$PINS"
