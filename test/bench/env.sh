# shellcheck shell=bash
# Settings of the bench. The bench itself (Xen in QEMU, dom0 with R4.3's
# qrexec and qubes-guid) is the one of qtb, in the repository fata-morgana.
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TOP="$(cd "$HERE/../.." && pwd)"
: "${QTB:=$TOP/../fata-morgana/qtb}"
QTB="$(cd "$QTB" && pwd)"
: "${QTB_BUILD:=$HOME/.cache/qtb-build}"
: "${HARNESS:=$(dirname "$QTB_BUILD")/harness}"
: "${GVP_BUILD:=$HOME/.cache/gvpool-build}"
: "${GVPOOLD:=$GVP_BUILD/cargo/x86_64-unknown-linux-musl/release/gvpoold}"
: "${RUNSC_DIR:=$GVP_BUILD/gvisor}"
: "${PROXY_KERNEL:=$GVP_BUILD/gvp-proxy.xen}"
: "${BACKEND_KERNEL:=$GVP_BUILD/vmlinux}"
export TOP QTB QTB_BUILD HARNESS GVP_BUILD GVPOOLD RUNSC_DIR PROXY_KERNEL BACKEND_KERNEL
