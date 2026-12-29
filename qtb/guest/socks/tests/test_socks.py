#!/usr/bin/env python3
"""Functional tests of qtb-socks in all three modes (tests a to d).

  test_socks.py [--binary static|asan] [--modes tcp,qrexec,mux]
                [--only NAME[,NAME]] [--scale N]

Everything is native: qtb-socks, the fake qrexec-client-vm, qtb-muxd and a
test server that stands in for tor all run in this container. The exit
status is 0 only if every selected test passed, qtb-socks exited cleanly
each time, and (for the asan binary) no sanitizer reported anything.
"""

import argparse
import asyncio
import json
import os
import random
import shutil
import signal
import socket
import sys
import time
import traceback

import qtbtest as q

MIB = 1024 * 1024


class Env:
    """One test's private qtb-socks and upstream."""

    def __init__(self, binary, mode, name, scale):
        self.binary = binary
        self.mode = mode
        self.scale = scale
        self.workdir = os.path.join(
            q.TESTDIR, "run",
            "%s-%s-%s" % (os.path.basename(binary), mode, name))
        self.upstream = q.Upstream(os.path.join(self.workdir, "tor.sock"))
        self.socks = q.Socks(binary, mode, self.workdir, self.upstream)
        self.notes = {}

    async def start(self, gate_open=True, upstream_listen=True):
        shutil.rmtree(self.workdir, ignore_errors=True)
        os.makedirs(self.workdir)
        if not upstream_listen:
            # A port that refuses connections: bound once, then released.
            with socket.socket() as probe:
                probe.bind(("127.0.0.1", 0))
                self.upstream.port = probe.getsockname()[1]
        await self.upstream.start(listen=upstream_listen)
        self.socks.start(gate_open=gate_open)

    async def stop(self):
        status, findings = self.socks.stop()
        await self.upstream.stop()
        assert not findings, "sanitizer: %s" % findings[:3]
        assert status == 0, "qtb-socks exit status %r" % (status,)

    def muxd_pid(self):
        """The mux server: the fake qrexec client turned into qtb-muxd."""
        kids = self.socks.children()
        assert len(kids) == 1, "expected one mux child, found %r" % kids
        return kids[0]

    async def settle(self, what, cond, timeout=10.0):
        deadline = time.monotonic() + timeout
        while not cond():
            assert time.monotonic() < deadline, "timed out: " + what
            await asyncio.sleep(0.01)


def ctx_switches(pid):
    return q.mem_kb(pid, "voluntary_ctxt_switches") + q.mem_kb(
        pid, "nonvoluntary_ctxt_switches")


async def try_connection(path, payload=b"SINK\nmust-not-arrive"):
    """Connect, send, and return what comes back before the close."""
    reader, writer = await q.connect(path)
    got = b""
    try:
        writer.write(payload)
        await writer.drain()
        got = await asyncio.wait_for(reader.read(), 5)
    except ConnectionError:
        pass
    await q.close(writer)
    return got


# ---- a. activation gate ----

async def test_gate(env):
    await env.start(gate_open=False)
    path = env.socks.listen
    t0 = time.monotonic()
    for _ in range(25):
        assert await try_connection(path) == b"", "bytes before the gate"
    env.notes["closed_gate_ms_per_conn"] = round(
        (time.monotonic() - t0) * 1000 / 25, 2)
    await asyncio.sleep(0.3)
    assert env.upstream.total == 0, "upstream contacted before the gate"
    # The mux session itself is started at once, gate or not; nothing else.
    expect_calls = 1 if env.mode == "mux" else 0
    assert env.socks.call_count() == expect_calls, (
        "qrexec calls before the gate: %d" % env.socks.call_count())

    # No polling: an idle process is not scheduled at all. The greeting of
    # qtb-muxd does wake it, once, and comes late from an interpreter that is
    # not in the page cache (0.43 s seen): idle begins after that.
    if env.mode == "mux":
        await env.settle("mux session up",
                         lambda: " mux-up " in env.socks.log_text())
        await asyncio.sleep(0.1)
    before = ctx_switches(env.socks.proc.pid)
    await asyncio.sleep(1.5)
    idle = ctx_switches(env.socks.proc.pid) - before
    env.notes["idle_context_switches_1.5s"] = idle
    assert idle == 0, "qtb-socks woke up %d times while idle" % idle

    t0 = time.monotonic()
    env.socks.open_gate()
    await q.sink_transfer(path, 200000, 1)
    env.notes["gate_to_first_transfer_ms"] = round(
        (time.monotonic() - t0) * 1000, 1)
    assert "gate-open refused_before=25" in env.socks.log_text()
    assert env.upstream.total == 1


