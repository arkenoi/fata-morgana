#!/bin/bash
# run-tests.sh: every check of the dom0 component, without a Qubes system.
#
#   1. shellcheck and "bash -n" on the shell scripts
#   2. the Python files compiled, and the tools' --help run, under -W error
#   3. the menu entry checked with desktop-file-validate (when installed)
#   4. unit tests: qtb-launch and qtb-bench against a fake qubesd (the latter
#      needs Xvfb and python3-xlib, else it is skipped), install.sh and
#      uninstall.sh against PATH shims, the policy against the real parser
#      of qubes-core-qrexec, next to the policy files Qubes itself installs
#
# The qrexec sources and the shipped policy files are copied from $QTB_REFS
# into the build directory first, so that nothing is ever written into the
# reference checkouts. Without them the policy tests are skipped and the
# summary says so.
#
# usage: [QTB_BUILD=DIR] [QTB_REFS=DIR] run-tests.sh [-v]

set -euo pipefail

# Same defaults as the other components (DESIGN.md section 11).
QTB_BUILD=${QTB_BUILD:-$HOME/.cache/qtb-build}
QTB_REFS=${QTB_REFS:-$QTB_BUILD/refs}
HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
DOM0=$(dirname -- "$HERE")
WORK=$QTB_BUILD/dom0
PYTHON=${PYTHON:-/usr/bin/python3}
VERBOSE=()
if [ "${1:-}" = -v ]; then VERBOSE=(-v); fi

mkdir -p -- "$WORK"
cd -- "$WORK"
failed=0
skipped=()

step() {
    printf '\n== %s\n' "$*"
}

step "shellcheck $(shellcheck --version | awk '/^version:/ { print $2 }')"
shell_scripts=("$DOM0"/install.sh "$DOM0"/uninstall.sh "$DOM0"/mkdist.sh "$HERE"/run-tests.sh)
shellcheck "${shell_scripts[@]}" || failed=1
for script in "${shell_scripts[@]}"; do
    bash -n "$script" || failed=1
done
echo "checked: ${shell_scripts[*]##*/}"

step "Python files under -W error ($("$PYTHON" --version))"
python_files=("$DOM0"/qtb-launch "$DOM0"/qtb-bench "$HERE"/*.py)
"$PYTHON" -W error -I -B -c '
import sys
for path in sys.argv[1:]:
    with open(path, encoding="utf-8") as source:
        compile(source.read(), path, "exec")
print("compiled:", len(sys.argv) - 1, "files")
' "${python_files[@]}" || failed=1
"$PYTHON" -W error -IS "$DOM0/qtb-launch" --help >/dev/null || failed=1
"$PYTHON" -W error -I "$DOM0/qtb-bench" --help >/dev/null || failed=1
echo "qtb-launch --help and qtb-bench --help: no warnings"

step "desktop entry"
if command -v desktop-file-validate >/dev/null; then
    desktop-file-validate "$DOM0/qtb-tor-browser.desktop" || failed=1
    echo "desktop-file-validate: ok"
else
    skipped+=("desktop-file-validate is not installed")
    echo "skipped: desktop-file-validate is not installed"
fi

step "real qrexec policy parser"
QREXEC_SOURCE=$QTB_REFS/guest-r43/qubes-core-qrexec
export QTB_QREXEC_SRC=
if [ -d "$QREXEC_SOURCE/qrexec/policy" ]; then
    rm -rf -- "$WORK/qrexec-src"
    mkdir -p -- "$WORK/qrexec-src"
    cp -r -- "$QREXEC_SOURCE/qrexec" "$WORK/qrexec-src/"
    find "$WORK/qrexec-src" -name __pycache__ -prune -exec rm -rf -- {} +
    QTB_QREXEC_SRC=$WORK/qrexec-src
    echo "using a copy of $QREXEC_SOURCE ($(cat "$QREXEC_SOURCE/version" 2>/dev/null || echo 'version unknown'))"
else
    skipped+=("policy tests: no qrexec sources at $QREXEC_SOURCE")
    echo "skipped: no qrexec sources at $QREXEC_SOURCE"
fi

# What a Qubes R4.3 dom0 has in /etc/qubes/policy.d before qtb is installed:
# the three files qubes-core-admin installs as they are (its Makefile, target
# "install"), the one of qubes-core-qrexec that needs no system directory, and
# the one of qubes-gui-daemon (clipboard and window icons).
# Left out: 35-compat.policy, whose only line "!compat-4.0" makes the parser
# read /etc/qubes-rpc/policy of the machine the tests run on, and
# 90-admin-default.policy, which the package build generates from the list of
# Admin API methods (rules for admin.* services to dom0 only).
step "shipped policy files"
ADMIN_SOURCE=$QTB_REFS/guest-r43/qubes-core-admin
export QTB_ADMIN_SRC=$ADMIN_SOURCE # test_install takes a copy of one file
GUI_SOURCE=$QTB_REFS/guest-r43/qubes-gui-daemon
export QTB_POLICY_DEFAULTS=
if [ -n "$QTB_QREXEC_SRC" ] && [ -f "$ADMIN_SOURCE/qubes-rpc-policy/90-default.policy" ] &&
    [ -f "$GUI_SOURCE/common/90-default-gui-daemon.policy" ]; then
    rm -rf -- "$WORK/policy-defaults"
    mkdir -p -- "$WORK/policy-defaults/include"
    for name in 85-admin-backup-restore.policy 90-default.policy 91-admin-default-deny.policy; do
        cp -- "$ADMIN_SOURCE/qubes-rpc-policy/$name" "$WORK/policy-defaults/"
    done
    cp -- "$QREXEC_SOURCE/policy.d/90-admin-policy-default.policy" "$WORK/policy-defaults/"
    cp -- "$GUI_SOURCE/common/90-default-gui-daemon.policy" "$WORK/policy-defaults/"
    cp -- "$QREXEC_SOURCE/policy.d/include/"* "$WORK/policy-defaults/include/"
    QTB_POLICY_DEFAULTS=$WORK/policy-defaults
    echo "from $ADMIN_SOURCE ($(cat "$ADMIN_SOURCE/version" 2>/dev/null || echo 'version unknown')), $GUI_SOURCE ($(cat "$GUI_SOURCE/version" 2>/dev/null || echo 'version unknown')) and $QREXEC_SOURCE:"
    (cd -- "$WORK/policy-defaults" && sha256sum -- *.policy include/*)
else
    skipped+=("policy tests against the shipped files: not all at $ADMIN_SOURCE and $GUI_SOURCE")
    echo "skipped: not all shipped policy files at $ADMIN_SOURCE and $GUI_SOURCE"
fi

for test in test_launch test_policy test_bench test_install; do
    step "$test"
    "$PYTHON" -W error -B "$HERE/$test.py" "${VERBOSE[@]}" || failed=1
done

step "result"
for reason in "${skipped[@]}"; do
    echo "skipped: $reason"
done
if [ "$failed" = 0 ]; then
    echo "all checks passed"
else
    echo "FAILED"
fi
exit "$failed"
