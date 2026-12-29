#!/bin/bash
# build-check.sh -- does the top-level build.sh run the right scripts in the
# right order, and does it stop, loudly, at the first one that fails?
#
# build.sh runs here in a tree in which every component's script is replaced
# by a stand-in that writes down how it was called, and fails when told to.
# Nothing is built. The commands build.sh looks for on the machine must
# exist (see "build.sh --check"); downloads are empty files, the clones git
# repositories with one empty commit.
#
# Prints one line per check; exit status 0 only if all passed.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
: "${QTB_BUILD:=$HOME/.cache/qtb-build}"
T=$QTB_BUILD/test/build-check
rm -rf "${T:?}"
mkdir -p "$T/src"

pass=0 fail=0
ok() { pass=$((pass + 1)); echo "ok   $*"; }
bad() { fail=$((fail + 1)); echo "FAIL $*"; }
check() {   # check DESCRIPTION COMMAND...
    local what=$1
    shift
    if "$@"; then ok "$what"; else bad "$what"; fi
}

# ---- the tree of stand-ins ----------------------------------------------------------------
cp "$here/../build.sh" "$T/src/build.sh"
for script in kernel/build.sh guest/agents/mkchroot.sh guest/agents/build.sh guest/init/build.sh \
              guest/socks/build.sh guest/rootfs/build.sh guest/rootfs/tests/image-check.sh \
              test/image-contract.sh dom0/mkdist.sh; do
    mkdir -p "$T/src/$(dirname "$script")"
    cat > "$T/src/$script" <<STUB
#!/bin/bash
aliases=
[ "\${QTB_ONION_ALIASES:-1}" = 1 ] || aliases=" (aliases \$QTB_ONION_ALIASES)"
echo "$script\${*:+ \$*}\${QTB_LEAN:+ (lean)}\$aliases" >> "$T/calls"
echo "output of $script"
case " \${STUB_FAIL:-} " in *" $script\${1:+:\$1} "* | *" $script "*) echo "stand-in fails" >&2; exit 7 ;; esac
STUB
    chmod 755 "$T/src/$script"
done
mkdir -p "$T/src/guest/rootfs/lib" "$T/dl/gnupg" "$T/build/out" "$T/build/dist"
# shellcheck disable=SC2016  # expanded when build.sh reads the file
echo 'TB_TARBALL=$QTB_DL/tor-browser.tar.xz' > "$T/src/guest/rootfs/lib/common.sh"
echo '# unpacks $QTB_DL/linux-1.2.3.tar.xz' >> "$T/src/kernel/build.sh"
touch "$T/dl/linux-1.2.3.tar.xz" "$T/dl/linux-1.2.3.tar.sign" "$T/dl/tor-browser.tar.xz" \
    "$T/dl/tor-browser.tar.xz.asc" "$T/dl/gnupg/pubring.kbx" "$T/keyring.gpg"
# Two clones, one of them in a subdirectory, and the list that pins them.
PINS=$T/src/guest/agents/sources.txt
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
commit() {   # commit CLONE: a new empty commit in it; prints its name
    git -C "$T/refs/$1" -c user.name=qtb -c user.email=qtb@localhost commit --quiet --allow-empty -m "$RANDOM$RANDOM"
    git -C "$T/refs/$1" rev-parse HEAD
}
echo '# name clone branch commit voucher' > "$PINS"
for repo in guest-r43/one two; do
    git init --quiet "$T/refs/$repo"
    printf '%s %s main %s tag:v1\n' "${repo##*/}" "$repo" "$(commit "$repo")" >> "$PINS"
done
pinned_one=$(awk '$1 == "one" { print $4 }' "$PINS")
mkdir "$T/cgroup"
touch "$T/cgroup/cgroup.controllers"
echo image > "$T/build/out/qtb-root.img"

