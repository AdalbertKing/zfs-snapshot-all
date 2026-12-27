#!/usr/bin/env python3
# growth-ntfs.py -- which files of a Windows guest changed, read from `zfs send -i @a disk@b`
# on stdin (A8, owner 2026-12-27). Used by growth-guard.sh for the text of an alarm.
#
# The stream carries exactly the blocks written between the two snapshots, so nothing is mounted
# and no device of the guest appears on the host. NTFS keeps one record ("FILE", 1 or 4 KiB) for
# each file: name, folder number, size, dates. A block holds several records, also of files nobody
# touched: a file counts only when its own dates fall between the snapshots (<t0> <t1>, epoch; SLACK added).
#
# The input is a guest's data and may be hostile: this runs without privileges, opens nothing,
# and prints only numbers and cleaned text. Removed files are not counted: the freed record keeps
# its old dates. Lines out: "n new changed", "x count ext",
# "d count folder", "f size name", and last "end ok|cut|bad" -- without it the reader died.
import resource
import struct
import sys
from collections import Counter

REC = 312                 # sizeof(dmu_replay_record_t)
MAGIC = 0x2F5BACBAC
EPOCH = 11644473600       # seconds from 1601 (NTFS) to 1970
SLACK = 120               # the guest's clock against the host's
MAXFILES = 200000


def clean(s, n):
    s = ''.join(c if c.isprintable() else '?' for c in s)
    return s if len(s) <= n else s[:n - 1] + '~'


