#!/bin/bash
# mkroot.sh -- assemble the test root file system for guest/init.
#
# Content: the real programs from stage 30-init, the stand-ins from fakes/,
# a static busybox as /bin/sh, the test helper tprobe, and the host's Xvfb,
# xkbcomp and xeyes with their shared libraries. Used three ways:
#   run-native.sh   chroot + namespaces on the build machine
#   run-qemu.sh     packed as an initramfs for the production kernel
#   run-xen.sh      (builds its own root from this one plus the real agents)
#
# Output: $QTB_BUILD/init/test/root, $QTB_BUILD/init/test/{tprobe,unit-offset}
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
: "${QTB_BUILD:=$HOME/.cache/qtb-build}"
STAGE="$QTB_BUILD/stage/30-init"
OUT="$QTB_BUILD/init/test"
ROOT="$OUT/root"

[ -x "$STAGE/sbin/init" ] || "$HERE/../build.sh"
for tool in busybox Xvfb xkbcomp xeyes musl-gcc; do
    command -v "$tool" > /dev/null || { echo "mkroot.sh: $tool not found on the build machine" >&2; exit 1; }
done
file -L "$(command -v busybox)" | grep -q 'statically linked' ||
    { echo "mkroot.sh: busybox must be static (package busybox-static)" >&2; exit 1; }

rm -rf "${ROOT:?}"
mkdir -p "$ROOT"/{proc,sys,dev,run,tmp,root,var/lib/xkb,bin,usr/bin,usr/lib,usr/lib64,etc/qtb,etc/qtb-test}
ln -s ../run "$ROOT/var/run"
# Where the dynamic loader and the libraries of the host's programs live.
ln -s usr/lib "$ROOT/lib"
ln -s usr/lib64 "$ROOT/lib64"

cp -a "$STAGE/." "$ROOT/"

musl-gcc -std=gnu11 -O2 -Wall -Wextra -Werror -static -isystem "$QTB_BUILD/init/kinc" \
    -o "$OUT/tprobe" "$HERE/tprobe.c" "$HERE/../src/x11.c" "$HERE/../src/common.c"
musl-gcc -std=gnu11 -O2 -D_GNU_SOURCE -Wall -Wextra -Werror -static -isystem "$QTB_BUILD/init/kinc" \
    -o "$OUT/unit-offset" "$HERE/unit-offset.c" "$HERE/../src/common.c" "$HERE/../src/qdb.c" "$HERE/../src/net.c"

cp "$(command -v busybox)" "$ROOT/bin/busybox"
for applet in $("$ROOT/bin/busybox" --list); do
    [ -e "$ROOT/bin/$applet" ] || ln -s busybox "$ROOT/bin/$applet"
done

T="$ROOT/usr/lib/qtb-test"
mkdir -p "$T" "$ROOT/usr/lib/qubes"
install -m 0755 "$OUT/tprobe" "$OUT/unit-offset" "$T/"
ln -s tprobe "$T/init-nosysctl"
install -m 0644 "$HERE/fakes/lib.sh" "$T/lib.sh"
install -m 0755 "$HERE/fakes/inspect" "$HERE/inroot-tests.sh" "$T/"
install -m 0755 "$HERE/fakes/qrexec-agent" "$ROOT/usr/lib/qubes/qrexec-agent"
install -m 0755 "$HERE/fakes/qubesdb-daemon" "$HERE/fakes/qubesdb-multiread" \
    "$HERE/fakes/qubesdb-read" "$HERE/fakes/qubesdb-rm" "$HERE/fakes/qubes-gui" "$ROOT/usr/bin/"
install -m 0755 "$HERE/fakes/qtb-socks" "$HERE/fakes/on-x-ready" "$HERE/fakes/on-activated" \
    "$ROOT/usr/lib/qtb/"

# install_elf BIN: a host program plus everything ldd lists, at the same paths.
install_elf() {
    local bin lib
    bin="$(command -v "$1")"
    install -D -m 0755 "$bin" "$ROOT/usr/bin/$1"
    while read -r lib; do
        [ -e "$ROOT$lib" ] || install -D -m 0755 "$(readlink -f "$lib")" "$ROOT$lib"
    done < <(ldd "$bin" | awk '$2 == "=>" && $3 ~ /^\// {print $3} $1 ~ /^\// {print $1}')
}
install_elf Xvfb
install_elf xkbcomp
install_elf xeyes
mkdir -p "$ROOT/usr/share/X11"
cp -a /usr/share/X11/xkb "$ROOT/usr/share/X11/xkb"

cat > "$ROOT/etc/passwd" <<'EOT'
root:x:0:0:root:/root:/bin/sh
qtbx:x:990:990:X server:/:/bin/false
qtbnet:x:991:991:network proxy:/:/bin/false
user:x:1000:1000:user:/home/user:/bin/sh
EOT
cat > "$ROOT/etc/group" <<'EOT'
root:x:0:
qubes:x:98:qtbnet
qtbx:x:990:qtbnet
qtbnet:x:991:
user:x:1000:
EOT

# The two directories that get an overlay, with seed content.
D="$ROOT/opt/tor-browser/Browser/TorBrowser/Data"
mkdir -p "$D/Browser/profile.default" "$D/Browser/Caches/lowerdir" "$D/Browser/Caches/lowerdir2" \
    "$ROOT/home/user"
echo seed-data > "$D/Browser/profile.default/seed"
echo x > "$D/Browser/profile.default/removable"
echo x > "$D/Browser/Caches/lowerdir/file-in-lower"
echo x > "$D/Browser/Caches/lowerdir2/file-in-lower"
# Large enough to tell a copy of the data from a copy of the metadata.
head -c 262144 /dev/urandom > "$D/Browser/profile.default/large"
sha256sum < "$D/Browser/profile.default/large" > "$ROOT/etc/qtb-test/large.sha256"
echo seed-home > "$ROOT/home/user/seed"
chown -R 1000:1000 "$ROOT/opt/tor-browser/Browser/TorBrowser" "$ROOT/home/user"
chmod 0700 "$ROOT/home/user"
# What "browser.cmd is missing" falls back to: ./firefox.real in this directory.
install -m 0755 "$OUT/tprobe" "$ROOT/opt/tor-browser/Browser/firefox.real"

cat > "$ROOT/etc/qtb/prefetch.list" <<'EOT'
# files read into the page cache at boot (test list)
/usr/bin/Xvfb
/usr/lib/qtb-test/tprobe
/nonexistent/file
EOT

echo "test root: $ROOT ($(du -sh "$ROOT" | cut -f1))"
