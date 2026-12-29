#!/usr/bin/python3
"""Measure what qtb-launch itself adds to a click.

For each way of starting the launcher, the time from just before the process
is created until the fake qubesd has received the complete first request
(admin.vm.CreateDisposable) and the second (admin.vm.Start), and until the
launcher has exited. The fake daemon answers immediately, so the numbers are
the launcher's own cost; on a real system qubesd's work comes on top.

All variants but one run with --no-notify. That one asks for the date of the
browser after the second request has been answered (and gets none): the first
two numbers must not show it, the third does.

Both clocks are CLOCK_MONOTONIC of the same machine. The numbers describe the
machine this runs on (state it when quoting them); in dom0 only the relative
order of the variants can be expected to carry over.

usage: measure_launch_overhead.py [RUNS [OTHER]]   (RUNS: default 200)

OTHER is another version of the launcher (a file), run interleaved with the
installed one: the way to see whether a change to the launcher costs time,
which two separate runs on a machine with changing load cannot show.
"""

import os
import shutil
import statistics
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from helpers import LAUNCH, FakeQubesd  # pylint: disable=wrong-import-position

PYTHON = "/usr/bin/python3"
VARIANTS = (
    ("as installed (#!python3 -IS)", [LAUNCH]),
    ("python3 -I", [PYTHON, "-I", LAUNCH]),
    ("python3, no flags", [PYTHON, LAUNCH]),
    ("as installed, with --time", [LAUNCH, "--time"]),
)
ASKS_FOR_DATE = ("as installed, asks for the date", [LAUNCH])
REFERENCES = (
    ("reference: python3 -IS -c pass", [PYTHON, "-IS", "-c", "pass"]),
    ("reference: /bin/true", ["/bin/true"]),
)


def main():
    global VARIANTS  # pylint: disable=global-statement
    runs = int(sys.argv[1]) if len(sys.argv) > 1 else 200
    if len(sys.argv) > 2:
        VARIANTS += (("other version (#!python3 -IS)", [os.path.abspath(sys.argv[2])]),)
    VARIANTS += (ASKS_FOR_DATE,)
    tmp = tempfile.mkdtemp(prefix="qtb-overhead-")
    daemon = FakeQubesd(tmp, {"pool": 0, "max": 0, "boot_delay": 0.0})
    to_request = {name: [] for name, _ in VARIANTS}
    to_start = {name: [] for name, _ in VARIANTS}
    to_exit = {name: [] for name, _ in VARIANTS + REFERENCES}
    try:
        # Interleaved, so that drift of the machine's load hits all alike.
        for _ in range(runs):
            for name, command in VARIANTS:
                seen = len(daemon.requests())
                start = time.clock_gettime(time.CLOCK_MONOTONIC)
                subprocess.run(
                    command
                    + (["--no-notify"] if name != ASKS_FOR_DATE[0] else [])
                    + ["--socket", daemon.socket],
                    stderr=subprocess.DEVNULL,
                    check=True,
                )
                to_exit[name].append(time.clock_gettime(time.CLOCK_MONOTONIC) - start)
                requests = {r["method"]: r["t"] for r in daemon.requests()[seen:]}
                assert ("admin.vm.feature.Get" in requests) == (name == ASKS_FOR_DATE[0])
                to_request[name].append(requests["admin.vm.CreateDisposable"] - start)
                to_start[name].append(requests["admin.vm.Start"] - start)
            for name, command in REFERENCES:
                start = time.clock_gettime(time.CLOCK_MONOTONIC)
                subprocess.run(command, check=True)
                to_exit[name].append(time.clock_gettime(time.CLOCK_MONOTONIC) - start)
    finally:
        daemon.stop()
        shutil.rmtree(tmp)

    def row(values):
        ordered = sorted(values)
        return "{:7.2f} {:7.2f} {:7.2f}".format(
            statistics.median(ordered) * 1000,
            ordered[0] * 1000,
            ordered[int(len(ordered) * 0.9)] * 1000,
        )

    print("{} runs each, milliseconds: median, minimum, 90th percentile".format(runs))
    line = "{:34s} {:>23s}   {:>23s}   {:>23s}"
    print(line.format("", "-> CreateDisposable", "-> Start", "-> exit"))
    for name, _ in VARIANTS:
        print(
            line.format(
                name, row(to_request[name]), row(to_start[name]), row(to_exit[name])
            )
        )
    for name, _ in REFERENCES:
        print(line.format(name, "", "", row(to_exit[name])))
    return 0


if __name__ == "__main__":
    sys.exit(main())
