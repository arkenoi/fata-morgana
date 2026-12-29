#!/usr/bin/env python3
"""
imgpkgs.py - which Debian packages the image's files come from.

  imgpkgs.py IMAGE.files POOL

IMAGE.files is the entry list mkimage.sh writes; POOL is the package pool.
Prints "package version files bytes" for every pool package that owns at
least one regular file of the image, and one line for the files no package
owns (the other stages, generated and fixed files).  A file counts for a
package only if the image's content is byte-identical to the pool's.

Standard library only.
"""
import glob
import hashlib
import os
import sys


def main():
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    listing, pool = sys.argv[1], sys.argv[2]
    owner = {}
    for lst in glob.glob(pool + "/var/lib/dpkg/info/*.list"):
        pkg = os.path.basename(lst)[:-len(".list")].split(":")[0]
        with open(lst) as f:
            for line in f:
                owner[line.rstrip("\n")] = pkg
    version = {}
    with open(pool + "/var/lib/dpkg/status") as f:
        pkg = None
        for line in f:
            if line.startswith("Package: "):
                pkg = line.split()[1]
            elif line.startswith("Version: ") and pkg:
                version[pkg] = line.split()[1]
    stats = {}
    with open(listing) as f:
        for line in f:
            kind, _mode, _uid, _gid, size, digest, path = line.rstrip("\n").split(" ", 6)
            if kind != "f":
                continue
            pkg = owner.get(path)
            if pkg:
                h = hashlib.sha256()
                try:
                    with open(pool + path, "rb") as g:
                        h.update(g.read())
                except OSError:
                    pkg = None
                if pkg and h.hexdigest() != digest:
                    pkg = None
            entry = stats.setdefault(pkg or "(no-package)", [0, 0])
            entry[0] += 1
            entry[1] += int(size)
    for pkg in sorted(stats, key=lambda p: (-stats[p][1], p)):
        print("%s %s %d %d" % (pkg, version.get(pkg, "-"), stats[pkg][0], stats[pkg][1]))
    return 0


if __name__ == "__main__":
    sys.exit(main())
