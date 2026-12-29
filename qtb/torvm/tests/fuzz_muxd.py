#!/usr/bin/env python3
"""Hostile-input tests for qtb-muxd (test e).

  fuzz_muxd.py [--seconds N] [--seed N] [--python /usr/bin/python3.X]

Three parts, all against the qtb-muxd next to this directory:

  oracle   In-process. Random frame sequences, valid and invalid, are fed to
           a Session. An independent model of the protocol rules predicts
           for every sequence whether it must end the session and with
           which reason; the Session has to agree exactly, and so do the
           set of streams it holds and its counters.
  chaos    In-process. Random sequences against upstreams that echo, close,
           refuse, flood or stall, with a peer that sometimes does not read.
           No prediction; checked are the invariants: no internal error,
           every buffer within its limit, well-formed output that respects
           the window, and an end within the time limit once the peer is
           gone.
  process  The real program as a child process with a socket pair as stdin
           and stdout: every kind of violation, floods, truncation at every
           byte, slowloris, garbage, signals, the per-source session limit.
           Checked: exit status, no traceback on stderr, exit within the
           time limit, peak memory, and what the log says of a session:
           nothing when all is well, unless --verbose asks for it. Most
           cases run with --verbose, because its counters are the evidence.

The in-process parts run in the interpreter that runs this script; --python
selects the interpreter for the process part. Exit status 0 means no check
failed. The last line of output is a JSON object with the counts.
"""

import argparse
import asyncio
import fcntl
import importlib.machinery
import importlib.util
import json
import os
import random
import resource
import shutil
import signal
import socket
import socketserver
import struct
import subprocess
import sys
import tempfile
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
# QTB_MUXD selects another copy, for example an installed one.
MUXD = os.environ.get("QTB_MUXD") or os.path.normpath(
    os.path.join(HERE, "..", "qtb-muxd"))

MAGIC = b"QTBMUX1\n"
HEADER = struct.Struct("<IBBH")
MAX_PAYLOAD = 16384
WINDOW = 262144
MAX_STREAMS = 256
T_OPEN, T_DATA, T_EOF, T_RESET, T_WINDOW = 1, 2, 3, 4, 5

# DATA per stream in a case that the model judges; see oracle_case().
ORACLE_STREAM_BYTES = 48000


def load_muxd():
    loader = importlib.machinery.SourceFileLoader("qtb_muxd", MUXD)
    spec = importlib.util.spec_from_loader("qtb_muxd", loader)
    module = importlib.util.module_from_spec(spec)
    sys.dont_write_bytecode = True
    loader.exec_module(module)
    return module


def frame(sid, typ, payload=b"", flags=0, length=None):
    if length is None:
        length = len(payload)
    return HEADER.pack(sid, typ, flags, length) + payload


class Failure(Exception):
    """A check of this test failed."""


def check(cond, text):
    if not cond:
        raise Failure(text)


# --------------------------------------------------------------------------
# The model: what the protocol says, written independently of qtb-muxd.
# It assumes an upstream that accepts every connection, takes every byte at
# once and never sends or closes; with that, the outcome of a frame sequence
# does not depend on timing.
# --------------------------------------------------------------------------

class Model:
    def __init__(self):
        self.last_id = 0
        self.open = {}      # stream id -> True once the peer sent EOF
        self.n_opened = 0
        self.n_refused = 0
        self.bytes_up = 0

    def apply(self, sid, typ, flags, length):
        """Returns None if the frame is acceptable, else the reason."""
        if typ not in (T_OPEN, T_DATA, T_EOF, T_RESET, T_WINDOW):
            return "unknown frame type"
        if flags:
            return "nonzero flags"
        if sid == 0:
            return "stream id 0"
        if typ == T_DATA:
            if length > MAX_PAYLOAD:
                return "frame too long"
        elif length != (4 if typ == T_WINDOW else 0):
            return "wrong payload length for frame type"
        if typ == T_OPEN:
            if sid <= self.last_id:
                return "stream id not above the previous one"
            self.last_id = sid
            if len(self.open) >= MAX_STREAMS:
                self.n_refused += 1
            else:
                self.open[sid] = False
                self.n_opened += 1
            return None
        if sid not in self.open:
            if sid > self.last_id:
                return "frame for a stream that was never opened"
            return None
        if typ == T_DATA:
            if self.open[sid]:
                return "DATA after EOF"
            self.bytes_up += length
        elif typ == T_EOF:
            if self.open[sid]:
                return "second EOF"
            self.open[sid] = True
        elif typ == T_RESET:
            del self.open[sid]
        return None


def random_frame(rng, model, credit_ok, faults=True):
    """One frame: (sid, typ, flags, length, payload). Mostly sensible.

    credit_ok says whether a WINDOW frame with credit may be valid; against
    the model's silent upstream it never is, and the caller decides.
    Without faults only frames that the protocol allows are made.
    """
    roll = rng.random()
    if not faults:
        roll *= 0.93
        credit_ok = True
    open_ids = list(model.open)
    some_open = rng.choice(open_ids) if open_ids else None
    closed = None
    if model.last_id > len(model.open):
        for _ in range(4):
            cand = rng.randint(1, model.last_id)
            if cand not in model.open:
                closed = cand
                break
    if roll < 0.30 or some_open is None:
        sid = model.last_id + rng.choice((1, 1, 1, 2, 7, 1000))
        return sid, T_OPEN, 0, 0, b""
    if roll < 0.62:
        if not faults and model.open[some_open]:
            return some_open, T_WINDOW, 0, 4, bytes(4)
        size = rng.choice((0, 1, 5, 100, 1000, 4000, MAX_PAYLOAD))
        size = rng.randint(0, size)
        return some_open, T_DATA, 0, size, rng.randbytes(size)
    if roll < 0.70:
        if not faults and model.open[some_open]:
            return some_open, T_RESET, 0, 0, b""
        return some_open, T_EOF, 0, 0, b""
    if roll < 0.78:
        return some_open, T_RESET, 0, 0, b""
    if roll < 0.84:
        credit = rng.choice((0, 0, 0, 1, 70000)) if not credit_ok else 0
        return some_open, T_WINDOW, 0, 4, struct.pack("<I", credit)
    if roll < 0.93 and closed is not None:
        typ = rng.choice((T_DATA, T_EOF, T_RESET, T_WINDOW))
        size = {T_DATA: rng.randint(0, 3000), T_WINDOW: 4}.get(typ, 0)
        return closed, typ, 0, size, rng.randbytes(size)
    if not faults:
        return model.last_id + 1, T_OPEN, 0, 0, b""
    # The rest: something that is wrong in one way.
    bad = rng.randrange(9)
    if bad == 0:
        typ = rng.choice((0, 6, 7, 42, 128, 255))
        size = rng.randint(0, 64)
        return some_open, typ, 0, size, rng.randbytes(size)
    if bad == 1:
        return some_open, T_DATA, rng.randint(1, 255), 1, b"x"
    if bad == 2:
        return 0, rng.choice((T_OPEN, T_DATA, T_RESET)), 0, 0, b""
    if bad == 3:
        size = rng.randint(MAX_PAYLOAD + 1, 65535)
        # The payload is not sent: the header alone must be enough.
        return some_open, T_DATA, 0, size, b""
    if bad == 4:
        typ = rng.choice((T_OPEN, T_EOF, T_RESET, T_WINDOW))
        size = rng.choice((1, 3, 5, 8, 4 if typ != T_WINDOW else 0))
        return some_open, typ, 0, size, rng.randbytes(size)
    if bad == 5:
        return rng.randint(1, model.last_id), T_OPEN, 0, 0, b""
    if bad == 6:
        sid = model.last_id + rng.randint(1, 5)
        typ = rng.choice((T_DATA, T_EOF, T_RESET, T_WINDOW))
        size = 4 if typ == T_WINDOW else 0
        return sid, typ, 0, size, bytes(size)
    if bad == 7:
        return some_open, T_EOF, 0, 0, b""
    credit = struct.pack("<I", rng.randint(1, 2**32 - 1))
    return some_open, T_WINDOW, 0, 4, credit


