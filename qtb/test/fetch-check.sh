#!/bin/bash
# fetch-check.sh -- does fetch.sh fetch what build.sh wants, take nothing that
# it cannot verify, and continue where it stopped?
#
# fetch.sh runs in a copy of the files that it reads its pins from, in which
# the hash, the fingerprints and the commits are those of small stand-ins made
# here: archives signed with keys of this test, and two git repositories. They
# come from a web server on this machine (fetch-server.py) that can break off
# and that writes down what it was asked for. No request leaves the machine.
# As root, fetch.sh is run as user 65534: it must not need more.
#
# Not covered: the real addresses (only that they are asked for, through a
# proxy) and the real guest/agents/sources.sh, which has its own tests
# (guest/agents/tests/sources-test.sh). For those, run fetch.sh.
#
# Prints one line per check; exit status 0 only if all passed.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
for tool in curl git gpg gpgv xz python3 setpriv; do
    command -v "$tool" > /dev/null || { echo "fetch-check.sh: $tool not found" >&2; exit 1; }
done

# Not below $QTB_BUILD: an ordinary user may not get there, and the path of
# gpg-agent's socket has a limit of 107 bytes.
T=$(mktemp -d /tmp/qtb-fetch.XXXXXX)
server=
finish() {
    [ -z "$server" ] || kill "$server" 2> /dev/null || true
    GNUPGHOME=$T/gnupg gpgconf --kill gpg-agent || true
    rm -rf "${T:?}"
}
trap finish EXIT
chmod 755 "$T"
mkdir "$T/www" "$T/home" "$T/user"

pass=0 fail=0
ok() { pass=$((pass + 1)); echo "ok   $*"; }
bad() { fail=$((fail + 1)); echo "FAIL $*"; tail -n 15 "$T/log" | sed 's/^/     | /'; }
check() {   # check DESCRIPTION COMMAND...
    local what=$1
    shift
    if "$@"; then ok "$what"; else bad "$what"; fi
}

# ---- keys, archives, repositories ----------------------------------------------------------
export GNUPGHOME=$T/gnupg GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
mkdir -m 700 "$GNUPGHOME"
printf '%s\n' batch quiet no-auto-check-trustdb 'trust-model always' > "$GNUPGHOME/gpg.conf"
new_key() {   # new_key NAME: a primary key with a subkey that signs; prints the fingerprint
    local fpr
    gpg --passphrase '' --quick-gen-key "$1 <$1@invalid>" ed25519 cert never 2>> "$T/gpg.log"
    fpr=$(gpg --with-colons --list-keys "$1@invalid" | awk -F: '$1 == "fpr" { print $10; exit }')
    gpg --passphrase '' --quick-add-key "$fpr" ed25519 sign never 2>> "$T/gpg.log"
    printf '%s' "$fpr"
}
kernel_key=$(new_key kernel) browser_key=$(new_key browser) stranger=$(new_key stranger)
sign() { gpg --yes --armor --local-user "$1" --output "$3" --detach-sign "$2"; }   # sign KEY FILE SIGNATURE

