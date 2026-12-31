#!/bin/bash
# In a container with Fedora: does dom0 take the rpm? dom0 checks each one as
# qubes-receive-updates does, before dnf sees it. /packages has it, signed, and
# key.asc.
set -euo pipefail
printf '[qubes]\nname=qubes\nbaseurl=https://yum.qubes-os.org/r4.3/current/dom0/fc41\ngpgcheck=0\nenabled=0\n' > /etc/yum.repos.d/qubes.repo
dnf -yq --enablerepo=qubes install qubes-rpm-oxide > /dev/null 2>&1
f=/tmp/canon.rpm
canon() { rpmcanon --allow-old-pkgs -- "$(ls /packages/fata*.rpm)" $f; }
strict=(--define '_pkgverify_level all' --define '_pkgverify_flags 0x0')
check() { local what=$1; shift; if "$@"; then echo "ok   $what"; else echo "FAIL $what"; exit 1; fi; }
not() { ! "$@"; }
check "without our key it is refused" not canon
rpmkeys --import /packages/key.asc
check "with it, it is taken" canon
check "  and it is signed well" rpmkeys -K "${strict[@]}" "$f"
cp "$f" /tmp/x.rpm; printf x | dd of=/tmp/x.rpm bs=1 seek=300000 conv=notrunc 2> /dev/null
check "a changed one is refused" not rpmkeys -K "${strict[@]}" /tmp/x.rpm
rpm -qlp "$f"; rpm -qp --requires "$f"
while read -r need; do
    check "dom0 has $need" sh -c 'dnf -q --enablerepo=qubes repoquery --whatprovides "$1" | grep -q .' - "$need"
done < <(rpm -qp --requires "$f" | grep -v '^rpmlib(')
rpm -i --nodeps "$f"
check "its files are whole" sh -c 'cd /usr/share/fata-morgana/dom0 && sha256sum --quiet -c SHA256SUMS'
check "its command answers" sh -c 'fata-morgana-setup --help | grep -q -- --template'
check "nothing is in use yet" test ! -e /etc/qubes/policy.d/30-gvpool.policy
rpm -e fata-morgana-dom0
check "it goes without a trace" test ! -e /usr/share/fata-morgana/dom0