build() {   # build [VAR=value...] [--] ARGS...: build.sh in that tree; status in $rc, output in $T/log
    local vars=()
    while [[ ${1:-} == *=* ]]; do vars+=("$1"); shift; done
    : > "$T/calls"
    rc=0
    env QTB_BUILD="$T/build" QTB_DL="$T/dl" QTB_REFS="$T/refs" QTB_KEYRING="$T/keyring.gpg" \
        QTB_DEBIAN_KEYRING="$T/keyring.gpg" QTB_LEAN='' QTB_ONION_ALIASES='' QTB_QUBES_PINS='' \
        QTB_CGROUP2="$T/cgroup" KSRC_TARBALL='' KSRC_SIGN='' "${vars[@]}" \
        "$T/src/build.sh" "$@" > "$T/log" 2>&1 || rc=$?
}
called() { diff "$T/calls" - > "$T/diff" || { sed 's/^/     /' "$T/diff"; return 1; }; }
said() { grep -qF -- "$1" "$T/log"; }
silent() { [ ! -s "$T/calls" ]; }

dist_calls() {   # dist_calls SUFFIX NOTE
    echo "guest/rootfs/tests/image-check.sh$2"
    echo "test/image-contract.sh $T/build/out/qtb-root$1.img$2"
    echo "dom0/mkdist.sh --image $T/build/out/qtb-root$1.img --out $T/build/dist$1$2"
}

# ---- order and selection --------------------------------------------------------------------
build
check "everything: succeeds" test "$rc" = 0
check "everything: in dependency order" called <<EXPECTED
kernel/build.sh prod
guest/agents/mkchroot.sh
guest/agents/build.sh
guest/init/build.sh
guest/socks/build.sh static
$(printf 'guest/rootfs/build.sh %s\n' pool tb trace base seed stage image prefetch)
$(dist_calls "" "")
EXPECTED
check "the summary has the image with its hash" said "$(sha256sum < "$T/build/out/qtb-root.img" | cut -d' ' -f1)"
check "the summary says what does not exist" said "not built"
check "a step's output is kept" grep -q "output of guest/init/build.sh" "$T/build/logs/build/init.log"
build dist init image init
check "single steps: sorted, each once" called <<EXPECTED
guest/init/build.sh
guest/rootfs/build.sh image
$(dist_calls "" "")
EXPECTED
build --from stage
check "--from: that step and the rest" called <<EXPECTED
$(printf 'guest/rootfs/build.sh %s\n' stage image prefetch)
$(dist_calls "" "")
EXPECTED
build QTB_LEAN=1 base image dist
check "QTB_LEAN=1: lean stages, lean image, a bundle of its own" called <<EXPECTED
$(printf 'guest/rootfs/build.sh %s (lean)\n' base image)
$(dist_calls "-lean" " (lean)")
EXPECTED
build QTB_LEAN=0 image
check "QTB_LEAN=0 is the default image" called <<< "guest/rootfs/build.sh image"

# ---- failures ----------------------------------------------------------------------------------
build STUB_FAIL=guest/socks/build.sh
check "a failing step: its exit status" test "$rc" = 7
check "a failing step: nothing after it runs" test "$(tail -n 1 "$T/calls")" = "guest/socks/build.sh static"
check "a failing step: named" said "step socks FAILED with status 7"
check "a failing step: the steps that were not run are named" \
    said "not run: pool tb trace base seed stage image prefetch dist"
if said "== summary"; then bad "a failing step: no summary"; else ok "a failing step: no summary"; fi
for script in guest/rootfs/tests/image-check.sh test/image-contract.sh; do
    build STUB_FAIL="$script" dist
    check "$script fails: the run fails" test "$rc" = 7
    check "$script fails: no bundle is written" test "$(tail -n 1 "$T/calls" | cut -d' ' -f1)" = "$script"
done
build STUB_FAIL=dom0/mkdist.sh dist
check "the last command of the last step fails: the run fails" test "$rc" = 7

