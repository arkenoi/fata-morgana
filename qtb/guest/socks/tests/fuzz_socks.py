#!/usr/bin/env python3
"""Hostile mux server against qtb-socks (test f).

  fuzz_socks.py [--binary asan|fast] [--seconds N] [--seed N]

qtb-socks runs in mode mux. Its fake qrexec-client-vm connects every new
session to a server inside this script, which misbehaves in a different way
each time while clients keep using qtb-socks. Three phases:

  1. One session per kind of violation, with a client under the test's
     control. qtb-socks must end each session, and its log must name
     exactly the expected reason.
  2. Random sessions for the given time under client load: scripted
     violations, servers that vanish, stall or trickle, and a real qtb-muxd
     whose answers are damaged on the way (bits flipped, bytes inserted,
     dropped, repeated, cut off).
  3. An honest session: transfers must be intact, and qtb-socks must hold
     exactly the descriptors and children it held at the start.

Throughout, everything qtb-socks sends is checked against the protocol.
With the asan binary any sanitizer report fails the run. The last line of
output is a JSON object with the counts.
"""

import argparse
import asyncio
import json
import os
import random
import re
import shutil
import socket
import struct
import sys
import time

import qtbtest as q

GONE = {"closed-by-peer", "read-error", "write-error"}

# kind -> (weight in phase 2, reasons qtb-socks may log, needs a stream)
KINDS = {
    "bad_magic": (10, {"bad-magic"}, False),
    "bad_frame": (22, {"bad-frame"}, False),
    "second_eof": (5, {"second-eof"}, True),
    "data_after_eof": (5, {"data-after-eof"}, True),
    "credit": (5, {"credit-exceeds-sent"}, True),
    "window": (4, {"window-exceeded"}, True),
    "close_early": (12, GONE, False),
    "stall": (2, GONE | {"peer-not-reading"}, False),
    "trickle": (3, GONE, False),
    "mitm": (10, None, False),
    "honest": (2, GONE, False),
    "idle": (0, GONE, False),
    "final": (0, GONE, False),
}


class ClientView:
    """Checks what qtb-socks sends as a mux client."""

    def __init__(self, record):
        self.record = record
        self.buf = bytearray()
        self.greeted = False
        self.last_open = 0
        self.live = []          # ids opened and not ended by the client
        self.sent = {}
        self.eof = set()
        self.reset = set()
        self.check_window = True
        self.frames = 0

    def _need(self, cond, text):
        if not cond and text not in self.record["errors"]:
            self.record["errors"].append("client: " + text)

    def feed(self, data):
        self.buf += data
        if not self.greeted:
            if len(self.buf) < 8:
                return
            self._need(self.buf[:8] == q.MAGIC, "bad magic")
            del self.buf[:8]
            self.greeted = True
        while len(self.buf) >= 8:
            sid, typ, flags, length = q.HEADER.unpack_from(self.buf)
            self._need(flags == 0 and length <= q.MAX_PAYLOAD
                       and typ in (1, 2, 3, 4, 5) and sid != 0,
                       "malformed frame")
            if length > q.MAX_PAYLOAD:
                self.buf.clear()
                return
            if len(self.buf) < 8 + length:
                return
            del self.buf[:8 + length]
            self.frames += 1
            if typ == q.T_OPEN:
                self._need(length == 0, "OPEN with payload")
                self._need(sid > self.last_open, "stream id went backwards")
                self.last_open = sid
                self.live.append(sid)
                continue
            self._need(sid <= self.last_open, "frame for an unopened id")
            self._need(sid not in self.reset, "frame after its own RESET")
            if typ == q.T_DATA:
                self._need(length > 0, "empty DATA")
                self._need(sid not in self.eof, "DATA after its own EOF")
                self.sent[sid] = self.sent.get(sid, 0) + length
                if self.check_window:
                    self._need(self.sent[sid] <= q.WINDOW,
                               "DATA beyond the window")
            elif typ == q.T_EOF:
                self._need(length == 0 and sid not in self.eof, "bad EOF")
                self.eof.add(sid)
            elif typ == q.T_RESET:
                self._need(length == 0, "RESET with payload")
                self.reset.add(sid)
            else:
                self._need(length == 4, "WINDOW length")
            if sid in self.live and (typ in (q.T_EOF, q.T_RESET)):
                self.live.remove(sid)


