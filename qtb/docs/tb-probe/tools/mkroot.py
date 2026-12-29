#!/usr/bin/env python3
"""
mkroot.py - build a minimal root directory from closure-files.txt so the
closure can be *validated*: `tbprobe.py run --chroot ROOT ...` starts the
browser with nothing but these files (plus /proc, /sys, /dev, a tmpfs /tmp and
the Tor Browser tree bind-mounted in).  Removal experiments then simply delete
files from a hard-linked copy of ROOT.

  mkroot.py --closure closure-files.txt --root /path/ROOT [--user tbuser]
            [--extra PATH ...] [--no-passwd]

What goes in:
  * every regular file of the "regular files and directories" section (copied,
    never hard-linked to the live system), under its resolved path;
  * every alias ("as:" column) re-created as the same chain of symlinks the
    live system has (/lib -> usr/lib, libX11.so.6 -> libX11.so.6.4.0, ...);
  * directories that were listed (flag D) or only stat()ed, as empty dirs;
  * the ELF interpreter /lib64/ld-linux-x86-64.so.2 (the kernel loads it, so
    it never shows up as an openat() in strace);
  * minimal /etc/passwd and /etc/group holding only root and the probe user.

Standard library only; run as root.
"""
import argparse
import os
import pwd
import shutil
import sys


def replicate(path, root, copied):
    """Make `path` exist under root, reproducing symlinks component by component."""
    parts = [p for p in path.split("/") if p]
    cur = "/"
    for i, comp in enumerate(parts):
        cur = os.path.join(cur, comp)
        dst = root + cur
        if os.path.islink(cur):
            if not os.path.lexists(dst):
                os.makedirs(os.path.dirname(dst), exist_ok=True)
                os.symlink(os.readlink(cur), dst)
            # follow the link on the live system and replicate its target too
            tgt = os.path.realpath(cur)
            rest = "/".join(parts[i + 1:])
            replicate(os.path.join(tgt, rest) if rest else tgt, root, copied)
            return
        if os.path.isdir(cur):
            if not os.path.lexists(dst):
                os.makedirs(dst, exist_ok=True)
                st = os.stat(cur)
                os.chmod(dst, st.st_mode & 0o7777)
                os.utime(dst, (st.st_atime, st.st_mtime))
        elif os.path.exists(cur):
            if not os.path.lexists(dst):
                os.makedirs(os.path.dirname(dst), exist_ok=True)
                shutil.copy2(cur, dst)
                copied.append(cur)
        else:
            return


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--closure", required=True)
    ap.add_argument("--root", required=True)
    ap.add_argument("--user", default=os.environ.get("TBPROBE_USER", "tbuser"))
    ap.add_argument("--extra", action="append", default=[], help="additional path to include")
    ap.add_argument("--no-probed", action="store_true",
                    help="do not create the paths that were only stat()ed")
    ap.add_argument("--no-passwd", action="store_true")
    a = ap.parse_args()
    root = os.path.abspath(a.root)
    os.makedirs(root, exist_ok=True)
    copied = []
    section = None
    for line in open(a.closure):
        line = line.rstrip("\n")
        if line.startswith("# ----"):
            section = line
            continue
        if not line or line.startswith("#"):
            continue
        if "/proc, /sys, /dev" in (section or ""):
            continue
        flags, rest = line[:5].strip(), line[6:]
        path = rest.split("  ")[0]
        aliases = rest.split("  as: ", 1)[1].split(" ") if "  as: " in rest else []
        if "only stat()" in (section or ""):
            if a.no_probed:
                continue
            # present-but-not-opened: create dirs / symlinks, copy small files
            if os.path.isdir(path) or os.path.islink(path) or \
                    (os.path.isfile(path) and os.path.getsize(path) < 1 << 20):
                replicate(path, root, copied)
            continue
        if path.startswith("/tmp/"):
            continue
        replicate(path, root, copied)
        for al in aliases:
            replicate(al, root, copied)
    for p in ["/lib64/ld-linux-x86-64.so.2"] + a.extra:
        replicate(p, root, copied)
    for d in ("proc", "sys", "dev", "tmp", "run", "var/tmp"):
        os.makedirs(os.path.join(root, d), exist_ok=True)
    os.chmod(os.path.join(root, "tmp"), 0o1777)
    if not a.no_passwd:
        pw = pwd.getpwnam(a.user)
        os.makedirs(root + "/etc", exist_ok=True)
        for name in ("passwd", "group"):
            if os.path.lexists(root + "/etc/" + name):
                os.unlink(root + "/etc/" + name)
        with open(root + "/etc/passwd", "w") as f:
            f.write("root:x:0:0:root:/root:/bin/sh\n")
            f.write("%s:x:%d:%d::/home/%s:/bin/sh\n" % (a.user, pw.pw_uid, pw.pw_gid, a.user))
        with open(root + "/etc/group", "w") as f:
            f.write("root:x:0:\n%s:x:%d:\n" % (a.user, pw.pw_gid))
    nfiles = nbytes = 0
    for d, _, fs in os.walk(root):
        for fn in fs:
            p = os.path.join(d, fn)
            if not os.path.islink(p):
                nfiles += 1
                nbytes += os.path.getsize(p)
    print("root %s: %d regular files, %.1f MB" % (root, nfiles, nbytes / 1e6))


if __name__ == "__main__":
    main()
