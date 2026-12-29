#!/usr/bin/env python3
"""
ovlmerge.py - apply the upper directory of an overlayfs to a plain tree.

  ovlmerge.py UPPER TARGET

After a browser run, UPPER holds what the run changed below one mount point:
new and rewritten files, and whiteouts (character devices 0:0) for what it
deleted.  TARGET is the directory that was the lower layer of that mount, as
a plain copy.  Afterwards TARGET looks like the merged directory looked to
the browser, with owners, modes and times of the upper entries, and without
any whiteout: the result has to be storable in the image.

Standard library only.
"""
import os
import shutil
import stat
import sys


def remove(path):
    if os.path.islink(path) or not os.path.isdir(path):
        os.unlink(path)
    else:
        shutil.rmtree(path)


def copy_meta(src, dst):
    st = os.lstat(src)
    os.chown(dst, st.st_uid, st.st_gid, follow_symlinks=False)
    if not stat.S_ISLNK(st.st_mode):
        os.chmod(dst, stat.S_IMODE(st.st_mode))
    os.utime(dst, ns=(st.st_atime_ns, st.st_mtime_ns), follow_symlinks=False)


def is_opaque(path):
    try:
        return os.getxattr(path, "trusted.overlay.opaque") == b"y"
    except OSError:
        return False


def apply(upper, target):
    for name in sorted(os.listdir(upper)):
        src, dst = os.path.join(upper, name), os.path.join(target, name)
        st = os.lstat(src)
        if stat.S_ISCHR(st.st_mode) and st.st_rdev == 0:        # whiteout
            if os.path.lexists(dst):
                remove(dst)
        elif stat.S_ISDIR(st.st_mode):
            if os.path.lexists(dst) and (is_opaque(src) or os.path.islink(dst) or not os.path.isdir(dst)):
                remove(dst)
            if not os.path.lexists(dst):
                os.mkdir(dst)
            apply(src, dst)
            copy_meta(src, dst)
        elif stat.S_ISREG(st.st_mode) or stat.S_ISLNK(st.st_mode):
            if os.path.lexists(dst):
                remove(dst)
            if stat.S_ISLNK(st.st_mode):
                os.symlink(os.readlink(src), dst)
            else:
                shutil.copyfile(src, dst)
            copy_meta(src, dst)
        else:
            raise RuntimeError("unexpected file type in overlay upper: " + src)


def main():
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    upper, target = sys.argv[1], sys.argv[2]
    if not os.path.isdir(upper) or not os.path.isdir(target):
        sys.exit("ovlmerge.py: both arguments must be directories")
    apply(upper, target)
    copy_meta(upper, target)


if __name__ == "__main__":
    main()
