#!/usr/bin/env python3
"""Run QEMU for the Xen bench and timestamp its serial output on the host.

usage: qemu-run.py --log FILE [--timeout S] [--quiet] -- qemu-system-x86_64 ...

QEMU must be started with "-serial stdio" (and "-display none").  Every
serial line is written to FILE (and echoed unless --quiet) as

    [HH:MM:SS.mmm +SSSS.mmm] <line>

where the first field is host wall-clock time and the second is seconds
since QEMU was started.  The timestamp is taken when the first byte of the
line is received, so it is not skewed by lines that complete late.

When the dom0 init prints "@@BENCH-DONE rc=N" the run is over: QEMU gets
15 s to power off by itself and is terminated otherwise.  Exit status: N
from the marker, 124 on timeout, 125 if QEMU died without the marker.
"""
import argparse
import os
import re
import select
import signal
import subprocess
import sys
import time


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--log", required=True)
    ap.add_argument("--timeout", type=float, default=900.0)
    ap.add_argument("--quiet", action="store_true")
    ap.add_argument("cmd", nargs=argparse.REMAINDER)
    a = ap.parse_args()
    cmd = a.cmd[1:] if a.cmd and a.cmd[0] == "--" else a.cmd
    if not cmd:
        ap.error("no QEMU command given")

    done_re = re.compile(rb"@@BENCH-DONE rc=(\d+)")
    t0 = time.monotonic()
    proc = subprocess.Popen(cmd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                            stderr=subprocess.STDOUT, start_new_session=True)
    fd = proc.stdout.fileno()
    os.set_blocking(fd, False)
    rc = None
    deadline = t0 + a.timeout
    done_at = None
    buf = b""
    line_t = None       # (wall, rel) of the first byte of the pending line

    def stamp():
        now = time.time()
        return (time.strftime("%H:%M:%S", time.localtime(now)) + ".%03d" % int(now % 1 * 1000),
                time.monotonic() - t0)

    def emit(out, line, ts):
        text = "[%s +%09.3f] %s\n" % (ts[0], ts[1], line.decode("utf-8", "replace").rstrip("\r"))
        out.write(text)
        out.flush()
        if not a.quiet:
            sys.stdout.write(text)
            sys.stdout.flush()

    with open(a.log, "w") as out:
        while True:
            now = time.monotonic()
            if now > deadline:
                emit(out, b"@@HOST timeout after %d s, killing QEMU" % int(a.timeout), stamp())
                rc = 124 if rc is None else rc
                break
            if done_at is not None and now > done_at + 15:
                emit(out, b"@@HOST QEMU did not power off by itself, terminating it", stamp())
                break
            r, _, _ = select.select([fd], [], [], 0.2)
            if not r:
                if proc.poll() is not None:
                    break
                continue
            try:
                data = os.read(fd, 65536)
            except BlockingIOError:
                continue
            if not data:
                break
            if line_t is None:
                line_t = stamp()
            buf += data
            while b"\n" in buf:
                line, buf = buf.split(b"\n", 1)
                emit(out, line, line_t)
                m = done_re.search(line)
                if m and done_at is None:
                    rc = int(m.group(1))
                    done_at = time.monotonic()
                line_t = stamp() if buf else None
        if buf:
            emit(out, buf, line_t or stamp())
        if proc.poll() is None:
            try:
                os.killpg(proc.pid, signal.SIGTERM)
                proc.wait(timeout=5)
            except Exception:
                try:
                    os.killpg(proc.pid, signal.SIGKILL)
                except Exception:
                    pass
        emit(out, b"@@HOST qemu exited, total %.1f s" % (time.monotonic() - t0), stamp())
    sys.exit(125 if rc is None else rc)


if __name__ == "__main__":
    main()
