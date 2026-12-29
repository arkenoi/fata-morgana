#!/usr/bin/env python3
"""
closure.py - turn `strace -f -yy` logs of a Tor Browser start into the list of
files *outside the Tor Browser directory* that the browser really used.

Input : one or more strace logs made by `tbprobe.py run --strace ...`
Output (in --out DIR):
  closure-files.txt      sorted list, one path per line, with a flag column:
                           X = executed (execve)      M = mmap'ed
                           R = opened for reading     W = opened for writing/creating
                           D = directory opened (listed)
                         and, where the requested path was a symlink, the
                         resolved target.  /proc, /sys and /dev are listed in
                         their own sections at the end.
  closure-packages.txt   owning Debian/Ubuntu package (dpkg -S) of every regular
                         file in the list, with the bytes each package contributes
  closure-missing.txt    paths the browser looked for and did not find (ENOENT),
                         i.e. optional things a fuller system would provide
  closure-sockets.txt    unix/abstract/inet sockets it tried to connect to
  closure-summary.json   counts and total size

Paths under --exclude prefixes (the install dir, the profile, HOME, the run
dir) are ignored: they are the application and its own data, not the OS.

Standard library only.  Run as root (dpkg -S needs nothing special, but the
logs usually are root-only).
"""
import argparse
import collections
import json
import os
import re
import subprocess
import sys

RE_LINE = re.compile(r"^(\d+)\s+(.*)$")
RE_UNFINISHED = re.compile(r"^(.*) <unfinished \.\.\.>$")
RE_RESUMED = re.compile(r"^<\.\.\. (\w+) resumed>(.*)$")
RE_CALL = re.compile(r"^(\w+)\((.*)\)\s+= (-?\d+|\?|0x[0-9a-f]+)(?:<(.*?)>)?(?: (E\w+) .*)?$")
RE_STR = re.compile(r'"((?:[^"\\]|\\.)*)"')
RE_FDPATH = re.compile(r"^(?:AT_FDCWD|\d+)<([^>]*)>")


def unescape(s):
    try:
        return bytes(s, "latin-1").decode("unicode_escape").encode("latin-1").decode("utf-8", "replace")
    except Exception:
        return s


def joined_lines(path):
    """Yield (pid, complete_call_text) with unfinished/resumed pairs joined."""
    pending = {}
    with open(path, errors="replace") as f:
        for raw in f:
            m = RE_LINE.match(raw.rstrip("\n"))
            if not m:
                continue
            pid, rest = m.group(1), m.group(2)
            mu = RE_UNFINISHED.match(rest)
            if mu:
                pending[pid] = mu.group(1)
                continue
            mr = RE_RESUMED.match(rest)
            if mr:
                head = pending.pop(pid, None)
                if head is None:
                    continue
                rest = head + mr.group(2)
            yield pid, rest


