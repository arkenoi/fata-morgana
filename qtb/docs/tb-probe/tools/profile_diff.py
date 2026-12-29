#!/usr/bin/env python3
"""
profile_diff.py - what in a freshly generated Tor Browser profile is unique
to that profile?

Give it two or more profile directories produced the same way (same build,
same command line, fresh start, clean exit).  Whatever is byte-identical in
all of them is deterministic; whatever differs is either a timestamp or a
random value.  The script looks inside the differing files:

  * prefs.js / *.json / *.ini        key-level diff
  * *.lz4 / *.mozlz4 / *.jsonlz4     mozLz4-decompressed, then key-level diff
  * *.sqlite / *.db (SQLite)         row-level diff per table and column
  * anything else                     reported as "binary differs" with sizes

and classifies each differing value as
  TIME   an integer/float within a day of the profile's creation time
         (s, ms or us since the epoch), or an ISO date
  UUID   a UUID / {UUID}
  HEX    another hex or base64-looking token of >= 8 chars
  OTHER  anything else
It also greps every file (decompressed where possible) for UUIDs and lists
those that are not the same in all profiles.

Nothing is guessed: the output only says "this value differed between
profiles made identically".  Standard library only.

  profile_diff.py PROFILE_A PROFILE_B [PROFILE_C ...] [--json out.json]
"""
import argparse
import hashlib
import json
import os
import re
import sqlite3
import struct
import sys

UUID_RE = re.compile(r"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}")


def lz4_block_decompress(src, uncompressed_size):
    dst = bytearray()
    i = 0
    n = len(src)
    while i < n:
        token = src[i]; i += 1
        lit = token >> 4
        if lit == 15:
            while True:
                b = src[i]; i += 1
                lit += b
                if b != 255:
                    break
        dst += src[i:i + lit]; i += lit
        if i >= n:
            break
        off = src[i] | (src[i + 1] << 8); i += 2
        ml = token & 15
        if ml == 15:
            while True:
                b = src[i]; i += 1
                ml += b
                if b != 255:
                    break
        ml += 4
        start = len(dst) - off
        for k in range(ml):
            dst.append(dst[start + k])
    return bytes(dst)


def read_maybe_mozlz4(path):
    data = open(path, "rb").read()
    if data[:8] == b"mozLz40\0":
        size = struct.unpack("<I", data[8:12])[0]
        try:
            return lz4_block_decompress(data[12:], size), True
        except Exception:
            return data, False
    return data, False


def flatten(obj, prefix=""):
    out = {}
    if isinstance(obj, dict):
        for k, v in obj.items():
            out.update(flatten(v, "%s/%s" % (prefix, k)))
    elif isinstance(obj, list):
        for i, v in enumerate(obj):
            out.update(flatten(v, "%s[%d]" % (prefix, i)))
    else:
        out[prefix] = obj
    return out


def parse_prefs(text):
    out = {}
    for m in re.finditer(r'user_pref\("([^"]+)",\s*(.*)\);\s*$', text, re.M):
        val = m.group(2)
        try:
            v = json.loads(val)
            if isinstance(v, str) and v[:1] in "{[":
                try:
                    out.update({m.group(1) + k: x for k, x in flatten(json.loads(v)).items()})
                    continue
                except ValueError:
                    pass
            out[m.group(1)] = v
        except ValueError:
            out[m.group(1)] = val
    return out


def keyed(path):
    """Return {key: value} for a file if we know how to look inside, else None."""
    name = os.path.basename(path)
    data, was_lz4 = read_maybe_mozlz4(path)
    if name in ("prefs.js", "user.js"):
        return parse_prefs(data.decode("utf-8", "replace"))
    if data[:16] == b"SQLite format 3\0":
        out = {}
        try:
            con = sqlite3.connect("file:%s?mode=ro&immutable=1" % path, uri=True)
            for (tbl,) in con.execute("select name from sqlite_master where type='table'"):
                try:
                    cur = con.execute('select * from "%s"' % tbl)
                except sqlite3.Error:
                    continue
                cols = [c[0] for c in cur.description]
                for rn, row in enumerate(cur):
                    for c, v in zip(cols, row):
                        if isinstance(v, bytes):
                            v = "blob:" + v.hex()[:64]
                        out["%s[%d].%s" % (tbl, rn, c)] = v
            for (k,) in con.execute("pragma user_version"):
                out["pragma.user_version"] = k
            con.close()
        except sqlite3.Error as e:
            out["sqlite-error"] = str(e)
        return out
    text = None
    try:
        text = data.decode("utf-8")
    except UnicodeDecodeError:
        return None
    try:
        return flatten(json.loads(text))
    except ValueError:
        pass
    if name.endswith(".ini") or name.endswith(".txt"):
        return {"line%d" % i: l for i, l in enumerate(text.splitlines())}
    return None


