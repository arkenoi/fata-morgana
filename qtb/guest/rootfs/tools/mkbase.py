#!/usr/bin/env python3
"""
mkbase.py - build a pruned Debian root (stage 10-base) from the package pool.

  mkbase.py --pool POOL --out DIR --perms FILE --epoch SECONDS
            --access ACCESS.json [...]   what traced browser runs touched
            --packages LIST [...]        packages copied whole (minus docs)
            --paths LIST [...]           pool paths that must be there: a file,
                                         a glob pattern, or, with a "/" at the
                                         end, a directory with all it holds
            --exclude LIST [...]         glob patterns that are never copied
            --applets LIST               busybox applets that get a symlink
            --files DIR                  fixed files, copied on top
            --report FILE                one line per entry: source and path

What goes in, in this order:

  1. every path a traced run looked up successfully (closure.py "requested"
     and "real"): files and the symlinks leading to them are copied,
     directories are created empty;
  2. all files of the listed packages except documentation, and the
     listed paths (one the pool does not have is an error);
  3. the shared libraries all of that needs (elfdeps.py), repeatedly;
  4. busybox as /bin/sh, the directory skeleton, the fixed files, ld.so.cache
     is left to mkimage.sh, which knows the libraries of the other stages.

Nothing that is setuid, setgid or a device node is ever copied: such an entry
aborts the build.  Every entry gets the same modification time (--epoch), so
that caches keyed on times (fontconfig, the browser's startup caches) stay
valid between the build and the booted image.

Standard library only.
"""
import argparse
import fnmatch
import glob
import json
import os
import shutil
import stat
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import elfdeps  # noqa: E402  (same directory)

# Not part of the base: kernel file systems, run-time state, and what stage
# 50-tb ships.
SKIP_PREFIXES = ("/proc", "/sys", "/dev", "/tmp", "/run", "/home", "/mnt", "/var/run", "/var/lock",
                 "/var/tmp", "/opt/tor-browser", "/etc/qtb")
DOC_PREFIXES = ("/usr/share/doc/", "/usr/share/man/", "/usr/share/lintian/", "/usr/share/bug/",
                "/usr/share/info/", "/usr/share/locale/", "/usr/share/menu/", "/usr/share/apport/")
# Directories of a root file system that programs expect to exist.
SKELETON = [("/dev", 0o755), ("/proc", 0o555), ("/sys", 0o555), ("/run", 0o755), ("/tmp", 0o1777),
            ("/mnt", 0o755), ("/opt", 0o755), ("/root", 0o700), ("/home", 0o755), ("/etc", 0o755),
            ("/etc/X11", 0o755), ("/usr/bin", 0o755), ("/usr/sbin", 0o755), ("/usr/lib", 0o755),
            ("/usr/lib64", 0o755), ("/usr/share", 0o755), ("/var", 0o755), ("/var/lib", 0o755),
            ("/var/cache", 0o755), ("/var/log", 0o755)]
SYMLINKS = [("/bin", "usr/bin"), ("/sbin", "usr/sbin"), ("/lib", "usr/lib"), ("/lib64", "usr/lib64"),
            ("/var/run", "/run"), ("/var/lock", "/run/lock"), ("/var/tmp", "/tmp"),
            ("/etc/mtab", "/proc/self/mounts")]


