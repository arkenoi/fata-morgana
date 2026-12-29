#!/usr/bin/env python3
"""
readlist.py - do what qtb-init's page-cache warmer does, and time it.

  readlist.py [--evict HOSTFILE] ROOT LIST

Reads every file named in LIST (one absolute path per line, "#" starts a
comment line; the format of /etc/qtb/prefetch.list) below ROOT from beginning
to end, in order, in 256 KiB pieces, and prints one line:

  files=N missing=M bytes=B seconds=S

With --evict the page cache of HOSTFILE (the image file ROOT is mounted
from) is dropped first with posix_fadvise(DONTNEED); nothing else on the
machine is touched.

Standard library only.
"""
import argparse
import os
import sys
import time

CHUNK = 262144


def evict(path):
    fd = os.open(path, os.O_RDONLY)
    try:
        os.fsync(fd)
        os.posix_fadvise(fd, 0, 0, os.POSIX_FADV_DONTNEED)
    finally:
        os.close(fd)


def read_list(root, listfile):
    """Returns (files read, files missing, bytes read)."""
    files = missing = total = 0
    with open(listfile) as f:
        paths = [line.rstrip("\n") for line in f]
    for path in paths:
        if not path or path.startswith("#"):
            continue
        try:
            fd = os.open(root + path, os.O_RDONLY)
        except OSError:
            missing += 1
            continue
        try:
            while True:
                data = os.read(fd, CHUNK)
                if not data:
                    break
                total += len(data)
        finally:
            os.close(fd)
        files += 1
    return files, missing, total


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--evict", metavar="HOSTFILE")
    ap.add_argument("root")
    ap.add_argument("list")
    a = ap.parse_args()
    if a.evict:
        evict(a.evict)
    start = time.monotonic()
    files, missing, total = read_list(a.root.rstrip("/"), a.list)
    print("files=%d missing=%d bytes=%d seconds=%.3f" % (files, missing, total, time.monotonic() - start))
    return 0


if __name__ == "__main__":
    sys.exit(main())
