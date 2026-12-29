#!/bin/bash
# shellcheck disable=SC2086  # $NICE is a command prefix of several words
# Build vchan, qubesdb and qrexec from the release4.3 branches for both sides
# of the bench: $CORE_R43/{sysroot,dom0,guest}.
#
# The bench's own staged binaries (../xen-harness/build-qubes-agents.sh) come
# from the main branches (qrexec 4.4.2, vchan with peer-death watches).  The
# target is R4.3, so the GUI tests replace them:
#   dom0   libvchan-xen, libqubesdb, qubesdb-daemon/-cmd, libqrexec-utils,
#          qrexec-daemon, qrexec-client          (mk-dom0-layers.sh, layer "r43")
#   guest  the same libraries, qubesdb-daemon, qrexec-agent, qrexec-client-vm
#          (mk-bench-guest.sh), which is what DESIGN.md section 11 asks of the
#          real image.
#
# The recipe is the bench's: this script only points it at other sources and
# another output directory, so both builds stay comparable.  The bench's
# no-PAM setuid patch for qrexec-agent is applied as there (NOPAM_SETUID=1).
set -euo pipefail
. "$(dirname "$0")/env.sh"

need_ref "$R43/qubes-core-vchan-xen" "$R43/qubes-core-qubesdb" "$R43/qubes-core-qrexec" \
         "$R43/qubes-core-agent-linux"
mkdir -p "$E2E_LOGS" "$E2E_SRC"

# The recipe installs qubes-rpc-base/qubes.WaitForSession from the qrexec
# tree.  That file moved there after 4.3; in release4.3 it is part of
# qubes-core-agent-linux.  Hand the recipe a source view in which the R4.3
# file sits where it looks, instead of changing the shared recipe.
VIEW="$E2E_SRC/refs-view-r43"
rm -rf "$VIEW"
mkdir -p "$VIEW"
for r in qubes-core-vchan-xen qubes-core-qubesdb qubes-core-qrexec; do
    cp -a "$R43/$r" "$VIEW/$r"
done
install -D -m 0755 "$R43/qubes-core-agent-linux/qubes-rpc/qubes.WaitForSession" \
    "$VIEW/qubes-core-qrexec/qubes-rpc-base/qubes.WaitForSession"

# build-qubes-agents.sh removes $QBUILD and $STAGE before it starts and writes
# its log to $HARNESS/logs: give it directories of our own for all three.
log "building release4.3 vchan/qubesdb/qrexec into $CORE_R43"
REFS="$VIEW" STAGE="$CORE_R43" QBUILD="$E2E_SRC/core-r43" HARNESS="$E2E_BUILD/core-r43-build" \
    "$XH/build-qubes-agents.sh"
rm -rf "$VIEW"
log "done: $CORE_R43/MANIFEST"
