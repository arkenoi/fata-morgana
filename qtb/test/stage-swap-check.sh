#!/bin/bash
# stage-swap-check.sh -- every component replaces its stage as a whole and
# under the stage lock (guest/swap-stage.sh), so that an image that is being
# made from the stages never reads half of one.
#
#   stage-swap-check.sh [swap] [init] [socks] [agents]     default: all four
#
#   swap    guest/swap-stage.sh by itself, on a few small files
#   init, socks, agents
#           the build.sh of that component: while a reader holds the lock it
#           fails after the timeout and the old stage is untouched; without
#           a reader it puts the new stage in place and leaves nothing behind
#
# The fourth stage writer, guest/rootfs, is covered by its own
# tests/mkimage-check.sh. Everything here happens in a build directory of its
# own below $QTB_BUILD/test; the real stages are neither read nor written.
# "agents" runs "build.sh --assemble" on the compiled files of the last real
# build of guest/agents, which must exist. Needs root (chroot).
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
src=$(dirname "$here")
: "${QTB_BUILD:=$HOME/.cache/qtb-build}"
real=$QTB_BUILD
T=$real/test/stage-swap
export QTB_BUILD=$T/build
S=$QTB_BUILD/stage

pass=0 fail=0
ok() { pass=$((pass + 1)); echo "ok   $*"; }
bad() { fail=$((fail + 1)); echo "FAIL $*"; }
check() {   # check DESCRIPTION COMMAND...
    local what=$1
    shift
    if "$@"; then ok "$what"; else bad "$what"; fi
}
refuses() { ! "$@" > "$T/log" 2>&1; }

# The lock is held by this shell, on descriptor 8: a build opens the file
# itself, so its request conflicts with ours like that of any other process.
hold() {   # hold shared|exclusive
    mkdir -p "$QTB_BUILD"
    exec 8>>"$QTB_BUILD/stage.lock"
    flock "--$1" --nonblock 8
}
release() { exec 8>&-; }

# State of a stage: its files with their hashes, the lists next to it, and
# whether anything of an unfinished swap lies around.
content() {
    (cd "$S" && find "$1" "$1".* \( -type f -o -type l \) -printf '%p %l %m\n' 2>/dev/null | sort &&
        find "$1" "$1".* -type f -exec sha256sum {} + | sort -k 2)
}
leftovers() { find "$S" -maxdepth 1 -name '.*' ! -name . -print | grep -q .; }
no_leftovers() { ! leftovers; }
timed_out() { grep -q 'could not take the exclusive lock' "$T/log"; }

swap_tests() {
    local sw=$src/guest/swap-stage.sh before
    echo "== swap-stage.sh"
    mkdir -p "$S"
    check "no argument: refused" refuses "$sw"
    check "a name with a slash: refused" refuses "$sw" ../10-x
    check "a name with a leading dot: refused" refuses "$sw" .10-x
    check "no new stage: refused" refuses "$sw" 10-x
    mkdir -p "$S/.10-x.new/a"
    echo one > "$S/.10-x.new/a/one"
    check "no .perms file: refused" refuses "$sw" 10-x
    : > "$S/.10-x.new.perms"
    check "first stage of that name" "$sw" 10-x
    check "it is in place" grep -qx one "$S/10-x/a/one"
    check "with its .perms file" test -f "$S/10-x.perms"
    check "nothing is left over" no_leftovers

    mkdir -p "$S/.10-x.new/b"
    echo two > "$S/.10-x.new/b/two"
    echo '/b 1 1 700' > "$S/.10-x.new.perms"
    echo pkg > "$S/.10-x.new.pkgs"
    before=$(content 10-x)
    hold shared
    check "a reader holds the lock: fails after the timeout" \
        refuses env QTB_STAGE_LOCK_TIMEOUT=1 "$sw" 10-x
    check "and says so" timed_out
    check "and the old stage is unchanged" test "$(content 10-x)" = "$before"
    release
    hold exclusive
    check "another writer holds the lock: fails after the timeout" \
        refuses env QTB_STAGE_LOCK_TIMEOUT=1 "$sw" 10-x
    release
    # The lock is waited for, not only tried once.
    hold shared
    (exec 8>&-; exec "$sw" 10-x) &
    local waiting=$!
    sleep 1
    check "while a reader is at work the swap waits" test -f "$S/10-x/a/one"
    release
    check "and goes on when the reader is done" wait "$waiting"
    check "the new stage is in place" grep -qx two "$S/10-x/b/two"
    check "nothing of the old one is in it" test ! -e "$S/10-x/a"
    check "its .perms file was replaced" grep -qx '/b 1 1 700' "$S/10-x.perms"
    check "its other list as well" grep -qx pkg "$S/10-x.pkgs"
    check "nothing is left over" no_leftovers
}

# builds NAME COMMAND...: the checks every build.sh has to pass.
builds() {
    local name=$1 before
    shift
    echo "== stage $name: ${*#"$src"/}"
    check "$name: builds" build "$@"
    [ -d "$S/$name" ] || { cat "$T/log"; return 0; }
    check "$name: leaves nothing over" no_leftovers
    echo old > "$S/$name/canary"
    before=$(content "$name")
    hold shared
    check "$name: with a reader at work the build fails after the timeout" \
        refuses env QTB_STAGE_LOCK_TIMEOUT=1 "$@"
    check "$name: because of the lock" timed_out
    check "$name: the old stage is untouched" test "$(content "$name")" = "$before"
    release
    check "$name: builds again without a reader" build "$@"
    check "$name: the old stage is gone as a whole" test ! -e "$S/$name/canary"
    rm "$S/$name.perms"
    check "$name: a missing .perms file comes back" build "$@"
    check "$name: .perms is there" test -f "$S/$name.perms"
    check "$name: leaves nothing over" no_leftovers
}
build() { "$@" > "$T/log" 2>&1 || { tail -n 20 "$T/log"; return 1; }; }

[ $# -gt 0 ] || set -- swap init socks agents
rm -rf "$T"
mkdir -p "$S"
for part in "$@"; do
    case $part in
    swap) swap_tests ;;
    init) builds 30-init "$src/guest/init/build.sh" ;;
    socks) builds 40-socks "$src/guest/socks/build.sh" ;;
    agents)
        [ -d "$real/agents/work/out" ] || {
            echo "stage-swap-check.sh: no compiled agents in $real/agents (run guest/agents/build.sh)" >&2
            exit 1
        }
        mkdir -p "$QTB_BUILD/agents"
        for f in chroot work chroot-packages.txt; do
            ln -s "$real/agents/$f" "$QTB_BUILD/agents/$f"
        done
        builds 20-agents "$src/guest/agents/build.sh" --assemble
        ;;
    *) echo "usage: $0 [swap] [init] [socks] [agents]" >&2; exit 2 ;;
    esac
done
rm -rf --one-file-system "$T"
echo "SUMMARY passed=$pass failed=$fail"
[ "$fail" = 0 ]
