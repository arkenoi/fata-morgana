#!/usr/bin/env python3
"""
scrub.py - per-profile identifiers of a Tor Browser profile seed.

  scrub.py ids  DATA              print the identifiers of a profile as JSON
  scrub.py scan DATA IDS.json     list the files that contain one of them
  scrub.py scrub DATA [--steps a,b,...]
                                  remove what carries identifiers (default:
                                  all steps; see STEPS below)

DATA is the directory Browser/TorBrowser/Data of an installation, the one
that qtb mounts writable.  The seed in the image is the same for every user
and every boot, so whatever the browser generated at random while the seed
was made must not stay in it: the browser has to generate it again at every
boot.  "ids" and "scan" exist to prove that: the identifiers of the seeding
runs must be found nowhere in the scrubbed seed, and two boots from it must
end with different ones (tests/seed-check.sh).

Standard library only.
"""
import argparse
import glob
import json
import os
import re
import shutil
import sqlite3
import sys
import urllib.parse

PROFILE = "Browser/profile.default"
CACHES = "Browser/Caches/profile.default"
MOZLZ4_MAGIC = b"mozLz40\0"
ID_PREFS = ("extensions.webextensions.uuids", "nimbus.profileId", "toolkit.profiles.storeID")
# Identifiers every profile has by construction (bookmark roots).
FIXED_GUIDS = {"root________", "menu________", "toolbar_____", "tags________", "unfiled_____",
               "mobile______"}


def lz4_block_decode(src):
    out = bytearray()
    i, n = 0, len(src)
    while i < n:
        token = src[i]
        i += 1
        length = token >> 4
        if length == 15:
            while True:
                b = src[i]
                i += 1
                length += b
                if b != 255:
                    break
        out += src[i:i + length]
        i += length
        if i >= n:
            break
        offset = src[i] | (src[i + 1] << 8)
        i += 2
        length = token & 15
        if length == 15:
            while True:
                b = src[i]
                i += 1
                length += b
                if b != 255:
                    break
        start = len(out) - offset
        for k in range(length + 4):
            out.append(out[start + k])
    return bytes(out)


