#!/bin/bash
# Boots the tor unikernel of qubes-mirage-tor on emulated Xen and calls its
# service qtb.SocksMux through R4.3's qrexec. There is no tor network here, so
# only what comes before one is seen.
#   TOR_KERNEL=.../unikernel/dist/qubes-tor.xen tor.sh [OUT-DIR]
set -euo pipefail
. "$(dirname "$0")/env.sh"
OUT=${1:-$GVP_BUILD/runs/tor-$(date +%Y%m%d-%H%M%S)}
LAYERS="$QTB_BUILD/benchgui/img"
mkdir -p "$OUT"
rc=0
"$QTB/test/xen-harness/run.sh" guest --kernel "${TOR_KERNEL:?}" --cmdline "-l *:info" --type pvh --mem 96 --vcpus 1 --name sys-tor \
    --cfg-extra 'vif = [ "mac=00:16:3e:5e:6c:00,ip=10.137.0.9,script=/bench/vif,backend=0" ]' \
    --qdb "/qubes-ip 10.137.0.9" --qdb "/qubes-gateway 10.138.0.1" \
    --qdb "/qubes-primary-dns 10.139.1.1" --qdb "/qubes-secondary-dns 10.139.1.2" \
    --dom0-layer "$LAYERS/dom0-r43.cpio.gz" --dom0-layer "$LAYERS/dom0-gui.cpio.gz" \
    --pre "$HERE/tor.pre.sh" --test "$HERE/tor.test.sh" --file "$HERE/tor-call.py:/bench/tor-call.py" \
    --out "$OUT" --timeout 600 --quiet > "$OUT/host.log" 2>&1 || rc=$?
cat "$OUT/results/bench/tor-call.txt" 2> /dev/null || { echo "no results; see $OUT/host.log" >&2; rc=1; }
echo "exit $rc; logs in $OUT"
exit $rc
