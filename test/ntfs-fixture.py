#!/usr/bin/env python3
# ntfs-fixture.py -- hand-made NTFS file records for the tests of hostscripts/growth-ntfs.py (A8).
#   image TIME        32 KiB for a zvol: the records below, touched at TIME (epoch)
#   stream TIME KIND  the same as a `zfs send -i` stream; KIND ok | cut | garbage | none | packed, or one
#                     record number twice (B47 F2): moved (two folders) | twovol (two volumes)
# Expected with TIME between the snapshots: new 1, changed 5; .locked 2, .bak 1, .docx 1;
# folders /dane/kat 3, / 1, /dane 1; largest baza.bak 61440 MiB, q?ALARM?.x 2 MiB.
import struct
import sys


def attr(t, v):
    n = (24 + len(v) + 7) & ~7
    return (struct.pack('<IIBBHHHIHBB', t, n, 0, 0, 24, 0, 0, len(v), 24, 0, 0) + v).ljust(n, b'\0')


def big(size):              # a non-resident $DATA: only its size is read
    return (struct.pack('<IIBBHHH', 0x80, 72, 1, 0, 64, 0, 0) + struct.pack('<QQHHI', 0, 0, 64, 0, 0)
            + struct.pack('<QQQ', size, size, size)).ljust(72, b'\0')


def rec(num, name, parent, crt, mt, ct, lsn=100, used=1, isdir=0, size=0, base=0, torn=False):
    ft = [(x + 11644473600) * 10000000 for x in (crt, mt, ct, mt)]
    nm = name.encode('utf-16-le')
    body = attr(0x10, struct.pack('<QQQQ', *ft) + bytes(16))
    body += attr(0x30, struct.pack('<Q', parent | 1 << 48) + bytes(56) + bytes([len(nm) // 2, 1]) + nm)
    body += big(size) if size else attr(0x80, b'x' * 100)
    body += struct.pack('<II', 0xFFFFFFFF, 0)
    b = bytearray(b'FILE' + struct.pack('<HHQHHHHIIQHHI', 48, 3, lsn, 1, 1, 56, used | isdir * 2,
                                        56 + len(body), 1024, base, 9, 0, num))
    b = bytearray((bytes(b).ljust(56, b'\0') + body).ljust(1024, b'\0'))
    b[48:50] = b'\x07\0'
    for i in (1, 2):
        b[48 + 2 * i:50 + 2 * i] = b[i * 512 - 2:i * 512]
        b[i * 512 - 2:i * 512] = b'\x08\0' if torn and i == 2 else b'\x07\0'
    return bytes(b)


def blocks(t):
    o = t - 90 * 86400      # long before the pair
    r = [rec(30, 'dane', 5, o, o, o, isdir=1), rec(31, 'kat', 30, o, o, o, isdir=1),
         rec(40, 'petla', 40, o, o, o, isdir=1),
         rec(100, 'a.docx.LOCKED', 31, o, o, t, lsn=200),     # renamed, its dates put back
         rec(101, 'b.docx.LOCKED', 31, o, o, t),
         rec(102, 'nowy.pdf', 5, t, t, t),
         rec(103, 'stary.txt', 31, o, o, o),                  # a neighbour nobody touched
         rec(104, 'baza.bak', 30, o, t, t, size=60 << 30),
         rec(105, 'zwolniony.txt', 31, o, t, t, used=0),
         rec(106, 'rozdarty.txt', 31, o, t, t, torn=True),
         rec(107, 'dalszy.txt', 31, o, t, t, base=104),
         rec(108, 'q\nALARM\u202e.x', 40, o, t, t, size=2 << 20),
         rec(104, 'baza.bak', 30, o, t, t, lsn=50, size=90 << 30),   # an older copy: dropped
         rec(100, 'a.docx', 31, o, t, t, lsn=150)]            # the same record under its old name: counted
    b = b''.join(r).ljust(32768, b'\0')
    return [b[:16384], b[16384:]]


def head(t, body, plen=0):
    return (struct.pack('<II', t, plen) + body).ljust(312, b'\0')


def main():
    out, t = sys.stdout.buffer, int(sys.argv[2])
    if sys.argv[1] == 'image':
        out.write(b''.join(blocks(t)))
        return
    kind = sys.argv[3]
    if kind == 'garbage':
        out.write(bytes(range(256)) * 400)
        return
    out.write(head(0, struct.pack('<Q', 0x2F5BACBAC)))
    out.write(head(1, struct.pack('<QIIII', 1, 23, 0, 16384, 5)) + bytes(8))         # OBJECT, 5 -> 8 bytes
    out.write(head(4, struct.pack('<QQQ', 1, 0, 16384)))                              # FREE
    data, o = blocks(t), t - 90 * 86400
    if kind == 'moved':
        data = [rec(100, 'old.docx', 30, o, t, t, lsn=100) + rec(100, 'new.locked', 31, o, t, t, lsn=200)]
    if kind == 'twovol':
        data = [rec(100, 'one.docx', 5, o, t, t, lsn=100) + rec(100, 'two.locked', 5, o, t, t, lsn=200)]
    for i, b in enumerate(data):
        if kind == 'none':
            b = bytes(len(b))
        w = bytearray(head(3, struct.pack('<QIIQQ', 1, 23, 0, i * 16384, len(b))))
        w[50] = 15 if kind == 'packed' else 0
        out.write(bytes(w) + b)
    if kind == 'cut':
        out.write(b'\3\0\0\0')
        return
    out.write(head(5, b''))


main()
