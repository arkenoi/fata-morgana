import gzip,sys,zlib,base64
d=gzip.open(sys.argv[1]).read(); p=d.split(None,4)[:4]; w,h=int(p[1]),int(p[2]); px=d[-w*h*3:]
y0,y1=h-190,h-20
rows=[bytes(px[(y*w+x)*3+1] for x in range(200,1700)) for y in range(y0,y1)]
raw=b"".join(b"\0"+r for r in rows)
def c(t,b):
    import struct
    return struct.pack(">I",len(b))+t+b+struct.pack(">I",zlib.crc32(t+b))
import struct
print("PNG64 "+sys.argv[1].split("/")[-1]+" "+base64.b64encode(b"\x89PNG\r\n\x1a\n"+c(b"IHDR",struct.pack(">IIBBBBB",1500,y1-y0,8,0,0,0,0))+c(b"IDAT",zlib.compress(raw,9))+c(b"IEND",b"")).decode())
