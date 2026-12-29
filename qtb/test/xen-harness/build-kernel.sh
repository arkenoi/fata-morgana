#!/bin/bash
# Build the bench kernel (linux-6.18.71): one image usable as Xen PV dom0 and
# as Xen PVH domU.  Output: $KTREE/arch/x86/boot/bzImage and $KTREE/vmlinux.
#
#   ./build-kernel.sh           build if missing / config fragment changed
#   FORCE=1 ./build-kernel.sh   always rebuild
set -euo pipefail
. "$(dirname "$0")/env.sh"

FRAG="$HERE_XH/harness.config"
STAMP="$KTREE/.harness-config.sha256"

mkdir -p "$KTREE" "$HARNESS/logs"
if [ ! -f "$KTREE/Makefile" ]; then
    log "extracting $(basename "$KSRC_TARBALL") into $KTREE"
    $NICE tar -xJf "$KSRC_TARBALL" -C "$KTREE" --strip-components=1
fi

want="$(sha256sum < "$FRAG")"
if [ -z "${FORCE:-}" ] && [ -f "$KTREE/arch/x86/boot/bzImage" ] && [ "$(cat "$STAMP" 2>/dev/null)" = "$want" ]; then
    log "kernel up to date: $KTREE/arch/x86/boot/bzImage"
    exit 0
fi

cd "$KTREE"
log "configuring (tinyconfig + harness.config)"
make -s tinyconfig
# merge_config.sh -m only merges; olddefconfig then resolves dependencies.
KCONFIG_CONFIG=.config scripts/kconfig/merge_config.sh -m .config "$FRAG" >"$HARNESS/logs/kernel-merge.log" 2>&1
make -s olddefconfig

# Fail early if Kconfig dependency resolution dropped anything the fragment
# asked for ("=y" lines only; "=n" lines are best-effort).
missing=0
while IFS='=' read -r sym val; do
    [ "$val" = y ] || continue
    grep -q "^${sym}=y" .config || { log "dropped by Kconfig: $sym"; missing=1; }
done < <(grep -E '^CONFIG_[A-Za-z0-9_]+=y' "$FRAG")
[ "$missing" = 0 ] || die "harness.config asks for symbols Kconfig did not keep; see $KTREE/.config"

log "building (make -j$JOBS)"
start=$(date +%s)
$NICE make -j"$JOBS" bzImage >"$HARNESS/logs/kernel-build.log" 2>&1 || { tail -30 "$HARNESS/logs/kernel-build.log" >&2; die "kernel build failed"; }
end=$(date +%s)
echo "$want" > "$STAMP"
log "kernel built in $((end-start)) s: $(ls -la arch/x86/boot/bzImage | awk '{print $5}') bytes"
