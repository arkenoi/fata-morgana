#!/bin/bash
# build.sh -- build the guest's PID 1 and session programs and populate stage
# 30-init (DESIGN.md section 11).
#
#   ./build.sh            build everything from scratch
#   ./build.sh clean      remove the build directory and the stage
#
# Output:
#   $QTB_BUILD/init/bin/          the six static programs
#   $QTB_BUILD/init/MANIFEST      tool versions and SHA-256 of every program
#   $QTB_BUILD/stage/30-init/     files at their final paths
#   $QTB_BUILD/stage/30-init.perms  "path uid gid mode" for entries that are
#                                 not root:root with the file's own mode (none
#                                 here, so the file is empty)
#
# Needs: musl-gcc (Ubuntu/Debian package musl-tools) and the kernel's
# user-space headers (linux-libc-dev). Nothing is downloaded.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
: "${QTB_BUILD:=$HOME/.cache/qtb-build}"
OUT="$QTB_BUILD/init"
if [ "${1:-}" = clean ]; then
    rm -rf "${OUT:?}"
    mkdir -p "$QTB_BUILD"
    flock --exclusive --timeout "${QTB_STAGE_LOCK_TIMEOUT:-300}" "$QTB_BUILD/stage.lock" \
        rm -rf "$QTB_BUILD/stage/30-init" "$QTB_BUILD/stage/30-init.perms"
    exit 0
fi

# The stage is made here and put in place at the end by ../swap-stage.sh,
# under the lock that guest/rootfs/mkimage.sh reads the stages with.
STAGE="$QTB_BUILD/stage/.30-init.new"
PERMS="$STAGE.perms"

command -v musl-gcc >/dev/null || { echo "build.sh: musl-gcc not found (install musl-tools)" >&2; exit 1; }

rm -rf "${OUT:?}/bin" "${OUT:?}/kinc" "${STAGE:?}" "${PERMS:?}"
mkdir -p "$OUT/bin" "$OUT/kinc" "$STAGE"

# musl-gcc does not see the kernel's user-space headers (<linux/rtnetlink.h>,
# <linux/random.h>). Give it exactly those three directories and nothing else
# from the glibc include tree.
ARCH_INC="/usr/include/$(gcc -print-multiarch)"
for d in /usr/include/linux /usr/include/asm-generic "$ARCH_INC/asm"; do
    [ -d "$d" ] || { echo "build.sh: $d missing (install linux-libc-dev)" >&2; exit 1; }
done
ln -s /usr/include/linux "$OUT/kinc/linux"
ln -s /usr/include/asm-generic "$OUT/kinc/asm-generic"
ln -s "$ARCH_INC/asm" "$OUT/kinc/asm"

# _FORTIFY_SOURCE is left out on purpose: musl has no fortified wrappers, the
# macro would claim a protection that is not there.
CFLAGS=(-std=gnu11 -O2 -D_GNU_SOURCE -isystem "$OUT/kinc"
        -Wall -Wextra -Werror -Wformat=2 -Wshadow -Wstrict-prototypes
        -Wmissing-prototypes -Wpointer-arith -Wcast-qual -Wwrite-strings -Wvla
        -fPIE -fstack-protector-strong -fstack-clash-protection -fcf-protection=full
        -fno-strict-aliasing -ffunction-sections -fdata-sections
        "-ffile-prefix-map=$HERE=.")
# shellcheck disable=SC2054  # the commas belong to the linker options
LDFLAGS=(-static-pie -s -Wl,-z,relro,-z,now,-z,noexecstack -Wl,--gc-sections)

build() {   # build NAME SOURCE...
    local name="$1"; shift
    local srcs=()
    for s in "$@"; do srcs+=("$HERE/src/$s"); done
    musl-gcc "${CFLAGS[@]}" "${LDFLAGS[@]}" -o "$OUT/bin/$name" "${srcs[@]}"
}

build qtb-init    qtb-init.c common.c qdb.c net.c
build qtb-session qtb-session.c common.c x11.c
build qtb-ready   qtb-ready.c common.c qdb.c
build qtb-rpc     qtb-rpc.c common.c qdb.c net.c
build poweroff    poweroff.c common.c
build logger      logger.c common.c

# Every program must be static: the image may not contain what a dynamic
# loader would look for.
for f in "$OUT"/bin/*; do
    if readelf -l "$f" | grep -q 'Requesting program interpreter'; then
        echo "build.sh: $f is not static" >&2; exit 1
    fi
done

# ---- stage ---------------------------------------------------------------------
install -D -m 0755 "$OUT/bin/qtb-init"    "$STAGE/sbin/init"
install -D -m 0755 "$OUT/bin/poweroff"    "$STAGE/sbin/poweroff"
install -D -m 0755 "$OUT/bin/qtb-session" "$STAGE/usr/lib/qtb/qtb-session"
install -D -m 0755 "$OUT/bin/qtb-ready"   "$STAGE/usr/lib/qtb/qtb-ready"
install -D -m 0755 "$OUT/bin/qtb-rpc"     "$STAGE/usr/lib/qtb/qtb-rpc"
install -D -m 0755 "$OUT/bin/logger"      "$STAGE/usr/bin/logger"

# The qrexec services are symlinks to static programs that look at the name
# they were called by: no shell on the path of the preload checkpoint.
# qubes.SetMonitorLayout is shipped by guest/agents.
mkdir -p "$STAGE/etc/qubes-rpc"
for svc in qubes.WaitForRunningSystem qubes.WaitForSession; do
    ln -s /usr/lib/qtb/qtb-ready "$STAGE/etc/qubes-rpc/$svc"
done
for svc in qubes.WaitForNetworkUplink qubes.SuspendPre qubes.SuspendPost \
           qubes.SuspendPreAll qubes.SuspendPostAll qubes.VMShell qubes.VMRootShell; do
    ln -s /usr/lib/qtb/qtb-rpc "$STAGE/etc/qubes-rpc/$svc"
done

: > "$PERMS"
"$HERE/../swap-stage.sh" 30-init

{
    echo "# guest/init build manifest"
    echo "musl-gcc: $(musl-gcc --version | head -1)"
    echo "musl-tools: $(dpkg-query -W -f '${Version}' musl-tools 2>/dev/null || echo unknown)"
    echo "linux-libc-dev: $(dpkg-query -W -f '${Version}' linux-libc-dev 2>/dev/null || echo unknown)"
    (cd "$OUT/bin" && sha256sum -- *)
} > "$OUT/MANIFEST"

echo "built: $OUT/bin ($(du -cb "$OUT"/bin/* | tail -1 | cut -f1) bytes in $(find "$OUT/bin" -type f | wc -l) programs)"
echo "stage: $QTB_BUILD/stage/30-init"
