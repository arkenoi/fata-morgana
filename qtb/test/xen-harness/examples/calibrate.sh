# shellcheck shell=dash
# Example --test script (sourced by dom0/main.sh after qrexec-agent connected).
# Runs three small CPU-bound workloads in the guest through qrexec and prints
# their duration on the guest clock.  Run the same commands on the host (see
# README, "How slow is the bench") to get the emulation slow-down factor.
#
#   ./run.sh guest --kernel $KTREE/arch/x86/boot/bzImage \
#        --initrd $IMG/guest-bench.cpio.gz --test examples/calibrate.sh
WORK='
t() { a=$(bt now); "$@" >/dev/null 2>&1; b=$(bt now); awk -v a="$a" -v b="$b" -v n="$1" "BEGIN { printf \"CALIB %-8s %.3f s\\n\", n, b - a }"; }
shloop() { i=0; while [ $i -lt 200000 ]; do i=$((i+1)); done; }
md5()    { dd if=/dev/zero bs=1M count=64 2>/dev/null | md5sum; }
forks()  { i=0; while [ $i -lt 200 ]; do /bin/true; i=$((i+1)); done; }
t shloop; t md5; t forks
'
qrun root "$WORK" </dev/null 2>&1 | sed 's/^/guest: /'
echo "$WORK" | sh 2>&1 | sed 's/^/dom0:  /'
