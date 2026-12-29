#!/bin/sh
# swap-stage.sh NAME -- put a freshly built stage in the place of the old one.
#
# The stages below $QTB_BUILD/stage are written by four components and read
# by guest/rootfs/mkimage.sh, possibly at the same time. So a build never
# works in the stage itself. It prepares
#
#   $QTB_BUILD/stage/.NAME.new          the directory
#   $QTB_BUILD/stage/.NAME.new.perms    and its list(s): .perms always,
#   $QTB_BUILD/stage/.NAME.new.SUFFIX   others if the component has them
#
# and calls this script as its last step. Only here, for a few renames, the
# lock $QTB_BUILD/stage.lock is held exclusively; mkimage.sh holds it shared
# while it copies the stages. A build that fails half-way therefore leaves
# the old stage as it was.
#
# Environment:
#   QTB_BUILD                build directory (default $HOME/.cache/qtb-build)
#   QTB_STAGE_LOCK_TIMEOUT   seconds to wait for the lock (default 300); then
#                            the script fails and the old stage stays
#
# Exit status 0 only if the new stage and all its lists are in place.
set -eu

[ $# = 1 ] || { echo "usage: $0 NAME" >&2; exit 2; }
name=$1
stage=${QTB_BUILD:-$HOME/.cache/qtb-build}/stage
lock=${stage%/stage}/stage.lock
timeout=${QTB_STAGE_LOCK_TIMEOUT:-300}
new=$stage/.$name.new
old=$stage/.$name.old

case $name in
"" | .* | */*) echo "swap-stage.sh: not a stage name: '$name'" >&2; exit 2 ;;
esac
[ -d "$new" ] || { echo "swap-stage.sh: no new stage at $new" >&2; exit 1; }
[ -f "$new.perms" ] || { echo "swap-stage.sh: $new.perms is missing" >&2; exit 1; }

rm -rf "$old"
exec 9>>"$lock"
flock --exclusive --timeout "$timeout" 9 || {
    echo "swap-stage.sh: could not take the exclusive lock $lock within $timeout s (an image is being made, or another build holds it); $stage/$name is unchanged" >&2
    exit 1
}
# From here to the last rename an interrupt would leave a mixture.
trap '' HUP INT TERM
if [ -e "$stage/$name" ]; then
    mv "$stage/$name" "$old"
fi
mv "$new" "$stage/$name"
for list in "$new".*; do
    mv "$list" "$stage/$name.${list#"$new".}"
done
trap - HUP INT TERM
flock --unlock 9
exec 9>&-
rm -rf "$old"