class Evil:
    def __init__(self, path, upstream_path, rng):
        self.path = path
        self.upstream_path = upstream_path
        self.rng = rng
        self.records = []
        self.forced = []
        self.mode = "idle"
        self.kick_event = asyncio.Event()
        self.server = None

    async def start(self):
        self.server = await asyncio.start_unix_server(
            self._session, self.path, limit=65536, backlog=64)

    async def stop(self):
        self.server.close()
        self.kick()
        await self.server.wait_closed()

    def kick(self):
        """End the sessions that only wait."""
        self.kick_event.set()
        self.kick_event = asyncio.Event()

    def force(self, kind):
        record = self._record(kind, strict=True)
        self.forced.append(record)
        return record

    @staticmethod
    def _record(kind, strict):
        return {"kind": kind, "strict": strict, "errors": [], "detail": "",
                "begun": asyncio.Event(), "ended": asyncio.Event()}

    def _pick(self):
        if self.forced:
            return self.forced.pop(0)
        if self.mode != "random":
            return self._record(self.mode, strict=False)
        names = [k for k, v in KINDS.items() if v[0]]
        weights = [KINDS[k][0] for k in names]
        return self._record(self.rng.choices(names, weights)[0], strict=False)

    async def _session(self, reader, writer):
        record = self._pick()
        self.records.append(record)
        view = ClientView(record)
        record["begun"].set()
        try:
            await asyncio.wait_for(
                getattr(self, "_" + record["kind"])(view, reader, writer,
                                                    record), 60)
        except (ConnectionError, OSError, asyncio.IncompleteReadError):
            pass
        except asyncio.TimeoutError:
            record["errors"].append("session handler timed out")
        record["frames"] = view.frames
        writer.close()
        record["ended"].set()

    # ---- helpers ----

    @staticmethod
    async def _pump(view, reader, done):
        """Read and check client frames until done() or the end."""
        while not done():
            data = await reader.read(65536)
            if not data:
                return
            view.feed(data)

    async def _closed_within(self, view, reader, seconds):
        try:
            await asyncio.wait_for(self._pump(view, reader, lambda: False),
                                   seconds)
        except asyncio.TimeoutError:
            return False
        except (ConnectionError, OSError):
            pass
        return True

    async def _expect_close(self, view, reader, record):
        """qtb-socks has been sent a violation: it must hang up."""
        if not await self._closed_within(view, reader, 5):
            record["errors"].append("%s: session was not ended"
                                    % record["kind"])

    async def _stream(self, view, reader, writer, record):
        """Greets and waits for the client to open a stream."""
        writer.write(q.MAGIC)
        try:
            await asyncio.wait_for(
                self._pump(view, reader, lambda: bool(view.live)),
                10 if record["strict"] else 0.5)
        except asyncio.TimeoutError:
            pass
        if view.live:
            return view.live[-1]
        if record["strict"]:
            record["errors"].append("no stream was opened")
        return None

    async def _after_stream_violation(self, view, reader, record):
        if record["strict"]:
            await self._expect_close(view, reader, record)
        else:
            # The client may have ended the stream just before; then the
            # frames were for a finished stream and are rightly ignored.
            await self._closed_within(view, reader, 1)

    # ---- the kinds ----

    async def _bad_magic(self, view, reader, writer, record):
        rng = self.rng
        pick = rng.randrange(5)
        if pick == 0:
            data = bytearray(q.MAGIC)
            data[rng.randrange(8)] ^= 1 << rng.randrange(8)
        elif pick == 1:
            data = b"QTBMUX2\n"
        elif pick == 2:
            data = b"HTTP/1.1 400 Bad Request\r\n\r\n"
        elif pick == 3:
            data = bytes(8) + rng.randbytes(rng.randint(0, 70000))
        else:
            data = rng.randbytes(8)
            if data == q.MAGIC:
                data = bytes(8)
        writer.write(bytes(data))
        await self._expect_close(view, reader, record)

    async def _bad_frame(self, view, reader, writer, record):
        rng = self.rng
        pick = rng.randrange(11)
        junk = rng.randbytes(rng.randint(0, 20))
        far = rng.choice((0x7fffffff, 0xffffffff, 100000))
        bad = {
            0: q.frame(far, q.T_DATA, b"x"),
            1: q.frame(far, q.T_RESET),
            2: q.frame(far, q.T_WINDOW, bytes(4)),
            3: q.frame(0, q.T_DATA, b"x"),
            4: q.frame(1, q.T_OPEN),
            5: q.frame(1, rng.choice((0, 6, 9, 77, 255)), junk),
            6: q.frame(1, q.T_DATA, b"x", flags=rng.randint(1, 255)),
            7: q.frame(1, q.T_DATA, length=rng.randint(16385, 65535)),
            8: q.frame(1, q.T_EOF, b"x"),
            9: q.frame(1, q.T_RESET, b"xy"),
            10: q.frame(1, q.T_WINDOW, rng.choice((b"", b"abc", b"abcde"))),
        }[pick]
        record["detail"] = "variant %d" % pick
        data = q.MAGIC + bad
        if rng.random() < 0.3:
            for i in range(len(data)):
                writer.write(data[i:i + 1])
                await writer.drain()
                await asyncio.sleep(0)
        else:
            writer.write(data + junk)
        await self._expect_close(view, reader, record)

    async def _second_eof(self, view, reader, writer, record):
        sid = await self._stream(view, reader, writer, record)
        if sid is not None:
            writer.write(q.frame(sid, q.T_EOF) + q.frame(sid, q.T_EOF))
            await self._after_stream_violation(view, reader, record)

    async def _data_after_eof(self, view, reader, writer, record):
        sid = await self._stream(view, reader, writer, record)
        if sid is not None:
            writer.write(q.frame(sid, q.T_DATA, b"fine")
                         + q.frame(sid, q.T_EOF)
                         + q.frame(sid, q.T_DATA, b"late"))
            await self._after_stream_violation(view, reader, record)

    async def _credit(self, view, reader, writer, record):
        sid = await self._stream(view, reader, writer, record)
        if sid is not None:
            # One more than the client can have sent on this stream.
            credit = self.rng.choice((view.sent.get(sid, 0) + 1 + q.WINDOW,
                                      0xffffffff))
            writer.write(q.frame(sid, q.T_WINDOW, struct.pack("<I", credit)))
            await self._after_stream_violation(view, reader, record)

    async def _window(self, view, reader, writer, record):
        sid = await self._stream(view, reader, writer, record)
        if sid is None:
            return
        pump = asyncio.ensure_future(
            self._pump(view, reader, lambda: False))
        sent, limit = 0, 8 * 1024 * 1024
        chunk = q.frame(sid, q.T_DATA, bytes(q.MAX_PAYLOAD))
        try:
            while sent < limit and not pump.done():
                writer.write(chunk)
                sent += q.MAX_PAYLOAD
                await asyncio.wait_for(writer.drain(), 5)
        except (ConnectionError, OSError, asyncio.TimeoutError):
            pass
        record["detail"] = "DATA sent before the end: %d" % sent
        if record["strict"] and sent >= limit:
            record["errors"].append("window: %d bytes were taken" % sent)
        if not pump.done():
            await asyncio.wait({pump}, timeout=1)
        pump.cancel()

    async def _close_early(self, view, reader, writer, record):
        rng = self.rng
        pick = rng.randrange(4)
        if pick == 1:
            writer.write(q.MAGIC[:rng.randint(1, 7)])
        elif pick == 2:
            # Less than a header: nothing to judge yet.
            writer.write(q.MAGIC + q.frame(1, q.T_DATA, b"abcdef")[
                :rng.randint(1, 7)])
        elif pick == 3:
            writer.write(q.MAGIC)
            await self._closed_within(view, reader, rng.uniform(0, 0.3))

    async def _stall(self, _view, _reader, writer, _record):
        # Reads nothing at all, greeting or not, then goes away.
        if self.rng.random() < 0.5:
            writer.write(q.MAGIC)
        await asyncio.sleep(self.rng.uniform(0.2, 1.0))

    async def _trickle(self, view, reader, writer, _record):
        # The greeting and then harmless frames, one byte at a time. Stream
        # 1 can be named only once the client has opened it.
        data = q.MAGIC + b"".join(q.frame(1, q.T_WINDOW, bytes(4))
                                  for _ in range(4))
        pump = asyncio.ensure_future(self._pump(view, reader, lambda: False))
        try:
            for i in range(self.rng.randint(1, len(data))):
                if i >= len(q.MAGIC) and view.last_open == 0:
                    break
                writer.write(data[i:i + 1])
                await writer.drain()
                await asyncio.sleep(self.rng.uniform(0.001, 0.02))
        finally:
            pump.cancel()

    async def _relay(self, view, reader, writer, record, damage, until):
        """A real qtb-muxd behind this server; its answers may be damaged."""
        view.check_window = False
        rng = self.rng
        proc = await asyncio.create_subprocess_exec(
            q.MUXD_PYTHON, "-I", q.MUXD, "--socks", self.upstream_path,
            stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.DEVNULL)

        async def up():
            while True:
                data = await reader.read(65536)
                if not data:
                    break
                view.feed(data)
                proc.stdin.write(data)
                await proc.stdin.drain()

        async def down():
            offset = rng.randint(8, 60000) if damage else -1
            seen = 0
            while True:
                data = await proc.stdout.read(65536)
                if not data:
                    break
                if 0 <= offset < seen + len(data):
                    at = offset - seen
                    how = rng.randrange(5)
                    record["detail"] = "damage %d at byte %d" % (how, offset)
                    if how == 0:
                        flipped = bytearray(data)
                        flipped[at] ^= 1 << rng.randrange(8)
                        data = bytes(flipped)
                    elif how == 1:
                        data = (data[:at] + rng.randbytes(rng.randint(1, 20))
                                + data[at:])
                    elif how == 2:
                        data = data[:at] + data[at + rng.randint(1, 20):]
                    elif how == 3:
                        data = data[:at] + data[at:at + 64] + data[at:]
                    else:
                        writer.write(data[:at])
                        break
                    # More than once in a while: later damage finds the
                    # client in a different state.
                    offset = (seen + len(data) + rng.randint(1, 200000)
                              if rng.random() < 0.5 else -1)
                seen += len(data)
                writer.write(data)
                await writer.drain()

        tasks = [asyncio.ensure_future(up()), asyncio.ensure_future(down()),
                 asyncio.ensure_future(until)]
        try:
            await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
        finally:
            for task in tasks:
                task.cancel()
            await asyncio.gather(*tasks, return_exceptions=True)
            try:
                proc.kill()
            except ProcessLookupError:
                pass
            # Reads what is left: before Python 3.13 wait() alone returns
            # only when every pipe has been read to its end.
            await proc.communicate()

    async def _mitm(self, view, reader, writer, record):
        await self._relay(view, reader, writer, record, True,
                          asyncio.sleep(self.rng.uniform(0.2, 1.5)))

    async def _honest(self, view, reader, writer, record):
        await self._relay(view, reader, writer, record, False,
                          asyncio.sleep(self.rng.uniform(0.3, 1.0)))

    async def _final(self, view, reader, writer, record):
        await self._relay(view, reader, writer, record, False,
                          self.kick_event.wait())

    async def _idle(self, view, reader, writer, _record):
        writer.write(q.MAGIC)
        kick = asyncio.ensure_future(self.kick_event.wait())
        pump = asyncio.ensure_future(self._pump(view, reader, lambda: False))
        await asyncio.wait({kick, pump}, return_when=asyncio.FIRST_COMPLETED)
        kick.cancel()
        pump.cancel()