def record(b):
    """One FILE record -> dict, or None when it is not one (damaged, crafted, half written)."""
    b = bytearray(b)
    uo, un = struct.unpack_from('<HH', b, 4)
    if un != len(b) // 512 + 1 or uo + 2 * un > 512:
        return None
    for i in range(1, un):                      # the update sequence proves a whole record
        e = i * 512
        if b[e - 2:e] != b[uo:uo + 2]:
            return None
        b[e - 2:e] = b[uo + 2 * i:uo + 2 * i + 2]
    lsn, seq = struct.unpack_from('<QH', b, 8)
    p, flags = struct.unpack_from('<HH', b, 20)
    base = int.from_bytes(b[32:38], 'little')
    d = dict(num=struct.unpack_from('<I', b, 44)[0], seq=seq, lsn=lsn, used=flags & 1,
             dir=flags & 2, base=base, name=None, parent=0, size=0, times=None)
    space = 9
    while p + 24 <= len(b):
        t, ln = struct.unpack_from('<II', b, p)
        if t == 0xFFFFFFFF:
            break
        if ln < 24 or p + ln > len(b):
            return None
        a = b[p:p + ln]
        p += ln
        if a[8] == 0:
            v = a[struct.unpack_from('<H', a, 20)[0]:]
            if t == 0x10 and len(v) >= 24:
                d['times'] = [x // 10000000 - EPOCH for x in struct.unpack_from('<QQQ', v, 0)]
            elif t == 0x30 and len(v) >= 66 and len(v) >= 66 + 2 * v[64] and (space == 9 or space == 2):
                space = v[65]                   # 2 = the short DOS name: only when nothing else
                d['parent'] = int.from_bytes(v[:6], 'little')
                d['name'] = v[66:66 + 2 * v[64]].decode('utf-16-le', 'replace')
            elif t == 0x80 and a[9] == 0:
                d['size'] = struct.unpack_from('<I', a, 16)[0]
        elif t == 0x80 and a[9] == 0 and len(a) >= 56 and a[16:24] == bytes(8):
            d['size'] = struct.unpack_from('<Q', a, 48)[0]
    return d


class Files:
    def __init__(self, t0, t1):
        self.t0, self.t1 = t0 - SLACK, t1 + SLACK
        self.files, self.dirs, self.full = {}, {}, False

    def block(self, b):
        if b.find(b'FILE') < 0:
            return
        o = 0
        while o + 1024 <= len(b):
            if b[o:o + 4] != b'FILE':
                o += 512
                continue
            size = struct.unpack_from('<I', b, o + 28)[0]
            if size not in (1024, 4096) or o + size > len(b):
                o += 512
                continue
            r = record(b[o:o + size])
            o += size
            if r and r['used'] and not r['base'] and r['name'] and r['times'] and r['num'] >= 24:
                self.add(r)

    def add(self, r):
        if r['dir']:
            old = self.dirs.get(r['num'])
            if (not old or old[2] < r['lsn']) and (old or len(self.dirs) < MAXFILES):
                self.dirs[r['num']] = (r['name'], r['parent'], r['lsn'])
            return
        if not any(self.t0 <= t <= self.t1 for t in r['times'][:3]):
            return
        # A record says nothing of its volume, so this is an estimate: only a second copy of the same
        # number, folder and name (a shadow copy inside the guest) is dropped, the newest stays.
        k = (r['num'], r['parent'], r['name'])
        old = self.files.get(k)
        if old and old['lsn'] >= r['lsn']:
            return
        if not old and len(self.files) >= MAXFILES:
            self.full = True
            return
        self.files[k] = r

    def folder(self, i):
        path = []
        for _ in range(64):
            if i == 5:
                return '/' + '/'.join(reversed(path[-2:]))
            if i not in self.dirs:
                return '.../' + '/'.join(reversed(path[-2:])) if path else None
            name, i, _lsn = self.dirs[i]
            path.append(name)
        return None

    def report(self):
        n, ext, dirs = Counter(), Counter(), Counter()
        for r in self.files.values():
            n['new' if self.t0 <= r['times'][0] <= self.t1 else 'changed'] += 1
            stem, dot, x = r['name'].rpartition('.')
            ext['.' + clean(x.lower(), 19) if dot and stem and x else '-'] += 1
            f = self.folder(r['parent'])
            if f:
                dirs[clean(f, 80)] += 1
        print('n\t%d\t%d' % (n['new'], n['changed']))
        for tag, c in (('x', ext), ('d', dirs)):
            for k, v in sorted(c.items(), key=lambda kv: (-kv[1], kv[0]))[:3]:
                print('%s\t%d\t%s' % (tag, v, k))
        big = sorted(self.files.values(), key=lambda r: (-r['size'], r['name']))
        for r in [r for r in big[:3] if r['size'] >= 1 << 20]:
            print('f\t%d\t%s' % (r['size'], clean(r['name'], 80)))


def stream(src, out):
    """Every data block of the stream to out.block(); 'ok' at its END record, 'cut' without one."""
    def take(n):
        b = src.read(n)
        if len(b) != n:
            raise EOFError
        return b
    first = True
    try:
        while True:
            h = take(REC)
            t, plen = struct.unpack_from('<II', h, 0)
            if first:
                if t != 0 or struct.unpack_from('<Q', h, 8)[0] != MAGIC:
                    return 'bad'
                first = False
            if t == 0:                                          # BEGIN
                n = plen
            elif t == 1:                                        # OBJECT
                n = struct.unpack_from('<I', h, 36)[0] or (struct.unpack_from('<I', h, 28)[0] + 7) & ~7
            elif t == 3:                                        # WRITE
                if h[50]:
                    return 'bad'                                # compressed: never asked for
                n = struct.unpack_from('<Q', h, 32)[0]
            elif t == 5:                                        # END
                return 'ok'
            elif t == 7:                                        # SPILL
                n = struct.unpack_from('<Q', h, 16)[0]
            elif t == 8:                                        # WRITE_EMBEDDED
                n = (struct.unpack_from('<I', h, 52)[0] + 7) & ~7
            elif t in (2, 4):                                   # FREEOBJECTS, FREE
                n = 0
            else:
                return 'bad'
            if n > 1 << 24:
                return 'bad'
            b = take(n) if n else b''
            if t == 3 and struct.unpack_from('<Q', h, 8)[0] == 1:   # object 1: the disk itself
                out.block(b)
    except EOFError:
        return 'bad' if first else 'cut'


def main():
    sys.stdout.reconfigure(encoding='utf-8', errors='replace')
    b'a\0'.decode('utf-16-le')                 # loads the codec: no file can be opened below
    for what, most in ((resource.RLIMIT_AS, 1 << 30), (resource.RLIMIT_CPU, 120),
                       (resource.RLIMIT_NPROC, 0), (resource.RLIMIT_NOFILE, 0)):
        resource.setrlimit(what, (most, most))
    out = Files(int(sys.argv[1]), int(sys.argv[2]))
    end = stream(sys.stdin.buffer, out)
    out.report()
    print('end\t' + ('cut' if end == 'ok' and out.full else end))


if __name__ == '__main__':
    main()
