#!/usr/bin/env python3
"""
closure.py - what a traced browser run touched in the file system.

  closure.py parse STRACE_LOG --out ACCESS.json
  closure.py order ACCESS.json [--min-bytes N] [--resident FILE]
  closure.py lost ACCESS.json --pool POOL [--root DIR] [--exclude LIST]

"parse" reads a log written by "tbrun.py --strace" (strace -f -y -ttt, paths as
the browser sees them inside its root) and writes one JSON document:

  requested   path as asked for -> {"flags": "...", "t": seconds after exec}
                R opened read-only   W opened for writing   D opened as directory
                X executed           S stat/access succeeded L readlink succeeded
  real        resolved path of every file that was opened, executed or mapped
              -> {"flags": "...", "t": first access, "n": rank of first access}
                as above, plus M = mmap()ed
  missing     path looked up without success -> number of lookups

"requested" is what a root file system must make resolvable (including the
symlinks on the way), "real" tells which files were actually read and in which
order, and "missing" is compared between two roots by the tests.

"order" prints the regular files of "real" in first-access order; it is the
raw material of /etc/qtb/prefetch.list.

The browser's sandboxed child processes need care: their file system calls
are trapped by seccomp and answered by a broker thread of the parent, and
strace then shows the trapped call "returning" its own system call number
(openat = 257, without a path behind the descriptor).  Such a line says
nothing about the file; only the broker's own call, which is traced too,
does.  So an open counts only if strace could name the opened file, a
stat or access only if it returned 0.

"lost" is the check of a pruned root: it lists the paths a run inside the
pruned root looked up in vain although the package pool has them, i.e. what
the pruning took away from this run.  A program that lists a directory asks
for no name, so with --root (the pruned root) the directories which the run
opened as such are compared too: every entry that only the pool's has is
listed.  Exit status 1 if there are any of either kind.

Standard library only.
"""
import argparse
import fnmatch
import json
import os
import re
import sys

import elfdeps

RE_LINE = re.compile(r"^(\d+)\s+(\d+\.\d+)\s+(.*)$")
RE_UNFINISHED = re.compile(r"^(.*) <unfinished \.\.\.>$")
RE_RESUMED = re.compile(r"^<\.\.\. \w+ resumed>(.*)$")
RE_CALL = re.compile(r"^(\w+)\((.*)\)\s+= (-?\d+|\?|0x[0-9a-f]+)(?:<(.*?)>)?(?: (E\w+) .*)?$")
RE_STR = re.compile(r'"((?:[^"\\]|\\.)*)"')
RE_DIRFD = re.compile(r"^(?:AT_FDCWD|\d+)<([^>]*)>")
RE_MMAP_FD = re.compile(r", \d+<(/[^>]*)>, ")

STAT_CALLS = {"stat", "lstat", "newfstatat", "statx", "access", "faccessat", "faccessat2"}
LINK_CALLS = {"readlink", "readlinkat"}
CWD_DEFAULT = "/opt/tor-browser/Browser"


def unescape(s):
    """Undo strace's C-style escaping of a path."""
    try:
        return bytes(s, "latin-1").decode("unicode_escape").encode("latin-1").decode("utf-8", "replace")
    except (UnicodeDecodeError, UnicodeEncodeError):
        return s


def norm(path):
    """normpath, except that "//x" (which POSIX lets differ from "/x") becomes "/x"."""
    path = os.path.normpath(path)
    return path[1:] if path.startswith("//") else path


def calls(path):
    """Yield (pid, time, text) for every complete call; split calls are joined."""
    pending = {}
    with open(path, errors="replace") as f:
        for raw in f:
            m = RE_LINE.match(raw.rstrip("\n"))
            if not m:
                continue
            pid, t, rest = m.group(1), float(m.group(2)), m.group(3)
            unfinished = RE_UNFINISHED.match(rest)
            if unfinished:
                pending[pid] = unfinished.group(1)
                continue
            resumed = RE_RESUMED.match(rest)
            if resumed:
                head = pending.pop(pid, None)
                if head is None:
                    continue
                rest = head + resumed.group(1)
            yield pid, t, rest


