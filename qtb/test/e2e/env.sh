# shellcheck shell=bash
# Common environment for test/e2e.  Sourced (bash) by every host-side script here.
#
# Build variables of the project (DESIGN.md section 11):
#   QTB_BUILD  build directory, outside the repository
#   QTB_DL     verified downloads
#   QTB_REFS   clones of the Qubes sources; this directory needs
#                guest-r43/<repo>   release4.3 branches
#                <repo>             main branches (qubes-gui-agent-linux, qubes-gui-common)
#
# Everything this directory builds goes to $QTB_BUILD/benchgui (E2E_BUILD).
# The Xen bench itself lives in ../xen-harness; its build directory ($HARNESS)
# is only read, except for the per-run output that run.sh writes there.

: "${QTB_BUILD:=$HOME/.cache/qtb-build}"
: "${QTB_DL:=$QTB_BUILD/dl}"
: "${QTB_REFS:=$QTB_BUILD/refs}"
: "${E2E_BUILD:=$QTB_BUILD/benchgui}"
: "${JOBS:=3}"                     # shared machine: be polite
: "${NICE:=nice -n 5}"
export QTB_BUILD QTB_DL QTB_REFS E2E_BUILD JOBS NICE

HERE_E2E="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
XH="$(cd "$HERE_E2E/../xen-harness" && pwd)"
export HERE_E2E XH

R43="$QTB_REFS/guest-r43"          # release4.3 checkouts
E2E_SRC="$E2E_BUILD/src"           # private writable copies of the sources
E2E_STAGE="$E2E_BUILD/stage"       # what goes into the bench images
E2E_IMG="$E2E_BUILD/img"           # generated layers and guest images
E2E_LOGS="$E2E_BUILD/logs"
E2E_RUNS="$E2E_BUILD/runs"
# vchan/qubesdb/qrexec built from release4.3 by build-qubes-r43.sh:
# $CORE_R43/{sysroot,dom0,guest}
CORE_R43="$E2E_BUILD/core-r43"
export R43 E2E_SRC E2E_STAGE E2E_IMG E2E_LOGS E2E_RUNS CORE_R43

log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*" >&2; }
die() { log "FATAL: $*"; exit 1; }

# run LOGFILE cmd...  - run a build step quietly; on failure show the tail of its log
run() {
    local logf="$1"; shift
    echo "+ $*" >> "$logf"
    "$@" >> "$logf" 2>&1 || { tail -40 "$logf" >&2; die "command failed: $* (log: $logf)"; }
}

# need_ref DIR...  - fail early with a useful message when a checkout is missing
need_ref() {
    local d
    for d in "$@"; do
        [ -d "$d" ] || die "missing source checkout $d (set QTB_REFS)"
    done
}

# src_id DIR  - "version commit" of a reference checkout, for manifests
src_id() {
    printf '%s %s' "$(cat "$1/version" 2>/dev/null || echo '?')" \
                   "$(git -C "$1" rev-parse HEAD 2>/dev/null || echo '?')"
}
