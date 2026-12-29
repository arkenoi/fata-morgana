#!/bin/bash
# 60-stage-tb.sh - assemble stage 50-tb from the scrubbed seed.
#
# Stage 50-tb is the browser tree with the scrubbed profile seed, /home/user
# and /etc/qtb (browser.cmd, browser.env, prefetch.list).  Its .perms file
# lists everything that is not root's: the writable trees belong to "user"
# (1000:1000), because the overlays qtb-init mounts over them take owner and
# mode of the lower directory.
#
# prefetch.list is kept if steps/70-prefetch.sh has already measured one for
# this variant; otherwise the stage gets a list with only a comment, which
# makes qtb-init's warmer do nothing.
set -euo pipefail
# shellcheck source-path=SCRIPTDIR source=../lib/common.sh
. "$(dirname "$0")/../lib/common.sh"
need_root

V=$RB/$VARIANT
[ -d "$V/seed-scrubbed" ] || die "missing $V/seed-scrubbed (run steps/50-seed.sh)"

rm -rf "$V/50-tb"
cp -a "$V/seed-scrubbed" "$V/50-tb"
if [ -f "$V/prefetch.list" ]; then
    cp "$V/prefetch.list" "$V/50-tb/etc/qtb/prefetch.list"
else
    echo "# No prefetch list has been measured for this image (steps/70-prefetch.sh)." \
        > "$V/50-tb/etc/qtb/prefetch.list"
fi
chmod 0644 "$V/50-tb/etc/qtb/prefetch.list"
find "$V/50-tb" -exec touch -h -d "@$QTB_EPOCH" {} +

if find "$V/50-tb" \( -type b -o -type c -o -type p -o -type s -o -perm /6000 \) | grep -q .; then
    die "special files or setuid/setgid entries in $V/50-tb"
fi
{
    echo "# path uid gid mode"
    (cd "$V/50-tb" && find . \( ! -uid 0 -o ! -gid 0 \) -printf '/%P %U %G %m\n' | LC_ALL=C sort)
} > "$V/50-tb.perms"

if [ "$VARIANT" = default ]; then
    install_stage 50-tb "$V/50-tb" "$V/50-tb.perms"
fi
log "stage 50-tb ($VARIANT): $(du -sh "$V/50-tb" | cut -f1), $(($(wc -l < "$V/50-tb.perms") - 1)) entries owned by uid 1000"
