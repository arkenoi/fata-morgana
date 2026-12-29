#!/usr/bin/env python3
"""
usecheck.py - does a root have what a user would miss?

  usecheck.py ROOT --cursors LIST [--agent-source vmside.c]

The browser starts without a word when these are missing, so no other test of
the image as a file system sees it:

  cursors   every pointer name of LIST (config/cursor-names.txt) that is not
            marked "absent" leads to a cursor file, every link in the
            directory resolves, and "absent" is still true.  With
            --agent-source the names of LIST are compared with the table
            supported_cursors in that file.
  dialogs   icon-theme.cache names no icon the theme's directories lack; the
            SVG loader is there and gdk-pixbuf's loaders.cache names it; every
            file type that mime.cache can answer with has its description
  sound     libpulse finds a client.conf that starts the server on demand,
            the server and the modules of its script are there, and no
            client.conf.d adds to it
  policies  the policy file is the one of this source tree in its three
            settings, Web Serial's default among them

ROOT is a stage or the mounted image; links resolve inside it.  Prints one
line per group, "FAIL: ..." for each defect, and exits with 1 if there was
any.  Standard library only.
"""
import argparse
import glob
import json
import os
import re
import struct
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import elfdeps  # noqa: E402  (same directory)

THEME = "/usr/share/icons/Adwaita"
CURSORS = THEME + "/cursors"
MIME = "/usr/share/mime"
CURSOR_MAGIC = b"Xcur"
POLICIES = "/opt/tor-browser/Browser/distribution/policies.json"
# What config/policies.json is there for (README.md, "Updates are disabled").
WANTED_POLICIES = {"DisableAppUpdate": True, "ExtensionUpdate": False, "DefaultSerialGuardSetting": 3}


class Root:
    def __init__(self, top):
        self.top = top.rstrip("/")
        self.failures = 0

    def fail(self, text):
        print("FAIL: " + text)
        self.failures += 1

    def file(self, path):
        """Where PATH's content is outside, or None if it is not a file in the root."""
        found = elfdeps.inside(self.top, path)
        return self.top + found if found and os.path.isfile(self.top + found) else None

    def read(self, path):
        real = self.file(path)
        if real is None:
            self.fail("%s is missing" % path)
            return b""
        with open(real, "rb") as f:
            return f.read()


def read_names(path):
    """config/cursor-names.txt as {name: the theme has it}."""
    names = {}
    with open(path) as f:
        for line in f:
            words = line.split("#", 1)[0].split()
            if words:
                names[words[0]] = words[1:] != ["absent"]
    return names


def agent_table(path):
    with open(path) as f:
        text = f.read()
    table = re.search(r"supported_cursors\[\] = \{(.*?)\n\};", text, re.S)
    if not table:
        sys.exit("usecheck.py: %s has no table supported_cursors" % path)
    body = re.sub(r"/\*.*?\*/|//[^\n]*", "", table.group(1), flags=re.S)
    return set(re.findall(r'\{\s*"([^"]+)"', body))


def check_cursors(root, names, source):
    if source:
        table = agent_table(source)
        for name in sorted(table ^ set(names)):
            root.fail("cursor %s is only in %s" % (name, "the agent's table" if name in table else "the list"))
    there = 0
    for name, wanted in sorted(names.items()):
        real = root.file(CURSORS + "/" + name)
        if real is None:
            if wanted:
                root.fail("no pointer %s: %s/%s" % (name, CURSORS, name))
            continue
        with open(real, "rb") as f:
            if f.read(4) != CURSOR_MAGIC:
                root.fail("%s/%s is not a cursor file" % (CURSORS, name))
        if not wanted:
            root.fail("pointer %s is there although the list calls it absent" % name)
        there += 1
    entries = sorted(os.listdir(root.top + CURSORS)) if os.path.isdir(root.top + CURSORS) else []
    for name in entries:
        if root.file(CURSORS + "/" + name) is None:
            root.fail("%s/%s leads nowhere" % (CURSORS, name))
    print("cursors: %d of the agent's %d names, %d entries in the theme" % (there, len(names), len(entries)))


def cached_icons(data):
    """
    (directory, icon name) of every image an icon-theme.cache lists.
    Layout: gtk/docs/iconcache.txt of the GTK sources; all numbers big-endian.
    """
    def u16(at):
        return struct.unpack_from(">H", data, at)[0]

    def u32(at):
        return struct.unpack_from(">I", data, at)[0]

    def text(at):
        return data[at:data.index(b"\0", at)].decode()

    hashes, dirs = u32(4), u32(8)
    names = [text(u32(dirs + 4 + 4 * i)) for i in range(u32(dirs))]
    for bucket in range(u32(hashes)):
        icon = u32(hashes + 4 + 4 * bucket)
        while icon != 0xffffffff:
            images = u32(icon + 8)
            for i in range(u32(images)):
                yield names[u16(images + 4 + 8 * i)], text(u32(icon + 4))
            icon = u32(icon)


