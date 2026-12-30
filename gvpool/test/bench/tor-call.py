"""Calls qtb.SocksMux in the tor qube, as qrexec does it for a browser's qube.
usage: tor-call.py QUBE"""
import select
import struct
import subprocess
import sys
import time

failed = 0


def check(name, ok, note=""):
    global failed
    failed += not ok
    print(f"{'ok  ' if ok else 'FAIL'} {name}{f': {note}' if note != '' else ''}", flush=True)


class Call:
    def __init__(self, source, arg=""):
        self.p = subprocess.Popen(["qrexec-client", "-d", sys.argv[1], f"user:QUBESRPC qtb.SocksMux+{arg} {source}"],
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0)
        self.buf = b""

    def send(self, data):
        self.p.stdin.write(data)

    def frame(self, sid, typ, data=b""):
        self.send(struct.pack("<IBBH", sid, typ, 0, len(data)) + data)

    def fill(self, timeout):
        if not select.select([self.p.stdout], [], [], timeout)[0]:
            return False
        d = self.p.stdout.read(65536)
        self.buf += d
        return bool(d)

    def take(self, n, timeout=20):
        end = time.monotonic() + timeout
        while len(self.buf) < n and self.fill(max(0, end - time.monotonic())):
            pass
        d, self.buf = self.buf[:n], self.buf[n:]
        return d

    def stream(self, want, timeout=20):
        """what comes for streams until `want` is in it: {stream: bytes}"""
        got, end = {}, time.monotonic() + timeout
        while time.monotonic() < end:
            h = self.take(8, end - time.monotonic())
            if len(h) < 8:
                break
            sid, typ, _, n = struct.unpack("<IBBH", h)
            got[sid] = got.get(sid, b"") + (self.take(n) if typ == 2 else f"<{typ}>".encode() + self.take(n))
            if any(want in v for v in got.values()):
                break
        return got


t = time.monotonic()
a = Call("gvp-backend")
a.send(b"QTBMUX1\n")
check("the call is served", a.take(8) == b"QTBMUX1\n", f"{(time.monotonic() - t) * 1000:.0f} ms")
a.frame(1, 1)
a.frame(1, 2, b"AUTHENTICATE\r\nGETINFO version\r\nGETINFO status/bootstrap-phase\r\n")
got = a.stream(b"bootstrap-phase").get(1, b"")
check("control port", got.startswith(b"250 OK\r\n250-version="), got)
a.frame(2, 1)
a.frame(2, 2, b"\5\1\0" + b"\5\1\0\3\x0bexample.com\1\xbb")
a.frame(3, 1)
a.frame(3, 2, b"\5\1\0" + b"\5\1\0\3\x0a10.137.0.1\0\x50")
got = a.stream(b"<3>")
check("a local address is refused", got.get(3, b"").startswith(b"\5\0\5\1"), got)
check("a site waits for tor", got.get(2, b"\5\0") == b"\5\0" and not a.stream(b"-", 3).get(2), got.get(2))
b = Call("work")
b.send(b"GET / HTTP/1.1\r\n\r\n")
check("no greeting, no service", b.take(9) == b"QTBMUX1\n" and b.p.wait(20) != 0, b.p.returncode)
a.p.stdin.close()
check("the call ends with its caller", a.p.wait(20) == 0, a.p.returncode)
c = Call("work", "again")
c.send(b"QTBMUX1\n")
check("and the next one is served, as a browser's later call", c.take(8) == b"QTBMUX1\n")
c.p.kill()
print(f"{failed} failed")
sys.exit(bool(failed))