# --------------------------------------------------------------------------
# What qtb-muxd sends back must itself be a valid frame stream.
# --------------------------------------------------------------------------

class OutputCheck:
    def __init__(self):
        self.buf = bytearray()
        self.greeted = False
        self.opened = set()   # ids for which an OPEN was sent to qtb-muxd
        self.sent = {}        # id -> DATA bytes sent to qtb-muxd
        self.credit = {}      # id -> credit sent to qtb-muxd
        self.rcvd = {}        # id -> DATA bytes received
        self.credited = {}    # id -> credit received
        self.ended = set()    # ids for which RESET was received
        self.eof = set()
        self.resets = 0
        self.frames = 0

    def feed(self, data):
        self.buf += data
        if not self.greeted:
            if len(self.buf) < len(MAGIC):
                check(MAGIC.startswith(bytes(self.buf)), "output: bad magic")
                return
            check(self.buf[:8] == MAGIC, "output: bad magic")
            del self.buf[:8]
            self.greeted = True
        while len(self.buf) >= 8:
            sid, typ, flags, length = HEADER.unpack_from(self.buf)
            check(typ in (T_DATA, T_EOF, T_RESET, T_WINDOW),
                  "output: frame type %d" % typ)
            check(flags == 0, "output: flags")
            check(length <= MAX_PAYLOAD, "output: length %d" % length)
            if len(self.buf) < 8 + length:
                return
            payload = bytes(self.buf[8:8 + length])
            del self.buf[:8 + length]
            self.frames += 1
            check(sid in self.opened, "output: frame for unopened id %d" % sid)
            check(sid not in self.ended, "output: frame after RESET")
            if typ == T_DATA:
                check(length > 0, "output: empty DATA")
                check(sid not in self.eof, "output: DATA after EOF")
                self.rcvd[sid] = self.rcvd.get(sid, 0) + length
                out = self.rcvd[sid] - self.credit.get(sid, 0)
                check(out <= WINDOW, "output: window exceeded (%d)" % out)
            elif typ == T_EOF:
                check(length == 0 and sid not in self.eof, "output: bad EOF")
                self.eof.add(sid)
            elif typ == T_RESET:
                check(length == 0, "output: RESET with payload")
                self.ended.add(sid)
                self.resets += 1
            else:
                check(length == 4, "output: WINDOW length")
                (credit,) = struct.unpack("<I", payload)
                self.credited[sid] = self.credited.get(sid, 0) + credit
                check(self.credited[sid] <= self.sent.get(sid, 0),
                      "output: credit for more than was sent")

    def note_sent(self, sid, typ, length, payload):
        if typ == T_OPEN:
            self.opened.add(sid)
        elif typ == T_DATA:
            self.sent[sid] = self.sent.get(sid, 0) + length
        elif typ == T_WINDOW and len(payload) == 4:
            self.credit[sid] = (self.credit.get(sid, 0)
                                + struct.unpack("<I", payload)[0])


# --------------------------------------------------------------------------
# In-process harness
# --------------------------------------------------------------------------

class Upstreams:
    """Stand-ins for tor's socket, all in the test's event loop."""

    def __init__(self, loop, directory):
        self.loop = loop
        self.dir = directory
        self.servers = []
        self.held = []
        self.stall_sock = None
        self.paths = {}

    async def start(self):
        for name, handler in (("hold", self._hold), ("echo", self._echo),
                              ("close", self._close),
                              ("source", self._source)):
            path = os.path.join(self.dir, name + ".sock")
            self.servers.append(await asyncio.start_unix_server(
                handler, path, backlog=512))
            self.paths[name] = path
        # Listening but never accepting: connections succeed until the
        # backlog is full and nothing is ever read from them.
        path = os.path.join(self.dir, "stall.sock")
        self.stall_sock = socket.socket(socket.AF_UNIX)
        self.stall_sock.bind(path)
        self.stall_sock.listen(8)
        self.paths["stall"] = path
        self.paths["absent"] = os.path.join(self.dir, "absent.sock")

    def end_of_case(self):
        for writer in self.held:
            writer.close()
        self.held = []

    def renew_stall(self):
        """Throw away the connections queued on the stalled listener."""
        path = self.paths["stall"]
        self.stall_sock.close()
        os.unlink(path)
        self.stall_sock = socket.socket(socket.AF_UNIX)
        self.stall_sock.bind(path)
        self.stall_sock.listen(8)

    async def _hold(self, reader, writer):
        self.held.append(writer)
        try:
            while await reader.read(65536):
                pass
        except (ConnectionError, OSError):
            pass

    async def _echo(self, reader, writer):
        try:
            while True:
                data = await reader.read(65536)
                if not data:
                    break
                writer.write(data)
                await writer.drain()
        except (ConnectionError, OSError):
            pass
        writer.close()

    async def _close(self, _reader, writer):
        writer.close()

    async def _source(self, _reader, writer):
        try:
            for _ in range(24):
                writer.write(bytes(65536))
                await writer.drain()
        except (ConnectionError, OSError):
            pass
        writer.close()


