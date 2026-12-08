#!/usr/bin/env python3
# readblocks.py DEV FIRST COUNT: prints "blk header" for each block whose header starts with "run=".
import os, sys
dev, first, count = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
fd = os.open(dev, os.O_RDONLY)
for b in range(first, first + count):
    data = os.pread(fd, 4096, b * 4096)
    if data.startswith(b"run="):
        print(b, data[:64].decode(errors="replace").strip())
