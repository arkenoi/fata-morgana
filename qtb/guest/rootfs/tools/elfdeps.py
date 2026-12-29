#!/usr/bin/env python3
"""
elfdeps.py - shared-library dependencies of the ELF files in a directory tree.

  elfdeps.py check TREE [--pool POOL]

Every ELF file below TREE is read (no external tool, no code from TREE is
run) and each of its DT_NEEDED entries, and its program interpreter, must be
found inside TREE.  With --pool, a library that is missing is copied from the
package pool, together with the symlinks that lead to it and with its own
dependencies, and reported on stdout as "added <path>".  Anything that cannot
be found in either place is reported as "unresolved" and makes the exit status
1.

A needed name is looked up the way the dynamic loader would inside the image:
DT_RUNPATH/DT_RPATH of the file ($ORIGIN expanded), the directories named in
TREE's /etc/ld.so.conf (and the files it includes), then the default
directories.  One rule is an approximation: the directory of the file itself
is searched too.  That covers application-private libraries which the
application loads by absolute path before anything needs them (libxul.so and
its neighbours in /opt/tor-browser/Browser).

The module is also imported by mkbase.py.  Standard library only.
"""
import argparse
import glob
import os
import shutil
import struct
import sys

DEFAULT_DIRS = ["/lib/x86_64-linux-gnu", "/usr/lib/x86_64-linux-gnu", "/lib", "/usr/lib"]

PT_LOAD, PT_DYNAMIC, PT_INTERP = 1, 2, 3
DT_NULL, DT_NEEDED, DT_STRTAB, DT_SONAME, DT_RPATH, DT_RUNPATH = 0, 1, 5, 14, 15, 29


class Elf:
    """The few fields of a 64-bit little-endian ELF file that matter here."""

    def __init__(self, interp, needed, runpath, soname):
        self.interp = interp
        self.needed = needed
        self.runpath = runpath
        self.soname = soname


def read_elf(path):
    """Return an Elf for a dynamic or static ELF64 file, None for anything else."""
    try:
        with open(path, "rb") as f:
            head = f.read(64)
            if len(head) < 64 or head[:4] != b"\x7fELF" or head[4] != 2 or head[5] != 1:
                return None
            e_type = struct.unpack_from("<H", head, 16)[0]
            if e_type not in (2, 3):                 # ET_EXEC, ET_DYN
                return None
            e_phoff, = struct.unpack_from("<Q", head, 32)
            e_phentsize, e_phnum = struct.unpack_from("<HH", head, 54)
            f.seek(e_phoff)
            ph = f.read(e_phentsize * e_phnum)
            loads, dyn, interp = [], None, None
            for i in range(e_phnum):
                p_type, _flags, p_offset, p_vaddr, _paddr, p_filesz = struct.unpack_from(
                    "<IIQQQQ", ph, i * e_phentsize)
                if p_type == PT_LOAD:
                    loads.append((p_vaddr, p_offset, p_filesz))
                elif p_type == PT_DYNAMIC:
                    dyn = (p_offset, p_filesz)
                elif p_type == PT_INTERP:
                    f.seek(p_offset)
                    interp = f.read(p_filesz).split(b"\0", 1)[0].decode()
            if dyn is None:
                return Elf(interp, [], [], None)
            f.seek(dyn[0])
            table = f.read(dyn[1])
            entries = []
            for off in range(0, len(table) - 15, 16):
                tag, val = struct.unpack_from("<qQ", table, off)
                if tag == DT_NULL:
                    break
                entries.append((tag, val))
            strtab_vaddr = next((v for t, v in entries if t == DT_STRTAB), None)
            strtab_off = None
            for vaddr, offset, filesz in loads:
                if strtab_vaddr is not None and vaddr <= strtab_vaddr < vaddr + filesz:
                    strtab_off = offset + strtab_vaddr - vaddr

            def string(index):
                f.seek(strtab_off + index)
                return f.read(4096).split(b"\0", 1)[0].decode()

            needed, runpath, soname = [], [], None
            if strtab_off is not None:
                for tag, val in entries:
                    if tag == DT_NEEDED:
                        needed.append(string(val))
                    elif tag in (DT_RPATH, DT_RUNPATH):
                        runpath += [p for p in string(val).split(":") if p]
                    elif tag == DT_SONAME:
                        soname = string(val)
            return Elf(interp, needed, runpath, soname)
    except (OSError, struct.error):
        return None


def conf_dirs(tree):
    """Library directories named by TREE/etc/ld.so.conf, includes followed."""
    dirs = []

    def parse(conf):
        try:
            with open(conf) as f:
                lines = f.read().splitlines()
        except OSError:
            return
        for line in lines:
            line = line.split("#", 1)[0].strip()
            if not line:
                continue
            if line.startswith("include"):
                pattern = line.split(None, 1)[1]
                if not pattern.startswith("/"):
                    pattern = "/etc/" + pattern
                for inc in sorted(glob.glob(tree + pattern)):
                    parse(inc)
            elif line.startswith("/"):
                dirs.append(line)

    parse(tree + "/etc/ld.so.conf")
    return dirs


