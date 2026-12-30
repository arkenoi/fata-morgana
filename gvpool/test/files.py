#!/usr/bin/env python3
"""Files copied into a session and sent out of it, without Xen. This program
is the other qube, too, and speaks the format of qubes.Filecopy.

usage: files.py SOCKET GRANTS-DIR OUT-DIR
"""
import errno
import os
import stat
import struct
import sys
import time
import zlib

from fakeproxy import (CONFIGURE, IN_ACK, IN_BEGIN, IN_DATA, IN_REPLY, OUT_ACK, OUT_BEGIN, OUT_DATA, OUT_REPLY, SHMIMAGE, Proxy)

sock, grants, out = sys.argv[1:]
WINDOW, PIECE, LINE = 131072, 16384, 26
failed = 0


def check(name, ok, note=""):
    global failed
    failed += not ok
    print(f"{'ok  ' if ok else 'FAIL'} {name}{f': {note}' if note != '' else ''}", flush=True)


def entry(name, data, mode=stat.S_IFREG | 0o644):
    # the name with its zero byte, as qfile-agent sends it
    return struct.pack("<2IQ4I", len(name) + 1, mode, len(data), 1, 0, 1, 0) + name + b"\0" + data


def copy_in(p, source, stream):
    """what qvm-copy in another qube does; returns error number and "checksum is right\""""
    p.send(IN_BEGIN, source)
    credit, answer = WINDOW, None
    rest = stream
    while answer is None:
        while rest and credit >= PIECE:
            p.send(IN_DATA, rest[:PIECE])
            credit -= len(rest[:PIECE])
            rest = rest[PIECE:]
        m = p.recv(10)
        if m is None:
            raise TimeoutError("no answer")
        if m[0] == IN_ACK:
            credit += struct.unpack("<I", m[1])[0]
        elif m[0] == IN_REPLY:
            answer = m[1]
    error, _, crc = struct.unpack("<2IQ", answer[:16])
    return error, crc == zlib.crc32(stream)


def panel(p):
    """lines of the panel at the lower edge, by its colour"""
    rows, n = p.pixels(), 0
    while n < 5 and rows[p.size[1] - 1 - n * LINE][:3] == b"\x30\x30\x30":
        n += 1
    return n


def lines(p, n, timeout=10):
    end = time.monotonic() + timeout
    while panel(p) != n and time.monotonic() < end:
        p.recv(0.1)
    return panel(p) == n


def send(p, line, reply, hold=False):
    """clicks "Send to qube..." and is the other qube; returns what came"""
    p.click(p.size[0] - 125, p.size[1] - panel(p) * LINE + line * LINE + LINE // 2)
    p.wait(OUT_BEGIN, 5)
    if reply is None:
        p.send(OUT_REPLY)
        return b""
    got, unanswered = b"", 0
    if hold:    # dom0's question is open: no more than the window may come
        while m := p.recv(1.5):
            if m[0] == OUT_DATA:
                got += m[1]
        check("no more than the window without an acknowledgement", len(got) == WINDOW, len(got))
        p.words(OUT_ACK, len(got))
    while not got.endswith(bytes(32)):
        d = p.wait(OUT_DATA, 10)
        got += d
        p.words(OUT_ACK, len(d))
    p.send(OUT_REPLY, reply(got))
    p.send(OUT_REPLY)
    return got


def right(got):
    return struct.pack("<2IQ", 0, 0, zlib.crc32(got))


p = Proxy(sock, grants, os.getpid())
p.activate()
p.wait(SHMIMAGE, 60)
p.settle()
check("no panel at first", panel(p) == 0)

big = os.urandom(1_000_003)
error, crc = copy_in(p, b"work", entry(b"report.pdf", big) + bytes(32))
check("a file comes in", (error, crc) == (0, True), error)
check("the window says so, and offers the download", lines(p, 2))
p.settle(0.3)
p.png(os.path.join(out, "files.png"))
error, _ = copy_in(p, b"work", entry(b"report.pdf", b"other") + bytes(32))
check("a file is not replaced", error == errno.EEXIST, error)
error, _ = copy_in(p, b"work", entry(b"../../x", b"x") + bytes(32))
check("no way out of the folder", error == errno.EILSEQ, error)

# the panel has the newest line where show() puts it; only one has the button
order = [l for l in range(2) if p.pixels()[p.size[1] - (2 - l) * LINE + 5][(p.size[0] - 170) * 4:][:3] == b"\xd0\xd0\xd0"]
check("one of them can be sent", len(order) == 1, order)
download = order[0]
send(p, download, None)
p.settle(0.5)
got = send(p, download, right, hold=True)
head = struct.unpack("<2IQ4I", got[:32])
check("refused once, the file goes out the second time", got[32:43] == b"report.pdf\0" and got[43:-32] == big)
check("as a plain file", (head[0], head[1], head[2]) == (11, stat.S_IFREG | 0o644, len(big)), head[:3])
p.settle(0.5)
row = p.pixels()[p.size[1] - (2 - download) * LINE + 5]
check("it is not offered again", row[(p.size[0] - 170) * 4:][:3] != b"\xd0\xd0\xd0")

p.resize(1000, 600)
p.wait(CONFIGURE, 5)
check("the panel stays at the edge of a resized window", lines(p, 2) and p.size == (1000, 600), p.size)
p.settle(0.5)
p.png(os.path.join(out, "files-small.png"))
for n in (1, 0):
    p.click(p.size[0] - 35, p.size[1] - LINE // 2)
    check(f"Close: {n} left", lines(p, n))
sys.exit(failed > 0)