class Builder:
    def __init__(self, pool, out, excludes):
        self.pool = pool
        self.out = out
        self.excludes = excludes
        self.source = {}                 # image path -> why it is there

    def excluded(self, path):
        if any(path == p or path.startswith(p + "/") for p in SKIP_PREFIXES):
            return True
        return any(fnmatch.fnmatchcase(path, pat) or fnmatch.fnmatchcase(path, pat + "/*")
                   for pat in self.excludes)

    def add(self, path, why):
        """Copy one pool path (see elfdeps.copy_path); directories are created empty."""
        # An excluded file stays out whatever name it was asked for by
        # (/lib/... and /usr/lib/... are the same file).
        resolved = elfdeps.inside(self.pool, path)
        if self.excluded(path) or (resolved and self.excluded(resolved)):
            return False
        src = self.pool + path
        if not os.path.lexists(src):
            return False
        st = os.lstat(src)
        if stat.S_ISDIR(st.st_mode):
            self.mkdirs(path, why)
            return True
        if not (stat.S_ISREG(st.st_mode) or stat.S_ISLNK(st.st_mode)):
            raise RuntimeError("refusing to copy special file " + path)
        self.mkdirs(os.path.dirname(path), why)
        copied = []
        if not elfdeps.copy_path(self.pool, self.out, path, copied):
            return False
        for p in copied:
            self.source.setdefault(p, why)
        return True

    def mkdirs(self, path, why):
        """Create a directory as the pool has it, symlinked parents included."""
        if path in ("", "/"):
            return
        copied = []
        if os.path.lexists(self.pool + path):
            elfdeps.copy_path(self.pool, self.out, path, copied)
            for p in copied:
                self.source.setdefault(p, why)
        real = elfdeps.inside(self.out, path)
        if real is None:
            os.makedirs(self.out + path, exist_ok=True)
        self.source.setdefault(path, why)

    def package_files(self, name):
        info = self.pool + "/var/lib/dpkg/info/"
        for cand in (name + ".list", name + ":amd64.list"):
            if os.path.isfile(info + cand):
                with open(info + cand) as f:
                    return [line.rstrip("\n") for line in f if line.startswith("/")]
        raise RuntimeError("package %s is not installed in the pool (run steps/10-pool.sh)" % name)


def expand(pool, entry):
    """The pool paths an entry of a --paths list stands for."""
    if any(c in entry for c in "*?["):
        return sorted(p[len(pool):] for p in glob.glob(pool + entry))
    if not entry.endswith("/"):
        return [entry]
    found = []
    for d, dirs, files in os.walk(pool + entry.rstrip("/")):
        dirs.sort()
        found.append(d[len(pool):])
        # os.walk lists a link to a directory among the directories
        found.extend(os.path.join(d, n)[len(pool):] for n in sorted(files + dirs))
    return found


def read_list(path):
    with open(path) as f:
        return [line.split("#", 1)[0].strip() for line in f if line.split("#", 1)[0].strip()]


def install_busybox(b, applets):
    """
    The static busybox is the only shell.  It finds its applets by itself
    when run as a shell; a symlink is needed only for a name that another
    program executes by path.
    """
    if not b.add("/usr/bin/busybox", "busybox"):
        raise RuntimeError("busybox is missing in the pool (package busybox-static)")
    if elfdeps.read_elf(b.out + "/usr/bin/busybox").interp:
        raise RuntimeError("busybox in the pool is not static")
    for name in applets:
        link = b.out + "/usr/bin/" + name
        if os.path.lexists(link):
            continue                        # a real program of that name wins
        os.symlink("busybox", link)
        b.source["/usr/bin/" + name] = "busybox"


def copy_fixed(b, files_dir):
    for d, _dirs, files in os.walk(files_dir):
        rel = d[len(files_dir):]
        os.makedirs(b.out + rel, exist_ok=True)
        for name in files:
            dst = b.out + rel + "/" + name
            if os.path.lexists(dst):
                os.unlink(dst)
            shutil.copyfile(os.path.join(d, name), dst)
            os.chmod(dst, 0o644)
            b.source[rel + "/" + name] = "fixed"


