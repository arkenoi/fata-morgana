#!/usr/bin/env python3
"""Real Tor Browser through qtb-socks and qtb-muxd (test g, second half).

  test_browser.py [--tb /opt/tbprobe/dist/tor-browser] [--user tbuser]

The chain, all on this machine and nothing leaving it:

  Tor Browser (TOR_PROVIDER=none, TOR_SOCKS_IPC_PATH)
    -> tap         a relay in this script that records what the browser
                   sends at the start of each connection
    -> qtb-socks   mode mux, running as user nobody
    -> fake qrexec-client-vm -> qtb-muxd
    -> the tb-probe SOCKS stub (socks5_logger.py --mode canned), which
       stands in for tor, logs the SOCKS credentials of every connection
       and serves one page for a made-up .onion address.

The browser is started twice against the same qtb-socks process: first
with the activation gate closed (its connections must be closed and
nothing may reach the stub), then with the gate open.

Passes if in the second run the browser fetched the page and then the
image that only the page's HTML names (so it parsed what it got), and if
the username/password pairs the stub logged are exactly the ones the tap
saw the browser send. Whether the page's script reported back is printed
but not required: it depends on the browser's script policy, not on the
path under test.

Needs root (to start the browser as another user), Xvfb, and the Tor
Browser tree of the tb-probe track. Uses a temporary directory in /var/tmp
because the browser's user cannot enter the build directory.
"""

import argparse
import asyncio
import json
import os
import pwd
import secrets
import shutil
import signal
import subprocess
import sys
import tempfile
import time

import qtbtest as q

STUB = os.path.join(q.REPO, "docs", "tb-probe", "tools", "socks5_logger.py")
HOST = "q" * 55 + "d.onion"

PAGE = """<!doctype html><html><head><meta charset="utf-8">
<title>QTB-E2E-%(nonce)s</title></head>
<body style="background:#204080;color:#fff"><h1>qtb end-to-end page</h1>
<img src="/img-%(nonce)s.png" width="8" height="8" alt="">
<script>
new Image().src = "/report?" + encodeURIComponent(JSON.stringify(
  {nonce: "%(nonce)s", title: document.title, href: location.href}));
</script></body></html>
"""


def demote(user):
    info = pwd.getpwnam(user)

    def apply():
        os.setgroups([])
        os.setgid(info.pw_gid)
        os.setuid(info.pw_uid)
    return apply


def socks_credentials(head):
    """(username, password) from the start of a SOCKS5 conversation."""
    if len(head) < 3 or head[0] != 5:
        return None
    pos = 2 + head[1]
    if 2 not in head[2:pos] or len(head) < pos + 2 or head[pos] != 1:
        return None
    ulen = head[pos + 1]
    user = head[pos + 2:pos + 2 + ulen]
    plen_at = pos + 2 + ulen
    if len(head) <= plen_at:
        return None
    password = head[plen_at + 1:plen_at + 1 + head[plen_at]]
    return user.decode("utf-8", "backslashreplace"), password.decode(
        "utf-8", "backslashreplace")


class Tap:
    """Relay in front of qtb-socks that keeps what the browser sent first."""

    def __init__(self, listen, target):
        self.listen = listen
        self.target = target
        self.heads = []
        self.server = None

    async def start(self):
        self.server = await asyncio.start_unix_server(self._handle,
                                                      self.listen)
        os.chmod(self.listen, 0o666)

    async def _handle(self, reader, writer):
        head = bytearray()
        self.heads.append(head)
        try:
            up_reader, up_writer = await asyncio.open_unix_connection(
                self.target)
        except OSError:
            writer.close()
            return

        async def pipe(src, dst, keep):
            try:
                while True:
                    data = await src.read(65536)
                    if not data:
                        break
                    if keep is not None and len(keep) < 1024:
                        keep += data[:1024 - len(keep)]
                    dst.write(data)
                    await dst.drain()
                dst.write_eof()
            except (ConnectionError, OSError):
                pass

        await asyncio.gather(pipe(reader, up_writer, head),
                             pipe(up_reader, writer, None))
        writer.close()
        up_writer.close()


def free_display():
    for number in range(170, 200):
        if not os.path.exists("/tmp/.X11-unix/X%d" % number) and (
                not os.path.exists("/tmp/.X%d-lock" % number)):
            return number
    raise RuntimeError("no free X display number")


