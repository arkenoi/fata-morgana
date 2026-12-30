# a SOCKS5 server on the unix socket that answers every name with the test page
import os, socket, threading
P = "/run/qtb/socks/socks.sock"
page = open("/lab/bench.html", "rb").read()
def one(c):
    def need(n):
        b = b""
        while len(b) < n:
            d = c.recv(n - len(b))
            if not d: raise EOFError
            b += d
        return b
    try:
        v, n = need(2); m = need(n)
        if 2 in m:
            c.sendall(b"\5\2"); _, l = need(2); need(l); l, = need(1); need(l); c.sendall(b"\1\0")
        else: c.sendall(b"\5\0")
        _, _, _, t = need(4)
        need({1: 4, 4: 16}.get(t) or need(1)[0]); need(2)
        c.sendall(b"\5\0\0\1\0\0\0\0\0\0")
        while True:
            h = b""
            while b"\r\n\r\n" not in h:
                d = c.recv(65536)
                if not d: return
                h += d
            path = h.split(b" ")[1]
            body, ty, more = page, b"text/html", b""
            if b"file.bin" in path: body, ty, more = os.urandom(3000000), b"application/octet-stream", b"Content-Disposition: attachment; filename=file.bin\r\n"
            elif path != b"/" and b"bench" not in path: body = b""
            c.sendall(b"HTTP/1.1 200 OK\r\nContent-Type: " + ty + b"\r\n" + more + b"Content-Length: " + str(len(body)).encode() + b"\r\n\r\n" + body)
    except (EOFError, OSError): pass
    finally: c.close()
s = socket.socket(socket.AF_UNIX); s.bind(P); s.listen(64)
while True: threading.Thread(target=one, args=(s.accept()[0],), daemon=True).start()