def verify(out, epoch):
    """No special bits, no special files, root ownership, one timestamp."""
    count = size = 0
    for d, dirs, files in os.walk(out):
        for name in dirs + files:
            p = os.path.join(d, name)
            st = os.lstat(p)
            os.utime(p, (epoch, epoch), follow_symlinks=False)
            if not (stat.S_ISDIR(st.st_mode) or stat.S_ISREG(st.st_mode) or stat.S_ISLNK(st.st_mode)):
                raise RuntimeError("special file in the stage: " + p)
            if st.st_mode & 0o6000:
                raise RuntimeError("setuid/setgid entry in the stage: " + p)
            if st.st_uid != 0 or st.st_gid != 0:
                raise RuntimeError("entry not owned by root in the stage: " + p)
            count += 1
            if stat.S_ISREG(st.st_mode):
                size += st.st_size
    os.utime(out, (epoch, epoch))
    return count, size


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--pool", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--perms", required=True)
    ap.add_argument("--epoch", type=int, required=True)
    ap.add_argument("--access", action="append", default=[])
    ap.add_argument("--packages", action="append", default=[])
    ap.add_argument("--paths", action="append", default=[])
    ap.add_argument("--exclude", action="append", default=[])
    ap.add_argument("--applets", required=True)
    ap.add_argument("--files", required=True)
    ap.add_argument("--report", required=True)
    a = ap.parse_args()
    if os.geteuid() != 0:
        sys.exit("mkbase.py: must run as root (ownership of the stage)")
    pool, out = os.path.abspath(a.pool), os.path.abspath(a.out)
    if os.path.lexists(out):
        shutil.rmtree(out)
    os.makedirs(out)
    os.chmod(out, 0o755)
    b = Builder(pool, out, [pat for lst in a.exclude for pat in read_list(lst)])

    for link, target in SYMLINKS[:4]:           # the merged-/usr links come first
        os.makedirs(out + "/" + target, exist_ok=True)
        os.symlink(target, out + link)
        b.source[link] = "skeleton"
    for path, mode in SKELETON:
        os.makedirs(out + path, exist_ok=True)
        os.chmod(out + path, mode)
        b.source.setdefault(path, "skeleton")
    for link, target in SYMLINKS[4:]:
        os.symlink(target, out + link)
        b.source[link] = "skeleton"

    traced = set()
    for acc in a.access:
        with open(acc) as f:
            doc = json.load(f)
        traced.update(doc["requested"])
        traced.update(doc["real"])
    for path in sorted(traced):
        b.add(path, "trace")

    packages = [p for lst in a.packages for p in read_list(lst)]
    for name in dict.fromkeys(packages):
        for path in b.package_files(name):
            if path.startswith(DOC_PREFIXES) or path in ("/.", "/"):
                continue
            b.add(path, "package " + name)

    for lst in a.paths:
        for entry in read_list(lst):
            paths = expand(pool, entry)
            if not paths:
                sys.exit("mkbase.py: %s names %s, which matches nothing in the pool" % (lst, entry))
            for path in paths:
                if not b.add(path, "list " + os.path.basename(lst)) and not b.excluded(path):
                    sys.exit("mkbase.py: %s names %s, which the pool does not have" % (lst, path))

    install_busybox(b, read_list(a.applets))
    copy_fixed(b, os.path.abspath(a.files))

    added, unresolved = elfdeps.check(out, pool)
    for p in added:
        b.source.setdefault(p, "elf")
        if b.excluded(p):
            sys.exit("mkbase.py: %s is excluded, but something in the stage links against it" % p)
    if unresolved:
        sys.exit("mkbase.py: unresolved libraries:\n  " + "\n  ".join(unresolved))

    count, size = verify(out, a.epoch)
    with open(a.perms, "w"):
        pass                                # everything is root:root with its own mode
    with open(a.report, "w") as f:
        for path in sorted(b.source):
            f.write("%s\t%s\n" % (b.source[path], path))
    by = {}
    for why in b.source.values():
        key = why.split(" ", 1)[0]
        by[key] = by.get(key, 0) + 1
    print("%s: %d entries, %.1f MiB in regular files (%s)" % (
        out, count, size / 1048576, ", ".join("%s %d" % kv for kv in sorted(by.items()))))


if __name__ == "__main__":
    main()
