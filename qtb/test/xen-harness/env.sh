# shellcheck shell=bash
# Common environment for the Xen test bench.  Sourced by every script here.
# Every path can be overridden from the caller's environment.
#
# The defaults come from the project's build variables (DESIGN.md section
# 11). The bench builds next to the build directory, not in it: it is not
# part of the product, and guest/init and test/e2e look for it there.

: "${QTB_BUILD:=$HOME/.cache/qtb-build}"
: "${DL:=${QTB_DL:-$QTB_BUILD/dl}}"          # verified downloads (read-only)
: "${REFS:=${QTB_REFS:-$QTB_BUILD/refs}}"    # Qubes reference sources (read-only)
: "${HARNESS:=$(dirname "$QTB_BUILD")/harness}"  # build trees, images, logs
: "${KSRC_TARBALL:=$DL/linux-6.18.71.tar.xz}"
: "${KTREE:=$HARNESS/linux}"                 # harness kernel build tree
: "${STAGE:=$HARNESS/stage}"                 # staged Qubes binaries: $STAGE/{dom0,guest}
: "${QBUILD:=$HARNESS/qubes-build}"          # private writable copies of the Qubes sources
: "${IMG:=$HARNESS/img}"                     # generated initramfs images etc.
: "${RUNS:=$HARNESS/runs}"                   # one directory per bench run
: "${XEN_GZ:=/boot/xen-4.17-amd64.gz}"       # Ubuntu's Xen 4.17 hypervisor
: "${XEN_BIN:=/usr/lib/xen-4.17/bin}"        # Ubuntu's xen-utils-4.17
: "${JOBS:=3}"                               # shared 4-core box: be polite
: "${NICE:=nice -n 5}"

export QTB_BUILD DL REFS HARNESS KSRC_TARBALL KTREE STAGE QBUILD IMG RUNS XEN_GZ XEN_BIN JOBS NICE

HERE_XH="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export HERE_XH

log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*" >&2; }
die() { log "FATAL: $*"; exit 1; }
