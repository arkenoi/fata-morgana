#!/usr/bin/env python3
"""
imgtree.py - assemble and check the directory tree that becomes the image.

  imgtree.py merge  TREE STAGE [STAGE ...]   merge stage directories, in order
  imgtree.py check  TREE                     no setuid/setgid, no special files
  imgtree.py stamp  TREE SECONDS             one mtime for every entry
  imgtree.py list   TREE                     manifest lines on stdout
  imgtree.py digest STAGE                    content hash of a stage directory

"merge": a stage is a directory with files at their final paths; the file
STAGE.perms next to it (optional) has lines "path uid gid mode" for the
entries that are not root:root with the file's own mode.  Whatever a stage
file's owner is on the build machine, it becomes root:root unless the perms
file says otherwise.  A path may contain spaces: the three numbers are taken
from the right.  Later stages win over earlier ones (reported on stderr).
The base stage uses the merged-/usr layout (/bin, /sbin, /lib, /lib64 are
symlinks); a stage that ships, say, sbin/init as a real directory entry is
merged through the symlink into usr/sbin.

"list" prints, per entry: type, octal mode, uid, gid, size, SHA-256 (files)
or link target (symlinks), path.

"digest" prints "SHA-256 entries bytes" for a stage: the hash covers, per
entry, type, mode, size, content hash or link target and path, and then the
contents of STAGE.perms.  It is what the stage contributes to an image and
nothing else: owners and times on the build machine are left out, because
"merge" replaces them.  mkimage.sh records it in the image's manifest and
uses it to notice a stage that changed while it was being copied.

Standard library only.
"""
import hashlib
import os
import shutil
import stat
import sys


def resolve_dir(tree, rel):
    """
    Where a stage directory lands in the tree: the same path, or, if the tree
    has a symlink to a directory there, that directory.
    """
    dst = os.path.join(tree, rel) if rel else tree
    hops = 0
    while os.path.islink(dst):
        hops += 1
        if hops > 8:
            raise RuntimeError("symlink loop at " + dst)
        target = os.readlink(dst)
        if target.startswith("/"):
            dst = tree + target
        else:
            dst = os.path.normpath(os.path.join(os.path.dirname(dst), target))
        if not (dst + "/").startswith(tree + "/"):
            raise RuntimeError("symlink leaves the image: " + rel)
    return dst


def merge_stage(tree, stage, overrides):
    for d, dirs, files in os.walk(stage):
        rel = os.path.relpath(d, stage)
        rel = "" if rel == "." else rel
        dst_dir = resolve_dir(tree, rel)
        if os.path.lexists(dst_dir) and not os.path.isdir(dst_dir):
            raise RuntimeError("%s: a directory of stage %s is a file in the image" % (rel, stage))
        if not os.path.lexists(dst_dir):
            os.makedirs(dst_dir)
            os.chmod(dst_dir, stat.S_IMODE(os.lstat(d).st_mode))
        # a symlink to a directory is an entry to copy, not a directory to enter
        for name in [n for n in dirs if os.path.islink(os.path.join(d, n))]:
            dirs.remove(name)
            files.append(name)
        for name in sorted(files):
            src, dst = os.path.join(d, name), os.path.join(dst_dir, name)
            st = os.lstat(src)
            if not (stat.S_ISREG(st.st_mode) or stat.S_ISLNK(st.st_mode)):
                raise RuntimeError("special file in stage: " + src)
            if os.path.lexists(dst):
                if os.path.isdir(dst) and not os.path.islink(dst):
                    raise RuntimeError("%s: a file of stage %s is a directory in the image" % (src, stage))
                overrides.append(os.path.join("/", rel, name))
                os.unlink(dst)
            if stat.S_ISLNK(st.st_mode):
                os.symlink(os.readlink(src), dst)
            else:
                shutil.copyfile(src, dst)
                os.chmod(dst, stat.S_IMODE(st.st_mode))


def apply_perms(tree, perms):
    with open(perms) as f:
        for ln, line in enumerate(f, 1):
            line = line.rstrip("\n")
            if not line.strip() or line.startswith("#"):
                continue
            try:
                path, uid, gid, mode = line.rsplit(None, 3)
                uid, gid, mode = int(uid), int(gid), int(mode, 8)
            except ValueError:
                raise RuntimeError("%s:%d: expected 'path uid gid mode'" % (perms, ln)) from None
            rel = path.lstrip("/")
            target = os.path.join(resolve_dir(tree, os.path.dirname(rel)), os.path.basename(rel))
            if not os.path.lexists(target):
                raise RuntimeError("%s:%d: %s is not in the image" % (perms, ln, path))
            if mode & 0o6000:
                raise RuntimeError("%s:%d: setuid/setgid mode for %s" % (perms, ln, path))
            os.chown(target, uid, gid, follow_symlinks=False)
            if not os.path.islink(target):
                os.chmod(target, mode)