class Case:
    """One Session with the test at the other end of its descriptors."""

    def __init__(self, loop, mod, socks_path, read_output=True):
        self.loop = loop
        self.mod = mod
        self.feed_sock, self.sess_in = socket.socketpair()
        self.sess_out, self.drain_sock = socket.socketpair()
        for sock in (self.feed_sock, self.sess_in, self.sess_out,
                     self.drain_sock):
            sock.setblocking(False)
        self.session = mod.Session(loop, self.sess_in.fileno(),
                                   self.sess_out.fileno(), socks_path)
        self.streams_at_end = None
        real_end = self.session.end

        def end(code, reason):
            if self.streams_at_end is None:
                self.streams_at_end = set(self.session.streams)
            real_end(code, reason)

        self.session.end = end
        self.out = OutputCheck()
        self.out_error = None
        self.pending = bytearray()
        self.close_when_fed = False
        self.fed = loop.create_future()
        self.feeding = False
        self.reading = False
        if read_output:
            self.start_reading()

    def start_reading(self):
        if not self.reading:
            self.loop.add_reader(self.drain_sock, self._on_output)
            self.reading = True

    def _on_output(self):
        try:
            data = self.drain_sock.recv(262144)
        except (BlockingIOError, InterruptedError):
            return
        except OSError:
            data = b""
        if not data:
            self.loop.remove_reader(self.drain_sock)
            self.reading = False
            return
        try:
            self.out.feed(data)
        except Failure as exc:
            self.out_error = self.out_error or str(exc)

    def feed(self, data, close=False):
        self.pending += data
        self.close_when_fed = self.close_when_fed or close
        if not self.feeding:
            self.loop.add_writer(self.feed_sock, self._pump)
            self.feeding = True

    def _pump(self):
        try:
            if self.pending:
                n = self.feed_sock.send(self.pending[:65536])
                del self.pending[:n]
        except (BlockingIOError, InterruptedError):
            return
        except OSError:
            self.pending.clear()
        if not self.pending:
            self.loop.remove_writer(self.feed_sock)
            self.feeding = False
            if self.close_when_fed:
                try:
                    self.feed_sock.shutdown(socket.SHUT_WR)
                except OSError:
                    pass
            if not self.fed.done():
                self.fed.set_result(None)

    def stop_feeding(self):
        if self.feeding:
            self.loop.remove_writer(self.feed_sock)
            self.feeding = False
        self.pending.clear()

    def stop_reading(self):
        if self.reading:
            self.loop.remove_reader(self.drain_sock)
            self.reading = False

    def peer_leaves(self, how):
        """The peer goes away in one of the ways it can."""
        self.stop_feeding()
        if how == "close-input":
            self.feed_sock.close()
            self.start_reading()
        elif how == "close-both":
            self.stop_reading()
            self.feed_sock.close()
            self.drain_sock.close()
        else:
            try:
                self.feed_sock.shutdown(socket.SHUT_WR)
            except OSError:
                pass
            self.start_reading()

    def invariants(self):
        """Limits that must hold at any moment."""
        mod, s = self.mod, self.session
        check(s.exit_code != mod.EXIT_INTERNAL,
              "internal error: %s" % s.reason)
        check(len(s.streams) <= MAX_STREAMS, "too many streams")
        check(s.out_len <= mod.OUT_HARD_LIMIT + MAX_PAYLOAD + 64,
              "output queue %d" % s.out_len)
        check(s.out_len == sum(len(x) for x in s.out), "out_len is off")
        check(len(s.inbuf) <= 2 * mod.READ_SIZE + MAX_PAYLOAD + 8,
              "input buffer %d" % len(s.inbuf))
        for st in s.streams.values():
            check(st.rx_len <= WINDOW, "stream buffer %d" % st.rx_len)
            check(st.rx_len == sum(len(x) for x in st.rx), "rx_len is off")
            check(st.tx_out <= WINDOW, "sent beyond the window")

    def close(self):
        self.stop_feeding()
        self.stop_reading()
        self.session.end(self.mod.EXIT_OK, "test over")
        for sock in (self.feed_sock, self.sess_in, self.sess_out,
                     self.drain_sock):
            sock.close()


def cut(rng, data):
    """Yields the data in pieces: mostly large, sometimes single bytes."""
    pos = 0
    style = rng.randrange(4)
    while pos < len(data):
        if style == 0:
            size = len(data)
        elif style == 1:
            size = rng.randint(1, 9)
        else:
            size = max(1, int(2 ** rng.uniform(0, 17)))
        yield data[pos:pos + size]
        pos += size


async def oracle_case(loop, mod, ups, rng, stats):
    model = Model()
    case = Case(loop, mod, ups.paths["hold"])
    data = bytearray()
    expected = None
    budget = {}
    if rng.random() < 0.03:
        bad = bytearray(MAGIC)
        bad[rng.randrange(8)] ^= 1 << rng.randrange(8)
        data += bad
        expected = "bad magic"
    else:
        data += MAGIC
        burst = rng.random() < 0.04
        faults = rng.random() < 0.65
        count = rng.randint(250, 300) if burst else rng.randint(0, 60)
        for index in range(count):
            if burst and index < 262:
                fr = (model.last_id + 1, T_OPEN, 0, 0, b"")
            else:
                fr = random_frame(rng, model, False, faults)
            sid, typ, flags, length, payload = fr
            if typ == T_DATA and len(payload) == length:
                # Stay below what the upstream's socket buffer takes at
                # once; else the outcome would depend on its timing.
                if budget.get(sid, 0) + length > ORACLE_STREAM_BYTES:
                    length, payload = 0, b""
                budget[sid] = budget.get(sid, 0) + length
            data += frame(sid, typ, payload, flags, length)
            case.out.note_sent(sid, typ, length, payload)
            verdict = model.apply(sid, typ, flags, length)
            if verdict is None and typ == T_WINDOW and length == 4 and (
                    sid in model.open
                    and struct.unpack("<I", payload)[0] > 0):
                # The model's upstream never sends, so nothing is owed.
                verdict = "credit for more than was sent"
            if verdict is not None:
                expected = verdict
                # Whatever follows a violation must not matter.
                data += rng.randbytes(rng.randint(0, 40))
                break
    try:
        case.session.start()
        if rng.random() < 0.5:
            case.feed(bytes(data), close=True)
        else:
            for piece in cut(rng, bytes(data)):
                case.feed(piece)
                await asyncio.wait((case.fed, case.session.done),
                                   return_when=asyncio.FIRST_COMPLETED)
                if case.session.done.done():
                    break
                case.fed = loop.create_future()
                await asyncio.sleep(0)
            case.feed(b"", close=True)
        await asyncio.wait_for(asyncio.shield(case.session.done), 20)
        s = case.session
        case.invariants()
        check(case.out_error is None, case.out_error)
        if expected is None:
            check(s.exit_code == mod.EXIT_OK and s.reason == "end of input",
                  "expected a clean end, got %r %r" % (s.exit_code, s.reason))
            check(case.streams_at_end == set(model.open),
                  "streams differ from the model")
            check(s.n_opened == model.n_opened
                  and s.n_refused == model.n_refused
                  and s.last_id == model.last_id, "counters differ")
            check(s.bytes_up == model.bytes_up, "bytes_up differs")
            stats["oracle_clean"] += 1
        else:
            want = "protocol violation: " + expected
            check(s.exit_code == mod.EXIT_VIOLATION and s.reason == want,
                  "expected %r, got %r %r" % (want, s.exit_code, s.reason))
            stats["oracle_violation"] += 1
            stats["reasons"][expected] = stats["reasons"].get(expected, 0) + 1
    except asyncio.TimeoutError:
        raise Failure("session did not end (expected %r)" % expected) from None
    finally:
        case.close()
        ups.end_of_case()


