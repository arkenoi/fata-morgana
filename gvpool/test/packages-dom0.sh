#!/bin/bash
# In a container with Fedora: does dom0 take the rpm? dom0 checks each one as
# qubes-receive-updates does, before dnf sees it. /site is what sign.sh made.
set -euo pipefail
f=$(ls /site/rpm/fata*.rpm)
strict=(--define '_pkgverify_level all' --define '_pkgverify_flags 0x0')
check() { local what=$1; shift; if "$@"; then echo "ok   $what"; else echo "FAIL $what"; exit 1; fi; }
not() { ! "$@"; }
check "without our key it is refused" not rpmkeys -K "${strict[@]}" "$f"
rpmkeys --import /site/key.asc
check "with it, it is taken" rpmkeys -K "${strict[@]}" "$f"
cp "$f" /tmp/x.rpm; printf x | dd of=/tmp/x.rpm bs=1 seek=300000 conv=notrunc 2> /dev/null
check "a changed one is refused" not rpmkeys -K "${strict[@]}" /tmp/x.rpm
printf '[fm]\nname=fm\nbaseurl=file:///site/rpm\nenabled=1\ngpgcheck=1\ngpgkey=file:///site/key.asc\n' > /etc/yum.repos.d/fm.repo
check "dnf finds it" dnf -q --repo fm repoquery fata-morgana-dom0
rpm -qlp "$f"; rpm -qp --requires "$f"
rpm -i --nodeps "$f"
check "its files are whole" sh -c 'cd /usr/share/fata-morgana/dom0 && sha256sum --quiet -c SHA256SUMS'
check "its command answers" sh -c 'fata-morgana-setup --help | grep -q -- --template'
check "nothing is in use yet, nor our repository known" test ! -e /etc/qubes/policy.d/30-gvpool.policy -a ! -e /etc/yum.repos.d/fata-morgana.repo
rpm -e fata-morgana-dom0
check "it goes without a trace" test ! -e /usr/share/fata-morgana/dom0
