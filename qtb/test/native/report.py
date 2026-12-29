#!/usr/bin/env python3
"""
report.py - results.json and results.md from the runs measure.py recorded.

  report.py [RESULTS]          default: $QTB_BUILD/native/results

Every number is "median (smallest-largest)" over the runs of a variant. Runs
that failed are left out and counted. Standard library only.
"""
import json
import os
import statistics
import sys

import guest
import picture
import rule

KEYS = ("qrexec-agent-started", "gui-agent-started", "x-ready", "browser-exec", "window-mapped", "ready")


def load(directory):
    """{variant: [run, ...]} and the number of failed runs."""
    variants, failed = {}, 0
    if not os.path.isdir(directory):
        return variants, failed
    for name in sorted(os.listdir(directory)):
        if name.endswith(".json"):
            with open(os.path.join(directory, name)) as f:
                run = json.load(f)
            if "failed" in run:
                failed += 1
            else:
                variants.setdefault(run["variant"], []).append(run)
    return variants, failed


def spread(values, digits):
    """{"n", "median", "min", "max", "text"} of the values that are there."""
    v = [x for x in values if x is not None]
    if not v:
        return {"n": 0, "median": None, "min": None, "max": None, "text": "-"}
    m, lo, hi = statistics.median(v), min(v), max(v)
    fmt = "%%.%df (%%.%df-%%.%df)" % (digits, digits, digits)
    return {"n": len(v), "median": round(m, digits + 2), "min": lo, "max": hi, "text": fmt % (m, lo, hi)}


def table(head, rows):
    lines = ["| " + " | ".join(head) + " |", "|" + "|".join(["---"] + ["---:"] * (len(head) - 1)) + "|"]
    return "\n".join(lines + ["| " + " | ".join(str(c) for c in row) + " |" for row in rows]) + "\n"


def conditions(variants, failed):
    """The line that belongs under every table."""
    runs = [r for v in variants.values() for r in v]
    loads = [r["facts"]["loadavg"][0] for r in runs]
    foreign = [r["facts"]["foreign_cpu_share"] for r in runs]
    return {"runs": len(runs), "failed": failed,
            "per_variant": sorted({len(v) for v in variants.values()}),
            "first": min(r["utc"] for r in runs), "last": max(r["utc"] for r in runs),
            "load_1min": [min(loads), statistics.median(loads), max(loads)],
            "foreign_cpu_share": [min(foreign), statistics.median(foreign), max(foreign)],
            "with_qemu": sum(r["facts"]["qemu_running"] > 0 for r in runs)}


def conditions_text(c):
    return ("%d runs (%s per variant, interleaved), %d failed; %s to %s; load average (1 min) before a run "
            "%.2f-%.2f, median %.2f; an emulated bench of somebody else ran on CPUs %s in %d of them; "
            "other work on the guest's CPUs up to \"ready\": median %.1f %%, at most %.1f %%.\n" % (
                c["runs"], "/".join(map(str, c["per_variant"])), c["failed"], c["first"], c["last"],
                c["load_1min"][0], c["load_1min"][2], c["load_1min"][1], guest.HARNESS_CPUS, c["with_qemu"],
                100 * c["foreign_cpu_share"][1], 100 * c["foreign_cpu_share"][2]))


FACTORS = (("cold instead of warm", "cold", "warm"), ("lean instead of default", "lean", "default"),
           ("warmer instead of none", "warmer", "no-warmer"))


def differences(variants, key):
    """
    What one factor changes, all else equal: the difference of the two runs
    of each round. {text: {variant: spread}}
    """
    out = {}
    for text, one, other in FACTORS:
        for name, runs in variants.items():
            parts = name.split("/")
            if one not in parts:
                continue
            partner = variants.get("/".join(other if p == one else p for p in parts), [])
            by_round = {r["n"]: r["milestones"][key] for r in partner}
            d = [r["milestones"][key] - by_round[r["n"]] for r in runs if r["n"] in by_round]
            if d:
                rest = "/".join("*" if p == one else p for p in parts)
                out.setdefault(text, {})[rest] = dict(spread([1000 * x for x in d], 0),
                                                      later=sum(x > 0 for x in d))
    return out