async def run(args):
    nonce = secrets.token_hex(8)
    tmp = tempfile.mkdtemp(prefix="qtb-browser-test.", dir="/var/tmp")
    os.chmod(tmp, 0o755)
    procs = []
    result = {"ok": False}
    try:
        tb_user = pwd.getpwnam(args.user)
        os.mkdir(os.path.join(tmp, "home"), 0o700)
        os.chown(os.path.join(tmp, "home"), tb_user.pw_uid, tb_user.pw_gid)
        # qtb-socks runs as nobody, like the unprivileged qtbnet user of
        # the real system; it needs its files outside the build directory.
        bindir = os.path.join(tmp, "bin")
        os.mkdir(bindir, 0o755)
        for src in (q.BINARIES["static"], q.FAKE_QREXEC, q.MUXD):
            shutil.copy(src, bindir)
        rundir = os.path.join(tmp, "run")
        os.mkdir(rundir)
        shutil.chown(rundir, "nobody")
        page = os.path.join(tmp, "page.html")
        with open(page, "w", encoding="utf-8") as f:
            f.write(PAGE % {"nonce": nonce})

        stub_sock = os.path.join(tmp, "tor.sock")
        stub_log = os.path.join(tmp, "socks.jsonl")
        with open(os.path.join(tmp, "stub.out"), "wb") as out:
            procs.append(subprocess.Popen(
                ["/usr/bin/python3", "-I", STUB, "--unix", stub_sock,
                 "--mode", "canned", "--log", stub_log, "--page", page],
                stdout=out, stderr=subprocess.STDOUT))
        socks_sock = os.path.join(rundir, "socks.sock")
        gate = os.path.join(rundir, "activated")
        socks_log = os.path.join(tmp, "qtb-socks.log")
        env = {"PATH": "/usr/bin:/bin",
               "QTB_FAKE_MUX_CMD": "/usr/bin/python3 -I %s --socks %s" % (
                   os.path.join(bindir, "qtb-muxd"), stub_sock)}
        with open(socks_log, "wb") as log:
            procs.append(subprocess.Popen(
                [os.path.join(bindir, "qtb-socks"), "-m", "mux",
                 "-l", socks_sock, "-g", gate,
                 "-q", os.path.join(bindir, "fake-qrexec-client-vm"), "-v"],
                stderr=log, env=env, preexec_fn=demote("nobody")))
        display = free_display()
        with open(os.path.join(tmp, "xvfb.log"), "wb") as log:
            procs.append(subprocess.Popen(
                ["Xvfb", ":%d" % display, "-screen", "0", "1280x800x24",
                 "-ac", "-nolisten", "tcp"], stdout=log, stderr=log))
        deadline = time.monotonic() + 20
        while not (os.path.exists(stub_sock) and os.path.exists(socks_sock)
                   and os.path.exists("/tmp/.X11-unix/X%d" % display)):
            if time.monotonic() > deadline:
                raise RuntimeError("stub, qtb-socks or Xvfb did not start")
            await asyncio.sleep(0.05)

        tap = Tap(os.path.join(tmp, "browser.sock"), socks_sock)
        await tap.start()

        browser_env = {
            "PATH": "/usr/bin:/bin", "HOME": os.path.join(tmp, "home"),
            "USER": args.user, "LOGNAME": args.user,
            "DISPLAY": ":%d" % display, "TOR_PROVIDER": "none",
            "TOR_SOCKS_IPC_PATH": tap.listen,
            "DBUS_SESSION_BUS_ADDRESS": "disabled:",
        }
        url = "http://%s/" % HOST

        profile = os.path.join(tmp, "profile")
        os.mkdir(profile, 0o700)
        os.chown(profile, tb_user.pw_uid, tb_user.pw_gid)

        def start_browser(run):
            with open(os.path.join(tmp, "browser%d.log" % run), "wb") as log:
                proc = subprocess.Popen(
                    [os.path.join(args.tb, "Browser", "firefox.real"),
                     "--profile", profile, url],
                    stdout=log, stderr=log, env=browser_env,
                    preexec_fn=demote(args.user), start_new_session=True)
            procs.append(proc)
            return proc

        def stub_records():
            if not os.path.exists(stub_log):
                return []
            with open(stub_log, encoding="utf-8") as f:
                return [json.loads(line) for line in f if line.strip()]

        # Run 1, gate closed: the browser asks for the page; its
        # connections are closed by qtb-socks and nothing reaches the stub.
        browser = start_browser(1)
        deadline = time.monotonic() + args.timeout
        while not tap.heads and time.monotonic() < deadline:
            await asyncio.sleep(0.1)
        await asyncio.sleep(3)
        result["connections_while_gate_closed"] = len(tap.heads)
        result["stub_records_while_gate_closed"] = len(stub_records())
        os.killpg(browser.pid, signal.SIGTERM)
        browser.wait(timeout=30)
        gated_heads = len(tap.heads)

        # Run 2, gate open, same qtb-socks process and mux session: a
        # browser without a remote-control channel cannot be told to load
        # the page again, hence a second start.
        with open(gate, "w", encoding="ascii"):
            pass
        t_start = t_parsed = time.monotonic()
        start_browser(2)
        # The page is there when the browser has asked for the image that
        # only the page's HTML names; its script then reports by itself.
        image = "GET /img-%s.png " % nonce
        parsed, report = False, None
        deadline = time.monotonic() + args.timeout
        while time.monotonic() < deadline:
            for rec in stub_records():
                if rec.get("first_bytes", "").startswith(image):
                    parsed = True
                if rec.get("report", {}).get("nonce") == nonce:
                    report = rec["report"]
            if parsed and (report is not None
                           or time.monotonic() - t_parsed > 10):
                break
            if not parsed:
                t_parsed = time.monotonic()
            await asyncio.sleep(0.2)
        result["seconds_browser_start_to_page"] = round(
            t_parsed - t_start, 2)
        await asyncio.sleep(1)

        records = stub_records()
        seen_by_stub = sorted((r.get("username"), r.get("password"))
                              for r in records if "username" in r)
        sent = sorted(c for c in (socks_credentials(bytes(h))
                                  for h in tap.heads[gated_heads:])
                      if c is not None)
        page_hits = [r for r in records if r.get("target") == HOST + ":80"
                     and r.get("served") == "canned-http"]
        result.update({
            "page_parsed_by_browser": parsed,
            "page_script_report": report,
            "stub_connections": len(records),
            "stub_connections_to_test_host": len(page_hits),
            "browser_connections_after_gate": len(tap.heads) - gated_heads,
            "credentials_sent_by_browser": len(sent),
            "credentials_seen_by_stub": len(seen_by_stub),
            "credentials_identical": bool(sent) and sent == seen_by_stub,
            "example_username": seen_by_stub[0][0] if seen_by_stub else None,
            "example_password_length": (len(seen_by_stub[0][1])
                                        if seen_by_stub else None),
            "distinct_credentials": len(set(seen_by_stub)),
        })
        with open(socks_log, encoding="utf-8", errors="replace") as f:
            log = f.read()
        result["qtb_socks_streams"] = log.count(" conn-open ")
        result["qtb_socks_gated"] = log.count(" conn-gated ")
        result["qtb_socks_seccomp"] = "seccomp=on" in log
        result["ok"] = (parsed
                        and result["stub_records_while_gate_closed"] == 0
                        and result["connections_while_gate_closed"] > 0
                        and result["credentials_identical"]
                        and len(page_hits) > 0)
    finally:
        for proc in reversed(procs):
            if proc.poll() is None:
                try:
                    if proc.pid == os.getpgid(proc.pid):
                        os.killpg(proc.pid, signal.SIGTERM)
                    else:
                        proc.terminate()
                except ProcessLookupError:
                    pass
        for proc in procs:
            try:
                proc.wait(timeout=15)
            except subprocess.TimeoutExpired:
                proc.kill()
        keep = os.path.join(q.TESTDIR, "browser-test")
        shutil.rmtree(keep, ignore_errors=True)
        os.makedirs(keep)
        for name in ("socks.jsonl", "qtb-socks.log", "browser1.log",
                     "browser2.log", "stub.out"):
            if os.path.exists(os.path.join(tmp, name)):
                shutil.copy(os.path.join(tmp, name), keep)
        shutil.rmtree(tmp, ignore_errors=True)
    print(json.dumps(result, sort_keys=True))
    return 0 if result["ok"] else 1


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--tb", default="/opt/tbprobe/dist/tor-browser")
    ap.add_argument("--user", default="tbuser")
    ap.add_argument("--timeout", type=float, default=120)
    return asyncio.run(run(ap.parse_args()))


if __name__ == "__main__":
    sys.exit(main())
