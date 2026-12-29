"""In dom0: what qvm-copy in the qube "work" does, through dom0's qrexec.

usage: copy-in.py QUBE FILENAME SIZE
Prints the error number of the answer, or "refused". Exit status 0: the qube
has taken the file, and its checksum is right.
"""
import random
import struct
import subprocess
import sys
import zlib

qube, name, size = sys.argv[1], sys.argv[2].encode() + b"\0", int(sys.argv[3])
data = random.Random(size).randbytes(size)
stream = struct.pack("<2IQ4I", len(name), 0o100644, size, 1, 0, 1, 0) + name + data + bytes(32)
r = subprocess.run(["qrexec-client", "-d", qube, "DEFAULT:QUBESRPC qubes.Filecopy+ work"], input=stream, capture_output=True, timeout=300)
if len(r.stdout) < 16 or r.returncode != 0:
    print("refused", r.returncode, r.stdout[:80], r.stderr[-200:])
    sys.exit(1)
error, _, crc = struct.unpack("<2IQ", r.stdout[:16])
print(error)
sys.exit(error != 0 or crc != zlib.crc32(stream))