async def load_client(path, rng, counts, stop):
    """A client that uses qtb-socks in every way a browser might."""
    while not stop.is_set():
        kind = rng.randrange(8)
        seed = rng.getrandbits(30)
        try:
            limit = rng.uniform(0.2, 2.0)
            if kind == 0:
                await asyncio.wait_for(q.echo_transfer(
                    path, rng.randint(1, 200000), seed), limit)
            elif kind == 1:
                await asyncio.wait_for(q.source_transfer(
                    path, rng.randint(1, 1500000), seed), limit)
            elif kind == 2:
                await asyncio.wait_for(q.sink_transfer(
                    path, rng.randint(0, 400000), seed), limit)
            else:
                reader, writer = await q.connect(path)
                try:
                    if kind == 3:
                        pass  # connect and leave
                    elif kind == 4:
                        writer.write(b"SINK\n" + bytes(rng.randint(1, 300000)))
                        await asyncio.sleep(rng.uniform(0, 0.05))
                        writer.transport.abort()
                    elif kind == 5:
                        # Ask for a lot and read none of it.
                        writer.write(b"SOURCE 4000000 %d\n" % seed)
                        await asyncio.sleep(rng.uniform(0.1, 0.6))
                    elif kind == 6:
                        writer.write(b"ECHO\nabc")
                        writer.write_eof()
                        await asyncio.wait_for(reader.read(), limit)
                    else:
                        writer.write(b"SOURCE 4000000 %d\n" % seed)
                        await asyncio.wait_for(reader.read(70000), limit)
                        writer.transport.abort()
                finally:
                    await q.close(writer)
            counts["completed"] += 1
        except AssertionError:
            counts["wrong_or_short"] += 1
        except (asyncio.TimeoutError, ConnectionError, OSError,
                asyncio.IncompleteReadError):
            counts["cut_off"] += 1
        await asyncio.sleep(0)


