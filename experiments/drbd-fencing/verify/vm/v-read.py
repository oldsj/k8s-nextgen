#!/usr/bin/env python3
# v-read.py DEV RUN FIRST COUNT: prints "blk node" for each block tagged with RUN (O_DIRECT, bypasses page cache).
import mmap, os, sys
dev, run, first, count = sys.argv[1], sys.argv[2].encode(), int(sys.argv[3]), int(sys.argv[4])
fd = os.open(dev, os.O_RDONLY | os.O_DIRECT); buf = mmap.mmap(-1, 1 << 20); tag = b"v=" + run + b" "
b = first
while b < first + count:
    n = min(256, first + count - b); got = os.preadv(fd, [buf], b * 4096) // 4096
    for i in range(got):
        h = buf[i * 4096:i * 4096 + 80]
        if h.startswith(tag):
            f = dict(x.split(b"=", 1) for x in h.split()[1:3])
            if int(f[b"blk"]) == b + i: print(b + i, f[b"node"].decode())
    b += max(got, 1)