def report_start(variants, failed, md):
    out = {"conditions": conditions(variants, failed), "variants": {}}
    rows, checks = [], []
    for name, runs in variants.items():
        v = {k: spread([r["milestones"][k] for r in runs], 3) for k in KEYS}
        v["cpu_seconds_to_ready"] = spread([r["facts"]["cpu_seconds_to_ready"] for r in runs], 2)
        v["read_from_image_mib"] = spread([r["facts"]["read_from_image_mib"] for r in runs], 0)
        v["ms_since_map"] = spread([r["ms_since_map"] for r in runs], 0)
        v["cap_hit"] = sum(not r["quiesced"] for r in runs)
        v["painted_at_ready"] = sum(r["at_ready"]["painted"] for r in runs)
        v["differs"] = spread([r["at_ready"]["differs"] for r in runs], 5)
        v["cpu_after_ready"] = spread([r["cpu_after_ready"] for r in runs], 3)
        v["processes_at_ready"] = spread([r["facts"]["processes_at_ready"] for r in runs], 0)
        out["variants"][name] = v
        rows.append([name, len(runs)] + [v[k]["text"] for k in KEYS] +
                    [v["cpu_seconds_to_ready"]["text"], v["read_from_image_mib"]["text"]])
        checks.append([name, "%d of %d" % (v["painted_at_ready"], len(runs)), v["differs"]["max"],
                       v["ms_since_map"]["text"], v["cap_hit"], v["cpu_after_ready"]["text"]])
    md.append("### Init start to ready\n\nSeconds since \"init start\"; image / page cache / warmer.\n")
    md.append(table(["variant", "n"] + list(KEYS) + ["CPU s to ready", "read, MiB"], rows))
    md.append(conditions_text(out["conditions"]))
    out["differences_ms"] = {k: differences(variants, k) for k in ("x-ready", "window-mapped")}
    md.append("The same runs compared within each round: by how many milliseconds a milestone comes later, and in "
              "how many rounds it does.\n")
    md.append(table(["change", "in", "x-ready", "window-mapped"],
                    [[text, rest] + ["%s, %d/%d later" % (d["text"], d["later"], d["n"]) for d in (
                        out["differences_ms"][k][text][rest] for k in ("x-ready", "window-mapped"))]
                     for text, v in out["differences_ms"]["window-mapped"].items() for rest in v]))
    md.append("### The window at \"ready\"\n\nPainted: toolbars and page drawn, and at most 0.1 % of the "
              "pixels different from a picture taken 3 s after \"ready\".\n")
    md.append(table(["variant", "painted", "largest difference", "ms after window-mapped", "20 s cap hit",
                     "CPU s in the 3 s after"], checks))
    return out