def lz4_block_literal(data):
    """A valid LZ4 block that stores the data without compressing it."""
    n = len(data)
    head = bytearray([min(n, 15) << 4])
    if n >= 15:
        rest = n - 15
        head += b"\xff" * (rest // 255) + bytes([rest % 255])
    return bytes(head) + data


def read_mozlz4(path):
    with open(path, "rb") as f:
        raw = f.read()
    if raw[:8] != MOZLZ4_MAGIC:
        raise ValueError(path + " is not a mozLz4 file")
    return lz4_block_decode(raw[12:])


def write_mozlz4(path, data):
    st = os.stat(path)
    with open(path, "wb") as f:
        f.write(MOZLZ4_MAGIC + len(data).to_bytes(4, "little") + lz4_block_literal(data))
    os.chown(path, st.st_uid, st.st_gid)


def content(path):
    """File content as the browser sees it (mozLz4 files decompressed)."""
    with open(path, "rb") as f:
        raw = f.read()
    if raw[:8] == MOZLZ4_MAGIC:
        try:
            return lz4_block_decode(raw[12:])
        except IndexError:
            return raw
    return raw


def pref_value(prefs, name):
    m = re.search(r'^user_pref\("%s", (.*)\);$' % re.escape(name), prefs, re.M)
    return json.loads(m.group(1)) if m else None


def collect_ids(data):
    """All per-profile identifiers found below DATA, as {label: value}."""
    ids = {}
    prof = os.path.join(data, PROFILE)
    try:
        with open(prof + "/prefs.js") as f:
            prefs = f.read()
    except OSError:
        prefs = ""
    uuids = pref_value(prefs, "extensions.webextensions.uuids")
    for ext, uuid in sorted(json.loads(uuids).items() if uuids else []):
        ids["webext-uuid " + ext] = uuid
    for name in ID_PREFS[1:]:
        value = pref_value(prefs, name)
        if value:
            ids[name] = value
    try:
        with open(prof + "/extensions.json") as f:
            for addon in json.load(f)["addons"]:
                if addon.get("syncGUID"):
                    ids["syncGUID " + addon["id"]] = addon["syncGUID"]
    except OSError:
        pass
    for path in sorted(glob.glob(os.path.join(data, "Browser/Profile Groups/*.sqlite"))):
        ids["profile-group-db"] = os.path.basename(path)[:-len(".sqlite")]
    for path in sorted(glob.glob(prof + "/storage/default/moz-extension+++*")):
        ids["storage-origin " + str(len(ids))] = os.path.basename(path).split("+++")[1].split("^")[0]
    if os.path.exists(prof + "/places.sqlite"):
        uri = "file:" + urllib.parse.quote(os.path.abspath(prof) + "/places.sqlite") + "?mode=ro&immutable=1"
        con = sqlite3.connect(uri, uri=True)
        try:
            for table in ("moz_bookmarks", "moz_places"):
                for rowid, guid in con.execute("select id, guid from %s order by id" % table):
                    if guid not in FIXED_GUIDS:
                        ids["%s.guid %d" % (table, rowid)] = guid
        finally:
            con.close()
    return ids


def scan(data, ids):
    """Files below DATA whose content or name contains one of the identifiers."""
    needles = {}
    for label, value in ids.items():
        needles.setdefault(value.strip("{}"), label)
    hits = []
    for d, _dirs, files in os.walk(data):
        for name in sorted(files):
            p = os.path.join(d, name)
            if os.path.islink(p):
                continue
            body = content(p)
            rel = os.path.relpath(p, data)
            found = sorted(label for value, label in needles.items()
                           if value.encode() in body or value.encode("utf-16-le") in body or value in rel)
            if found:
                hits.append((rel, found))
    return sorted(hits)


# ---- scrub steps -----------------------------------------------------------

def rm(data, pattern):
    for p in glob.glob(os.path.join(glob.escape(data), pattern)):
        if os.path.isdir(p) and not os.path.islink(p):
            shutil.rmtree(p)
        else:
            os.unlink(p)


def step_prefs(data):
    """Random identifiers the browser creates when the prefs are absent."""
    path = os.path.join(data, PROFILE, "prefs.js")
    st = os.stat(path)
    with open(path) as f:
        lines = f.readlines()
    keep = [ln for ln in lines if not any(ln.startswith('user_pref("%s",' % n) for n in ID_PREFS)]
    with open(path, "w") as f:
        f.writelines(keep)
    os.chown(path, st.st_uid, st.st_gid)


def step_groups(data):
    """The profile group database is named after toolkit.profiles.storeID."""
    rm(data, "Browser/Profile Groups")


def step_extstorage(data):
    """Extension storage is filed under the extension's UUID."""
    rm(data, PROFILE + "/storage/default/moz-extension+++*")
    rm(data, PROFILE + "/storage.sqlite*")


def step_webextcache(data):
    """Cached parsed manifests contain moz-extension://<UUID>/ URLs."""
    rm(data, CACHES + "/startupCache/webext.sc.lz4")


def step_addonstartup(data):
    """
    addonStartup.json.lz4 remembers the listeners of each extension's
    background script, with URLs that contain the UUID.  Only that part is
    dropped; the list of installed add-ons, which saves the directory scan
    and the signature check at startup, stays.
    """
    path = os.path.join(data, PROFILE, "addonStartup.json.lz4")
    doc = json.loads(read_mozlz4(path))
    for location in doc.values():
        for addon in location.get("addons", {}).values():
            addon.pop("startupData", None)
    write_mozlz4(path, json.dumps(doc, separators=(",", ":")).encode())


def step_extjson(data):
    """The add-on database holds one random syncGUID per add-on."""
    rm(data, PROFILE + "/extensions.json")


def step_places(data):
    """Default bookmarks and their pages get random GUIDs when imported."""
    rm(data, PROFILE + "/places.sqlite*")
    rm(data, PROFILE + "/favicons.sqlite*")
    rm(data, PROFILE + "/bookmarkbackups")


STEPS = {"prefs": step_prefs, "groups": step_groups, "extstorage": step_extstorage,
         "webextcache": step_webextcache, "addonstartup": step_addonstartup,
         "extjson": step_extjson, "places": step_places}


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("ids")
    p.add_argument("data")
    p = sub.add_parser("scan")
    p.add_argument("data")
    p.add_argument("ids")
    p = sub.add_parser("scrub")
    p.add_argument("data")
    p.add_argument("--steps", default=",".join(STEPS), help="comma-separated subset of: " + ", ".join(STEPS))
    a = ap.parse_args()
    if not os.path.isdir(os.path.join(a.data, PROFILE)):
        sys.exit("scrub.py: %s is not a TorBrowser/Data directory" % a.data)
    if a.cmd == "ids":
        json.dump(collect_ids(a.data), sys.stdout, indent=1, sort_keys=True)
        print()
        return 0
    if a.cmd == "scan":
        with open(a.ids) as f:
            hits = scan(a.data, json.load(f))
        for rel, found in hits:
            print("%s: %s" % (rel, ", ".join(found)))
        return 1 if hits else 0
    for name in [s for s in a.steps.split(",") if s]:
        if name not in STEPS:
            sys.exit("scrub.py: unknown step " + name)
        STEPS[name](a.data)
    return 0


if __name__ == "__main__":
    sys.exit(main())
