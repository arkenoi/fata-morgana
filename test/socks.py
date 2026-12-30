#!/usr/bin/python3 -I
"""A SOCKS5 server on a unix socket that answers every connection itself.

Stands in for tor in tests. Serves one page for any http:// address (see HOG
for an exception) and writes the user name, the target and the request line of
every connection to the log file. /big is 3 MB. /eat is answered when the file
LOG.eat appears, and then only the last one of those that asked.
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


async def client(r, w):
    try:
        ver, n = await r.readexactly(2)
        methods = await r.readexactly(n)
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
        w.write(b"\5\0\0\1\0\0\0\0\0\0")
        head = b""
        if port == 80:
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