def entries(tree):
    for d, dirs, files in os.walk(tree):
        dirs.sort()
        for name in sorted(dirs + files):
            yield os.path.join(d, name)


def cmd_merge(tree, stages):
    if os.path.lexists(tree):
        shutil.rmtree(tree)
    os.makedirs(tree)
    os.chmod(tree, 0o755)
    for stage in stages:
        stage = stage.rstrip("/")
        overrides = []
        merge_stage(tree, stage, overrides)
        for path in overrides:
            print("imgtree: %s of stage %s replaces an earlier stage's file" % (path, os.path.basename(stage)),
                  file=sys.stderr)
    # ownership first for everything, then the exceptions of every stage
    os.chown(tree, 0, 0)
    for p in entries(tree):
        os.chown(p, 0, 0, follow_symlinks=False)
    for stage in stages:
        perms = stage.rstrip("/") + ".perms"
        if os.path.isfile(perms):
            apply_perms(tree, perms)


def cmd_check(tree):
    bad = []
    for p in entries(tree):
        st = os.lstat(p)
        if not (stat.S_ISREG(st.st_mode) or stat.S_ISDIR(st.st_mode) or stat.S_ISLNK(st.st_mode)):
            bad.append("special file: " + p)
        elif st.st_mode & 0o6000 and not stat.S_ISLNK(st.st_mode):
            bad.append("setuid/setgid: " + p)
    for line in bad:
        print(line, file=sys.stderr)
    return 1 if bad else 0


def cmd_stamp(tree, seconds):
    os.utime(tree, (seconds, seconds))
    for p in entries(tree):
        os.utime(p, (seconds, seconds), follow_symlinks=False)


def describe(p):
    """(type letter, lstat result, size, content hash or link target) of one entry."""
    st = os.lstat(p)
    if stat.S_ISLNK(st.st_mode):
        return "l", st, 0, "-> " + os.readlink(p)
    if stat.S_ISDIR(st.st_mode):
        return "d", st, 0, "-"
    if not stat.S_ISREG(st.st_mode):
        return "?", st, 0, "-"              # "merge" and "check" refuse these
    h = hashlib.sha256()
    with open(p, "rb") as f:
        for block in iter(lambda: f.read(1 << 20), b""):
            h.update(block)
    return "f", st, st.st_size, h.hexdigest()


def cmd_list(tree):
    for p in entries(tree):
        kind, st, size, extra = describe(p)
        print("%s %04o %d %d %d %s %s" % (kind, stat.S_IMODE(st.st_mode), st.st_uid, st.st_gid, size, extra,
                                          p[len(tree):]))


def cmd_digest(stage):
    h = hashlib.sha256()
    count = total = 0
    for p in entries(stage):
        kind, st, size, extra = describe(p)
        line = "%s %04o %d %s %s\n" % (kind, stat.S_IMODE(st.st_mode), size, extra, p[len(stage):])
        h.update(line.encode("utf-8", "surrogateescape"))
        count += 1
        total += size
    perms = stage + ".perms"
    if os.path.isfile(perms):
        with open(perms, "rb") as f:
            h.update(b"perms\n" + f.read())
    print("%s %d %d" % (h.hexdigest(), count, total))


def main():
    args = sys.argv[1:]
    try:
        if len(args) >= 3 and args[0] == "merge":
            cmd_merge(os.path.abspath(args[1]), [os.path.abspath(s) for s in args[2:]])
            return 0
        if len(args) == 2 and args[0] == "check":
            return cmd_check(os.path.abspath(args[1]))
        if len(args) == 3 and args[0] == "stamp":
            cmd_stamp(os.path.abspath(args[1]), int(args[2]))
            return 0
        if len(args) == 2 and args[0] == "list":
            cmd_list(os.path.abspath(args[1]))
            return 0
        if len(args) == 2 and args[0] == "digest":
            cmd_digest(os.path.abspath(args[1]).rstrip("/"))
            return 0
    except RuntimeError as e:
        sys.exit("imgtree.py: %s" % e)
    except OSError as e:
        # an entry that vanishes or changes type under the reader
        sys.exit("imgtree.py: %s: %s (is the directory being rewritten?)" % (args[0], e))
    sys.exit(__doc__)


if __name__ == "__main__":
    sys.exit(main())
