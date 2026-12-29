#!/bin/bash
# Runs the tests of the tor-qube side.
#
#   run-tests.sh [quick|full] [--tor]
#
#   quick   (default) installer tests and 20 s of fuzzing per Python
#   full    3 minutes of fuzzing per Python
#   --tor   also test_tor.sh: the real tor binary with the torrc snippet
#           (needs root, the tor package, and guest/socks/build.sh all), and
#           test_live.sh: install.sh on a running tor (needs root, the tor
#           package, and a kernel that allows namespaces and overlay mounts)
#
# Results are printed and kept in $QTB_BUILD/net/test/. Exit status 0 only
# if every test passed.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
: "${QTB_BUILD:=$HOME/.cache/qtb-build}"
export QTB_BUILD PYTHONDONTWRITEBYTECODE=1
out=$QTB_BUILD/net/test
seconds=20
tor=
for arg in "$@"; do
    case "$arg" in
    quick) seconds=20 ;;
    full) seconds=180 ;;
    --tor) tor=1 ;;
    *)
        echo "usage: $0 [quick|full] [--tor]" >&2
        exit 2
        ;;
    esac
done
mkdir -p "$out"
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

step install "$here/test_install.sh"
for py in /usr/bin/python3.11 /usr/bin/python3.12 /usr/bin/python3.13; do
    if [ -x "$py" ]; then
        step "fuzz-muxd-$(basename "$py")" "$py" "$here/fuzz_muxd.py" \
            --seconds "$seconds" --python "$py"
    fi
done
if [ -n "$tor" ]; then
    step tor "$here/test_tor.sh"
    step live "$here/test_live.sh"
fi

echo "$fails test groups failed"
[ "$fails" = 0 ]