# ---- b. integrity ----

async def test_single_stream(env):
    await env.start()
    big = 32 * MIB * env.scale
    await q.echo_transfer(env.socks.listen, big, 11)
    await q.source_transfer(env.socks.listen, big, 12)
    await q.sink_transfer(env.socks.listen, big, 13)
    env.notes["bytes_each"] = big


async def test_parallel_32(env):
    await env.start()
    size = 3 * MIB * env.scale
    kinds = (q.echo_transfer, q.source_transfer, q.sink_transfer)
    jobs = [kinds[i % 3](env.socks.listen, size + i * 4099, 100 + i)
            for i in range(32)]
    await asyncio.gather(*jobs)
    assert env.upstream.peak >= 16, "streams did not overlap"
    env.notes["peak_parallel_upstream"] = env.upstream.peak


async def test_half_close(env):
    await env.start()
    path = env.socks.listen
    # Client finishes first; the answer must still arrive.
    await q.sink_transfer(path, 300000, 21)
    await q.sink_transfer(path, 0, 22)
    if env.mode == "qrexec":
        # qtb.Socks is configured with exit-on-service-eof=true: the call
        # ends when tor closes, which tor only ever does for both
        # directions. The opposite order is therefore not a qrexec case.
        return
    # Server finishes first; the client must still be able to send.
    reader, writer = await q.connect(path)
    writer.write(b"SOURCE 100000 23\n")
    got, count = await q.read_all(reader)
    assert (count, got) == (100000, q.digest_of(23, 100000))
    writer.write(b"after-your-eof")
    await writer.drain()
    await q.close(writer)
    await env.settle("server saw data after its EOF",
                     lambda: b"after-your-eof" in env.upstream.after_eof)


async def test_early_half_close(env):
    """The client finishes sending before the upstream connection exists.

    The upstream's accept queue is full, so the relay's SYN is dropped and
    its connection stays half-made until the retransmission a second later.
    The client's end of stream, already read by then, must wait for that
    and must not abort the attempt.
    """
    await env.start(upstream_listen=False)
    loop = asyncio.get_running_loop()
    address = ("127.0.0.1", env.upstream.port)
    lsock = socket.socket()
    lsock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    lsock.bind(address)
    lsock.listen(0)
    lsock.setblocking(False)
    fillers = []
    for _ in range(3):
        filler = socket.socket()
        filler.setblocking(False)
        try:
            filler.connect(address)
        except BlockingIOError:
            pass
        fillers.append(filler)
    await asyncio.sleep(0.1)

    async def serve():
        while True:
            conn, _ = await loop.sock_accept(lsock)
            conn.setblocking(False)
            # The end of the client's stream arrives, then the answer goes.
            assert await loop.sock_recv(conn, 100) == b""
            await loop.sock_sendall(conn, b"answer")
            conn.close()

    reader, writer = await q.connect(env.socks.listen)
    writer.write_eof()
    await asyncio.sleep(0.3)
    assert "conn-close" not in env.socks.log_text(), (
        "the connection was given up while it was being made")
    for filler in fillers:
        filler.close()
    server = asyncio.ensure_future(serve())
    try:
        got = await asyncio.wait_for(reader.read(), 20)
    finally:
        server.cancel()
        lsock.close()
        await q.close(writer)
    assert got == b"answer", "client got %r" % got