def report_rule(variants, failed, md):
    out = {"conditions": conditions(variants, failed), "variants": {}, "candidates": {}}
    rows = []
    for name, runs in variants.items():
        spans = [rule.launches(r["samples"]) for r in runs]
        fired = [r["ms_since_map"] / 1000 for r in runs]
        v = {"fired_s": spread(fired, 2),
             "last_paint_s": spread([rule.last_paint(r["paint"]) for r in runs], 2),
             "quiet_gap_s": spread([rule.quiet_gap(r["samples"]) for r in runs], 2),
             "last_launch_begin_s": spread([b[0] for b in spans], 2),
             "last_launch_end_s": spread([b[1] for b in spans], 2),
             "fired_before_end_of_launch": sum(b[1] is not None and f < b[1] for f, b in zip(fired, spans)),
             "browser_cpu_after_s": spread([rule.browser_cpu_after(r["samples"], f)
                                            for r, f in zip(runs, fired)], 2),
             "painted": sum(r["at_ready"]["painted"] for r in runs)}
        # Does the replay below say of these runs what qtb-session did?
        v["replay_agrees"] = sum(abs((rule.fires(r["samples"], *rule.IN_USE) or 99) - f) < 0.125
                                 for r, f in zip(runs, fired))
        out["variants"][name] = v
        rows.append([name, len(runs)] + [v[k]["text"] for k in (
            "last_paint_s", "quiet_gap_s", "last_launch_begin_s", "last_launch_end_s", "fired_s")] +
            ["%d of %d" % (v["fired_before_end_of_launch"], len(runs)), v["browser_cpu_after_s"]["text"]])
    md.append("### What the quiescence rule sees\n\nSeconds since \"window-mapped\". The last work of the start is "
              "the launch of the content processes the browser keeps in advance, on a timer; the gap is the "
              "quiet time before it, which the rule has to outlast.\n")
    md.append(table(["variant", "n", "last change of the picture", "quiet gap", "last launch begins", "ends",
                     "rule fired", "fired before that end", "CPU s of the browser after firing"], rows))
    md.append(conditions_text(out["conditions"]))

    rows = []
    for c in rule.CANDIDATES:
        cells, entry = [], {}
        for name, runs in variants.items():
            times = [rule.fires(r["samples"], *c) for r in runs]
            ends = [rule.launches(r["samples"])[1] for r in runs]
            early = sum(t is not None and e is not None and t < e for t, e in zip(times, ends))
            unpainted = sum(t is not None and t < rule.last_paint(r["paint"]) for t, r in zip(times, runs))
            s = spread(times, 2)
            entry[name] = {"fires_s": s, "before_end_of_work": early, "before_last_paint": unpainted}
            cells.append("%s, %d/%d early" % (s["text"], early, len(runs)))
        label = "%d ms, %d %%, %d" % c
        out["candidates"][label] = entry
        rows.append([label + (" (in use)" if c == rule.IN_USE else "")] + cells)
    md.append("The same samples under other rules (interval, share of one CPU, intervals in a row): seconds after "
              "\"window-mapped\", and how many runs would have been called ready before the last launch was over. "
              "For the rule in use this replay gives the interval at which qtb-session really fired in "
              "%d of %d runs.\n" % (sum(v["replay_agrees"] for v in out["variants"].values()),
                                    sum(len(r) for r in variants.values())))
    md.append(table(["rule"] + list(variants), rows))
    return out


HIT = (("resume_to_connect_ms", "resume to connect() of the stand-in daemon (harness)"),
       ("connect_to_handshake_ms", "connect to handshake done"),
       ("connect_to_activated_ms", "connect to \"init activated\""),
       ("connect_to_gate_open_ms", "connect to gate-open in qtb-socks"),
       ("connect_to_window_dump_ms", "connect to the browser window's content announced to the daemon"),
       ("resume_to_window_dump_ms", "resume to the same"),
       ("typing_ms", "typing the address (70 characters, fixed delays)"),
       ("return_key_ms", "of the next lines: xdotool's own time to press Return"),
       ("return_to_connection_ms", "Return to the first connection at the SOCKS stub"),
       ("return_to_painted_ms", "Return to the page's colour on the screen"),
       ("return_to_load_event_ms", "Return to the page's load event at the stub"),
       ("return_to_second_frame_ms", "Return to its second animation frame"),
       ("cpu_seconds_resume_to_painted", "CPU seconds from resume to one second after the page"),
       ("refused_before_gate", "connections refused before activation"))


def step_table(variants, rows, value=lambda run, key: run[key]):
    """
    ({variant: {key: spread}}, the table) of rows (key, text): a column per
    variant. CPU seconds and rates with two decimals, everything else with one.
    """
    out = {name: {k: spread([value(r, k) for r in runs], 2 if k.startswith(("cpu", "rate")) else 1)
                  for k, _ in rows}
           for name, runs in variants.items()}
    return out, table(["step"] + ["%s (n=%d)" % (n, len(r)) for n, r in variants.items()],
                      [[text] + [out[n][k]["text"] for n in variants] for k, text in rows])


def report_hit(variants, failed, md):
    variants = {"pause: " + name: runs for name, runs in variants.items()}
    out = {"conditions": conditions(variants, failed)}
    out["variants"], text = step_table(variants, HIT)
    for name, runs in variants.items():
        out["variants"][name]["connections_before_url"] = sorted({r["connections_before_url"] for r in runs})
    md.append("### From ready to a loaded page, without Xen\n\nMilliseconds.\n")
    md.append(text)
    md.append(conditions_text(out["conditions"]))
    return out


