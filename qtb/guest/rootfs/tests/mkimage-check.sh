#!/bin/bash
# mkimage-check.sh - mkimage.sh reads its stages safely and records them.
#
# Works on a small build tree of its own (a few files per stage, the real
# package pool for mkfs.erofs and ldconfig), so it neither reads nor writes
# the real stages and images:
#
#   - the manifest names every stage with the content hash "imgtree.py
#     digest" gives; changing one byte of a stage, or one line of its .perms
#     file, changes that stage's hash and no other
#   - two runs on the same stages give the same image, bit for bit, also if
#     the second one works in another directory on another file system, on a
#     copy of the stages whose files were created in another order and have
#     other times, under another host name, time zone, locale and umask
#   - stages without onion alias rules: the manifest and a warning say so;
#     with a file the browser would not have written mkimage.sh fails
#   - while another process holds the stage lock exclusively mkimage.sh
#     waits and gives up after QTB_STAGE_LOCK_TIMEOUT; a shared holder (a
#     second reader) does not disturb it
#   - install_stage (lib/common.sh), the way this component replaces a
#     stage, waits for readers in the same way and swaps the whole stage
#   - a writer that ignores the lock and changes a stage during the merge
#     makes mkimage.sh fail
#   - QTB_EROFS_COMPRESS: the image is compressed, mounts, and has the same
#     content; an algorithm mkfs.erofs does not know fails
#   - a second mkimage.sh for the same variant waits for the first
#   - after every failed run the image of the last good run is still there
#
# shellcheck disable=SC2317  # the predicate functions are called through "check"
set -euo pipefail
# shellcheck source-path=SCRIPTDIR source=../lib/common.sh
. "$(dirname "$0")/../lib/common.sh"
need_root
need_tools python3 sha256sum flock
[ -x "$POOL/usr/bin/mkfs.erofs" ] || die "no mkfs.erofs in the pool $POOL (run steps/10-pool.sh)"

T=$RB/mkimage-check
B=$T/build                      # the build tree mkimage.sh is pointed at
S=$B/stage
IMG=$B/out/qtb-root.img
rm -rf "$T"
mkdir -p "$B/rootfs" "$S/10-base/usr/bin" "$S/10-base/etc" "$S/20-agents/usr/lib" \
    "$S/50-tb/opt/tor-browser/Browser" "$S/50-tb/etc/qtb" "$S/50-tb/home/user"
ln -s "$POOL" "$B/rootfs/pool"
ln -s usr/bin "$S/10-base/bin"
echo '#!/nothing' > "$S/10-base/usr/bin/sh"
echo 'root:x:0:0:root:/root:/bin/sh' > "$S/10-base/etc/passwd"
echo 'root:x:0:' > "$S/10-base/etc/group"
echo agent > "$S/20-agents/usr/lib/agent"
echo browser > "$S/50-tb/opt/tor-browser/Browser/firefox.real"
echo /opt/tor-browser/Browser > "$S/50-tb/etc/qtb/browser.cmd"
echo 0 > "$S/50-tb/counter"
# Something to copy, so that a merge takes a moment, and to compress.
head -c $((48 << 20)) /dev/zero | tr '\0' q > "$S/50-tb/filler"
: > "$S/10-base.perms"
: > "$S/20-agents.perms"
echo '/home/user 1000 1000 700' > "$S/50-tb.perms"

fail=0
ok() { echo "ok: $*"; }
bad() {
    echo "FAIL: $*"
    fail=1
}
check() {   # check DESCRIPTION COMMAND...: "ok" if the command succeeds
    local what=$1
    shift
    if "$@"; then
        ok "$what"
    else
        bad "$what"
        [ ! -f "$T/mk.log" ] || tail -5 "$T/mk.log"
    fi
}

mk() {   # mk [VAR=value...]: one mkimage.sh run on the test tree; output in $T/mk.log
    env QTB_BUILD="$B" QTB_LEAN='' QTB_EROFS_COMPRESS='' "$@" "$ROOTFS_SRC/mkimage.sh" > "$T/mk.log" 2>&1
}
install() {   # install [VAR=value...]: install_stage 20-agents from $T/new, as a build step would
    # shellcheck disable=SC2016  # expanded by the inner shell
    env QTB_BUILD="$B" "$@" bash -c '. "$1/lib/common.sh" && install_stage 20-agents "$2/new" "$2/new.perms"' \
        sh "$ROOTFS_SRC" "$T" > "$T/install.log" 2>&1
}
image_sum() { sha256sum "$IMG" | cut -d' ' -f1; }
image_bytes() { stat -c %s "$IMG"; }
manifest_digest() { sed -n "s/^stage $1 .* sha256 //p" "$IMG.manifest"; }
stage_digest() { python3 "$ROOTFS_SRC/tools/imgtree.py" digest "$S/$1" | cut -d' ' -f1; }
manifest_names() { [ -n "$(manifest_digest "$1")" ] && [ "$(manifest_digest "$1")" = "$(stage_digest "$1")" ]; }
kept() { [ "$(image_sum)" = "$good" ] && [ ! -e "$IMG.new" ]; }
said() { grep -q "$1" "$T/mk.log"; }
holder_pid=
hold() {   # hold shared|exclusive: another process takes the stage lock and keeps it
    flock "--$1" "$B/stage.lock" sleep 600 &
    holder_pid=$!
    # until it has the lock: an exclusive request cannot be granted then
    while flock --exclusive --nonblock "$B/stage.lock" true; do
        sleep 0.05
    done
}
release() {
    pkill -P "$holder_pid" 2>/dev/null || true
    kill "$holder_pid" 2>/dev/null || true
    wait "$holder_pid" 2>/dev/null || true
}

