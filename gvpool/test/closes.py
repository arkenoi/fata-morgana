"""lab: does CLOSE right after the first picture get lost?  closes.py SOCKET GRANTS SETTLE"""
import sys, time
from fakeproxy import CLOSE, SHMIMAGE, Closed, Proxy
sock, grants, quiet = sys.argv[1], sys.argv[2], float(sys.argv[3])
def gone(p, t):
    end = time.monotonic() + t
    try:
        while time.monotonic() < end: p.recv(0.5)
    except (Closed, BrokenPipeError, ConnectionResetError): return True
    return False
out = []
for n in range(8):
    p = Proxy(sock, grants, 50 + n); p.activate(safer=n % 2 == 1); p.wait(SHMIMAGE, 120); p.settle(quiet, 20)
    k = 1; p.send(CLOSE)
    while not gone(p, 6) and k < 5: k += 1; p.send(CLOSE)
    out.append(f"{'safer' if n % 2 else 'plain'}:{k}"); p.close()
print("LAB closes", quiet, *out, flush=True)
