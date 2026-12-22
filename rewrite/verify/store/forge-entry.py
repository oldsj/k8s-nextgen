#!/usr/bin/env python3
"""Appends one whole, well-formed group to the last segment of a stopped member's log: a normal
entry whose checksum, payload hash and chain are right and whose payload the applier cannot
apply. With a third word "then-valid" a second group follows it: a copy of the log's last
valid normal payload, so that the bad entry is not the log's last normal entry.
Usage: forge-entry.py LOGDIR higher-release|garbage [then-valid]. Standard library only."""
import hashlib, os, struct, sys

def crc32c(data, crc=0):
    crc ^= 0xFFFFFFFF
    for b in data:
        crc ^= b
        for _ in range(8):
            crc = (crc >> 1) ^ (0x82F63B78 if crc & 1 else 0)
    return crc ^ 0xFFFFFFFF

logdir, what = sys.argv[1], sys.argv[2]
seg = os.path.join(logdir, sorted(n for n in os.listdir(logdir) if n.endswith(".seg"))[-1])
data = open(seg, "rb").read()
at, last, valid = 48, None, None
while at < len(data):
    glen, _ = struct.unpack_from("<II", data, at)
    recs, r = data[at + 8:at + 8 + glen], 0
    while r < len(recs):
        blen, typ = struct.unpack_from("<IB", recs, r)
        body = recs[r + 5:r + 5 + blen]
        if typ == 1:
            index, term = struct.unpack_from("<QQ", body, 0)
            last = (index, term, body[49:81])
            if body[16] == 1:
                valid = body[81:]
        elif typ == 6 and last is None:  # the base: the entry before, and its chain
            index, term = struct.unpack_from("<QQ", body, 0)
            last = (index, term, body[16:48])
        r += 5 + blen
    at += 8 + glen
index, term, chain = last
bad = (b"\x01" + struct.pack("<I", 999) + b"an entry of a later release") if what == "higher-release" else b"\x63 not an entry"
payloads = [(what, bad)] + ([("a copy of the last valid payload", valid)] if len(sys.argv) > 3 else [])
size = len(data)
with open(seg, "ab") as f:
    for name, payload in payloads:
        index, kind = index + 1, 1
        ph = hashlib.sha256(payload).digest()
        chain = hashlib.sha256(chain + struct.pack("<QQ", index, term) + bytes([kind]) + ph).digest()
        body = struct.pack("<QQB", index, term, kind) + ph + chain + payload
        recs = struct.pack("<IB", len(body), 1) + body
        head = struct.pack("<I", len(recs))
        group = head + struct.pack("<I", crc32c(head + recs)) + recs
        f.write(group)
        print("appended entry %d/%d (%s, %d bytes) to %s at offset %d" % (index, term, name, len(group), os.path.basename(seg), size))
        size += len(group)