async def chaos_case(loop, mod, ups, rng, stats):
    kind = rng.choice(("hold", "echo", "echo", "close", "source", "source",
                       "stall", "absent"))
    read_output = rng.random() < 0.75
    case = Case(loop, mod, ups.paths[kind], read_output=read_output)
    model = Model()  # only to make plausible frames
    frames = []
    flood = rng.random() < 0.08
    faults = rng.random() < 0.4
    count = rng.randint(2000, 6000) if flood else rng.randint(1, 150)
    garbage_at = rng.randrange(count) if rng.random() < 0.15 else -1
    for index in range(count):
        if index == garbage_at:
            frames.append(rng.randbytes(rng.randint(1, 30)))
            break
        if flood and rng.random() < 0.9:
            fr = (model.last_id + 1, T_OPEN, 0, 0, b"")
        else:
            fr = random_frame(rng, model, True, faults)
        sid, typ, flags, length, payload = fr
        frames.append(frame(sid, typ, payload, flags, length))
        case.out.note_sent(sid, typ, length, payload)
        model.apply(sid, typ, flags, length)
    try:
        case.session.start()
        case.feed(MAGIC)
        pos = 0
        while pos < len(frames) and case.session.exit_code is None:
            step = rng.choice((1, 1, 3, 20, 500))
            group = b"".join(frames[pos:pos + step])
            pos += step
            # Return credit for what arrived, as an honest peer would;
            # only then do echo and source upstreams keep flowing.
            for sid, got in list(case.out.rcvd.items()):
                owed = got - case.out.credit.get(sid, 0)
                if owed >= 65536 and rng.random() < 0.8:
                    credit = struct.pack("<I", owed)
                    case.out.note_sent(sid, T_WINDOW, 4, credit)
                    group += frame(sid, T_WINDOW, credit)
            case.feed(group)
            try:
                await asyncio.wait_for(asyncio.shield(case.fed), 0.05)
                case.fed = loop.create_future()
            except asyncio.TimeoutError:
                break  # qtb-muxd stopped reading: allowed, it is paced
            await asyncio.sleep(0)
            case.invariants()
        await asyncio.sleep(rng.choice((0, 0, 0.001, 0.01)))
        case.invariants()
        if case.session.blocked:
            stats["chaos_paced_by_output"] += 1
        case.peer_leaves(rng.choice(("close-input", "close-both",
                                     "half-close")))
        await asyncio.wait_for(asyncio.shield(case.session.done), 20)
        case.invariants()
        check(case.out_error is None, case.out_error)
        check(not case.session.streams, "streams left after the end")
        code = case.session.exit_code
        stats["chaos_violation" if code == mod.EXIT_VIOLATION
              else "chaos_clean"] += 1
    except asyncio.TimeoutError:
        raise Failure("chaos: session did not end; upstream %s, reading %s"
                      % (kind, read_output)) from None
    finally:
        case.close()
        ups.end_of_case()
        if kind == "stall":
            ups.renew_stall()


async def window_case(loop, mod, ups, stats):
    """DATA beyond the window against an upstream that takes nothing."""
    case = Case(loop, mod, ups.paths["stall"])
    try:
        case.session.start()
        case.feed(MAGIC + frame(1, T_OPEN))
        sent = 0
        chunk = frame(1, T_DATA, bytes(MAX_PAYLOAD))
        while case.session.exit_code is None and sent < 64 * 1024 * 1024:
            case.feed(chunk)
            sent += MAX_PAYLOAD
            await case.fed
            case.fed = loop.create_future()
            await asyncio.sleep(0)
            case.invariants()
        s = case.session
        check(s.reason == "protocol violation: DATA beyond the window",
              "window: ended with %r after %d bytes" % (s.reason, sent))
        # The kernel's socket buffer takes some; beyond that exactly one
        # window may be outstanding.
        check(sent - s.bytes_up <= WINDOW + 4 * MAX_PAYLOAD,
              "window: %d bytes were held" % (sent - s.bytes_up))
        stats["window_violation_after_bytes"] = sent
    finally:
        case.close()
        ups.renew_stall()


async def handshake_case(loop, mod, ups, stats):
    """A session without a greeting ends after HANDSHAKE_TIMEOUT; one with
    a greeting is left alone, however long it then stays idle."""
    real = mod.HANDSHAKE_TIMEOUT
    mod.HANDSHAKE_TIMEOUT = 0.25
    try:
        for said in (b"", MAGIC[:3], MAGIC[:-1]):
            case = Case(loop, mod, ups.paths["echo"])
            try:
                t0 = time.monotonic()
                case.session.start()
                if said:
                    case.feed(said)
                while (case.session.exit_code is None
                       and time.monotonic() - t0 < 5):
                    await asyncio.sleep(0.01)
                took = time.monotonic() - t0
                s = case.session
                check(s.exit_code == mod.EXIT_VIOLATION and s.reason
                      == "protocol violation: no greeting within 0.25 s",
                      "silent peer after %r: %r, %r"
                      % (said, s.exit_code, s.reason))
                check(0.25 <= took < 2, "silent peer ended after %.2f s"
                      % took)
            finally:
                case.close()
        case = Case(loop, mod, ups.paths["echo"])
        try:
            case.session.start()
            case.feed(MAGIC)
            await asyncio.sleep(0.6)
            check(case.session.exit_code is None,
                  "a greeted session was ended: %r" % case.session.reason)
        finally:
            case.close()
        # A session that ends first takes its timer along.
        case = Case(loop, mod, ups.paths["echo"])
        try:
            case.session.start()
            case.peer_leaves("shutdown")
            while case.session.exit_code is None:
                await asyncio.sleep(0.01)
            check(case.session.exit_code == mod.EXIT_OK
                  and case.session.greeting_timer.cancelled(),
                  "timer left behind: %r" % case.session.reason)
        finally:
            case.close()
        stats["handshake_cases"] = 5
    finally:
        mod.HANDSHAKE_TIMEOUT = real


class RacingFlock:
    """Stands in for the fcntl module inside qtb-muxd: right before the
    first lock is taken, something else happens to the file, as when the
    session that had the slot ends between this one's open and lock."""

    LOCK_EX, LOCK_NB = fcntl.LOCK_EX, fcntl.LOCK_NB

    def __init__(self, first):
        self.first = first
        self.calls = 0

    def flock(self, fd, how):
        self.calls += 1
        if self.calls == 1:
            self.first()
        fcntl.flock(fd, how)


