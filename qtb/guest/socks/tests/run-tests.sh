#!/bin/bash
# Builds everything and runs the native tests of qtb-socks.
#
#   run-tests.sh [quick|full] [--browser] [--bench]
#
#   quick      (default) every test once, short fuzzing: a few minutes
#   full       larger transfers and several minutes of fuzzing
#   --browser  also the real Tor Browser test (needs root, Xvfb and the
#              browser tree of the tb-probe track in /opt/tbprobe)
#   --bench    also the measurements of bench.py
#
# Results are printed and kept in $QTB_BUILD/net/test/. Exit status 0 only
# if every test passed.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
: "${QTB_BUILD:=$HOME/.cache/qtb-build}"
export QTB_BUILD PYTHONDONTWRITEBYTECODE=1
out=$QTB_BUILD/net/test
level=quick
browser=
bench=
for arg in "$@"; do
    case "$arg" in
    quick | full) level=$arg ;;
    --browser) browser=1 ;;
    --bench) bench=1 ;;
    *)
        echo "usage: $0 [quick|full] [--browser] [--bench]" >&2
        exit 2
        ;;
    esac
done
if [ "$level" = full ]; then
    scale=4 fuzz=240
else
    scale=1 fuzz=30
fi
fails=0

step() {
    local name=$1
    shift
    echo "=== $name"
    if "$@" 2>&1 | tee "$out/$name.log" | tail -n 40; then
        echo "=== $name: passed"
    else
        echo "=== $name: FAILED (see $out/$name.log)"
        fails=$((fails + 1))
    fi
}

"$here/../build.sh" all
mkdir -p "$out"
shellcheck "$here/../build.sh" "$here"/*.sh

step seccomp-mux "$QTB_BUILD/net/test/seccomp-probe" 0 1
step seccomp-tcp "$QTB_BUILD/net/test/seccomp-probe" 1 0
step socks-static python3 "$here/test_socks.py" --binary static --scale "$scale"
step socks-asan python3 "$here/test_socks.py" --binary asan --scale "$scale"
# qtb-muxd under every Python 3 this machine has (Debian 12 and 13 and
# Fedora ship 3.11 to 3.13).
for py in /usr/bin/python3.11 /usr/bin/python3.12 /usr/bin/python3.13; do
    if [ -x "$py" ]; then
        QTB_TEST_PYTHON=$py step "socks-mux-$(basename "$py")" \
            python3 "$here/test_socks.py" --binary static --modes mux
    fi
done
step fuzz-asan python3 "$here/fuzz_socks.py" --binary asan --seconds "$fuzz"
step fuzz-fast python3 "$here/fuzz_socks.py" --binary fast \
    --seconds $((fuzz / 2)) --seed 2
if [ -n "$browser" ]; then
    step browser python3 "$here/test_browser.py"
fi
if [ -n "$bench" ]; then
    step bench python3 "$here/bench.py"
fi

echo "$fails test groups failed"
[ "$fails" = 0 ]
