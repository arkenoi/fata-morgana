#!/usr/bin/env python3
"""
minroot.py - shrink the closure root built by mkroot.py.

  level A  remove everything the removal experiment (exp/06-removal.sh) showed
           to be unnecessary AND without a web-visible effect: D-Bus binaries
           and config, machine-id, PulseAudio client libs, ALSA config,
           GSettings schemas, GIO modules, icon themes, gdk-pixbuf loaders,
           GTK settings/immodules, locale data, MIME database, resolver
           config, zoneinfo, ld.so.cache, os-release, /etc/xdg, system fonts
           and the system fontconfig configuration.
  level B  level A, plus Mesa/LLVM (removes WebGL: web-visible) and the system
           FFmpeg (removes H.264: web-visible), then every shared library that
           is no longer reachable through DT_NEEDED from the Tor Browser
           binaries or from the libraries listed in KEEP_DLOPEN.

The result is a directory tree (hard links into the source root, so it costs
no extra disk space) that tbprobe.py --chroot can start the browser in.

  minroot.py --root R0 --out Rmin --level A|B [--tb /opt/tbprobe/dist/tor-browser/Browser]
"""
import argparse
import glob
import os
import re
import shutil
import subprocess
import sys

LIB = "usr/lib/x86_64-linux-gnu"

LEVEL_A = [
    "usr/bin/dbus-launch", "usr/bin/dbus-daemon", "usr/share/dbus-1", "etc/dbus-1", "var/lib/dbus",
    "etc/machine-id",
    LIB + "/libpulse*", LIB + "/pulseaudio",
    "usr/share/alsa", "etc/alsa", "etc/asound.conf",
    "usr/share/glib-2.0", LIB + "/gio",
    "usr/share/icons", "usr/share/pixmaps", LIB + "/gdk-pixbuf-2.0",
    LIB + "/gtk-3.0", "etc/gtk-3.0",
    "usr/lib/locale", "usr/share/locale", "etc/locale.alias", LIB + "/gconv",
    "usr/share/mime", "etc/mime.types", "usr/share/applications",
    "etc/resolv.conf", "etc/host.conf", "etc/nsswitch.conf", "etc/hosts",
    "etc/localtime", "usr/share/zoneinfo",
    "etc/ld.so.cache", "etc/ld.so.conf", "etc/ld.so.conf.d",
    "etc/os-release", "usr/lib/os-release", "etc/xdg",
    "etc/fonts", "usr/share/fontconfig", "usr/share/fonts", "usr/local/share/fonts", "var/cache/fontconfig",
]
LEVEL_B = [
    LIB + "/libGL*", LIB + "/libEGL*", LIB + "/libgallium*", LIB + "/libLLVM*", LIB + "/dri",
    LIB + "/libgbm*", LIB + "/libglapi*", LIB + "/libvulkan*",
    "usr/share/drirc.d", "usr/share/glvnd", "etc/glvnd", "etc/vulkan", "usr/share/vulkan",
    LIB + "/libavcodec*", LIB + "/libavutil*", LIB + "/libswresample*",
]
# Libraries that are dlopen()ed (not DT_NEEDED) and must survive level B.
# libgcc_s: glibc loads it for pthread_exit/cancel and backtraces.
KEEP_DLOPEN = ["libgcc_s.so.1", "libXcursor.so.1", "libXss.so.1", "libxcb-shm.so.0", "libX11-xcb.so.1"]


def needed(path):
    out = subprocess.run(["readelf", "-d", path], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                         text=True).stdout
    return re.findall(r"\(NEEDED\)\s+Shared library: \[([^\]]+)\]", out)


def tree_bytes(root):
    seen, total = set(), 0
    for d, _, fs in os.walk(root):
        for f in fs:
            p = os.path.join(d, f)
            if os.path.islink(p):
                continue
            st = os.stat(p)
            if st.st_ino not in seen:
                seen.add(st.st_ino)
                total += st.st_size
    return total


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--root", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--level", choices=("A", "B"), default="A")
    ap.add_argument("--tb", default=os.environ.get("TBPROBE_INSTALL", "/opt/tbprobe/dist/tor-browser/Browser"))
    a = ap.parse_args()
    if os.path.exists(a.out):
        shutil.rmtree(a.out)
    subprocess.check_call(["cp", "-al", a.root, a.out])
    before = tree_bytes(a.out)
    for g in LEVEL_A + (LEVEL_B if a.level == "B" else []):
        for p in glob.glob(os.path.join(a.out, g)):
            if os.path.isdir(p) and not os.path.islink(p):
                shutil.rmtree(p)
            else:
                os.unlink(p)
    removed_unreachable = []
    if a.level == "B":
        libdir = os.path.join(a.out, LIB)
        todo = []
        for f in os.listdir(a.tb):
            p = os.path.join(a.tb, f)
            if os.path.isfile(p) and open(p, "rb").read(4) == b"\x7fELF":
                todo += needed(p)
        todo += KEEP_DLOPEN
        keep = set()
        while todo:
            so = todo.pop()
            if so in keep:
                continue
            p = os.path.join(libdir, so)
            if not os.path.exists(p):
                continue            # provided by the Tor Browser directory itself, or absent
            keep.add(so)
            keep.add(os.path.basename(os.path.realpath(p)))
            todo += needed(p)
        keep.add("ld-linux-x86-64.so.2")
        for f in sorted(os.listdir(libdir)):
            p = os.path.join(libdir, f)
            if os.path.isdir(p) and not os.path.islink(p):
                continue
            if ".so" in f and f not in keep:
                removed_unreachable.append(f)
                os.unlink(p)
    after = tree_bytes(a.out)
    nfiles = sum(len(fs) for _, _, fs in os.walk(a.out))
    print("level %s: %d -> %d bytes (%.1f -> %.1f MB), %d files left" % (
        a.level, before, after, before / 1e6, after / 1e6, nfiles))
    if removed_unreachable:
        print("removed as unreachable via DT_NEEDED (%d): %s" % (
            len(removed_unreachable), " ".join(removed_unreachable)))


if __name__ == "__main__":
    main()
