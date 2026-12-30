#!/usr/bin/python3 -I
"""A SOCKS5 server on a unix socket that answers every connection itself.

Stands in for tor in tests. Serves one page for any http:// address (see HOG
for an exception) and writes the user name, the target and the request line of
every connection to the log file. /big is 3 MB. /eat is answered when the file
LOG.eat appears, and then only the last one of those that asked. A host with
a directory LOG.d/HOST gets the files in it by the last part of the path, and
nothing else; with a file "off" there it cannot be reached at all.

A connection that does not begin as SOCKS 5 is a control connection, as Tor
Browser makes them when it is told of a control port: it gets the answers of a
tor in which nothing goes on.
usage: socks.py SOCKET LOG
"""
import asyncio
import os
import sys

PAGE = """<!doctype html><title>Page %s</title><body style="margin:0;background:#123456">
<p style="color:#fff;font:40px sans-serif">%s</p><textarea id=t style="position:absolute;left:0;top:200px;width:600px;height:100px;font-size:30px"></textarea>
<a href="https://target.example.org/a%%20b?x=1&amp;y=2#z" style="position:absolute;left:0;top:330px;width:600px;height:50px;background:#ccc">a link</a>
<div style="height:4000px;background:linear-gradient(#123456,#abcdef)"></div>"""

# for hosts whose name begins with "hog": takes memory until it is stopped
HOG = "<script>const a = []; setInterval(() => { for (let i = 0; i < 16; i++) a.push(new Uint8Array(1 << 20).fill(i + 1)); }, 20)</script>"


askers = 0


async def told_to_eat():
    global askers
    askers += 1
    ticket, file = askers, sys.argv[2] + ".eat"
    while ticket != askers or not os.path.exists(file):
        await asyncio.sleep(0.5)
    os.unlink(file)


def plain(name):
    """a file name that leads nowhere else"""
    return name.strip(b".") != b"" and all(c in b"abcdefghijklmnopqrstuvwxyz0123456789.-" for c in name)


INFO = {"version": "0.0.0-test", "circuit-status": "", "status/bootstrap-phase": 'NOTICE BOOTSTRAP PROGRESS=100 TAG=done SUMMARY="Done"'}


async def control(line, r, w):
    """the commands of Tor Browser 16 to a tor that it has not started itself"""
    while line.strip():
        cmd, *args = line.decode("latin1").split()
        if cmd.upper() == "GETINFO" and all(a in INFO for a in args):
            w.write("".join(f"250-{a}={INFO[a]}\r\n" for a in args).encode() + b"250 OK\r\n")
        elif cmd.upper() == "GETCONF" and [a.upper() for a in args] == ["BRIDGE"]:
            w.write(b"250 Bridge\r\n")
        elif cmd.upper() in ("GETINFO", "GETCONF"):
            w.write(b"552 Unrecognized key\r\n")
        elif cmd.upper() == "PROTOCOLINFO":
            w.write(b'250-PROTOCOLINFO 1\r\n250-AUTH METHODS=NULL\r\n250-VERSION Tor="0.0.0-test"\r\n250 OK\r\n')
        else:
            w.write(b"250 OK\r\n")
        await w.drain()
        line = await r.readline()


def note(line):
    with open(sys.argv[2], "a") as f:
        f.write(line + "\n")


async def through(user, host, port, r, w):
    """By hand only (LOG.d/HOST/through): this host is the real one, reached from here and not through tor."""
    try:
        ur, uw = await asyncio.wait_for(asyncio.open_connection(host, port), 30)
    except (OSError, asyncio.TimeoutError) as e:
        w.write(b"\5\4\0\1\0\0\0\0\0\0")
        return note(f"{user} {host}:{port} UNREACHED {e!r}")
    w.write(b"\5\0\0\1\0\0\0\0\0\0")
    note(f"{user} {host}:{port} THROUGH")
    count = [0, 0]

    async def pump(a, b, i):
        try:
            while data := await a.read(65536):
                count[i] += len(data)
                b.write(data)
                await b.drain()
        except (ConnectionError, OSError):
            pass
        finally:
            b.close()

    await asyncio.gather(pump(r, uw, 0), pump(ur, w, 1))
    note(f"{user} {host}:{port} CLOSED {count[0]} up, {count[1]} down")


async def client(r, w):
    try:
        ver = await r.readexactly(1)
        if ver != b"\5":
            return await control(ver + await r.readline(), r, w)
        methods = await r.readexactly((await r.readexactly(1))[0])
        user = b"-"
        if 2 in methods:
            w.write(b"\5\2")
            _, n = await r.readexactly(2)
            user = await r.readexactly(n)
            await r.readexactly((await r.readexactly(1))[0])
            w.write(b"\1\0")
        else:
            w.write(b"\5\0")
        _, _, _, kind = await r.readexactly(4)
        host = await r.readexactly({1: 4, 4: 16}.get(kind) or (await r.readexactly(1))[0])
        port = int.from_bytes(await r.readexactly(2), "big")
        own = os.path.join(sys.argv[2] + ".d", host.decode("latin1") if plain(host) else "-")
        if os.path.exists(os.path.join(own, "off")):
            w.write(b"\5\5\0\1\0\0\0\0\0\0")
            with open(sys.argv[2], "a") as f:
                f.write(f"{user.decode()} {host.decode('latin1')}:{port} OFF\n")
            return
        if port == 443 and os.path.exists(os.path.join(own, "through")):
            return await through(user.decode(), host.decode(), port, r, w)
        w.write(b"\5\0\0\1\0\0\0\0\0\0")
        head = b""
        if port == 80 and os.path.isdir(own):
            head = await r.readuntil(b"\r\n\r\n")
            name = head.split(b" ")[1].rsplit(b"/", 1)[-1]
            try:
                with open(os.path.join(own, name.decode("latin1") if plain(name) else "-"), "rb") as f:
                    body = f.read()
                w.write(b"HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: %d\r\nConnection: close\r\n\r\n" % len(body) + body)
            except OSError:
                w.write(b"HTTP/1.1 404 No\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        elif port == 80:
            head = await r.readuntil(b"\r\n\r\n")
            body = (PAGE % ((host.decode(),) * 2) + HOG * host.startswith(b"hog")).encode()
            if b"GET /big" in head:
                body = b"x" * 3_000_000
            if b"GET /eat" in head:
                await told_to_eat()
            if b"favicon" in head:
                w.write(b"HTTP/1.1 404 No\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
            else:
                w.write(b"HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: %d\r\nConnection: close\r\n\r\n" % len(body) + body)
        with open(sys.argv[2], "a") as f:
            f.write(f"{user.decode()} {host.decode('latin1')}:{port} {head.split(chr(13).encode())[0].decode()}\n")
        await w.drain()
    except (asyncio.IncompleteReadError, ConnectionError):
        pass
    finally:
        w.close()


async def main():
    if os.path.exists(sys.argv[1]):
        os.unlink(sys.argv[1])
    server = await asyncio.start_unix_server(client, sys.argv[1])
    await server.serve_forever()

asyncio.run(main())