kernel=$(grep -om 1 'linux-[0-9][0-9.]*\.tar' "$here/../kernel/build.sh")
browser=tor-browser-linux-x86_64-98.7.6.tar.xz
version=${kernel#linux-}
www_kernel=$T/www/kernel/v${version%%.*}.x www_browser=$T/www/dist/98.7.6
mkdir -p "$T/good" "$www_kernel" "$www_browser" "$T/www/archive/98.7.5"
head -c 400000 /dev/urandom > "$T/good/$kernel"
xz -k "$T/good/$kernel"
sign "$kernel_key" "$T/good/$kernel" "$T/good/$kernel.sign"
head -c 300000 /dev/urandom > "$T/good/$browser"
sign "$browser_key" "$T/good/$browser" "$T/good/$browser.asc"
gpg --export "$browser_key" > "$T/good/key"

commit() {   # commit REPOSITORY FILE TEXT: prints the new commit's name
    printf '%s\n' "$3" > "$T/www/git/$1/$2"
    git -C "$T/www/git/$1" add "$2"
    git -C "$T/www/git/$1" -c user.name=t -c user.email=t@invalid commit --quiet -m "$3"
    git -C "$T/www/git/$1" rev-parse HEAD
}
tag() { git -C "$T/www/git/$1" -c user.name=t -c user.email=t@invalid tag -a -m "$2" "$2"; }   # tag REPOSITORY NAME
for repo in one two; do git init --quiet -b main "$T/www/git/$repo"; done
commit one file first > /dev/null
one=$(commit one file second)
tag one v1
two=$(commit two file second)

# ---- the source tree -------------------------------------------------------------------------
S=$T/src
mkdir -p "$S/kernel/keys" "$S/guest/rootfs/lib" "$S/guest/rootfs/steps" "$S/guest/agents"
cp "$here/../fetch.sh" "$here/../build.sh" "$S/"
sed "s/^\(KSRC_SHA256=.*:-\)[0-9a-f]*/\1$(sha256sum < "$T/good/$kernel.xz" | cut -d' ' -f1)/; s/^\(KSRC_KEY_FPR=\).*/\1$kernel_key/" \
    "$here/../kernel/build.sh" > "$S/kernel/build.sh"
gpg --armor --export "$kernel_key" > "$S/kernel/keys/kernel-stable-release.asc"
cp "$here/../guest/rootfs/lib/common.sh" "$S/guest/rootfs/lib/"
sed "s/^\(TB_KEY_FPR=\).*/\1$browser_key/" "$here/../guest/rootfs/steps/20-tb-install.sh" > "$S/guest/rootfs/steps/20-tb-install.sh"
pins() {   # pins COMMIT-OF-ONE TAG
    printf '%s\n' '# name clone branch commit voucher' "one sub/one main $1 tag:$2" "two two main $two commit" \
        > "$S/guest/agents/sources.txt"
}
pins "$one" v1
# Writes down what it finds in the clones, and fails when told to.
cat > "$S/guest/agents/sources.sh" <<'STUB'
#!/bin/bash
set -eu
[ -z "${STUB_FAIL:-}" ] || { echo "stand-in: no valid signature" >&2; exit 1; }
mkdir -p "$QTB_BUILD/agents/git"
for clone in sub/one two; do
    echo "$1 $clone $(git -C "$QTB_REFS/$clone" rev-parse HEAD) $(git -C "$QTB_REFS/$clone" tag)"
done
STUB
chmod 755 "$S/guest/agents/sources.sh"
chmod -R a+rX "$S" "$T/www"

python3 -I "$here/fetch-server.py" "$T" 2> "$T/server.log" &
server=$!
for _ in $(seq 100); do [ ! -s "$T/port" ] || break; sleep 0.1; done
base=http://127.0.0.1:$(cat "$T/port")

# ---- running it ----------------------------------------------------------------------------------
as_user=()
if [ "$(id -u)" = 0 ]; then
    as_user=(setpriv --reuid 65534 --regid 65534 --clear-groups)
    chown -R 65534:65534 "$T/home" "$T/user"
fi
# git wants to know the owner of a repository; those of the server are root's.
git config --file "$T/home/.gitconfig" safe.directory '*'
B=$T/user/build
DL=$B/dl REFS=$B/refs
in_tree() {   # in_tree PROGRAM ARGUMENTS [VAR=value...]: status in $rc, output in $T/log, requests in $T/requests
    local program=$1 arguments
    read -ra arguments <<< "$2"
    shift 2
    : > "$T/requests"
    rc=0
    "${as_user[@]}" env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin HOME="$T/home" QTB_BUILD="$B" QTB_TB_VERSION=98.7.6 \
        QTB_KERNEL_URL="$base/kernel" QTB_TOR_URL="$base/dist" QTB_TOR_ARCHIVE_URL="$base/archive" \
        QTB_TOR_KEY_URL="$base/key?l=x" QTB_QUBES_URL="file://$T/www/git" GIT_CONFIG_NOSYSTEM=1 "$@" \
        "$S/$program" "${arguments[@]}" > "$T/log" 2>&1 < /dev/null || rc=$?
}
fetch() { in_tree fetch.sh '' "$@"; }
# The files that fetch.sh made belong to its user; what the test changes in
# them must belong to that user, too.
as_owner() { "${as_user[@]}" env HOME="$T/home" GIT_CONFIG_GLOBAL="$T/home/.gitconfig" "$@"; }
gone() {   # gone PATH...: remove these below the build directory of this test
    local path
    for path in "$@"; do rm -rf "${B:?}/${path:?}"; done
}
fresh() {   # nothing fetched yet, and the server has the right files
    gone dl refs
    as_owner mkdir -p "$DL"
    cp "$T/good/$kernel.xz" "$T/good/$kernel.sign" "$www_kernel/"
    cp "$T/good/$browser" "$T/good/$browser.asc" "$www_browser/"
    cp "$T/good/key" "$T/www/key"
}
have() { as_owner tee "$DL/$1" > /dev/null; }        # have FILE: its content comes from standard input
damage() { printf damaged | dd of="$1" bs=1 seek=5000 conv=notrunc status=none; }

said() { grep -qF -- "$1" "$T/log"; }
asked() { grep -qF -- "$1" "$T/requests"; }
silent() { [ ! -s "$T/requests" ]; }
same() { cmp -s "$DL/$1" "$T/good/${2:-$1}"; }       # same FILE: is it the good one?
none() { [ ! -e "$DL/$1" ] && [ ! -e "$DL/$1.part" ]; }
all_there() { same "$kernel.xz" && same "$kernel.sign" && same "$browser" && same "$browser.asc"; }
in_keybox() {   # the primary keys in the file that the build uses
    gpg --with-colons --no-default-keyring --keyring "$DL/gnupg/pubring.kbx" --list-keys |
        awk -F: '$1 == "pub" { p = 1 } $1 == "fpr" && p { print $10; p = 0 }'
}
in_clone() { git -c safe.directory='*' -C "$REFS/$1" "${@:2}"; }

# ---- into an empty directory -------------------------------------------------------------------
fresh
gone dl
fetch
check "everything: succeeds" test "$rc" = 0
check "everything: archives and signatures are the server's" all_there
check "everything: the browser's key, alone in its file" test "$(in_keybox)" = "$browser_key"
check "everything: one clone at its commit" test "$(in_clone sub/one rev-parse HEAD)" = "$one"
check "everything: the other one too" test "$(in_clone two rev-parse HEAD)" = "$two"
check "everything: the clones went through sources.sh, with the tag" said "check sub/one $one v1"
check "everything: says what it fetched, with its hash" said "$(sha256sum < "$T/good/$browser" | cut -d' ' -f1)"
check "everything: names the next command" said "sudo QTB_BUILD=$B ./build.sh --check"
check "everything: no partial file is left" test -z "$(find "$B" -name '*.part')"
in_tree build.sh '--check kernel agents tb'
check "\"build.sh --check\" finds all that these steps need" test "$rc" = 0

# ---- again ---------------------------------------------------------------------------------------
fetch
check "again: succeeds" test "$rc" = 0
check "again: asks for nothing" silent
fetch STUB_FAIL=1
check "a source that sources.sh refuses: status 1" test "$rc" = 1
check "a source that sources.sh refuses: named" said "NOT complete: Qubes sources"

# ---- incomplete and damaged files -----------------------------------------------------------------
fresh
head -c 100000 "$T/good/$kernel.xz" | have "$kernel.xz.part"
head -c 100000 "$T/good/$browser" | have "$browser"
fetch
check "a .part file: succeeds" test "$rc" = 0
check "a .part file: is continued" asked "$kernel.xz bytes=100000-"
check "an incomplete file without the ending: is continued" asked "$browser bytes=100000-"
check "both are whole then" all_there
damage "$DL/$kernel.xz"
gone "dl/$browser"
head -c 100000 "$T/good/$browser" | have "$browser.part"
damage "$DL/$browser.part"
fetch
check "a damaged file: noticed" said "$kernel.xz is there but fails its check"
check "a damaged file: replaced" same "$kernel.xz"
check "a damaged .part file: fetched again from the start" same "$browser"
gone "dl/$kernel.xz" "dl/$browser"
cat "$T/good/$kernel.xz" "$T/good/$browser" | have "$kernel.xz.part"
have "$browser.part" < "$T/good/$browser"
fetch
check "a .part file that is too long: replaced" same "$kernel.xz"
check "a .part file that is complete: taken" same "$browser"
check "a .part file that is complete: not fetched again" test "$(grep -cE "$browser( |\$)" "$T/requests")" = 1
sed 's/^iH/iJ/' "$T/good/$browser.asc" | have "$browser.asc"
gone "dl/$kernel.sign"
fetch
check "a bad and a missing signature: succeeds" test "$rc" = 0
check "a bad and a missing signature: replaced" all_there
check "a bad and a missing signature: the archives are not fetched again" \
    test "$(grep -cE "($kernel.xz|$browser)( |\$)" "$T/requests")" = 0
echo damaged | have gnupg/pubring.kbx
fetch
check "a damaged key file: replaced" test "$(in_keybox)" = "$browser_key"
fresh
echo 100000 > "$T/cut"
fetch
check "a connection that breaks: succeeds" test "$rc" = 0
check "a connection that breaks: goes on where it broke" asked "$kernel.xz bytes=100000-"
check "a connection that breaks: the file is right" same "$kernel.xz"
fresh
head -c 100000 "$T/good/$kernel.xz" | have "$kernel.xz.part"
touch "$T/no-ranges"
fetch
rm "${T:?}/no-ranges"
check "a server without ranges: succeeds" test "$rc" = 0
check "a server without ranges: the file is right" same "$kernel.xz"

# ---- what must not be accepted ----------------------------------------------------------------------
fresh
xz -c "$T/good/$browser" > "$www_kernel/$kernel.xz"
sign "$kernel_key" "$T/good/$browser" "$www_kernel/$kernel.sign"
fetch
check "another kernel, properly signed: status 1" test "$rc" = 1
check "another kernel, properly signed: not kept" none "$kernel.xz"
check "another kernel, properly signed: named" said "NOT complete: Linux"
check "another kernel, properly signed: the rest is fetched all the same" same "$browser"
fresh
sign "$stranger" "$T/good/$kernel" "$www_kernel/$kernel.sign"
fetch
check "the kernel signed by a stranger: status 1" test "$rc" = 1
check "the kernel signed by a stranger: not kept" none "$kernel.xz"
fresh
sign "$stranger" "$T/good/$browser" "$www_browser/$browser.asc"
gpg --export "$browser_key" "$stranger" > "$T/www/key"
fetch
check "a browser signed by a stranger whose key comes along: status 1" test "$rc" = 1
check "a browser signed by a stranger whose key comes along: not kept" none "$browser"
check "a browser signed by a stranger whose key comes along: nor its signature" none "$browser.asc"
fresh
gpg --export "$browser_key" "$stranger" > "$T/www/key"
fetch
check "a second key in the key's file: succeeds" test "$rc" = 0
check "a second key in the key's file: left out" test "$(in_keybox)" = "$browser_key"
fresh
gpg --export "$stranger" > "$T/www/key"
fetch
check "another key in its place: status 1" test "$rc" = 1
check "another key in its place: named" said "is not the key $browser_key"
check "another key in its place: not kept" none gnupg/pubring.kbx
fresh
fetch
echo '<html>please log in</html>' > "$www_kernel/$kernel.sign"
gone "dl/$kernel.sign"
fetch
check "a page in place of a signature: status 1" test "$rc" = 1
check "a page in place of a signature: the good archive stays" same "$kernel.xz"

# ---- a browser that is no longer current -------------------------------------------------------------
old=${browser/98.7.6/98.7.5}
fresh
cp "$T/good/$browser" "$T/www/archive/98.7.5/$old"
cp "$T/good/$browser.asc" "$T/www/archive/98.7.5/$old.asc"
fetch QTB_TB_VERSION=98.7.5
check "an old browser: succeeds" test "$rc" = 0
check "an old browser: is the archive's" same "$old" "$browser"
check "an old browser: with a warning" said "WARNING: Tor Browser 98.7.5 is not at $base/dist"
check "an old browser: says where the version is set" said "guest/rootfs/lib/common.sh"
fetch QTB_TB_VERSION=1.2.3
check "a browser that is nowhere: status 1" test "$rc" = 1
check "a browser that is nowhere: the archive was asked" asked "/archive/1.2.3/tor-browser-linux-x86_64-1.2.3.tar.xz.asc"
check "a browser that is nowhere: named" said "NOT complete: Tor Browser 1.2.3"

# ---- clones ---------------------------------------------------------------------------------------------
fresh
fetch
third=$(commit one file third)
tag one v2
pins "$third" v2
fetch
check "a new commit is pinned: succeeds" test "$rc" = 0
check "a new commit is pinned: checked out" test "$(in_clone sub/one rev-parse HEAD)" = "$third"
pins "$one" v1
echo mine | as_owner tee "$REFS/sub/one/file" > /dev/null
fetch
check "a changed file in the way: status 1" test "$rc" = 1
check "a changed file in the way: kept" grep -qx mine "$REFS/sub/one/file"
check "a changed file in the way: named" said "one: cannot check out commit $one"
gone refs/sub/one
as_owner git clone --quiet --no-tags "file://$T/www/git/one" "$REFS/sub/one"
fetch
check "a complete clone of the user's: the commit and its tag" said "check sub/one $one v1"
check "a complete clone of the user's: keeps its history" test "$(in_clone sub/one rev-list --count main)" = 3
gone refs/sub/one
as_owner mkdir -p "$REFS/sub/one.part/.git/objects"
fetch
check "a clone that broke off: begun again" test "$(in_clone sub/one rev-parse HEAD)" = "$one"
gone refs/two
as_owner mkdir "$REFS/two"
fetch
check "a directory that is no clone: status 1" test "$rc" = 1
check "a directory that is no clone: named" said "$REFS/two is there, but it is not a git clone"
gone refs/two refs/sub/one
pins "$one" v7
fetch
check "a tag that does not exist: status 1" test "$rc" = 1
check "a tag that does not exist: named" said "one: cannot fetch refs/tags/v7"
check "a tag that does not exist: no clone under the final name" test ! -e "$REFS/sub/one"
check "a tag that does not exist: the other clone is fetched" test "$(in_clone two rev-parse HEAD)" = "$two"
pins "$one" v1

# ---- the network ----------------------------------------------------------------------------------------
# The addresses it goes to when nobody says otherwise, and that it goes there
# through the proxy. The proxy refuses, so nothing is reached.
fresh
fetch https_proxy="$base" QTB_KERNEL_URL='' QTB_TOR_KEY_URL='' QTB_QUBES_URL=''
check "through https_proxy, which refuses: status 1" test "$rc" = 1
for host in cdn.kernel.org openpgpkey.torproject.org github.com; do
    check "through https_proxy: $host" asked "CONNECT $host:443"
done
fetch https_proxy="$base" QTB_TOR_URL=''
check "through https_proxy: dist.torproject.org" asked "CONNECT dist.torproject.org:443"
fetch https_proxy="$base" QTB_TOR_ARCHIVE_URL='' QTB_TB_VERSION=1.2.3
check "through https_proxy: archive.torproject.org" asked "CONNECT archive.torproject.org:443"
in_tree fetch.sh --no-such-option
check "unknown argument: refused" said "unknown argument --no-such-option"
check "unknown argument: nothing is asked for" silent

echo "SUMMARY passed=$pass failed=$fail"
[ "$fail" = 0 ]