def classify(vals, created):
    kinds = set()
    for v in vals:
        if v is None:
            kinds.add("ABSENT")
            continue
        if isinstance(v, bool):
            kinds.add("OTHER")
            continue
        if isinstance(v, (int, float)):
            for div in (1, 1e3, 1e6):
                if abs(v / div - created) < 86400:
                    kinds.add("TIME")
                    break
            else:
                kinds.add("NUMBER")
            continue
        s = str(v)
        if UUID_RE.search(s):
            kinds.add("UUID")
        elif re.fullmatch(r"\d{10,16}", s) and any(abs(int(s) / d - created) < 86400 for d in (1, 1e3, 1e6)):
            kinds.add("TIME")
        elif re.match(r"\d{4}-\d\d-\d\dT\d\d:\d\d", s) or re.match(r"\d{4}-\d\d-\d\d$", s):
            kinds.add("TIME")
        elif re.fullmatch(r"(blob:)?[0-9a-fA-F]{8,}", s) or re.fullmatch(r"[A-Za-z0-9+/_=-]{10,}", s):
            kinds.add("HEX")
        else:
            kinds.add("OTHER")
    return "+".join(sorted(kinds))


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("profiles", nargs="+")
    ap.add_argument("--json")
    a = ap.parse_args()
    profs = [os.path.abspath(p) for p in a.profiles]
    if len(profs) < 2:
        sys.exit("need at least two profiles")
    created = []
    for p in profs:
        try:
            created.append(json.load(open(os.path.join(p, "times.json")))["created"] / 1000)
        except Exception:
            created.append(os.path.getmtime(p))
    c0 = sum(created) / len(created)

    files = {}
    for i, p in enumerate(profs):
        for d, _, fs in os.walk(p):
            for fn in fs:
                full = os.path.join(d, fn)
                if os.path.islink(full):
                    continue
                files.setdefault(os.path.relpath(full, p), {})[i] = full
    report = {"profiles": profs, "identical": [], "differing": {}, "not_in_all": {},
              "uuids_not_shared": {}}
    total = ident_bytes = 0
    for rel in sorted(files):
        present = files[rel]
        if len(present) != len(profs):
            report["not_in_all"][rel] = sorted(present)
            continue
        hashes = [hashlib.sha256(open(present[i], "rb").read()).hexdigest() for i in range(len(profs))]
        size = os.path.getsize(present[0])
        total += size
        if len(set(hashes)) == 1:
            report["identical"].append([rel, size])
            ident_bytes += size
            continue
        entry = {"sizes": [os.path.getsize(present[i]) for i in range(len(profs))]}
        ks = [keyed(present[i]) for i in range(len(profs))]
        if all(k is not None for k in ks):
            allkeys = sorted(set().union(*[set(k) for k in ks]))
            diffs = {}
            for key in allkeys:
                vals = [k.get(key) for k in ks]
                if any(v != vals[0] for v in vals):
                    diffs[key] = {"kind": classify(vals, c0), "values": [str(v)[:120] for v in vals]}
            entry["keys_total"] = len(allkeys)
            entry["keys_differing"] = diffs
        else:
            entry["binary"] = True
        report["differing"][rel] = entry
        # UUID scan (decompressed where possible)
        sets = []
        for i in range(len(profs)):
            data, _ = read_maybe_mozlz4(present[i])
            sets.append(set(m.lower() for m in UUID_RE.findall(data.decode("latin-1"))))
        shared = set.intersection(*sets)
        uniq = [sorted(s - shared) for s in sets]
        if any(uniq):
            report["uuids_not_shared"][rel] = uniq
    report["bytes_total_common_files"] = total
    report["bytes_identical"] = ident_bytes

    print("profiles compared: %d" % len(profs))
    print("files present in all: %d, byte-identical: %d (%.1f of %.1f MB)" % (
        len(report["identical"]) + len(report["differing"]), len(report["identical"]),
        ident_bytes / 1e6, total / 1e6))
    print("\n== files not present in every profile")
    for rel, who in report["not_in_all"].items():
        print("   %s (in profiles %s)" % (rel, who))
    print("\n== differing files")
    for rel, e in report["differing"].items():
        if e.get("binary"):
            print("   %-55s BINARY differs, sizes %s" % (rel, e["sizes"]))
            continue
        kinds = {}
        for k, d in e["keys_differing"].items():
            kinds.setdefault(d["kind"], []).append(k)
        print("   %-55s %d of %d values differ: %s" % (rel, len(e["keys_differing"]), e["keys_total"],
              ", ".join("%s x%d" % (k, len(v)) for k, v in sorted(kinds.items()))))
        for k, d in e["keys_differing"].items():
            if d["kind"] != "TIME":
                print("        [%s] %s = %s" % (d["kind"], k[:90], " | ".join(v[:44] for v in d["values"])))
    print("\n== UUIDs that are not the same in all profiles")
    for rel, uniq in report["uuids_not_shared"].items():
        print("   %s: %s" % (rel, " | ".join(",".join(u[:3]) + ("…" if len(u) > 3 else "") for u in uniq)))
    if a.json:
        json.dump(report, open(a.json, "w"), indent=1)


if __name__ == "__main__":
    main()
