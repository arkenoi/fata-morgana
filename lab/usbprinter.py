"""A USB printer without hardware: attached the way Qubes attaches USB devices, through the kernel's vhci_hcd.
usbprinter.py OUTPUT  writes what is printed to the file OUTPUT"""
import socket, struct, sys
out = open(sys.argv[1], 'wb', 0)
a, b = socket.socketpair()
open('/sys/devices/platform/vhci_hcd.0/attach', 'w').write('%d %d %d %d' % (0, b.fileno(), 0x10002, 3))  # port, socket, device, high speed
ID = b'MFG:Lab;MDL:Printer;CMD:PCL;CLS:PRINTER;SN:1234;'
def s(t): t = t.encode('utf-16le'); return bytes([len(t) + 2, 3]) + t
DEV = struct.pack('<BBHBBBBHHHBBBB', 18, 1, 0x200, 0, 0, 0, 64, 0x1d6b, 0x0099, 0x100, 1, 2, 3, 1)
CFG = struct.pack('<BBBBBBBBB', 9, 4, 0, 0, 2, 7, 1, 2, 0) + struct.pack('<BBBBHB', 7, 5, 0x01, 2, 512, 0) + struct.pack('<BBBBHB', 7, 5, 0x82, 2, 512, 0)
CFG = struct.pack('<BBHBBBBB', 9, 2, 9 + len(CFG), 1, 1, 0, 0xc0, 50) + CFG
QUAL = struct.pack('<BBHBBBBBB', 10, 6, 0x200, 0, 0, 0, 64, 1, 0)
def control(setup):
    t, r, v, i, n = struct.unpack('<BBHHH', setup)
    if t == 0x80 and r == 6:
        d = {1: DEV, 2: CFG, 6: QUAL}.get(v >> 8)
        if v >> 8 == 3: d = [bytes([4, 3, 9, 4]), s('Lab'), s('Printer'), s('1234')][v & 255] if v & 255 < 4 else None
        return d and d[:n]
    if t == 0xa1 and r == 0: return (struct.pack('>H', len(ID) + 2) + ID)[:n]
    if t == 0xa1 and r == 1: return b'\x18'
    if t & 0x80: return bytes(n)[:2]
    return b''
def read(n):
    d = b''
    while len(d) < n:
        c = a.recv(n - len(d))
        if not c: sys.exit()
        d += c
    return d
def done(seq, status, n, data=b''): a.sendall(struct.pack('>IIIIIiiiii8x', 3, seq, 0, 0, 0, status, n, 0, 0, 0) + data)
while True:
    h = read(48)
    cmd, seq, _, inward, ep, _, n = struct.unpack('>IIIIIIi', h[:28])
    if cmd == 2: a.sendall(struct.pack('>IIIIIi24x', 4, seq, 0, 0, 0, -104)) ; continue
    data = b'' if inward else read(n)
    if ep == 0:
        d = control(h[40:48])
        if d is None: done(seq, -32, 0)
        elif inward: done(seq, 0, len(d), d)
        else: done(seq, 0, n)
    elif not inward: out.write(data) ; done(seq, 0, n)
    # a read from the printer waits for ever: it has nothing to say
