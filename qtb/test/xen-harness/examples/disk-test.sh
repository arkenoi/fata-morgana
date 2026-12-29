# shellcheck shell=dash
# Example --test script: read a file from the guest's disk (--disk IMG, seen
# as /dev/xvda in the guest) and an extra QubesDB key (--qdb "/qubes-test-key
# some value") through qrexec.  Sourced in dom0; a non-zero status fails the run.
#
#   mksquashfs somedir disk.squashfs
#   ./run.sh guest --kernel K --initrd I --disk disk.squashfs \
#        --qdb "/qubes-test-key some value" --test examples/disk-test.sh
out=$(qrun root 'mkdir -p /mnt && mount -t squashfs -o ro /dev/xvda /mnt && cat /mnt/hello.txt; grep xvda /proc/partitions' </dev/null 2>&1)
echo "DISK| $out"
echo "$out" | grep -q "hello from the guest disk image" || exit 1
out=$(qrun root 'qubesdb-read /qubes-test-key' </dev/null 2>&1)
echo "QDBX| $out"
[ "$out" = "some value" ] || exit 1
mark_save user-test-ok