async def run(args):
    rng = random.Random(args.seed)
    workdir = os.path.join(q.TESTDIR, "run", "fuzz-socks-%s"
                           % os.path.basename(args.binary))
    shutil.rmtree(workdir, ignore_errors=True)
    os.makedirs(workdir)
    upstream = q.Upstream(os.path.join(workdir, "tor.sock"))
    await upstream.start()
    evil = Evil(os.path.join(workdir, "evil.sock"), upstream.unix_path, rng)
    await evil.start()
    env = {"QTB_FAKE_MUX_SOCK": evil.path}
    if args.binary == "asan":
        # Freed memory that the sanitizer keeps aside would otherwise hide
        # the program's own memory use.
        env["ASAN_OPTIONS"] = ("exitcode=99:detect_leaks=1:"
                               "quarantine_size_mb=4")
    socks = q.Socks(args.binary, "mux", workdir, upstream, env=env)
    socks.start()
    path = socks.listen
    failures = []
    out = {"binary": args.binary, "seed": args.seed}

    async def settle(what, cond, timeout=15.0):
        deadline = time.monotonic() + timeout
        while not cond():
            if time.monotonic() > deadline:
                failures.append("timed out: " + what)
                return False
            await asyncio.sleep(0.01)
        return True

    await settle("first session", lambda: bool(evil.records))
    await asyncio.sleep(0.2)
    base_fds, base_children = socks.fd_count(), len(socks.children())

    # ---- phase 1: one of each, exact reasons ----
    order = (["bad_magic"] * 10 + ["bad_frame"] * 33 + ["close_early"] * 8
             + ["second_eof", "data_after_eof", "credit", "window"] * 3
             + ["stall", "trickle"])
    t0 = time.monotonic()
    for kind in order:
        record = evil.force(kind)
        evil.kick()
        if not await settle("session for " + kind, record["begun"].is_set):
            break
        client = None
        if KINDS[kind][2]:
            # A client that sends nothing and reads nothing.
            client = socket.socket(socket.AF_UNIX)
            client.connect(path)
        await settle("end of " + kind, record["ended"].is_set, 30)
        if client is not None:
            client.close()
    out["phase1_sessions"] = len(order)
    out["phase1_seconds"] = round(time.monotonic() - t0, 1)

    # ---- phase 2: random sessions under load ----
    counts = {"completed": 0, "wrong_or_short": 0, "cut_off": 0}
    stop = asyncio.Event()
    before = len(evil.records)
    evil.mode = "random"
    evil.kick()
    clients = [asyncio.ensure_future(load_client(
        path, random.Random(args.seed * 1000 + i), counts, stop))
        for i in range(12)]
    t0 = time.monotonic()
    peak_children = 0
    while time.monotonic() - t0 < args.seconds:
        await asyncio.sleep(0.25)
        if socks.proc.poll() is not None:
            failures.append("qtb-socks died with status %r"
                            % socks.proc.returncode)
            break
        peak_children = max(peak_children, len(socks.children()))
    stop.set()
    evil.mode = "final"
    await asyncio.wait(clients, timeout=10)
    for task in clients:
        task.cancel()
    out["phase2_seconds"] = args.seconds
    out["phase2_sessions"] = len(evil.records) - before
    out["phase2_client_connections"] = counts
    out["peak_children"] = peak_children
    if out["phase2_sessions"] < args.seconds:
        failures.append("only %d sessions in %d s: qtb-socks is stuck"
                        % (out["phase2_sessions"], args.seconds))

    # ---- phase 3: an honest server; everything must work again ----
    if socks.proc.poll() is None:
        await settle("honest session", lambda: evil.records[-1]["kind"]
                     == "final" and not evil.records[-1]["ended"].is_set(),
                     30)
        try:
            await asyncio.wait_for(asyncio.gather(
                *[q.echo_transfer(path, 4 * 1024 * 1024, 900 + i)
                  for i in range(4)],
                q.source_transfer(path, 8 * 1024 * 1024, 910),
                q.sink_transfer(path, 8 * 1024 * 1024, 911)), 120)
        except (AssertionError, ConnectionError, OSError,
                asyncio.TimeoutError) as exc:
            failures.append("transfers after the fuzz: %r" % (exc,))
        await settle("descriptors back to the start",
                     lambda: socks.fd_count() == base_fds)
        await settle("children back to the start",
                     lambda: len(socks.children()) == base_children)
        out["fds_start_end"] = [base_fds, socks.fd_count()]
        out["qtb_socks_rss_peak_kb"] = q.mem_kb(socks.proc.pid, "VmHWM")
        out["qtb_socks_rss_end_kb"] = q.mem_kb(socks.proc.pid)
        if args.binary == "fast" and out["qtb_socks_rss_peak_kb"] > 16384:
            failures.append("peak RSS %d kB" % out["qtb_socks_rss_peak_kb"])

    status, findings = socks.stop()
    await evil.stop()
    await upstream.stop()
    if status != 0:
        failures.append("qtb-socks exit status %r" % (status,))
    failures += ["sanitizer: " + line for line in findings[:5]]

    # ---- the log must agree with what the server did ----
    reasons = re.findall(r" mux-down why=(\S+)", socks.log_text())
    histogram, mismatches = {}, []
    for index, record in enumerate(evil.records):
        failures += ["session %d (%s %s): %s" % (index, record["kind"],
                                                 record["detail"], e)
                     for e in record["errors"]]
        if index >= len(reasons):
            continue
        why = reasons[index]
        key = "%s -> %s" % (record["kind"], why)
        histogram[key] = histogram.get(key, 0) + 1
        allowed = KINDS[record["kind"]][1]
        if allowed is None:
            continue
        if not record["strict"] and KINDS[record["kind"]][2]:
            allowed = allowed | GONE
        if why not in allowed:
            mismatches.append("session %d: %s %s ended with %s"
                              % (index, record["kind"], record["detail"],
                                 why))
    failures += mismatches[:10]
    out["sessions_total"] = len(evil.records)
    out["sessions_with_logged_end"] = len(reasons)
    out["client_frames_checked"] = sum(r.get("frames", 0)
                                       for r in evil.records)
    out["outcomes"] = dict(sorted(histogram.items()))
    out["failures"] = failures
    print(json.dumps(out, sort_keys=True))
    return 1 if failures else 0


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--binary", default="asan",
                    help="asan or fast (both have the short back-off this "
                         "test needs), or the path of a qtb-socks binary")
    ap.add_argument("--seconds", type=int, default=60,
                    help="length of the random phase")
    ap.add_argument("--seed", type=int, default=1)
    return asyncio.run(run(ap.parse_args()))


if __name__ == "__main__":
    sys.exit(main())
