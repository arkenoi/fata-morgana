#!/bin/bash
# Build the dom0 initramfs for the bench: $IMG/dom0-base.cpio.gz
#
# Contents: static busybox, the parts of Ubuntu's xen-utils-4.17 that are
# actually needed (xenstored, xenconsoled, xl, xen-init-dom0, xenstore-*),
# their shared libraries, the staged Qubes dom0 binaries (qubesdb-daemon,
# qrexec-daemon, qrexec-client), the bench helpers and dom0/ scripts.
# Per-run files (guest kernel, initrd, test script) are NOT in here; run.sh
# appends them as a second, uncompressed cpio.
set -euo pipefail
. "$(dirname "$0")/env.sh"
. "$HERE_XH/lib-image.sh"

[ -d "$STAGE/dom0" ] || die "no staged Qubes binaries; run build-qubes-agents.sh first"
build_tools

ROOT="$IMG/dom0-root"
OUT="$IMG/dom0-base.cpio.gz"
rm -rf "$ROOT"
mkdir -p "$ROOT"/{proc,sys,dev,run,tmp,root,etc/xen/scripts,etc/qubes-rpc,var/lib/xen,var/lib/xenstored,var/log,bench}
ln -s ../run "$ROOT/var/run"
install_busybox "$ROOT"
install_glibc_extras "$ROOT"
export STAGE_LIBPATH="$STAGE/dom0/usr/lib"

# --- Xen userland (paths kept identical to the host package: libxl has
#     /usr/lib/xen-4.17/bin compiled in for its helpers) ---------------------
for b in xl xenstored xenconsoled xenconsole xen-init-dom0 libxl-save-helper xenstore-control xenctx; do
    install_elf "$ROOT" "$XEN_BIN/$b"
done
for b in xenstore-read xenstore-write xenstore-ls xenstore-rm xenstore-exists xenstore-list xenstore-chmod xenstore-watch; do
    install_elf "$ROOT" "/usr/bin/$b"
done
# xl needs no config, but keep the distro default for documentation value.
cp /etc/xen/xl.conf "$ROOT/etc/xen/xl.conf"

# --- Qubes dom0 side ----------------------------------------------------------
cp -a "$STAGE/dom0/." "$ROOT/"
for b in "$STAGE"/dom0/usr/bin/qubesdb-cmd "$STAGE"/dom0/usr/bin/qubesdb-daemon \
         "$STAGE"/dom0/usr/sbin/qrexec-daemon "$STAGE"/dom0/usr/bin/qrexec-client; do
    install_elf "$ROOT" "$b" "${b#"$STAGE/dom0"}"
done

# --- bench helpers --------------------------------------------------------------
install -m 0755 "$HARNESS/tools/bt" "$ROOT/usr/bin/bt"
install_elf "$ROOT" "$HARNESS/tools/vchan-ping" /usr/bin/vchan-ping
install -m 0755 "$HERE_XH/dom0/init"               "$ROOT/init"
install -m 0755 "$HERE_XH/dom0/main.sh"            "$ROOT/bench/main.sh"
install -m 0644 "$HERE_XH/dom0/lib.sh"             "$ROOT/bench/lib.sh"
install -m 0755 "$HERE_XH/dom0/qrexec-policy-stub" "$ROOT/usr/bin/qrexec-policy-stub"
install -m 0755 "$HERE_XH/dom0/xen-block-script"   "$ROOT/etc/xen/scripts/block"
install -m 0755 "$HERE_XH/dom0/test.Echo"          "$ROOT/etc/qubes-rpc/test.Echo"
mkdir -p "$ROOT/bench/tests"
install -m 0755 "$HERE_XH"/dom0/tests/*.sh "$ROOT/bench/tests/"

cat > "$ROOT/etc/passwd" <<'EOF'
root:x:0:0:root:/root:/bin/sh
EOF
cat > "$ROOT/etc/group" <<'EOF'
root:x:0:
qubes:x:98:
EOF

pack_cpio "$ROOT" "$OUT" gzip
log "dom0 initramfs: $OUT ($(du -h "$OUT" | cut -f1) compressed, $(du -sh "$ROOT" | cut -f1) unpacked)"