def lock_slot_cases(mod, stats):
    """lock_slot never returns a lock on a file that lost its name."""
    directory = tempfile.mkdtemp(prefix="qtb-slot-")
    path = os.path.join(directory, "disp1.0")
    held = []
    real = mod.fcntl
    try:
        # The other session removes the file and is gone: the slot is free,
        # and the lock must be on the file that has the name now.
        mod.fcntl = RacingFlock(lambda: os.unlink(path))
        fd = mod.lock_slot(path)
        check(fd is not None and mod.fcntl.calls == 2, "slot not taken")
        check(os.path.samestat(os.fstat(fd), os.lstat(path)),
              "the lock is on a file without a name")
        mod.fcntl = real
        check(mod.lock_slot(path) is None, "one slot locked twice")
        mod.release_session_slot((fd, path))
        check(os.listdir(directory) == [], "slot file left behind")

        # The file is removed and a third session takes the slot at once.
        def replaced():
            os.unlink(path)
            other = os.open(path, os.O_RDWR | os.O_CREAT, 0o600)
            fcntl.flock(other, fcntl.LOCK_EX | fcntl.LOCK_NB)
            held.append(other)

        with open(path, "wb"):
            pass
        mod.fcntl = RacingFlock(replaced)
        check(mod.lock_slot(path) is None,
              "two sessions hold the same slot")
        stats["lock_slot_cases"] = 2
    finally:
        mod.fcntl = real
        for fd in held:
            os.close(fd)
        shutil.rmtree(directory, ignore_errors=True)


async def in_process(mod, seconds, seed, stats):
    loop = asyncio.get_running_loop()
    rng = random.Random(seed)
    directory = tempfile.mkdtemp(prefix="qtb-fuzz-")
    ups = Upstreams(loop, directory)
    await ups.start()
    try:
        await window_case(loop, mod, ups, stats)
        await handshake_case(loop, mod, ups, stats)
        lock_slot_cases(mod, stats)
        deadline = time.monotonic() + seconds
        while time.monotonic() < deadline:
            await oracle_case(loop, mod, ups, rng, stats)
            if rng.random() < 0.35:
                await chaos_case(loop, mod, ups, rng, stats)
    finally:
        for server in ups.servers:
            server.close()
        ups.stall_sock.close()
        shutil.rmtree(directory, ignore_errors=True)


# --------------------------------------------------------------------------
# The real program as a process
# --------------------------------------------------------------------------

class Child:
    def __init__(self, python, workdir, socks_path, env=None, verbose=True,
                 args=()):
        self.sock, theirs = socket.socketpair()
        self.errpath = tempfile.mktemp(prefix="stderr-", dir=workdir)
        full_env = {"PATH": "/usr/bin:/bin", "QTB_SOCKS_PATH": socks_path}
        full_env.update(env or {})
        with open(self.errpath, "wb") as err:
            self.proc = subprocess.Popen(
                [python, "-I", MUXD] + (["--verbose"] if verbose else [])
                + list(args),
                stdin=theirs, stdout=theirs, stderr=err, env=full_env)
        theirs.close()
        self.status = None

    def send(self, data):
        self.sock.sendall(data)

    def recv_until_closed(self, timeout=10.0):
        """Everything the child still sends; raises if it does not end."""
        self.sock.settimeout(timeout)
        out = bytearray()
        try:
            while True:
                data = self.sock.recv(262144)
                if not data:
                    return bytes(out)
                out += data
        except ConnectionError:
            return bytes(out)
        except socket.timeout:
            raise Failure("child kept the channel open") from None

    def peak_kb(self):
        with open("/proc/%d/status" % self.proc.pid, encoding="ascii") as f:
            for line in f:
                if line.startswith("VmHWM:"):
                    return int(line.split()[1])
        return 0

    def cpu_seconds(self):
        with open("/proc/%d/stat" % self.proc.pid, encoding="ascii") as f:
            fields = f.read().rsplit(")", 1)[1].split()
        return (int(fields[11]) + int(fields[12])) / os.sysconf("SC_CLK_TCK")

    def wait(self, timeout=10.0):
        try:
            self.status = self.proc.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            self.proc.wait()
            raise Failure("child did not exit") from None
        finally:
            self.sock.close()
        with open(self.errpath, encoding="utf-8", errors="replace") as f:
            self.stderr = f.read()
        os.unlink(self.errpath)
        check("Traceback" not in self.stderr and "Error" not in self.stderr,
              "child wrote an exception: %r" % self.stderr[-300:])
        check(self.status in (0, 1, 2),
              "child exit status %r: %r" % (self.status, self.stderr[-300:]))
        return self.status

    def expect(self, status, reason=None, timeout=10.0):
        got = self.wait(timeout)
        check(got == status, "exit status %r, expected %r: %r"
              % (got, status, self.stderr[-300:]))
        if reason is not None:
            check(reason in self.stderr, "stderr lacks %r: %r"
                  % (reason, self.stderr[-300:]))


class EchoHandler(socketserver.BaseRequestHandler):
    def handle(self):
        try:
            while True:
                data = self.request.recv(65536)
                if not data:
                    break
                self.request.sendall(data)
        except OSError:
            pass


class EchoServer(socketserver.ThreadingUnixStreamServer):
    daemon_threads = True
    request_queue_size = 512