AUDIO = (("click_to_page_ms", "click to the page's request for having the click"),
         ("click_to_resumed_ms", "click to the request for resume() having settled"),
         ("click_to_sound_ms", "click to the request for the context's clock moving"),
         ("page_resumed_ms", "resume() as the page's own clock has it (steps of 16.7 ms)"),
         ("rate", "seconds of sound per second"),
         ("server_pss_mib", "the sound server's PSS, MiB"),
         ("sum_change_mib", "PSS + tmpfs of the whole guest during the sound, compared with before the click, MiB"),
         ("cpu_seconds", "CPU seconds, click to 3 s of sound and the end of the context"),
         ("mouseup_ms", "of the first three lines: xdotool's own time to release the button, at most"))


def report_audio(variants, failed, md):
    out = {"conditions": conditions(variants, failed), "variants": {}}

    def value(run, key):
        return run[key[:-3] + "kb"] / 1024 if key.endswith("_mib") else run[key]
    md.append("### The first sound of a session\n\nMilliseconds, unless the line says otherwise.\n")
    # What is measured of the whole guest says something about the first click only.
    for n, title, rows in (("first", "The first click starts the sound server.", AUDIO),
                           ("second", "The second click, 5 to 6 s later, finds it running.", AUDIO[:5])):
        clicks = {name: [r[n] for r in runs] for name, runs in variants.items()}
        result, text = step_table(clicks, rows, value)
        for name, runs in variants.items():
            result[name]["running"] = sum(r[n]["state"] == "running" for r in runs)
            result[name]["servers"] = sorted({r[n]["servers"] for r in runs})
            result[name]["servers_before"] = sorted({r["servers_before"] for r in runs})
            out["variants"].setdefault(name, {})[n] = result[name]
        md += [title + "\n", text]
    first = [v["first"] for v in out["variants"].values()]
    md.append("Sound servers in the guest before the first click: %s; during a sound: %s.\n" % tuple(
        "/".join(map(str, sorted({n for v in first for n in v[k]}))) for k in ("servers_before", "servers")))
    md.append(conditions_text(out["conditions"]))
    return out


RESTART = (("click_to_old_window_gone_ms", "the old window is gone"),
           ("click_to_browser_restarted_ms", "\"session browser-restarted\""),
           ("click_to_window_mapped_ms", "the new window is mapped"),
           ("click_to_window_dump_ms", "its content announced to the GUI daemon's stand-in"),
           ("click_to_painted_ms", "its toolbars and its page are drawn"),
           ("click_to_last_change_ms", "the last change of the picture in the 5 s after that"),
           ("cpu_seconds_to_painted", "CPU seconds until it is drawn"),
           ("mouseup_ms", "of every line: xdotool's own time to release the button, at most"))


def report_restart(variants, failed, md):
    out = {"conditions": conditions(variants, failed)}
    out["variants"], text = step_table(variants, RESTART)
    good = 0
    for name, runs in variants.items():
        v = out["variants"][name]
        for key in ("level_is_safest", "page_after"):
            v[key] = sum(r[key] for r in runs)
        v["painted"] = sum(r["picture"]["painted"] for r in runs)
        v["differs"] = spread([r["picture"]["differs"] for r in runs], 5)
        good += sum(r["level_is_safest"] and r["page_after"] for r in runs)
    md.append("### A restart of the browser after a change of the security level\n\nMilliseconds since the click on "
              "\"Restart Tor Browser\".\n")
    md.append(text)
    md.append("In %d of %d runs the picture taken at \"drawn\" was the final one: at most %.1f %% of its pixels "
              "differed 5 s later. In %d the profile then said \"Safest\" and the new browser loaded a page.\n" % (
                  sum(v["painted"] for v in out["variants"].values()), sum(len(r) for r in variants.values()),
                  100 * picture.MAX_DIFFERENCE, good))
    md.append(conditions_text(out["conditions"]))
    return out


END = (("close_to_window_gone_ms", "the GUI daemon's stand-in is told that the window is gone"),
       ("close_to_browser_exit_ms", "\"session browser-exit\""),
       ("close_to_poweroff_ms", "\"init poweroff\""),
       ("close_to_end_ms", "no process of the guest is left"))


