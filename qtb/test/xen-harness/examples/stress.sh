# shellcheck shell=dash
# Example --test script: four rounds of a small CPU/pipe/fork workload in the
# guest through qrexec.  Used to compare the reliability of the paging modes
# (README, "HAP vs shadow").
for n in 1 2 3 4; do
  out=$(qrun root 'dd if=/dev/zero bs=1M count=64 2>/dev/null | md5sum; i=0; while [ $i -lt 100 ]; do /bin/true; i=$((i+1)); done; i=0; while [ $i -lt 50000 ]; do i=$((i+1)); done; echo STRESS-OK' </dev/null 2>&1)
  echo "round $n: $(echo "$out" | tr '\n' ' ')"
  echo "$out" | grep -q STRESS-OK || { echo "STRESS-FAILED round $n"; xl list; return 1; }
done
echo "STRESS-ALL-OK"