# ---- refusals -----------------------------------------------------------------------------------
build QTB_REFS="$T/no-refs" QTB_DL="$T/no-dl"
check "missing sources: refused" test "$rc" = 1
check "missing sources: nothing runs" silent
check "missing sources: every clone is named" said "git clone $T/no-refs/two"
check "missing sources: with the commit it needs" said "git clone $T/no-refs/guest-r43/one (branch main, commit $pinned_one)"
check "missing sources: the browser's signature too" said "file $T/no-dl/tor-browser.tar.xz.asc"
check "missing sources: the kernel archive too, by its full name" said "file $T/no-dl/linux-1.2.3.tar.xz"
check "missing sources: what downloads them" said "./fetch.sh"
rm "$T/dl/linux-1.2.3.tar.sign"
build kernel
check "a kernel archive without its signature: refused" test "$rc" = 1
check "a kernel archive without its signature: named" said "file $T/dl/linux-1.2.3.tar.sign"
mkdir -p "$T/kernel/linux"
touch "$T/kernel/linux/Makefile"
build kernel
check "a kernel tree that is unpacked already: no archive needed" test "$rc" = 0
rm -r "$T/kernel"
touch "$T/dl/linux-1.2.3.tar.sign"
moved_one=$(commit guest-r43/one)
build agents
check "a clone at another commit: refused" test "$rc" = 1
check "a clone at another commit: nothing runs" silent
check "a clone at another commit: both commits are named" \
    said "commit $pinned_one in $T/refs/guest-r43/one (checked out: $moved_one)"
sed "s/$pinned_one/$moved_one/" "$PINS" > "$T/other-pins"
build QTB_QUBES_PINS="$T/other-pins" agents
check "QTB_QUBES_PINS: another list of commits" test "$rc" = 0
git -C "$T/refs/guest-r43/one" checkout --quiet "$pinned_one"
build QTB_CGROUP2="$T/no-cgroup" trace
check "no cgroup version 2: refused" test "$rc" = 1
check "no cgroup version 2: named" said "cgroup version 2 at $T/no-cgroup"
build QTB_REFS="$T/no-refs" QTB_DL="$T/no-dl" init
check "sources that the step does not need are not asked for" test "$rc" = 0
mkdir "$T/bin"
for tool in bash dirname uname grep sort tr sed cat id env; do ln -s "$(command -v "$tool")" "$T/bin/$tool"; done
build PATH="$T/bin" init socks
check "missing commands: refused" test "$rc" = 1
check "missing commands: nothing runs" silent
check "missing commands: the package is named" said "command musl-gcc (package musl-tools)"
if said "./fetch.sh"; then bad "missing commands only: no word of downloads"; else ok "missing commands only: no word of downloads"; fi
build PATH="$T/bin" kernel agents trace
check "missing commands: the signature checkers are named" said "command gpgv (package gpgv)"
check "missing commands: gpg too" said "command gpg (package gpg)"
check "missing commands: the window manager of the traced session too" said "command openbox (package openbox)"
# The onion alias rules: what is needed depends on where they come from.
build PATH="$T/bin" seed
check "seed: curl is needed" said "command curl (package curl)"
check "seed: openssl is needed" said "command openssl (package openssl)"
build PATH="$T/bin" QTB_ONION_ALIASES=0 seed
check "seed without alias rules: refused for something else" said "command python3 (package python3)"
if said "command curl"; then bad "seed without alias rules: curl is not"; else ok "seed without alias rules: curl is not"; fi
build PATH="$T/bin" image
if said "command curl"; then bad "other steps: curl is not needed"; else ok "other steps: curl is not needed"; fi
build QTB_ONION_ALIASES=cached seed
check "cached alias rules, none there: refused" test "$rc" = 1
check "cached alias rules, none there: nothing runs" silent
check "cached alias rules, none there: the file is named" said "file $T/dl/onion-aliases/latest-rulesets-timestamp"
mkdir "$T/dl/onion-aliases"
touch "$T/dl/onion-aliases/latest-rulesets-timestamp"
build QTB_ONION_ALIASES=cached seed
check "cached alias rules, there: the step gets the setting" called <<< "guest/rootfs/build.sh seed (aliases cached)"
build QTB_ONION_ALIASES=no seed
check "unknown QTB_ONION_ALIASES: refused" test "$rc" = 1
check "unknown QTB_ONION_ALIASES: nothing runs" silent
build --check
check "--check: succeeds" test "$rc" = 0
check "--check: runs nothing" silent
build imago
check "unknown step: refused" test "$rc" = 1
check "unknown step: nothing runs" silent
build --from init dist
check "--from with a step: refused" test "$rc" = 1
check "--from with a step: nothing runs" silent

rm -rf "${T:?}"
echo "SUMMARY passed=$pass failed=$fail"
[ "$fail" = 0 ]