def resolve(base, path):
    if path.startswith("/"):
        return os.path.normpath(path)
    return os.path.normpath(os.path.join(base or "/", path))


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("logs", nargs="+")
    ap.add_argument("--out", required=True)
    ap.add_argument("--exclude", action="append", default=[],
                    help="path prefix that is application/own data, not OS (repeatable)")
    a = ap.parse_args()
    excl = [os.path.normpath(e) for e in a.exclude]

    def excluded(p):
        return any(p == e or p.startswith(e + "/") for e in excl)

    used = collections.defaultdict(set)       # requested path -> flags
    target = {}                               # requested path -> resolved path (from -yy)
    missing = collections.Counter()
    sockets = collections.Counter()
    execs = collections.Counter()

    for log in a.logs:
        for pid, text in joined_lines(log):
            m = RE_CALL.match(text)
            if not m:
                continue
            name, args, ret, retpath, err = m.groups()
            ok = err is None and ret not in ("?",) and not ret.startswith("-")
            if name in ("openat", "open", "openat2"):
                strs = RE_STR.findall(args)
                if not strs:
                    continue
                base = None
                if name != "open":
                    mb = RE_FDPATH.match(args)
                    base = mb.group(1) if mb else None
                p = resolve(base, unescape(strs[0]))
                if ok:
                    flags = args.split('",', 1)[1] if '",' in args else ""
                    if "O_DIRECTORY" in flags:
                        fl = "D"
                    elif any(x in flags for x in ("O_WRONLY", "O_RDWR", "O_CREAT")):
                        fl = "W"
                    else:
                        fl = "R"
                    used[p].add(fl)
                    if retpath and retpath.startswith("/") and os.path.normpath(retpath) != p:
                        target[p] = os.path.normpath(retpath)
                elif err == "ENOENT":
                    missing[p] += 1
            elif name in ("execve", "execveat"):
                strs = RE_STR.findall(args)
                if not strs:
                    continue
                p = resolve(None, unescape(strs[0]))
                if ok:
                    used[p].add("X")
                    execs[p] += 1
                elif err == "ENOENT":
                    missing[p] += 1
            elif name == "mmap":
                mm = re.search(r", (\d+)<(/[^>]*)>, ", args)
                if mm and ok:
                    p = os.path.normpath(mm.group(2))
                    if "(deleted)" in p:
                        continue
                    used[p].add("M")
            elif name in ("stat", "lstat", "newfstatat", "statx", "access", "faccessat", "faccessat2",
                          "readlink", "readlinkat", "statfs"):
                strs = RE_STR.findall(args)
                if not strs or not strs[0]:
                    continue
                mb = RE_FDPATH.match(args)
                p = resolve(mb.group(1) if mb else None, unescape(strs[0]))
                if ok:
                    used[p].add("s")          # probed and present (not opened)
                elif err == "ENOENT":
                    missing[p] += 1
            elif name == "connect":
                mm = re.search(r'sun_path=(@?)"([^"]*)"', args)
                if mm:
                    sockets[("unix-abstract:" if mm.group(1) else "unix:") + mm.group(2)
                            + (" ok" if ok else " FAILED " + (err or ""))] += 1
                else:
                    mm = re.search(r"sin6?_port=htons\((\d+)\).*?inet_(?:addr|pton)\((?:AF_INET6?, )?\"([^\"]*)\"", args)
                    if mm:
                        sockets["inet:%s:%s" % (mm.group(2), mm.group(1))
                                + (" ok" if ok or err == "EINPROGRESS" else " FAILED " + (err or ""))] += 1

    # ---- interpreters: the kernel opens "#!" interpreters and the ELF program
    # interpreter itself during execve(), so they never appear as openat().
    def interp_of(path):
        try:
            with open(path, "rb") as f:
                head = f.read(4096)
        except OSError:
            return None
        if head[:2] == b"#!":
            return head[2:].split(b"\n", 1)[0].split()[0].decode()
        if head[:4] == b"\x7fELF":
            out = subprocess.run(["readelf", "-l", path], stdout=subprocess.PIPE,
                                 stderr=subprocess.DEVNULL, text=True).stdout
            m = re.search(r"Requesting program interpreter: ([^\]]+)\]", out)
            return m.group(1) if m else None
        return None

    todo = list(execs)
    while todo:
        ip = interp_of(todo.pop())
        if ip and "X" not in used.get(ip, ()):
            used[ip].add("X")
            execs[ip] += 1
            todo.append(ip)

    # ---- classify
    os.makedirs(a.out, exist_ok=True)
    opened = {p: f for p, f in used.items() if f - {"s"} and not excluded(p)}
    probed = {p: f for p, f in used.items() if f == {"s"} and not excluded(p)}
    pseudo_prefix = ("/proc", "/sys", "/dev")

    def is_pseudo(p):
        return any(p == x or p.startswith(x + "/") for x in pseudo_prefix)

    def norm_proc(p):
        # collapse per-process paths so the list is stable across runs
        p = re.sub(r"^/proc/\d+/task/\d+", "/proc/<pid>/task/<tid>", p)
        p = re.sub(r"^/proc/\d+", "/proc/<pid>", p)
        p = re.sub(r"^/proc/self/task/\d+", "/proc/self/task/<tid>", p)
        p = re.sub(r"/fd/\d+$", "/fd/<n>", p)
        p = re.sub(r"^/dev/shm/org\.mozilla\.ipc\.\S+", "/dev/shm/org.mozilla.ipc.<pid>.<n>", p)
        return p

    # Group by resolved path: "/lib/x86_64-linux-gnu/libX11.so.6" (requested) and
    # "/usr/lib/x86_64-linux-gnu/libX11.so.6.4.0" (what -yy shows for the mmap)
    # are one file; the requested names are kept as aliases because a root
    # filesystem needs those symlinks too.
    byreal = collections.defaultdict(lambda: [set(), set()])   # real -> [flags, aliases]
    for p, f in opened.items():
        if is_pseudo(p):
            continue
        rp = os.path.realpath(p)
        byreal[rp][0] |= f
        if rp != p:
            byreal[rp][1].add(p)
    pseudo = collections.defaultdict(set)
    for p, f in opened.items():
        if is_pseudo(p):
            pseudo[norm_proc(p)] |= f

    total = 0
    sizes = {}
    pkg_of = {}
    lines = []
    real_files = sorted(byreal)
    for rp in real_files:
        flags = "".join(c for c in "XMRWD" if c in byreal[rp][0])
        extra = ""
        try:
            st = os.stat(rp)
            if os.path.isfile(rp):
                total += st.st_size
                sizes[rp] = st.st_size
                extra = "  %d" % st.st_size
        except OSError:
            extra = "  (gone)"
        al = sorted(byreal[rp][1])
        lines.append("%-5s %s%s%s" % (flags, rp, extra, ("  as: " + " ".join(al)) if al else ""))
    probed = {p: f for p, f in probed.items() if os.path.realpath(p) not in byreal}

    with open(os.path.join(a.out, "closure-files.txt"), "w") as f:
        f.write("# Files outside the Tor Browser directory used during startup + ~25 s idle.\n")
        f.write("# Flags: X executed, M mmap'ed, R opened read-only, W opened for write/create, D directory listed\n")
        f.write("# Columns: flags, resolved path, size in bytes (regular files), 'as:' the symlinked names it was requested by\n")
        f.write("# Generated by tools/closure.py from: %s\n" % " ".join(os.path.basename(os.path.dirname(l)) for l in a.logs))
        f.write("#\n# ---- regular files and directories ----\n")
        f.write("\n".join(lines) + "\n")
        f.write("#\n# ---- present, only stat()/access()/readlink()ed (not opened) ----\n")
        for p in sorted(probed):
            if not is_pseudo(p):
                f.write("s     %s\n" % p)
        f.write("#\n# ---- /proc, /sys, /dev (pids and fd numbers collapsed) ----\n")
        for p in sorted(pseudo):
            f.write("%-5s %s\n" % ("".join(c for c in "XMRWD" if c in pseudo[p]), p))
        probed_pseudo = sorted({norm_proc(p) for p in probed if is_pseudo(p)} - set(pseudo))
        for p in probed_pseudo:
            f.write("s     %s\n" % p)

    # ---- packages
    files_for_dpkg = sorted(sizes)
    pk = collections.defaultdict(lambda: [0, 0, []])
    for i in range(0, len(files_for_dpkg), 200):
        chunk = files_for_dpkg[i:i + 200]
        out = subprocess.run(["dpkg", "-S"] + chunk, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                             text=True).stdout
        for line in out.splitlines():
            if ": " in line:
                pkgs, path = line.split(": ", 1)
                pkg_of[path] = pkgs.split(",")[0].strip()
    # usrmerge: dpkg may know /lib/... while we have /usr/lib/...
    for p in files_for_dpkg:
        if p not in pkg_of and p.startswith("/usr/"):
            out = subprocess.run(["dpkg", "-S", p[4:]], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                 text=True).stdout
            if ": " in out:
                pkg_of[p] = out.split(": ", 1)[0].split(",")[0].strip()
    for p in files_for_dpkg:
        k = pkg_of.get(p, "(no package: generated at install/run time)")
        pk[k][0] += 1
        pk[k][1] += sizes[p]
        pk[k][2].append(p)
    vers = {}
    out = subprocess.run(["dpkg-query", "-W", "-f", "${binary:Package} ${Version} ${Installed-Size}\n"],
                         stdout=subprocess.PIPE, text=True).stdout
    for line in out.splitlines():
        parts = line.split()
        if len(parts) >= 3:
            vers[parts[0]] = (parts[1], int(parts[2]) if parts[2].isdigit() else 0)
    with open(os.path.join(a.out, "closure-packages.txt"), "w") as f:
        f.write("# package  version  files-used  bytes-used  (installed-size-of-whole-package kB)\n")
        for k in sorted(pk, key=lambda k: -pk[k][1]):
            v = vers.get(k, ("", 0))
            f.write("%-45s %-32s %4d %10d  (%d kB)\n" % (k, v[0], pk[k][0], pk[k][1], v[1]))
        f.write("\n# ---- per package file list ----\n")
        for k in sorted(pk):
            f.write("\n[%s]\n" % k)
            for p in pk[k][2]:
                f.write("  %10d %s\n" % (sizes[p], p))

    with open(os.path.join(a.out, "closure-missing.txt"), "w") as f:
        f.write("# Paths looked up and NOT found (ENOENT), count of lookups. Excludes app/profile/home.\n")
        for p, n in sorted(missing.items()):
            if not excluded(p) and p not in used:
                f.write("%5d %s\n" % (n, norm_proc(p) if is_pseudo(p) else p))
    with open(os.path.join(a.out, "closure-sockets.txt"), "w") as f:
        for s, n in sorted(sockets.items()):
            f.write("%5d %s\n" % (n, s))

    summ = {"regular_files_and_dirs": len(real_files), "unique_regular_files": len(sizes),
            "total_bytes_unique_regular_files": total, "packages": len(pk),
            "pseudo_fs_paths": len(pseudo), "executed": sorted(execs),
            "bytes_shared_libraries": sum(s for p, s in sizes.items() if ".so" in os.path.basename(p)),
            "bytes_fonts": sum(s for p, s in sizes.items() if "/fonts/" in p),
            "logs": a.logs, "excluded_prefixes": excl}
    json.dump(summ, open(os.path.join(a.out, "closure-summary.json"), "w"), indent=1)
    print(json.dumps({k: v for k, v in summ.items() if k not in ("logs",)}, indent=1))


if __name__ == "__main__":
    main()