def inside(tree, path):
    """
    Resolve an absolute image path inside TREE, following symlinks as the
    image would (absolute link targets stay inside TREE).  Returns the path of
    the final file relative to the image root, or None.
    """
    todo = [c for c in path.split("/") if c]
    done = []
    hops = 0
    while todo:
        comp = todo.pop(0)
        if comp == ".":
            continue
        if comp == "..":
            if done:
                done.pop()
            continue
        cur = tree + "/" + "/".join(done + [comp])
        if os.path.islink(cur):
            hops += 1
            if hops > 40:
                return None
            target = os.readlink(cur)
            if target.startswith("/"):
                done = []
            todo = [c for c in target.split("/") if c] + todo
            continue
        if not os.path.lexists(cur):
            return None
        done.append(comp)
    return "/" + "/".join(done)


def search_dirs(tree, image_path, elf):
    origin = os.path.dirname(image_path)
    dirs = [p.replace("$ORIGIN", origin).replace("${ORIGIN}", origin) for p in elf.runpath]
    return dirs + [origin] + conf_dirs(tree) + DEFAULT_DIRS


def find_needed(tree, image_path, elf, name):
    """Image path under which `name` is found for the given file, or None."""
    if "/" in name:
        return name if inside(tree, name) else None
    for d in search_dirs(tree, image_path, elf):
        cand = d + "/" + name
        real = inside(tree, cand)
        if real and os.path.isfile(tree + real):
            return cand
    return None


def elf_files(tree):
    """(image path, Elf) of every ELF file below TREE."""
    for d, _dirs, files in os.walk(tree):
        for name in sorted(files):
            p = os.path.join(d, name)
            if os.path.islink(p) or not os.path.isfile(p):
                continue
            elf = read_elf(p)
            if elf is not None:
                yield p[len(tree):], elf


def copy_path(src_root, dst_root, path, copied):
    """
    Make the absolute path exist in dst_root as it does in src_root: the
    symlinks on the way are reproduced one by one and their targets copied in
    turn.  Returns False if the path does not exist in src_root.
    """
    todo = [c for c in path.split("/") if c]
    cur = ""
    hops = 0
    while todo:
        comp = todo.pop(0)
        if comp == ".":
            continue
        if comp == "..":
            cur = os.path.dirname(cur).rstrip("/")      # the root is "", not "/"
            continue
        nxt = cur + "/" + comp
        src, dst = src_root + nxt, dst_root + nxt
        if os.path.islink(src):
            hops += 1
            if hops > 40:
                return False
            target = os.readlink(src)
            if os.path.lexists(dst):
                if not os.path.islink(dst) or os.readlink(dst) != target:
                    raise RuntimeError("%s exists and differs from the pool's symlink" % dst)
            else:
                os.symlink(target, dst)
                copied.append(nxt)
            todo = [c for c in target.split("/") if c] + todo
            if target.startswith("/"):
                cur = ""
            continue
        if os.path.isdir(src):
            if not os.path.lexists(dst):
                os.mkdir(dst)
                os.chmod(dst, os.stat(src).st_mode & 0o7777)
            cur = nxt
            continue
        if not os.path.lexists(src):
            return False
        if todo:
            return False                       # a file in the middle of a path
        if not os.path.lexists(dst):
            st = os.lstat(src)
            if st.st_mode & 0o6000:
                raise RuntimeError("refusing to copy setuid/setgid file " + nxt)
            shutil.copy2(src, dst)
            copied.append(nxt)
        cur = nxt
    return True


def check(tree, pool=None):
    """
    Verify the tree; with a pool, repair it.  Returns (added, unresolved):
    paths copied from the pool, and "file: needs NAME" strings.
    """
    added, unresolved = [], []
    seen = set()
    while True:
        progress = False
        unresolved = []
        for image_path, elf in elf_files(tree):
            wants = list(elf.needed)
            if elf.interp:
                wants.append(elf.interp)
            for name in wants:
                if (image_path, name) in seen:
                    continue
                if find_needed(tree, image_path, elf, name):
                    seen.add((image_path, name))
                    continue
                if pool:
                    cand = find_needed(pool, image_path, elf, name)
                    if cand and copy_path(pool, tree, cand, added):
                        seen.add((image_path, name))
                        progress = True
                        continue
                unresolved.append("%s: needs %s" % (image_path, name))
        # a copied library may itself need something: go round again
        if not progress:
            return added, unresolved


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    c = sub.add_parser("check")
    c.add_argument("tree")
    c.add_argument("--pool")
    a = ap.parse_args()
    tree = os.path.abspath(a.tree)
    pool = os.path.abspath(a.pool) if a.pool else None
    added, unresolved = check(tree, pool)
    for p in added:
        print("added", p)
    for u in unresolved:
        print("unresolved", u)
    count = sum(1 for _ in elf_files(tree))
    print("checked %d ELF files: %d added, %d unresolved" % (count, len(added), len(unresolved)))
    sys.exit(1 if unresolved else 0)


if __name__ == "__main__":
    main()