def report_end(variants, failed, md):
    out = {"conditions": conditions(variants, failed)}
    out["variants"], text = step_table(variants, END)
    for name, runs in variants.items():
        out["variants"][name]["reasons"] = sorted({r["reason"] for r in runs})
        out["variants"][name]["exit_status"] = sorted({r["exit_status"] for r in runs})
        out["variants"][name]["processes"] = spread([r["processes"] for r in runs], 0)
    md.append("### The end of a session\n\nMilliseconds since the GUI daemon's stand-in sent the request to close "
              "the browser's window.\n")
    md.append(text)
    md.append("Reasons given with \"init poweroff\": %s. Processes in the guest at the request: %s.\n" % (
        ", ".join(sorted({x for v in out["variants"].values() for x in v["reasons"]})),
        ", ".join("%s %s" % (n, v["processes"]["text"]) for n, v in out["variants"].items())))
    md.append(conditions_text(out["conditions"]))
    return out


def report_memory(variants, failed, md):
    out = {"conditions": conditions(variants, failed), "variants": {}}
    rows = []
    for name, runs in variants.items():
        out["variants"][name] = {}
        for step in runs[0]["steps"]:
            steps = [r["steps"][step] for r in runs]
            v = {"processes": spread([s["processes"] for s in steps], 0),
                 "pss_mib": spread([s["pss_kb"] / 1024 for s in steps], 0),
                 "tmpfs_mib": spread([s["tmpfs_total_kb"] / 1024 for s in steps], 1),
                 "sum_mib": spread([(s["pss_kb"] + s["tmpfs_total_kb"]) / 1024 for s in steps], 0)}
            for part in ("anon_kb", "file_kb", "shmem_kb"):
                v[part[:-3] + "_mib"] = spread([s[part] / 1024 for s in steps], 0)
            for kind in sorted({k for s in steps for k in s["kinds_kb"]}):
                v["pss_mib_" + kind] = spread([s["kinds_kb"].get(kind, 0) / 1024 for s in steps], 1)
            out["variants"][name][step] = v
            rows.append([name, step, len(runs)] + [v[k]["text"] for k in (
                "processes", "pss_mib", "anon_mib", "file_mib", "shmem_mib", "tmpfs_mib", "sum_mib")])
        out["variants"][name]["reports_per_tab"] = sorted({n for r in runs for n in r["reports"]})
    md.append("### Memory\n\nMiB. PSS over every process of the namespace, and what the guest's tmpfs mounts hold. "
              "Kernel memory and page cache that nobody maps are not included.\n")
    md.append(table(["variant", "state", "n", "processes", "PSS", "of it anonymous", "file", "shared memory",
                     "tmpfs", "PSS + tmpfs"], rows))
    md.append(conditions_text(out["conditions"]))
    return out


def report_disk(rows, md):
    out = {}
    for image in sorted({r["image"] for r in rows}):
        out[image] = spread([r["mib_per_s"] for r in rows if r["image"] == image], 0)
    md.append("### Disk\n\nSequential read of the evicted image file, MiB/s: " +
              "; ".join("%s %s, n=%d" % (i, s["text"], s["n"]) for i, s in out.items()) + ".\n")
    return out


def main():
    where = sys.argv[1] if len(sys.argv) > 1 else os.path.join(guest.BUILD, "results")
    result, md = {}, []
    info = os.path.join(where, "conditions.json")
    if os.path.exists(info):
        with open(info) as f:
            result["machine"] = json.load(f)
    for series, function in (("start", report_start), ("rule", report_rule), ("hit", report_hit),
                             ("memory", report_memory), ("audio", report_audio),
                             ("restart", report_restart), ("end", report_end)):
        variants, failed = load(os.path.join(where, series))
        if variants:
            result[series] = function(variants, failed, md)
    disk = os.path.join(where, "disk", "disk.json")
    if os.path.exists(disk):
        with open(disk) as f:
            result["disk"] = report_disk(json.load(f), md)
    if not md:
        sys.exit("report.py: no runs in " + where)
    with open(os.path.join(where, "results.json"), "w") as f:
        json.dump(result, f, indent=1)
    with open(os.path.join(where, "results.md"), "w") as f:
        f.write("\n".join(md))
    print("\n".join(md))
    return 0


if __name__ == "__main__":
    sys.exit(main())