async def test_upstream_refused(env):
    await env.start(upstream_listen=False)
    path = env.socks.listen
    t0 = time.monotonic()
    for _ in range(10):
        assert await try_connection(path) == b""
    env.notes["refusal_ms_per_conn"] = round(
        (time.monotonic() - t0) * 1000 / 10, 2)
    # tor comes back: the relay must have kept working.
    await env.upstream.start()
    await q.sink_transfer(path, 500000, 31)
    if env.mode == "mux":
        assert "mux-down" not in env.socks.log_text(), (
            "a refused stream must not cost the session")


async def test_client_abort(env):
    await env.start()
    path = env.socks.listen
    await q.sink_transfer(path, 1000, 40)
    fds = env.socks.fd_count()
    for i in range(6):
        reader, writer = await q.connect(path)
        if i % 2 == 0:
            writer.write(b"SOURCE %d %d\n" % (512 * MIB, 41 + i))
            await reader.readexactly(MIB)
        else:
            writer.write(b"SINK\n" + bytes(2 * MIB))
            await asyncio.sleep(0.05)
        writer.transport.abort()
    await env.settle("upstream connections released",
                     lambda: env.upstream.active == 0)
    await env.settle("descriptors released",
                     lambda: env.socks.fd_count() == fds)
    await q.echo_transfer(path, MIB, 49)
    env.notes["upstream_connections"] = env.upstream.total


# ---- c. flow control ----

async def test_stalled_reader(env):
    await env.start()
    path = env.socks.listen
    await q.sink_transfer(path, 1000, 50)
    pid = env.socks.proc.pid
    rss0 = q.mem_kb(pid)
    mux0 = q.mem_kb(env.muxd_pid()) if env.mode == "mux" else 0

    # A client that asks for 64 MiB and then reads nothing.
    total = 64 * MIB
    stalled = socket.socket(socket.AF_UNIX)
    stalled.connect(path)
    stalled.sendall(b"SOURCE %d 51\n" % total)
    number = env.upstream.total + 1
    await env.settle("stalled stream reached the server",
                     lambda: env.upstream.sent.get(number, 0) > 0)
    await asyncio.sleep(1.0)
    held = env.upstream.sent[number]

    t0 = time.monotonic()
    await asyncio.gather(*[q.echo_transfer(path, 8 * MIB, 52 + i)
                           for i in range(4)])
    env.notes["others_seconds"] = round(time.monotonic() - t0, 2)
    assert env.upstream.sent[number] == held, (
        "the server kept sending into a stalled stream")
    env.notes["server_sent_into_stalled_stream_kb"] = held // 1024
    env.notes["qtb_socks_rss_growth_kb"] = q.mem_kb(pid) - rss0
    env.notes["qtb_socks_rss_peak_kb"] = q.mem_kb(pid, "VmHWM")
    if env.mode == "mux":
        env.notes["muxd_rss_growth_kb"] = q.mem_kb(env.muxd_pid()) - mux0
        env.notes["muxd_rss_peak_kb"] = q.mem_kb(env.muxd_pid(), "VmHWM")
        assert env.notes["muxd_rss_growth_kb"] < 4096
    # Whatever sits between the two ends is a few socket buffers plus, in
    # mode mux, one window: far from the 64 MiB that was asked for. In
    # mode tcp the kernel's loopback TCP buffers grow to several MiB by
    # themselves (tcp_wmem and tcp_rmem maxima), hence the wider bound.
    bound = 16 * MIB if env.mode == "tcp" else 4 * MIB
    assert held < bound, "no back-pressure: %d bytes sent" % held
    if env.binary == "static":
        assert env.notes["qtb_socks_rss_growth_kb"] < 2048

    # The stalled client wakes up: every byte must still be right.
    stalled.setblocking(False)
    reader, writer = await asyncio.open_unix_connection(sock=stalled)
    got, count = await q.read_all(reader)
    await q.close(writer)
    assert (count, got) == (total, q.digest_of(51, total))