# ---- the manifest names its inputs ---------------------------------------------
mk || { cat "$T/mk.log"; die "mkimage.sh failed on the test tree"; }
good=$(image_sum)
for name in 10-base 20-agents 50-tb; do
    check "manifest has the content hash of stage $name" manifest_names "$name"
done
check "manifest says: compression none" grep -qx 'compression none' "$IMG.manifest"
check "a missing stage is named" grep -qx 'stage-missing 30-init' "$IMG.manifest"
check "no onion alias rules: the manifest says so" grep -qx 'onion-aliases none' "$IMG.manifest"
check "no onion alias rules: there is a warning" said '^WARNING: no onion alias rules'
check "second run succeeds" mk
check "second run: identical image" kept

# ---- same stages, another place --------------------------------------------------
# /dev/shm is a tmpfs, $QTB_BUILD normally is not: another order of directory
# entries, other inode numbers and block counts.
ELSE=$(mktemp -d /dev/shm/qtb-mkimage-check.XXXXXX)
trap 'rm -rf "$ELSE"' EXIT
mkdir -p "$ELSE/elsewhere/rootfs"
ln -s "$POOL" "$ELSE/elsewhere/rootfs/pool"
python3 - "$S" "$ELSE/elsewhere/stage" <<'PY'
import os
import shutil
import sys

src, dst = sys.argv[1:]
for d, dirs, files in os.walk(src):
    dirs.sort(reverse=True)
    here = os.path.join(dst, os.path.relpath(d, src))
    os.makedirs(here)
    os.chmod(here, os.stat(d).st_mode & 0o7777)
    for name in sorted(files + [n for n in dirs if os.path.islink(os.path.join(d, n))], reverse=True):
        shutil.copy(os.path.join(d, name), os.path.join(here, name), follow_symlinks=False)
PY
elsewhere() {
    # shellcheck disable=SC2016  # expanded by the inner shell
    unshare --uts -- /bin/bash -c 'hostname some-other-machine && umask 077 && exec "$@"' sh \
        env QTB_BUILD="$ELSE/elsewhere" QTB_LEAN='' QTB_EROFS_COMPRESS='' TZ=Asia/Kolkata LC_ALL=C \
        "$ROOTFS_SRC/mkimage.sh" > "$T/mk.log" 2>&1
}
same_elsewhere() {
    cmp "$IMG" "$ELSE/elsewhere/out/qtb-root.img" && cmp "$IMG.files" "$ELSE/elsewhere/out/qtb-root.img.files" \
        && cmp "$IMG.manifest" "$ELSE/elsewhere/out/qtb-root.img.manifest"
}
check "a run in another place succeeds" elsewhere
check "a run in another place: image, file list and manifest identical" same_elsewhere
rm -rf "$ELSE"

# ---- onion alias rules -----------------------------------------------------------
mkdir -p "$S/50-tb$(dirname "$ALIASES_FILE")"
echo '{"lastCheck":0,"channels":[]}' > "$S/50-tb$ALIASES_FILE"
if mk; then
    bad "mkimage.sh accepted a wrong onion-aliases.json"
else
    check "wrong onion-aliases.json: mkimage.sh says why" said 'wrong onion alias rules in the image tree'
    check "wrong onion-aliases.json: old image kept" kept
fi
rm -r "$S/50-tb/opt/tor-browser/Browser/TorBrowser"

before_base=$(manifest_digest 10-base)
before_tb=$(manifest_digest 50-tb)
before_agents=$(manifest_digest 20-agents)
echo agenu > "$S/20-agents/usr/lib/agent"
check "run after changing one byte of 20-agents" mk
one_changed() {
    [ "$(manifest_digest 20-agents)" != "$before_agents" ] && [ "$(manifest_digest 10-base)" = "$before_base" ] \
        && [ "$(manifest_digest 50-tb)" = "$before_tb" ] && [ "$(image_sum)" != "$good" ]
}
check "one changed byte: that stage's hash changes, the others do not" one_changed
echo '/home/user 1000 1000 750' > "$S/50-tb.perms"
check "run after changing a .perms line" mk
perms_counted() { [ "$(manifest_digest 50-tb)" != "$before_tb" ]; }
check "a changed .perms line changes the stage's hash" perms_counted
good=$(image_sum)

