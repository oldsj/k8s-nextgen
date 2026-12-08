#!/usr/bin/env python3
# readblocks.py DEV FIRST COUNT: prints "blk header" for each block whose header starts with "run=".
# O_DIRECT so the page cache of the backing device cannot hide what is on disk.
import mmap, os, sys
dev, first, count = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
fd = os.open(dev, os.O_RDONLY | os.O_DIRECT)
buf = mmap.mmap(-1, 4096)
for b in range(first, first + count):
    os.preadv(fd, [buf], b * 4096)
    data = bytes(buf[:64])
    if data.startswith(b"run="):
        print(b, data.decode(errors="replace").strip())