async def test_stalled_upstream(env):
    await env.start()
    path = env.socks.listen
    total = 24 * MIB
    slow = asyncio.ensure_future(q.sink_transfer(path, total, 61, b"SLOWSINK"))
    await asyncio.sleep(0.5)
    t0 = time.monotonic()
    await asyncio.gather(*[q.echo_transfer(path, 8 * MIB, 62 + i)
                           for i in range(4)])
    env.notes["others_seconds"] = round(time.monotonic() - t0, 2)
    assert not slow.done(), "the stalled upload finished by itself"
    env.notes["qtb_socks_rss_peak_kb"] = q.mem_kb(env.socks.proc.pid, "VmHWM")
    if env.mode == "mux":
        env.notes["muxd_rss_peak_kb"] = q.mem_kb(env.muxd_pid(), "VmHWM")
    env.upstream.release()
    await slow


# ---- d. loss of the mux session ----

async def test_session_loss(env):
    await env.start()
    path = env.socks.listen
    await q.sink_transfer(path, 1000, 70)
    old = env.muxd_pid()

    async def doomed(seed):
        reader, writer = await q.connect(path)
        writer.write(b"SOURCE %d %d\n" % (2048 * MIB, seed))
        count = 0
        try:
            while True:
                data = await reader.read(65536)
                if not data:
                    break
                count += len(data)
        except ConnectionError:
            pass
        await q.close(writer)
        return count

    jobs = [asyncio.ensure_future(doomed(71 + i)) for i in range(4)]
    await asyncio.sleep(0.7)
    assert not any(j.done() for j in jobs)
    t0 = time.monotonic()
    os.kill(old, signal.SIGKILL)
    counts = await asyncio.wait_for(asyncio.gather(*jobs), 5)
    env.notes["streams_ended_after_ms"] = round(
        (time.monotonic() - t0) * 1000, 1)
    assert all(0 < c < 2048 * MIB for c in counts)

    # Clients that arrive while the session is being replaced are served
    # by the new one.
    t0 = time.monotonic()
    await asyncio.gather(*[q.echo_transfer(path, MIB, 80 + i)
                           for i in range(8)])
    env.notes["new_streams_working_after_ms"] = round(
        (time.monotonic() - t0) * 1000, 1)
    assert env.muxd_pid() != old
    log = env.socks.log_text()
    assert log.count("mux-up") == 2 and "mux-down" in log, log[-400:]


async def test_tor_qube_down(env):
    """Every qrexec call is refused, as with the tor qube shut down."""
    refuse = os.path.join(env.workdir, "refuse")
    env.socks.extra_env["QTB_FAKE_REFUSE_FILE"] = refuse
    os.makedirs(env.workdir, exist_ok=True)
    await env.start()
    path = env.socks.listen
    await q.sink_transfer(path, 1000, 90)
    with open(refuse, "w", encoding="ascii"):
        pass
    os.kill(env.muxd_pid(), signal.SIGKILL)
    # After a few failed sessions clients are turned away at once.
    deadline = time.monotonic() + 30
    while True:
        t0 = time.monotonic()
        got = await try_connection(path, b"ECHO\nx")
        if got == b"" and time.monotonic() - t0 < 0.05 and (
                "failures=3" in env.socks.log_text()):
            break
        assert time.monotonic() < deadline, "never failed fast"
        await asyncio.sleep(0.05)
    os.unlink(refuse)
    # The next retry finds the service again.
    deadline = time.monotonic() + 30
    while True:
        try:
            await q.echo_transfer(path, 100000, 91)
            break
        except (AssertionError, ConnectionError):
            assert time.monotonic() < deadline, "never recovered"
            await asyncio.sleep(0.1)
    assert env.upstream.total >= 2


