#!/bin/bash
# Checks of ../sources.sh: that it accepts the pinned commits as they are, and
# stops on everything that is not one of them, properly signed. Works on
# clones and a build directory of its own below $QTB_BUILD/agents/sources-test;
# $QTB_REFS is only read. No root, no chroot. One check fetches a tag from
# github.com ("--offline" leaves it out).
set -euo pipefail
# shellcheck source-path=SCRIPTDIR source=../lib.sh
. "$(dirname "$0")/../lib.sh"

T=$AG_BUILD/sources-test
SOURCES=$AG_SRC/sources.sh
rm -rf "$T"
mkdir -p "$T"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
passed=0 failed=0
ok() { passed=$((passed + 1)); echo "ok   $1"; }
bad() { failed=$((failed + 1)); echo "FAIL $1"; sed 's/^/     | /' "$T/out"; }

# run ARG...: sources.sh on the clones of this test
run() { QTB_BUILD="$T/build" QTB_REFS="$T/refs" "$SOURCES" "$@" > "$T/out" 2>&1; }
accepts() { local what="$1"; shift; if run "$@"; then ok "$what"; else bad "$what"; fi; }
# refuses WHAT REGEX ARG...: it fails, with this message
refuses() {
    local what="$1" regex="$2"; shift 2
    if run "$@"; then bad "$what: accepted"
    elif ! grep -Eq "$regex" "$T/out"; then bad "$what: not because of /$regex/"
    else ok "$what"; fi
}
says() { if grep -Eq "$2" "$T/out"; then ok "$1"; else bad "$1: nothing matches /$2/"; fi; }

# clones: the five clones again, with their tags and nothing changed
clones() {
    rm -rf "$T/refs"
    while read -r _ clone _ commit _; do
        git init --quiet "$T/refs/$clone"
        git -C "$T/refs/$clone" fetch --quiet --depth 1 "file://$QTB_REFS/$clone" 'refs/tags/*:refs/tags/*'
        git -C "$T/refs/$clone" fetch --quiet --no-tags --depth 1 "file://$QTB_REFS/$clone" HEAD
        git -C "$T/refs/$clone" checkout --quiet --detach "$commit"
    done < <(grep -v '^#' "$AG_SRC/sources.txt")
}
vchan=$T/refs/guest-r43/qubes-core-vchan-xen
common=$T/refs/qubes-gui-common
vchan_commit=$(awk '$1 == "qubes-core-vchan-xen" { print $4 }' "$AG_SRC/sources.txt")
common_commit=$(awk '$1 == "qubes-gui-common" { print $4 }' "$AG_SRC/sources.txt")
marek=0064428F455451B3EBE78A7F063938BA42CFA724

# pins SED-EXPRESSION: a changed pin file, used until "unset QTB_QUBES_PINS"
pins() { sed -E "$1" "$AG_SRC/sources.txt" > "$T/pins"; export QTB_QUBES_PINS=$T/pins; }

clones
accepts "the five pinned sources" export "$T/export"
if [ "$(grep -c "signed tag .* $marek\$" "$T/out")" = 5 ]; then ok "all five by a signed tag"; else bad "all five by a signed tag"; fi
if [ "$(git -C "$vchan" archive "$vchan_commit" | tar -t | grep -vc '/$')" = "$(find "$T/export/qubes-core-vchan-xen" ! -type d | wc -l)" ] &&
    git -C "$vchan" archive "$vchan_commit" | tar -d -C "$T/export/qubes-core-vchan-xen" > "$T/out" 2>&1; then
    ok "exported files are those of the commit"
else
    bad "exported files are those of the commit"
fi

# --- the clone is not what is pinned ----------------------------------------------------
git -C "$vchan" -c user.name=t -c user.email=t@invalid commit --quiet --allow-empty -m other
refuses "clone at another commit" "is at commit [0-9a-f]{40}," check
says "the message says how to go on" 'Building other commits'
clones
echo "/* changed */" >> "$vchan/vchan/init.c"
accepts "changed work tree: only commits count" export "$T/export2"
if grep -rq "/\* changed \*/" "$T/export2/qubes-core-vchan-xen/vchan/init.c"; then
    bad "a change that is not committed stays out"
else
    ok "a change that is not committed stays out"