def parse(log):
    requested, real, missing = {}, {}, {}
    cwd = {}
    t0 = None
    rank = 0

    def note(table, path, flag, t):
        nonlocal rank
        ent = table.get(path)
        if ent is None:
            ent = table[path] = {"flags": "", "t": round(t - t0, 4)}
            if table is real:
                ent["n"] = rank
                rank += 1
        if flag not in ent["flags"]:
            ent["flags"] += flag

    for pid, t, text in calls(log):
        m = RE_CALL.match(text)
        if not m:
            continue
        name, args, ret, retpath, err = m.groups()
        if t0 is None:
            t0 = t
        ok = err is None and ret != "?" and not ret.startswith("-")
        strs = RE_STR.findall(args)

        def absolute(p, use_dirfd=True):
            if p.startswith("/"):
                return norm(p)
            base = None
            if use_dirfd:
                d = RE_DIRFD.match(args)
                base = d.group(1) if d else None
            return norm(os.path.join(base or cwd.get(pid, CWD_DEFAULT), p))

        if name in ("clone", "clone3", "fork", "vfork"):
            if ok and pid in cwd:
                cwd[ret] = cwd[pid]
        elif name == "chdir":
            if ok and strs:
                cwd[pid] = absolute(unescape(strs[0]), use_dirfd=False)
        elif name == "fchdir":
            d = re.match(r"^\d+<(/[^>]*)>", args)
            if ok and d:
                cwd[pid] = d.group(1)
        elif name in ("open", "openat", "openat2"):
            if not strs:
                continue
            p = absolute(unescape(strs[0]), use_dirfd=(name != "open"))
            if ok and retpath and retpath.startswith("/"):
                flags = args.split('",', 1)[1] if '",' in args else ""
                if "O_DIRECTORY" in flags:
                    flag = "D"
                elif any(x in flags for x in ("O_WRONLY", "O_RDWR", "O_CREAT")):
                    flag = "W"
                else:
                    flag = "R"
                note(requested, p, flag, t)
                if not retpath.endswith(" (deleted)"):
                    note(real, norm(retpath), flag, t)
            elif err == "ENOENT":
                missing[p] = missing.get(p, 0) + 1
        elif name in ("execve", "execveat"):
            if not strs:
                continue
            p = absolute(unescape(strs[0]), use_dirfd=(name == "execveat"))
            if ok:
                note(requested, p, "X", t)
                note(real, p, "X", t)
            elif err == "ENOENT":
                missing[p] = missing.get(p, 0) + 1
        elif name == "mmap":
            fd = RE_MMAP_FD.search(args)
            if ok and fd and not fd.group(1).endswith(" (deleted)"):
                note(real, norm(fd.group(1)), "M", t)
        elif name in STAT_CALLS or name in LINK_CALLS:
            if not strs or not strs[0]:
                continue
            p = absolute(unescape(strs[0]), use_dirfd=name not in ("stat", "lstat", "access", "readlink"))
            if name in LINK_CALLS:
                # the link's length; a trapped call shows its own number instead
                if ok and ret not in ("89", "267") and '", "' in args:
                    note(requested, p, "L", t)
            elif ok and ret == "0":
                note(requested, p, "S", t)
            elif err == "ENOENT":
                missing[p] = missing.get(p, 0) + 1
    return {"log": os.path.abspath(log), "requested": requested, "real": real, "missing": missing}


def cmd_parse(a):
    doc = parse(a.log)
    with open(a.out, "w") as f:
        json.dump(doc, f, indent=0, sort_keys=True)
    print("%s: %d requested paths, %d files read, %d missing" % (
        a.out, len(doc["requested"]), len(doc["real"]), len(doc["missing"])))


def cmd_order(a):
    with open(a.access) as f:
        doc = json.load(f)
    resident = {}
    if a.resident:
        with open(a.resident) as f:
            for line in f:
                if line.startswith("#"):
                    continue
                res, _total, path = line.rstrip("\n").split(" ", 2)
                resident[path] = int(res)
    pseudo = ("/proc/", "/sys/", "/dev/", "/tmp/", "/run/")
    rows = sorted(((e["n"], p, e) for p, e in doc["real"].items()), key=lambda r: r[0])
    for _n, path, ent in rows:
        if path.startswith(pseudo) or "D" in ent["flags"] or ent["flags"] == "W":
            continue
        if a.resident and resident.get(path, 0) < a.min_bytes:
            continue
        print("%8.3f %-4s %10d %s" % (ent["t"], ent["flags"], resident.get(path, 0), path))


def cmd_lost(a):
    with open(a.access) as f:
        doc = json.load(f)
    patterns = []
    for lst in a.exclude:
        with open(lst) as f:
            patterns += [line.split("#", 1)[0].strip() for line in f if line.split("#", 1)[0].strip()]
    # what the run could not have found in the pool either: run-time state
    # and the trees that do not come from the pool
    skip = ("/proc/", "/sys/", "/dev/", "/tmp/", "/run/", "/home/", "/opt/tor-browser/", "/etc/qtb/")
    tops = tuple(p.rstrip("/") for p in skip) + ("/",)

    def excluded(name):
        return any(fnmatch.fnmatchcase(name, pat) or fnmatch.fnmatchcase(name, pat + "/*") for pat in patterns)

    lost = []
    for path in sorted(doc["missing"]):
        if path.startswith(skip):
            continue
        # The file the pool would have answered with; an exclusion applies to
        # it under whatever name it was asked for (/lib/... or a symlink).
        resolved = elfdeps.inside(a.pool, path)
        if resolved is None or excluded(path) or excluded(resolved):
            continue
        lost.append(path)
    if a.root:
        for path in sorted(p for p, ent in doc["requested"].items() if "D" in ent["flags"]):
            there, here = elfdeps.inside(a.pool, path), elfdeps.inside(a.root, path)
            if path.startswith(skip) or path in tops or there is None or not os.path.isdir(a.pool + there):
                continue
            names = set(os.listdir(a.pool + there)) - set(os.listdir(a.root + here) if here else ())
            lost += [n for n in (there.rstrip("/") + "/" + name for name in sorted(names)) if not excluded(n)]
    for path in lost:
        print(path)
    print("%d lost: failed lookups (of %d) that would have succeeded in the pool%s" % (
        len(lost), len(doc["missing"]), ", and entries of listed directories" if a.root else ""), file=sys.stderr)
    return 1 if lost else 0


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("parse")
    p.add_argument("log")
    p.add_argument("--out", required=True)
    p.set_defaults(func=cmd_parse)
    o = sub.add_parser("order")
    o.add_argument("access")
    o.add_argument("--resident", help="residency report of 'tbrun.py --resident'")
    o.add_argument("--min-bytes", type=int, default=0, help="with --resident: minimum resident bytes")
    o.set_defaults(func=cmd_order)
    lo = sub.add_parser("lost")
    lo.add_argument("access")
    lo.add_argument("--pool", required=True)
    lo.add_argument("--root", help="the pruned root of the run, to compare the directories it listed")
    lo.add_argument("--exclude", action="append", default=[], help="list of glob patterns left out on purpose")
    lo.set_defaults(func=cmd_lost)
    a = ap.parse_args()
    return a.func(a)


if __name__ == "__main__":
    sys.exit(main())