def process_tests(python, seconds, seed, stats):
    rng = random.Random(seed + 1)
    workdir = tempfile.mkdtemp(prefix="qtb-fuzzp-")
    echo_path = os.path.join(workdir, "echo.sock")
    stall_path = os.path.join(workdir, "stall.sock")
    absent = os.path.join(workdir, "absent.sock")
    echo = EchoServer(echo_path, EchoHandler)
    threading.Thread(target=echo.serve_forever, daemon=True).start()
    stall = socket.socket(socket.AF_UNIX)
    stall.bind(stall_path)
    stall.listen(4)
    cases = 0

    def child(path=echo_path, env=None, verbose=True, args=()):
        return Child(python, workdir, path, env, verbose, args)

    try:
        # Clean ends: nothing at all, the greeting, one complete stream.
        c = child()
        c.sock.shutdown(socket.SHUT_WR)
        c.expect(0, "end of input")
        c = child()
        c.send(MAGIC)
        c.sock.shutdown(socket.SHUT_WR)
        check(c.recv_until_closed() == MAGIC, "greeting")
        c.expect(0, "end of input")
        c = child()
        c.send(MAGIC + frame(1, T_OPEN) + frame(1, T_DATA, b"hello")
               + frame(1, T_EOF))
        got = b""
        while len(got) < 8 + 13 + 8:
            got += c.sock.recv(4096)
        check(got == MAGIC + frame(1, T_DATA, b"hello") + frame(1, T_EOF),
              "echo through the child: %r" % got)
        c.sock.shutdown(socket.SHUT_WR)
        c.expect(0, "streams=1 refused=0 connect_failed=0 up=5 down=5")
        cases += 3

        # Every violation, as the first thing after a valid prefix.
        prefix = MAGIC + frame(1, T_OPEN) + frame(1, T_DATA, b"abc")
        badlen = "wrong payload length for frame type"
        order = "stream id not above the previous one"
        never = "frame for a stream that was never opened"
        table = [
            (b"QTBMUX2\n", "bad magic"),
            (b"GET / HTTP/1.1\r\n\r\n", "bad magic"),
            (b"\x00", "bad magic"),
            (prefix + frame(1, 0), "unknown frame type"),
            (prefix + frame(1, 6), "unknown frame type"),
            (prefix + frame(1, 255, b"x" * 9), "unknown frame type"),
            (prefix + frame(1, T_DATA, b"x", flags=1), "nonzero flags"),
            (prefix + frame(0, T_DATA, b"x"), "stream id 0"),
            (prefix + frame(0, T_OPEN), "stream id 0"),
            (prefix + frame(1, T_DATA, length=MAX_PAYLOAD + 1),
             "frame too long"),
            (prefix + frame(1, T_DATA, length=65535), "frame too long"),
            (prefix + frame(2, T_OPEN, b"x"), badlen),
            (prefix + frame(1, T_EOF, b"x"), badlen),
            (prefix + frame(1, T_RESET, b"xy"), badlen),
            (prefix + frame(1, T_WINDOW, b"xyz"), badlen),
            (prefix + frame(1, T_WINDOW, b"12345"), badlen),
            (prefix + frame(1, T_OPEN), order),
            (prefix + frame(1, T_RESET) + frame(1, T_OPEN), order),
            (prefix + frame(9, T_OPEN) + frame(5, T_OPEN), order),
            (prefix + frame(2, T_DATA, b"x"), never),
            (prefix + frame(7, T_RESET), never),
            (prefix + frame(7, T_EOF), never),
            (prefix + frame(7, T_WINDOW, bytes(4)), never),
            (prefix + frame(1, T_EOF) + frame(1, T_EOF), "second EOF"),
            (prefix + frame(1, T_EOF) + frame(1, T_DATA, b"x"),
             "DATA after EOF"),
            (prefix + frame(1, T_WINDOW, struct.pack("<I", 4)),
             "credit for more than was sent"),
            (prefix + frame(1, T_WINDOW, struct.pack("<I", 2**32 - 1)),
             "credit for more than was sent"),
        ]
        for data, reason in table:
            for pieces in (1, 0):
                c = child()
                if pieces:
                    c.send(data)
                else:
                    for i in range(len(data)):
                        c.send(data[i:i + 1])
                c.recv_until_closed()
                c.expect(1, "protocol violation: " + reason)
                cases += 1

        # Frames for finished streams are not violations.
        c = child()
        c.send(MAGIC + frame(1, T_OPEN) + frame(1, T_RESET)
               + frame(1, T_DATA, b"late") + frame(1, T_EOF)
               + frame(1, T_WINDOW, bytes(4)) + frame(1, T_RESET))
        c.sock.shutdown(socket.SHUT_WR)
        c.recv_until_closed()
        c.expect(0, "end of input")
        cases += 1

        # A valid conversation cut at every byte: always a clean end.
        talk = (MAGIC + frame(1, T_OPEN) + frame(1, T_DATA, b"0123456789")
                + frame(3, T_OPEN) + frame(1, T_WINDOW, bytes(4))
                + frame(3, T_EOF) + frame(1, T_RESET))
        for end in range(len(talk)):
            c = child()
            c.send(talk[:end])
            c.sock.shutdown(socket.SHUT_WR)
            c.recv_until_closed()
            c.expect(0, "end of input")
            cases += 1
        stats["truncation_points"] = len(talk)

        # tor is not there: every stream is reset, the session lives on.
        c = child(absent)
        n = 2000
        c.send(MAGIC + b"".join(frame(i, T_OPEN) for i in range(1, n + 1)))
        c.sock.shutdown(socket.SHUT_WR)
        got = c.recv_until_closed()
        want = MAGIC + b"".join(frame(i, T_RESET) for i in range(1, n + 1))
        check(got == want, "tor down: expected %d RESET frames" % n)
        c.expect(0, "streams=0 refused=0 connect_failed=%d" % n)
        cases += 1

        # More streams than allowed: the excess is reset.
        c = child()
        n = 400
        c.send(MAGIC + b"".join(frame(i, T_OPEN) for i in range(1, n + 1)))
        c.sock.settimeout(10)
        got = b""
        while len(got) < 8 + 8 * (n - MAX_STREAMS):
            got += c.sock.recv(65536)
        want = MAGIC + b"".join(frame(i, T_RESET)
                                for i in range(MAX_STREAMS + 1, n + 1))
        check(got == want, "stream limit: wrong answer")
        c.sock.shutdown(socket.SHUT_WR)
        c.recv_until_closed()
        c.expect(0, "streams=%d refused=%d" % (MAX_STREAMS, n - MAX_STREAMS))
        cases += 1

        # OPEN flood from a peer that reads nothing: memory must stay flat
        # and the child must stop taking input instead of queueing answers.
        c = child(absent)
        c.send(MAGIC)
        time.sleep(0.3)
        base = c.peak_kb()
        c.sock.setblocking(False)
        block = b"".join(frame(i, T_OPEN) for i in range(1, 8193))
        sent, next_id, idle_since = 0, 8193, time.monotonic()
        while time.monotonic() - idle_since < 1.0 and sent < 512 * 2**20:
            try:
                sent += c.sock.send(block[sent % len(block):])
                idle_since = time.monotonic()
                if sent % len(block) == 0:
                    block = b"".join(frame(i, T_OPEN) for i in range(
                        next_id, next_id + 8192))
                    next_id += 8192
            except BlockingIOError:
                time.sleep(0.01)
        check(sent < 64 * 2**20, "flood: child took %d bytes unread" % sent)
        grown = c.peak_kb() - base
        stats["open_flood_bytes_taken"] = sent
        stats["open_flood_rss_growth_kb"] = grown
        check(grown < 16 * 1024, "flood: RSS grew by %d kB" % grown)
        c.sock.close()
        c.expect(0, "browser qube went away")
        cases += 1

        # DATA flood into a stream whose upstream takes nothing.
        c = child(stall_path)
        c.send(MAGIC + frame(1, T_OPEN))
        c.sock.settimeout(10)
        sent = 0
        try:
            while sent < 64 * 2**20:
                c.sock.sendall(frame(1, T_DATA, bytes(MAX_PAYLOAD)))
                sent += MAX_PAYLOAD
        except (ConnectionError, socket.timeout):
            pass
        stats["data_flood_bytes_before_end"] = sent
        check(sent < 8 * 2**20, "DATA flood: %d bytes accepted" % sent)
        c.expect(1, "DATA beyond the window")
        cases += 1

        # Three windows filled with two-byte frames while tor takes
        # nothing: what waits for tor must cost about its own size, not one
        # queue entry per frame (which was 28 times as much).
        c = child(stall_path)
        tiny_streams = 3
        c.send(MAGIC + b"".join(frame(i, T_OPEN)
                                for i in range(1, tiny_streams + 1)))
        check(c.sock.recv(8) == MAGIC, "greeting")
        time.sleep(0.3)
        base = c.peak_kb()
        for sid in range(1, tiny_streams + 1):
            c.send(frame(sid, T_DATA, b"xy") * (WINDOW // 2))
        quiet, last = 0, (c.cpu_seconds(), c.peak_kb())
        while quiet < 3:  # until the child has taken all of it
            time.sleep(0.2)
            now = (c.cpu_seconds(), c.peak_kb())
            quiet = quiet + 1 if now == last else 0
            last = now
        grown = c.peak_kb() - base
        stats["tiny_frames_rss_growth_kb"] = grown
        check(grown < 4 * 1024, "tiny frames: RSS grew by %d kB for %d kB"
              % (grown, tiny_streams * WINDOW // 1024))
        c.sock.shutdown(socket.SHUT_WR)
        c.recv_until_closed()
        c.expect(0, "end of input")
        cases += 1

        # Slowloris: many sessions fed one byte at a time. Nothing to
        # enforce on a single one; they must cost no CPU and no memory.
        slow = [child() for _ in range(12)]
        script = MAGIC + frame(1, T_OPEN) + frame(1, T_DATA, bytes(40))
        t0 = time.monotonic()
        for i in range(len(script) - 3):
            for c in slow:
                c.send(script[i:i + 1])
            time.sleep(0.05)
        elapsed = time.monotonic() - t0
        cpu = [c.cpu_seconds() for c in slow]
        peak = [c.peak_kb() for c in slow]
        stats["slowloris_sessions"] = len(slow)
        stats["slowloris_seconds"] = round(elapsed, 1)
        stats["slowloris_cpu_s_max"] = max(cpu)
        stats["slowloris_rss_peak_kb_max"] = max(peak)
        for c in slow:
            c.sock.shutdown(socket.SHUT_WR)
            c.recv_until_closed()
            c.expect(0, "end of input")
            cases += 1

        # Signals end a session cleanly.
        for signum in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT):
            c = child()
            c.send(MAGIC + frame(1, T_OPEN))
            check(c.sock.recv(8) == MAGIC, "greeting")
            c.proc.send_signal(signum)
            c.expect(0, "signal")
            cases += 1

        # Positional arguments are refused: qrexec passes the caller's
        # service argument there.
        for extra in (["/etc/passwd"], ["--socks"], ["x", "y"]):
            proc = subprocess.run([python, "-I", MUXD] + extra, check=False,
                                  stdin=subprocess.DEVNULL,
                                  capture_output=True, timeout=10)
            check(proc.returncode == 2 and b"usage" in proc.stderr
                  and b"Traceback" not in proc.stderr, "argument check")
            cases += 1

        # Standard input that cannot be watched, or closed: refused with
        # status 2, not as a traceback and not as an internal error.
        for redirect in ("</dev/null", "<&-", "<&- >&-"):
            proc = subprocess.run(
                ["/bin/sh", "-c", 'exec "$0" -I "$1" ' + redirect, python,
                 MUXD], check=False, stdin=subprocess.DEVNULL,
                capture_output=True, timeout=10)
            check(proc.returncode == 2
                  and b"cannot serve on stdin/stdout" in proc.stderr
                  and b"Traceback" not in proc.stderr
                  and b"internal error" not in proc.stderr,
                  "unusable stdio (%s): status %r, %r"
                  % (redirect, proc.returncode, proc.stderr[-300:]))
            cases += 1

        # Closed standard error: the session works, and no tor connection
        # gets descriptor 2 and with it the log lines.
        ours, theirs = socket.socketpair()
        with subprocess.Popen(
                ["/bin/sh", "-c", 'exec "$0" -I "$1" 2>&-', python, MUXD],
                stdin=theirs, stdout=theirs,
                env={"PATH": "/usr/bin:/bin",
                     "QTB_SOCKS_PATH": echo_path}) as proc:
            theirs.close()
            ours.sendall(MAGIC + frame(1, T_OPEN)
                         + frame(1, T_DATA, b"hello") + frame(1, T_EOF))
            ours.settimeout(10)
            want = MAGIC + frame(1, T_DATA, b"hello") + frame(1, T_EOF)
            got = b""
            while len(got) < len(want):
                data = ours.recv(4096)
                if not data:
                    break
                got += data
            ours.close()
            check(got == want, "closed stderr: answer %r" % got[:80])
            check(proc.wait(timeout=10) == 0, "closed stderr: exit status")
        cases += 1

        # No greeting: the session is closed after HANDSHAKE_TIMEOUT, the
        # real one here. A session that did greet stays, idle or not.
        mute = [child(), child(), child()]
        mute[1].send(MAGIC[:5])
        mute[2].send(MAGIC)
        t0 = time.monotonic()
        for c in mute[:2]:
            check(c.recv_until_closed(timeout=30) == MAGIC,
                  "a session without a greeting got more than the greeting")
            c.expect(1, "protocol violation: no greeting within 10 s")
        waited = time.monotonic() - t0
        stats["handshake_timeout_seen_s"] = round(waited, 1)
        check(9.5 <= waited < 20, "closed after %.1f s" % waited)
        check(mute[2].proc.poll() is None, "a greeted session was closed")
        mute[2].sock.shutdown(socket.SHUT_WR)
        mute[2].expect(0, "end of input")
        cases += 3

        # Not more than two sessions per source qube.
        rundir = os.path.join(workdir, "run")
        os.mkdir(rundir, 0o700)
        lockdir = os.path.join(rundir, "qtb-muxd-%d" % os.getuid())
        env = {"QREXEC_REMOTE_DOMAIN": "disp1234", "XDG_RUNTIME_DIR": rundir}
        first, second = child(env=env), child(env=env)
        for c in (first, second):
            c.send(MAGIC)
            check(c.sock.recv(8) == MAGIC, "greeting")
        check(sorted(os.listdir(lockdir)) == ["disp1234.0", "disp1234.1"],
              "slot files: %r" % os.listdir(lockdir))
        third = child(env=env)
        check(third.recv_until_closed() == b"", "third session got bytes")
        third.expect(2, "already has 2 sessions")
        # ... unless the tor qube allows more.
        allowed = child(env=env, args=("--sessions", "3"))
        allowed.send(MAGIC)
        check(allowed.sock.recv(8) == MAGIC, "greeting with --sessions 3")
        fourth = child(env=env, args=("--sessions", "3"))
        check(fourth.recv_until_closed() == b"", "fourth session got bytes")
        fourth.expect(2, "already has 3 sessions")
        allowed.sock.shutdown(socket.SHUT_WR)
        allowed.expect(0)
        for wrong in ("0", "65", "x", "-1", ""):
            child(env=env, args=("--sessions", wrong)).expect(2, "usage")
        other = child(env={"QREXEC_REMOTE_DOMAIN": "disp99",
                           "XDG_RUNTIME_DIR": rundir})
        other.send(MAGIC)
        check(other.sock.recv(8) == MAGIC, "greeting")
        first.sock.shutdown(socket.SHUT_WR)
        first.expect(0)
        again = child(env=env)
        again.send(MAGIC)
        check(again.sock.recv(8) == MAGIC, "slot was not released")
        for c in (second, other, again):
            c.sock.shutdown(socket.SHUT_WR)
            c.expect(0)
        hostile = child(env={"QREXEC_REMOTE_DOMAIN": "../../x y",
                             "XDG_RUNTIME_DIR": rundir})
        hostile.sock.shutdown(socket.SHUT_WR)
        hostile.expect(0, "source=invalid-name")
        check(sorted(os.listdir(rundir)) == ["qtb-muxd-%d" % os.getuid()],
              "lock files outside their directory")
        # Every session removed its slot file: disposables have a new name
        # each time, and their files must not add up.
        check(os.listdir(lockdir) == [],
              "slot files left behind: %r" % os.listdir(lockdir))
        cases += 6

        # Without --verbose a session that goes well leaves no line at all:
        # not its start, not its end, not the qube's name, no counters. One
        # that ends abnormally leaves exactly one, without counters.
        env = {"QREXEC_REMOTE_DOMAIN": "disp4321", "XDG_RUNTIME_DIR": rundir}
        hello = (MAGIC + frame(1, T_OPEN) + frame(1, T_DATA, b"hello")
                 + frame(1, T_EOF))
        c = child(env=env, verbose=False)
        c.send(hello)
        want = len(MAGIC + frame(1, T_DATA, b"hello") + frame(1, T_EOF))
        got = b""
        while len(got) < want:
            got += c.sock.recv(4096)
        c.sock.shutdown(socket.SHUT_WR)
        c.expect(0)
        check(c.stderr == "", "a good session was logged: %r" % c.stderr)
        c = child(env=env, verbose=False)
        check(c.sock.recv(8) == MAGIC, "greeting")
        c.proc.send_signal(signal.SIGTERM)
        c.expect(0)
        check(c.stderr == "", "a stopped session was logged: %r" % c.stderr)
        c = child(env=env, verbose=False)
        c.send(hello + frame(1, T_DATA, b"x"))
        c.recv_until_closed()
        c.expect(1)
        check(c.stderr == "qtb-muxd: session of disp4321 ended: protocol"
              " violation: DATA after EOF\n", "log line: %r" % c.stderr)
        # tor out of reach: one line, at the first connection and not at
        # the end of the session, however many connections follow.
        c = child(absent, env=env, verbose=False)
        c.send(MAGIC + frame(1, T_OPEN) + frame(2, T_OPEN))
        got = b""
        while len(got) < 8 + 16:
            got += c.sock.recv(4096)
        line = ("qtb-muxd: session of disp4321: cannot connect to tor at %s:"
                " ENOENT\n" % absent)
        with open(c.errpath, encoding="utf-8") as f:
            early = f.read()
        check(early == line, "tor out of reach: %r" % early)
        c.send(frame(3, T_OPEN))
        c.sock.shutdown(socket.SHUT_WR)
        c.recv_until_closed()
        c.expect(0)
        check(c.stderr == line, "tor out of reach: %r" % c.stderr)
        cases += 4

        # Many sessions of one source at the same moment, again and again
        # while slots are released: never more than two get in, and never
        # fewer than two when that many ask.
        env = {"QREXEC_REMOTE_DOMAIN": "disp777", "XDG_RUNTIME_DIR": rundir}
        for _ in range(4):
            crowd = [child(env=env) for _ in range(8)]
            inside = []
            for c in crowd:
                # A session that is refused leaves without reading, and
                # the kernel then answers with a reset: that is a refusal.
                c.sock.settimeout(10)
                try:
                    c.send(MAGIC)
                    greeted = c.sock.recv(8) == MAGIC
                except ConnectionError:
                    greeted = False
                if greeted:
                    inside.append(c)
                else:
                    c.expect(2, "already has 2 sessions")
            check(len(inside) == 2, "%d sessions of one source at once"
                  % len(inside))
            for c in inside:
                c.sock.shutdown(socket.SHUT_WR)
                c.expect(0)
        check(os.listdir(lockdir) == [],
              "slot files left behind: %r" % os.listdir(lockdir))
        cases += 4

        # Random bytes and random frames until the time is up.
        deadline = time.monotonic() + seconds
        garbage = 0
        peak = 0
        while time.monotonic() < deadline:
            c = child(rng.choice((echo_path, absent)),
                      verbose=rng.random() < 0.5)
            model = Model()
            data = bytearray(MAGIC if rng.random() < 0.9 else b"")
            if rng.random() < 0.5:
                data += rng.randbytes(rng.randint(0, 200))
            else:
                for _ in range(rng.randint(1, 120)):
                    sid, typ, flags, length, payload = random_frame(
                        rng, model, credit_ok=True)
                    data += frame(sid, typ, payload, flags, length)
                    model.apply(sid, typ, flags, length)
            try:
                c.send(bytes(data))
                c.sock.shutdown(socket.SHUT_WR)
            except OSError:
                pass
            c.recv_until_closed()
            peak = max(peak, c.peak_kb() if c.proc.poll() is None else 0)
            status = c.wait()
            check(status in (0, 1), "garbage: status %r" % status)
            garbage += 1
        stats["process_random_cases"] = garbage
        stats["process_scripted_cases"] = cases
    finally:
        echo.shutdown()
        echo.server_close()
        stall.close()
        shutil.rmtree(workdir, ignore_errors=True)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--seconds", type=float, default=60,
                    help="time for the random in-process cases; the random "
                         "process cases get a quarter of it")
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--python", default=sys.executable,
                    help="interpreter for the process part")
    args = ap.parse_args()
    stats = {"oracle_clean": 0, "oracle_violation": 0, "chaos_clean": 0,
             "chaos_violation": 0, "chaos_paced_by_output": 0, "reasons": {},
             "python_in_process": sys.version.split()[0],
             "python_process": args.python, "seed": args.seed}
    mod = load_muxd()
    # The random cases make thousands of sessions whose tor is out of reach.
    mod.log = lambda text: None
    failed = None
    try:
        asyncio.run(in_process(mod, args.seconds, args.seed, stats))
        process_tests(args.python, args.seconds / 4, args.seed, stats)
    except Failure as exc:
        failed = str(exc)
    stats["in_process_peak_rss_kb"] = resource.getrusage(
        resource.RUSAGE_SELF).ru_maxrss
    stats["failure"] = failed
    print(json.dumps(stats, sort_keys=True))
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