fi
rm -rf "$vchan"
refuses "clone missing" "missing reference clone" check
clones
# An object whose content does not have its name: what a manipulated clone
# looks like that still claims to be at the pinned commit. (A fetch as small
# as this one leaves its objects as single files, not in a pack.)
blob=$(git -C "$vchan" rev-parse HEAD:vchan/init.c)
other=$(git -C "$vchan" rev-parse HEAD:version)
chmod -R u+w "$vchan/.git/objects"
cp "$vchan/.git/objects/${other:0:2}/${other:2}" "$vchan/.git/objects/${blob:0:2}/${blob:2}"
refuses "file content exchanged inside the clone" "cannot fetch" check

# --- tags and signatures ----------------------------------------------------------------
clones
git -C "$vchan" tag -f v4.2.8 "$(git -C "$vchan" rev-parse HEAD)" > /dev/null
refuses "tag without a signature (lightweight)" "cat-file|another name|no valid signature" check
git -C "$vchan" -c user.name=t -c user.email=t@invalid tag -f -a -m unsigned v4.2.8 HEAD > /dev/null
refuses "tag without a signature (annotated)" "no valid signature of a Qubes developer on tag v4.2.8" check
# Signed, but by a key made for this test, once unknown and once pretending.
# (Not below $T: the path of gpg-agent's socket has a limit of 107 bytes.)
GNUPGHOME=$(mktemp -d)
export GNUPGHOME
trap 'gpgconf --kill gpg-agent; rm -rf "$GNUPGHOME"' EXIT
gpg --batch --quiet --passphrase '' --quick-gen-key 'Test <t@invalid>' ed25519 sign never 2> "$T/out"
stranger=$(gpg --batch --with-colons --list-keys | awk -F: '$1 == "fpr" { print $10; exit }')
git -C "$vchan" -c user.name=t -c user.email=t@invalid -c user.signingkey="$stranger" tag -f -s -m signed v4.2.8 HEAD > /dev/null
refuses "tag signed by a stranger" "no valid signature of a Qubes developer on tag v4.2.8" check
clones
# A good signature, but on a tag of another name (an older version, say).
tag=$(git -C "$common" rev-parse refs/tags/mm_f8237f66)
git -C "$common" update-ref refs/tags/renamed "$tag"
pins 's/tag:mm_f8237f66/tag:renamed/'
refuses "signed tag filed under another name" "the tag filed as renamed has another name" check
# The tag is good, but not on the commit that is pinned.
git -C "$common" -c user.name=t -c user.email=t@invalid commit --quiet --allow-empty -m other
pins "s/$common_commit/$(git -C "$common" rev-parse HEAD)/"
refuses "signed tag on another commit" "tag:mm_f8237f66 is on commit $common_commit" check
clones
# One changed byte in the signed part of a tag.
git -C "$common" cat-file tag mm_f8237f66 | sed 's/^tagger Marek/tagger Merek/' > "$T/tag"
git -C "$common" update-ref refs/tags/mm_f8237f66 "$(git -C "$common" hash-object -t tag -w "$T/tag")"
unset QTB_QUBES_PINS
refuses "tag changed after it was signed" "no valid signature of a Qubes developer on tag mm_f8237f66" check
clones
pins 's/tag:mm_f8237f66/commit/'
refuses "commit signed by somebody who is not a Qubes developer" "no valid signature of a Qubes developer on commit $common_commit" check
pins 's/tag:v4.2.8/commit/'
accepts "commit signed by a developer" check
says "recorded as such" "^qubes-core-vchan-xen .*commit $vchan_commit  signed commit $marek\$"

# --- building other commits -------------------------------------------------------------
git -C "$vchan" -c user.name=t -c user.email=t@invalid commit --quiet --allow-empty -m local
new=$(git -C "$vchan" rev-parse HEAD)
unset QTB_QUBES_PINS
run current && cp "$T/out" "$T/pins"
says "\"current\" prints a pin file of the clones" "^qubes-core-vchan-xen .* $new  commit\$"
export QTB_QUBES_PINS=$T/pins
refuses "unsigned commit pinned as signed" "no valid signature of a Qubes developer on commit $new" check
sed -i "s/$new  commit/$new  unsigned/" "$T/pins"
accepts "unsigned commit pinned as unsigned" export "$T/export3"
says "with a warning" "WARNING: qubes-core-vchan-xen: nobody vouches for commit $new"
says "and recorded as not verified" "commit $new  NOT VERIFIED"
echo "qubes-core-vchan-xen ../x main $new commit" > "$T/pins"
refuses "malformed pin" "not a line of the form" check
: > "$T/pins"
refuses "empty pin file" "lists no sources" check
unset QTB_QUBES_PINS