def cached_types(data):
    """The file types a mime.cache can answer with (shared-mime-info specification): its names but the aliases."""
    def u32(at):
        return struct.unpack_from(">I", data, at)[0]

    names = set(re.findall(rb"(?<=\0)([a-z][a-z0-9-]*/[A-Za-z0-9.+_-]+)(?=\0)", data))
    aliases = u32(4)
    for i in range(u32(aliases)):
        at = u32(aliases + 4 + 8 * i)
        names.discard(data[at:data.index(b"\0", at)])
    # "mimetypeapplication/x-k...": bytes by which KOffice files are recognised
    return sorted(name.decode() for name in names if not name.startswith(b"mimetype"))


def check_dialogs(root):
    missing, count = {}, 0
    for where, icon in cached_icons(root.read(THEME + "/icon-theme.cache") or b"\0" * 16):
        count += 1
        if not any(root.file("%s/%s/%s.%s" % (THEME, where, icon, ext)) for ext in ("png", "svg", "symbolic.png")):
            missing.setdefault(where, []).append(icon)
    for where, icons in sorted(missing.items()):
        root.fail("icon-theme.cache lists %d icons that %s/%s lacks, such as %s"
                  % (len(icons), THEME, where, icons[0]))
    loaders = glob.glob(root.top + "/usr/lib/x86_64-linux-gnu/gdk-pixbuf-2.0/*/loaders.cache")
    known = ""
    for path in loaders:
        with open(path) as f:
            known += f.read()
    svg = re.search(r'^"(/[^"]*svg\.so)"', known, re.M)
    if not svg:
        root.fail("gdk-pixbuf knows no loader for SVG images")
    elif root.file(svg.group(1)) is None:
        root.fail("the SVG loader %s is missing" % svg.group(1))
    types = cached_types(root.read(MIME + "/mime.cache") or b"\0" * 8)
    bare = [name for name in types if root.file("%s/%s.xml" % (MIME, name.lower())) is None]
    if bare or not types:
        root.fail("%d of %d file types have no description, such as %s"
                  % (len(bare), len(types), bare[0] if bare else "any"))
    print("dialogs: %d icons, %d file types" % (count, len(types)))


def check_sound(root):
    settings = dict(re.findall(r"^\s*([a-z-]+)\s*=\s*(.*?)\s*$", root.read("/etc/pulse/client.conf").decode(), re.M))
    if settings.get("autospawn") != "yes":
        root.fail("/etc/pulse/client.conf does not start the sound server on demand")
    for extra in sorted(glob.glob(root.top + "/etc/pulse/client.conf.d/*")):
        root.fail("%s changes what /etc/pulse/client.conf says" % extra[len(root.top):])
    server = settings.get("daemon-binary", "")
    real = root.file(server) if server else None
    if real is None or not os.access(real, os.X_OK):
        root.fail("the sound server %s is missing" % (server or "(not named in client.conf)"))
    script = re.search(r"-F\s+(\S+)", settings.get("extra-arguments", ""))
    modules = []
    if script:
        modules = re.findall(r"^load-module\s+(\S+)", root.read(script.group(1)).decode(), re.M)
    if sorted(modules) != ["module-native-protocol-unix", "module-null-sink"]:
        root.fail("the sound server's script loads: %s" % (" ".join(modules) or "nothing"))
    for module in modules:
        if not glob.glob("%s/usr/lib/pulse-*/modules/%s.so" % (root.top, module)):
            root.fail("the sound server's %s is missing" % module)
    print("sound: %s with %s" % (server, ", ".join(modules)))


def check_policies(root):
    text = root.read(POLICIES)
    have = json.loads(text).get("policies") if text else None
    if have != WANTED_POLICIES:
        root.fail("%s sets %s" % (POLICIES, json.dumps(have)))
    print("policies: %s" % ", ".join(sorted(WANTED_POLICIES)))


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("root")
    ap.add_argument("--cursors", required=True, help="config/cursor-names.txt")
    ap.add_argument("--agent-source", help="vmside.c of the GUI agent, to compare the list with")
    a = ap.parse_args()
    root = Root(a.root)
    check_cursors(root, read_names(a.cursors), a.agent_source)
    check_dialogs(root)
    check_sound(root)
    check_policies(root)
    return 1 if root.failures else 0


if __name__ == "__main__":
    sys.exit(main())
