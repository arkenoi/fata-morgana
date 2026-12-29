#!/usr/bin/env python3
"""Cost of the relay path, measured natively (test h).

  bench.py [--connections N] [--mib N] [--repeat N]

Four paths from a client in this script to a server process:
  direct   client -> server
  tcp      client -> qtb-socks -m tcp -> server (TCP on loopback)
  qrexec   client -> qtb-socks -m qrexec -> fake qrexec-client-vm -> server
  mux      client -> qtb-socks -m mux -> fake qrexec-client-vm -> qtb-muxd
           -> server

  latency     the server is the tb-probe SOCKS stub in canned mode. One
              sample is a whole new connection: connect, SOCKS5 greeting,
              username/password, CONNECT, an HTTP request, the page, EOF.
  throughput  the server is the test server of qtbtest.py in its own
              process; one stream of zero bytes in each direction.
  CPU         user+system time of qtb-socks and of qtb-muxd during the
              throughput runs, per MiB carried.

What this does not contain: Xen, vchan, the real qrexec-client-vm, dom0's
policy check and the tor qube's qrexec agent. The fake client costs one
fork+exec per call, which is the smallest part of a real qrexec call. All
processes share this machine's CPUs with each other and with other jobs.
The last line of output is a JSON object.
"""

import argparse
import json
import os
import shutil
import socket
import statistics
import subprocess
import sys
import time

import qtbtest as q

STUB = os.path.join(q.REPO, "docs", "tb-probe", "tools", "socks5_logger.py")
MIB = 1024 * 1024
CONNECT = (b"\x05\x01\x00\x03" + bytes([len(b"bench.onion")]) + b"bench.onion"
           + (80).to_bytes(2, "big"))


def cpu_seconds(pid):
    with open("/proc/%d/stat" % pid, encoding="ascii") as f:
        fields = f.read().rsplit(")", 1)[1].split()
    return (int(fields[11]) + int(fields[12])) / os.sysconf("SC_CLK_TCK")


def wait_for(path, proc):
    deadline = time.monotonic() + 15
    while not os.path.exists(path):
        if proc.poll() is not None or time.monotonic() > deadline:
            raise RuntimeError("%s did not appear" % path)
        time.sleep(0.01)


def recv_exact(sock, n):
    data = b""
    while len(data) < n:
        part = sock.recv(n - len(data))
        if not part:
            raise ConnectionError("short read")
        data += part
    return data


def one_page(path):
    """A complete SOCKS conversation with the stub; returns seconds."""
    t0 = time.perf_counter()
    with socket.socket(socket.AF_UNIX) as sock:
        sock.connect(path)
        sock.sendall(b"\x05\x01\x02")
        if recv_exact(sock, 2) != b"\x05\x02":
            raise RuntimeError("greeting")
        sock.sendall(b"\x01\x05bench\x05bench")
        if recv_exact(sock, 2) != b"\x01\x00":
            raise RuntimeError("authentication")
        sock.sendall(CONNECT)
        if recv_exact(sock, 10)[1] != 0:
            raise RuntimeError("CONNECT refused")
        sock.sendall(b"GET / HTTP/1.1\r\nHost: bench.onion\r\n\r\n")
        page = b""
        while True:
            part = sock.recv(65536)
            if not part:
                break
            page += part
        if b"TBPROBE-CANNED-OK" not in page:
            raise RuntimeError("page")
    return time.perf_counter() - t0


def download(path, total):
    t0 = time.perf_counter()
    with socket.socket(socket.AF_UNIX) as sock:
        sock.connect(path)
        sock.sendall(b"ZERO %d\n" % total)
        got = 0
        while True:
            part = sock.recv(262144)
            if not part:
                break
            got += len(part)
    if got != total:
        raise RuntimeError("download: %d of %d bytes" % (got, total))
    return total / MIB / (time.perf_counter() - t0)


def upload(path, total):
    block = bytes(262144)
    t0 = time.perf_counter()
    with socket.socket(socket.AF_UNIX) as sock:
        sock.connect(path)
        sock.sendall(b"DISCARD\n")
        left = total
        while left:
            size = min(left, len(block))
            sock.sendall(block[:size])
            left -= size
        sock.shutdown(socket.SHUT_WR)
        answer = b""
        while True:
            part = sock.recv(100)
            if not part:
                break
            answer += part
    if int(answer or 0) != total:
        raise RuntimeError("upload: server got %r of %d" % (answer, total))
    return total / MIB / (time.perf_counter() - t0)