async def test_spawn_failure(env):
    """qrexec-client-vm cannot be started: the log must not grow with every
    attempt, and the first attempt that works must be the end of it."""
    link = os.path.join(env.workdir, "qrexec-link")
    env.socks.qrexec = link
    env.socks.verbose = False
    await env.start()
    path = env.socks.listen

    def lines():
        return [line for line in env.socks.log_text().splitlines()
                if " spawn-failed " in line]

    def quiet():
        return [line for line in lines() if line.endswith(" quiet=1")]

    if env.mode == "qrexec":
        # One attempt per connection of the browser.
        for _ in range(12):
            assert await try_connection(path, b"ECHO\nx") == b""
    else:
        # One attempt per retry of the session; they go on unseen.
        await env.settle("the line that announces silence", quiet, 60)
        await asyncio.sleep(4)
    assert len(lines()) == 5 and quiet() == lines()[4:], lines()
    assert all("service=qtb.Socks" in line and "errno=2" in line
               for line in lines()), lines()

    # The program is there again: the next attempt works, and counting
    # starts over.
    os.symlink(q.FAKE_QREXEC, link)
    deadline = time.monotonic() + 30
    while True:
        try:
            await q.echo_transfer(path, 50000, 95)
            break
        except (AssertionError, ConnectionError):
            assert time.monotonic() < deadline, "never recovered"
            await asyncio.sleep(0.1)
    assert len(lines()) == 5, lines()
    if env.mode == "qrexec":
        os.unlink(link)
        for _ in range(3):
            assert await try_connection(path, b"ECHO\nx") == b""
        assert len(lines()) == 8 and len(quiet()) == 1, lines()
        os.symlink(q.FAKE_QREXEC, link)


TESTS = [
    ("gate", test_gate, ("tcp", "qrexec", "mux")),
    ("single-stream", test_single_stream, ("tcp", "qrexec", "mux")),
    ("parallel-32", test_parallel_32, ("tcp", "qrexec", "mux")),
    ("half-close", test_half_close, ("tcp", "qrexec", "mux")),
    ("early-half-close", test_early_half_close, ("tcp",)),
    ("upstream-refused", test_upstream_refused, ("tcp", "qrexec", "mux")),
    ("client-abort", test_client_abort, ("tcp", "qrexec", "mux")),
    ("stalled-reader", test_stalled_reader, ("tcp", "qrexec", "mux")),
    ("stalled-upstream", test_stalled_upstream, ("tcp", "qrexec", "mux")),
    ("session-loss", test_session_loss, ("mux",)),
    ("tor-qube-down", test_tor_qube_down, ("mux",)),
    ("spawn-failure", test_spawn_failure, ("qrexec", "mux")),
]


async def run_one(binary, mode, name, func, scale):
    env = Env(binary, mode, name, scale)
    error = None
    t0 = time.monotonic()
    try:
        await asyncio.wait_for(func(env), 300)
    except Exception:  # pylint: disable=broad-except
        error = traceback.format_exc(limit=4)
    try:
        if env.socks.proc is not None:
            await env.stop()
    except AssertionError as exc:
        error = (error or "") + "at shutdown: %s\n" % exc
    return {"binary": binary, "mode": mode, "test": name,
            "ok": error is None, "seconds": round(time.monotonic() - t0, 2),
            "notes": env.notes, "error": error}


async def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--binary", default="static",
                    help="static, asan, or the path of a qtb-socks binary")
    ap.add_argument("--modes", default="tcp,qrexec,mux")
    ap.add_argument("--only", default="")
    ap.add_argument("--scale", type=int, default=1)
    args = ap.parse_args()
    only = set(filter(None, args.only.split(",")))
    results = []
    for mode in args.modes.split(","):
        for name, func, modes in TESTS:
            if mode not in modes or (only and name not in only):
                continue
            res = await run_one(args.binary, mode, name, func, args.scale)
            results.append(res)
            print("%-4s %-6s %-6s %-17s %6.2fs %s" % (
                "ok" if res["ok"] else "FAIL", res["binary"], mode, name,
                res["seconds"], json.dumps(res["notes"], sort_keys=True)),
                flush=True)
            if res["error"]:
                print(res["error"], flush=True)
    out = os.path.join(q.TESTDIR, "results-socks-%s-%s.json" % (
        os.path.basename(args.binary), args.modes.replace(",", "-")))
    with open(out, "w", encoding="utf-8") as f:
        json.dump(results, f, indent=1)
    failed = [r for r in results if not r["ok"]]
    print("%d tests, %d failed; results in %s" % (len(results), len(failed),
                                                  out))
    return 1 if failed else 0


if __name__ == "__main__":
    random.seed(1)
    sys.exit(asyncio.run(main()))