# ---- the lock ---------------------------------------------------------------------
hold exclusive
if mk QTB_STAGE_LOCK_TIMEOUT=1; then
    bad "mkimage.sh ran while the stage lock was held exclusively"
else
    check "exclusive holder: mkimage.sh gives up after the timeout" said 'could not take the shared lock'
    check "exclusive holder: old image kept" kept
fi
release
hold shared
check "shared holder: mkimage.sh runs" mk QTB_STAGE_LOCK_TIMEOUT=1
mkdir -p "$T/new/usr/lib"
echo replaced > "$T/new/usr/lib/agent2"
: > "$T/new.perms"
if install QTB_STAGE_LOCK_TIMEOUT=1; then
    bad "install_stage replaced a stage while a reader held the lock"
else
    check "shared holder: install_stage waits, the stage is untouched" test -f "$S/20-agents/usr/lib/agent"
fi
release
swapped() {
    [ -f "$S/20-agents/usr/lib/agent2" ] && [ ! -e "$S/20-agents/usr/lib/agent" ] \
        && [ -z "$(find "$S" -maxdepth 1 -name '.*' -print)" ]
}
check "install_stage without contention" install
check "install_stage swaps the whole stage and leaves nothing behind" swapped
check "run after install_stage" mk
good=$(image_sum)

# ---- two runs at once -------------------------------------------------------------
flock --exclusive "$B/rootfs/default/mkimage.lock" sleep 600 &
holder_pid=$!
while flock --exclusive --nonblock "$B/rootfs/default/mkimage.lock" true; do
    sleep 0.05
done
if mk QTB_STAGE_LOCK_TIMEOUT=1; then
    bad "a second mkimage.sh ran while the first held the variant's working tree"
else
    check "second mkimage.sh for the same variant: waits, then gives up" said 'another mkimage.sh is still building'
    check "second mkimage.sh for the same variant: old image kept" kept
fi
release

# ---- a writer that ignores the lock ---------------------------------------------
# It replaces one small file over and over, by rename, so that a reader
# always finds a complete file and never the same one for long.
(
    i=0
    while :; do
        i=$((i + 1))
        echo "$i" > "$T/counter.next"
        mv "$T/counter.next" "$S/50-tb/counter"
    done
) &
writer=$!
sleep 0.2
if mk; then
    bad "mkimage.sh made an image of a stage that changed under it"
else
    check "unlocked writer: mkimage.sh fails and says why" said 'a stage changed while it was being read'
    check "unlocked writer: old image kept" kept
fi
kill "$writer"
wait "$writer" 2>/dev/null || true

# ---- compression ----------------------------------------------------------------
check "run after the writer stopped" mk
plain_bytes=$(image_bytes)
cp "$IMG.files" "$T/plain.files"
check "QTB_EROFS_COMPRESS=lz4hc builds" mk QTB_EROFS_COMPRESS=lz4hc
compressed() {
    grep -qx 'compression lz4hc' "$IMG.manifest" && [ "$(image_bytes)" -lt "$plain_bytes" ] \
        && cmp -s "$IMG.files" "$T/plain.files"
}
check "lz4hc: smaller image ($(image_bytes) of $plain_bytes bytes), same entries, named in the manifest" compressed
mounts() {
    # shellcheck disable=SC2016  # expanded by the inner shell
    unshare --mount --propagation private -- /bin/sh -eu -c '
        mount -t tmpfs tmpfs /mnt
        mkdir /mnt/img
        mount -t erofs -o ro,loop "$1" /mnt/img
        python3 "$2" list /mnt/img | cmp -s - "$1.files"
    ' sh "$IMG" "$ROOTFS_SRC/tools/imgtree.py"
}
check "the compressed image mounts and holds what its .files list says" mounts
good=$(image_sum)
if mk QTB_EROFS_COMPRESS=no-such-algorithm; then
    bad "mkimage.sh accepted an unknown compression algorithm"
else
    check "unknown algorithm: mkimage.sh fails, old image kept" kept
fi
check "QTB_EROFS_COMPRESS=none builds" mk QTB_EROFS_COMPRESS=none
plain() { grep -qx 'compression none' "$IMG.manifest" && [ "$(image_bytes)" = "$plain_bytes" ]; }
check "QTB_EROFS_COMPRESS=none: uncompressed" plain

rm -rf "$T"
[ "$fail" = 0 ] && echo "PASS: stage lock, input hashes and compression option of mkimage.sh"
exit "$fail"
