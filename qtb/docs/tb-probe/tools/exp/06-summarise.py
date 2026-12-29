#!/usr/bin/env python3
"""
06-summarise.py - compare every removal variant (logs/r6-*) with r6-baseline.

For each variant it prints / writes:
  started      did a browser window with painted chrome appear
  t_paint      seconds from exec to first chrome paint (single run, indicative)
  stderr       lines on stdout/stderr that the baseline does not have
  px_diff      number of differing pixels between the final screenshots
  web_diff     keys of the web-visible probe report (probe-page.html) whose
               value differs from the baseline, with both values
Output: a text table on stdout and removal-results.json in $TBPROBE_LOGS.
"""
import glob
import json
import os
import re
import subprocess
import sys

QTB_BUILD = os.environ.get("QTB_BUILD") or os.path.expanduser("~/.cache/qtb-build")
LOGS = os.environ.get("TBPROBE_LOGS") or os.path.join(os.path.dirname(QTB_BUILD), "tbprobe", "logs")


def load(d):
    out = {"dir": d}
    try:
        out["res"] = json.load(open(os.path.join(d, "result.json")))
    except OSError:
        out["res"] = {}
    rep = {}
    stages = []
    p = os.path.join(d, "socks.jsonl")
    if os.path.exists(p):
        for line in open(p):
            r = json.loads(line)
            if "report" in r:
                stages.append(r["report"].get("stage"))
                for k, v in r["report"].items():
                    if k != "stage":
                        rep[k] = v
    out["report"] = rep
    out["stages"] = stages
    try:
        lines = open(os.path.join(d, "browser.out"), errors="replace").read().splitlines()
    except OSError:
        lines = []
    # normalise pids / addresses so identical messages compare equal
    out["stderr"] = sorted({re.sub(r"0x[0-9a-f]+|\b\d{3,}\b", "N", l)[:300] for l in lines if l.strip()})
    return out


def flat(d, prefix=""):
    o = {}
    for k, v in d.items():
        if isinstance(v, dict):
            o.update(flat(v, prefix + k + "."))
        else:
            o[prefix + k] = v
    return o


def px_diff(a, b):
    if not (os.path.exists(a) and os.path.exists(b)):
        return None
    r = subprocess.run(["compare", "-metric", "AE", a, b, "null:"], stdout=subprocess.PIPE,
                       stderr=subprocess.PIPE, text=True)
    m = re.match(r"\s*([0-9.e+]+)", r.stderr)
    return int(float(m.group(1))) if m else None


def main():
    # every directory r6-baseline* is a start in the unmodified root; a value
    # only counts as changed if it was seen in none of them
    bases = [load(d) for d in sorted(glob.glob(os.path.join(LOGS, "r6-baseline*")))]
    base = bases[0]
    bsets = {}
    for b in bases:
        for k, v in flat(b["report"]).items():
            bsets.setdefault(k, set()).add(json.dumps(v, sort_keys=True))
    unstable = sorted(k for k, vs in bsets.items() if len(vs) > 1)
    bstderr = set().union(*[set(b["stderr"]) for b in bases])
    results = {}
    for d in sorted(glob.glob(os.path.join(LOGS, "r6-*"))):
        name = os.path.basename(d)[3:]
        if name.startswith("baseline"):
            continue
        v = load(d)
        res = v["res"]
        started = res.get("t_first_chrome_paint") is not None
        vflat = flat(v["report"])
        web = {}
        for k in sorted(set(bsets) | set(vflat)):
            val = json.dumps(vflat.get(k), sort_keys=True)
            if val not in bsets.get(k, set()):
                web[k] = [sorted(json.loads(x) if x else None for x in bsets.get(k, []))[:1], vflat.get(k)]
        results[name] = {
            "started": started,
            "t_first_chrome_paint": res.get("t_first_chrome_paint"),
            "window_geom_final": res.get("window_geom_final"),
            "probe_stages": v["stages"],
            "new_stderr": [l for l in v["stderr"] if l not in bstderr],
            "px_diff_vs_baseline": px_diff(os.path.join(base["dir"], "shot-final.png"),
                                           os.path.join(d, "shot-final.png")),
            "web_visible_diff": web,
        }
    json.dump({"baselines": [b["dir"] for b in bases], "baseline_report": base["report"],
               "baseline_stderr": sorted(bstderr), "unstable_in_baseline": unstable,
               "variants": results}, open(os.path.join(LOGS, "removal-results.json"), "w"),
              indent=1, sort_keys=True)
    print("baselines: %d; keys that differ between identical baseline starts: %s" % (len(bases), unstable))
    print("baseline stderr:", sorted(bstderr))
    print("%-24s %-7s %-7s %-8s %s" % ("variant", "started", "t_paint", "px_diff", "web-visible values never seen in a baseline"))
    for name, r in results.items():
        keys = sorted(r["web_visible_diff"])
        groups = sorted({k.split(".")[0] for k in keys})
        print("%-24s %-7s %-7s %-8s %s" % (
            name, "yes" if r["started"] else "NO", r["t_first_chrome_paint"], r["px_diff_vs_baseline"],
            ("(no report)" if not r["probe_stages"] else (", ".join(groups) or "none"))))
        for l in r["new_stderr"][:3]:
            print("      ! " + l[:170])
        if r["probe_stages"]:
            for k in keys[:int(os.environ.get("SHOW", "4"))]:
                a, b = r["web_visible_diff"][k]
                print("      ~ %s: %s -> %s" % (k, json.dumps(a)[:60], json.dumps(b)[:60]))


if __name__ == "__main__":
    main()