class Target:
    """What stands in for tor in one of the two measurements."""

    def __init__(self, unix_path, port):
        self.unix_path = unix_path
        self.port = port


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--connections", type=int, default=400)
    ap.add_argument("--mib", type=int, default=512)
    ap.add_argument("--repeat", type=int, default=3)
    args = ap.parse_args()
    workdir = os.path.join(q.TESTDIR, "run", "bench")
    shutil.rmtree(workdir, ignore_errors=True)
    os.makedirs(workdir)
    out = {"conditions": {
        "where": "native, one shared 4-core container, no Xen, fake "
                 "qrexec-client-vm",
        "load_average_start": os.getloadavg()[0],
        "connections_per_path": args.connections,
        "mib_per_transfer": args.mib, "repeats": args.repeat,
        "python_for_muxd": q.MUXD_PYTHON}}
    procs = []
    try:
        # ---- latency against the SOCKS stub ----
        with socket.socket() as probe:
            probe.bind(("127.0.0.1", 0))
            port = probe.getsockname()[1]
        stub_path = os.path.join(workdir, "stub.sock")
        stub = subprocess.Popen(
            ["/usr/bin/python3", "-I", STUB, "--unix", stub_path,
             "--tcp", "127.0.0.1:%d" % port, "--mode", "canned"],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        procs.append(stub)
        wait_for(stub_path, stub)
        target = Target(stub_path, port)
        paths = {"direct": stub_path}
        running = {}
        for mode in ("tcp", "qrexec", "mux"):
            running[mode] = q.Socks("static", mode,
                                    os.path.join(workdir, "lat-" + mode),
                                    target)
            running[mode].verbose = False
            running[mode].start()
            paths[mode] = running[mode].listen
        for path in paths.values():
            for _ in range(20):
                one_page(path)
        samples = {name: [] for name in paths}
        # Interleaved, so that other load on the machine hits all alike.
        for _ in range(args.connections):
            for name, path in paths.items():
                samples[name].append(one_page(path))
        latency = {}
        for name, values in samples.items():
            values.sort()
            latency[name] = {
                "median_ms": round(statistics.median(values) * 1000, 3),
                "p10_ms": round(values[len(values) // 10] * 1000, 3),
                "p90_ms": round(values[len(values) * 9 // 10] * 1000, 3)}
        for name in ("tcp", "qrexec", "mux"):
            latency[name]["added_median_ms"] = round(
                latency[name]["median_ms"] - latency["direct"]["median_ms"],
                3)
        out["latency_new_connection"] = latency
        for socks in running.values():
            socks.stop()
        stub.terminate()

        # ---- throughput and CPU against the test server ----
        server_path = os.path.join(workdir, "server.sock")
        server = subprocess.Popen(
            [sys.executable, os.path.join(q.HERE, "qtbtest.py"), "serve",
             server_path], stdout=subprocess.PIPE)
        procs.append(server)
        target = Target(server_path, int(server.stdout.readline()))
        total = args.mib * MIB
        throughput, cpu = {}, {}
        for mode in ("direct", "tcp", "qrexec", "mux"):
            socks = None
            path = server_path
            if mode != "direct":
                socks = q.Socks("static", mode,
                                os.path.join(workdir, "thr-" + mode), target)
                socks.verbose = False
                socks.start()
                path = socks.listen
            download(path, 8 * MIB)
            muxd = socks.children()[0] if mode == "mux" else None
            before = [cpu_seconds(socks.proc.pid) if socks else 0,
                      cpu_seconds(muxd) if muxd else 0]
            down = [download(path, total) for _ in range(args.repeat)]
            middle = [cpu_seconds(socks.proc.pid) if socks else 0,
                      cpu_seconds(muxd) if muxd else 0]
            up = [upload(path, total) for _ in range(args.repeat)]
            after = [cpu_seconds(socks.proc.pid) if socks else 0,
                     cpu_seconds(muxd) if muxd else 0]
            throughput[mode] = {
                "download_mib_s": round(statistics.median(down), 1),
                "upload_mib_s": round(statistics.median(up), 1)}
            carried = args.mib * args.repeat
            if socks:
                cpu[mode] = {
                    "qtb_socks_cpu_ms_per_mib_download": round(
                        (middle[0] - before[0]) * 1000 / carried, 3),
                    "qtb_socks_cpu_ms_per_mib_upload": round(
                        (after[0] - middle[0]) * 1000 / carried, 3)}
            if muxd:
                cpu[mode]["qtb_muxd_cpu_ms_per_mib_download"] = round(
                    (middle[1] - before[1]) * 1000 / carried, 3)
                cpu[mode]["qtb_muxd_cpu_ms_per_mib_upload"] = round(
                    (after[1] - middle[1]) * 1000 / carried, 3)
                cpu[mode]["qtb_muxd_rss_peak_kb"] = q.mem_kb(muxd, "VmHWM")
            if socks:
                cpu[mode]["qtb_socks_rss_peak_kb"] = q.mem_kb(
                    socks.proc.pid, "VmHWM")
                socks.stop()
        out["throughput_single_stream"] = throughput
        out["cpu"] = cpu
        out["conditions"]["load_average_end"] = os.getloadavg()[0]
    finally:
        for proc in procs:
            if proc.poll() is None:
                proc.terminate()
        for proc in procs:
            proc.wait(timeout=10)
    with open(os.path.join(q.TESTDIR, "results-bench.json"), "w",
              encoding="utf-8") as f:
        json.dump(out, f, indent=1)
    print(json.dumps(out, sort_keys=True))
    return 0


if __name__ == "__main__":
    sys.exit(main())
