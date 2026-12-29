#!/bin/bash
# Build the bench's own guest initramfs: $IMG/guest-bench.cpio.gz
#
# busybox + glibc + Xen client libraries + the staged Qubes guest binaries
# (qubesdb-daemon, qrexec-agent, qrexec-client-vm) + bench helpers.  This is
# the reference "is qrexec alive" guest, NOT the Tor Browser image.
set -euo pipefail
. "$(dirname "$0")/env.sh"
. "$HERE_XH/lib-image.sh"

[ -d "$STAGE/guest" ] || die "no staged Qubes binaries; run build-qubes-agents.sh first"
build_tools

ROOT="$IMG/guest-root"
OUT="$IMG/guest-bench.cpio.gz"
rm -rf "$ROOT"
mkdir -p "$ROOT"/{proc,sys,dev,run,tmp,root,etc/qubes-rpc,var/log,home/user}
ln -s ../run "$ROOT/var/run"
install_busybox "$ROOT"
install_glibc_extras "$ROOT"
export STAGE_LIBPATH="$STAGE/guest/usr/lib"

cp -a "$STAGE/guest/." "$ROOT/"
for b in usr/bin/qubesdb-cmd usr/bin/qubesdb-daemon usr/lib/qubes/qrexec-agent \
         usr/bin/qrexec-client-vm usr/bin/qrexec-fork-server; do
    install_elf "$ROOT" "$STAGE/guest/$b" "/$b"
done
# getpwnam() in a glibc program needs the "files" NSS backend; in glibc >= 2.34
# it is built into libc.so.6, so no libnss_files.so copy is required.

install -m 0755 "$HARNESS/tools/bt" "$ROOT/usr/bin/bt"
install_elf "$ROOT" "$HARNESS/tools/vchan-ping" /usr/bin/vchan-ping
# xenstore-read/-ls are handy for debugging from qrexec
for b in xenstore-read xenstore-ls xenstore-write; do install_elf "$ROOT" "/usr/bin/$b"; done
install -m 0755 "$HERE_XH/guest/init"           "$ROOT/init"
install -m 0755 "$HERE_XH/guest/test.GuestEcho" "$ROOT/etc/qubes-rpc/test.GuestEcho"

cat > "$ROOT/etc/passwd" <<'EOP'
root:x:0:0:root:/root:/bin/sh
user:x:1000:1000:user:/home/user:/bin/sh
EOP
cat > "$ROOT/etc/group" <<'EOP'
root:x:0:
qubes:x:98:user
user:x:1000:
EOP
echo 'export PATH=/usr/sbin:/usr/bin:/sbin:/bin' > "$ROOT/etc/profile"
chown -R 1000:1000 "$ROOT/home/user"

pack_cpio "$ROOT" "$OUT" gzip
log "guest initramfs: $OUT ($(du -h "$OUT" | cut -f1) compressed, $(du -sh "$ROOT" | cut -f1) unpacked)"