# --- keys -------------------------------------------------------------------------------
clones
cp -r "$AG_SRC" "$T/agents"
SOURCES=$T/agents/sources.sh
gpg --batch --armor --export "$stranger" > "$T/agents/keys/marmarek-qubes-code-signing-keys.asc"
refuses "developer's key exchanged" "is not the key $marek \(found: $stranger\)" check
cat "$AG_SRC/keys/marmarek-qubes-code-signing-keys.asc" >> "$T/agents/keys/marmarek-qubes-code-signing-keys.asc"
refuses "a second key in the developer's file" "is not the key $marek" check
sed -i "s/$marek/$stranger/" "$T/agents/sources.sh"
gpg --batch --armor --export "$stranger" > "$T/agents/keys/marmarek-qubes-code-signing-keys.asc"
refuses "key without the master key's certification" "is not certified by the Qubes Master Signing Key" check
# The master key is in the keyring, but only to certify. Its place is taken by
# the test's key, which certifies the developer's and signs a tag.
cp "$AG_SRC/sources.sh" "$T/agents/sources.sh"
sed -i "s/^MASTER_KEY=.*/MASTER_KEY=\"$stranger qubes-master-key.asc\"/" "$T/agents/sources.sh"
gpg --batch --armor --export "$stranger" > "$T/agents/keys/qubes-master-key.asc"
gpg --batch --quiet --import "$AG_SRC/keys/marmarek-qubes-code-signing-keys.asc"
gpg --batch --quiet --yes --quick-sign-key "$marek" > "$T/out" 2>&1
gpg --batch --armor --export "$marek" > "$T/agents/keys/marmarek-qubes-code-signing-keys.asc"
accepts "keys certified by another master key, where that one is wanted" check
git -C "$vchan" -c user.name=t -c user.email=t@invalid -c user.signingkey="$stranger" tag -f -s -m signed v4.2.8 HEAD > /dev/null
refuses "tag signed by the master key" "signed by $stranger, which is not one of the developers' keys" check
clones
accepts "the developer's own tag, again" check
# The same key after the master key has withdrawn its certification.
sleep 1                                 # gpg's times are whole seconds
gpg --batch --quiet --yes --quick-revoke-sig "$marek" "$stranger" > "$T/out" 2>&1
gpg --batch --armor --export "$marek" > "$T/agents/keys/marmarek-qubes-code-signing-keys.asc"
refuses "key whose certification was withdrawn" "is not certified by the Qubes Master Signing Key" check
# Another developer, who signs a tag and revokes the key later: gpg still finds
# the signature itself valid.
gpg --batch --quiet --passphrase '' --quick-gen-key 'Developer <d@invalid>' ed25519 sign never 2> "$T/out"
developer=$(gpg --batch --with-colons --list-keys 'Developer <d@invalid>' | awk -F: '$1 == "fpr" { print $10; exit }')
gpg --batch --quiet --yes --local-user "$stranger" --quick-sign-key "$developer" > "$T/out" 2>&1
sed -i "s/$marek/$developer/" "$T/agents/sources.sh"
gpg --batch --armor --export "$developer" > "$T/agents/keys/marmarek-qubes-code-signing-keys.asc"
pins 's/tag:v4.2.8/tag:local/; /^#/d; /vchan/!d'
git -C "$vchan" -c user.name=t -c user.email=t@invalid -c user.signingkey="$developer" tag -s -m signed local HEAD > /dev/null
accepts "tag signed by the developer who is wanted here" check
sed 's/^:-----/-----/' "$GNUPGHOME/openpgp-revocs.d/$developer.rev" | gpg --batch --quiet --import 2> "$T/out"
gpg --batch --armor --export "$developer" > "$T/agents/keys/marmarek-qubes-code-signing-keys.asc"
refuses "tag signed by a key that is revoked" "no valid signature of a Qubes developer on tag local" check
unset QTB_QUBES_PINS
SOURCES=$AG_SRC/sources.sh

# --- a shallow clone without tags -------------------------------------------------------
if [ "${1:-}" != --offline ]; then
    git -C "$vchan" tag -d v4.2.8 > /dev/null
    accepts "missing tag fetched from the origin" check
    says "and said so" "the clone has no tag v4.2.8, fetching it from https://github.com/QubesOS/qubes-core-vchan-xen"
fi

rm -rf "$T"
echo "SUMMARY passed=$passed failed=$failed"
[ "$failed" = 0 ]
