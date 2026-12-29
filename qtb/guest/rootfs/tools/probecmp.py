#!/usr/bin/env python3
"""
probecmp.py - read and compare the reports of a probe page.

  probecmp.py show SOCKS.jsonl             flattened "key = value" lines
  probecmp.py diff A.jsonl B.jsonl [LIST]  values that differ

A probe page sends what a web page can observe in GET /report?<json>
requests, one per group of values ("stage"), which the canned SOCKS stub
stores in its log.  Two pages exist, told apart by their stages:
tools/probe-page.html, the project's probe, and the older and shorter one of
docs/tb-probe/tools, which the memory measurements still load.  Both commands
fail unless every stage of the page has arrived: a browser that renders the
page but cannot report, or stops half-way, is broken.

"diff" exits with 1 if any value differs, with these exceptions, which it
lists separately:
  - TIME_KEYS: the time of day.  Two runs of the same browser differ in them.
  - keys that match a glob pattern of LIST (one per line, "#" starts a
    comment): differences that are known and wanted.  A pattern that no
    difference matches is an error, so that the list cannot go stale, unless
    it begins with "?": such a value differs in some runs and not in others.

Of STEP_KEYS "diff" compares only the smallest number.  They list the steps in
which a clock was seen to advance while the page looked at it for 0.7 s: 16 and
17 ms for a clock with 1/60 s.  When the machine is busy the page misses a step
and lists 33 as well, or 34; that says something about the machine and nothing
about the browser.  A clock that is finer or coarser has another smallest step.

One answer is left out by both commands: which modifiers are on, in the events
of a modifier key itself.  The browser takes that from the X event after the
key's, if it has arrived by then (GetModifierState() in
widget/gtk/nsGtkKeyUtils.cpp), so that two runs of the same stock browser differ
in it now and then.

Standard library only.
"""
import fnmatch
import json
import sys

PAGES = (
    ("start", "nav", "intl", "mq", "css", "widgets", "fonts1", "fonts2", "codecs", "media", "audio",
     "webgl", "misc", "clock", "ready", "gesture", "codecs2", "events"),
    ("sync", "async", "late"),
)
TIME_KEYS = ("start.t", "clock.t")
STEP_KEYS = ("misc.date.gran", "misc.perf.gran")
MODIFIER_KEYS = ("Shift", "Control", "Alt", "AltGraph", "Meta", "CapsLock", "NumLock", "ScrollLock")
MODIFIER_STATE = ("shiftKey", "ctrlKey", "altKey", "metaKey", "mods")


def flatten(value, prefix, out):
    if isinstance(value, dict):
        for k in sorted(value):
            flatten(value[k], prefix + "." + k if prefix else k, out)
    else:
        out[prefix] = json.dumps(value, sort_keys=True)


def drop_unsettled(events):
    for e in events:
        if e.get("key") in MODIFIER_KEYS:
            for state in MODIFIER_STATE:
                e.pop(state, None)


def load(path):
    """Flattened reports of one run: {"<stage>.<key>": json text}."""
    stages = {}
    with open(path) as f:
        for line in f:
            rep = json.loads(line).get("report")
            if isinstance(rep, dict) and "stage" in rep:
                stages[rep["stage"]] = rep
    names = PAGES[1] if PAGES[1][0] in stages else PAGES[0]
    missing = [s for s in names if s not in stages]
    if missing:
        sys.exit("%s: probe page did not report stage(s): %s" % (path, ", ".join(missing)))
    out = {}
    for name in names:
        rep = dict(stages[name])
        del rep["stage"]
        if name == "events":
            drop_unsettled(rep.get("ev", []))
        flatten(rep, name, out)
    return out


def compared(key, text):
    """What "diff" compares of a value: all of it, but for STEP_KEYS."""
    if key in STEP_KEYS and text is not None:
        try:
            return min(float(step) for step in json.loads(text).split(","))
        except (AttributeError, ValueError):
            pass        # not a list of steps: the clock stood still, or an error
    return text


def diff(path_a, path_b, patterns):
    a, b = load(path_a), load(path_b)
    wanted = [p.lstrip("?") for p in patterns]
    keys = sorted(set(a) | set(b))
    differ = [k for k in keys if compared(k, a.get(k)) != compared(k, b.get(k))]
    time = [k for k in differ if k in TIME_KEYS]
    listed = [k for k in differ if k not in time and any(fnmatch.fnmatchcase(k, p) for p in wanted)]
    other = [k for k in differ if k not in time and k not in listed]
    for title, group in (("on the list of wanted differences", listed), ("DIFFERENT", other)):
        for k in group:
            print("%s: %s\n  A: %s\n  B: %s" % (title, k, a.get(k, "(absent)"), b.get(k, "(absent)")))
    print("%d values compared: %d differ in the time (%s), %d as listed, %d otherwise" % (
        len(keys), len(time), ", ".join(time) or "none", len(listed), len(other)))
    stale = [p for p in patterns if not p.startswith("?") and not fnmatch.filter(listed, p)]
    for p in stale:
        print("the list has %s, but no such value differs" % p)
    return 1 if other or stale else 0


def main():
    if len(sys.argv) == 3 and sys.argv[1] == "show":
        for k, v in sorted(load(sys.argv[2]).items()):
            print("%s = %s" % (k, v))
        return 0
    if len(sys.argv) in (4, 5) and sys.argv[1] == "diff":
        wanted = []
        if len(sys.argv) == 5:
            with open(sys.argv[4]) as f:
                wanted = [line.split("#", 1)[0].strip() for line in f if line.split("#", 1)[0].strip()]
        return diff(sys.argv[2], sys.argv[3], wanted)
    sys.exit(__doc__)


if __name__ == "__main__":
    sys.exit(main())
