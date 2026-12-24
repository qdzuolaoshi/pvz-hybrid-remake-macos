#!/usr/bin/env python3
"""Turn a ReadyToRun x64 assembly (crossgen2, not composite) back into a plain IL-only image for the osx-arm64 runtime.

usage: python3 -I strip_r2r.py <in.dll> <out.dll>
exit code: 0 written; 3 the input is a managed image without ReadyToRun code (nothing written, handle it as before);
           1 refused: something in the image is not what this tool knows (nothing written)

What crossgen2 does to an assembly (dotnet/runtime v10.0.11, src/coreclr/tools/aot/ILCompiler.ReadyToRun, Copied*Node.cs):
it copies the CLI header (clears ILONLY, sets IL_LIBRARY, adds the ManagedNativeHeader directory), the metadata (only the
RVA columns of the MethodDef and FieldRVA tables change), every IL body, the data of every RVA field, the managed resources
and the strong name signature into a new PE file, next to the native code. This tool copies the same parts into a new PE file
of the shape the C# compiler writes for /platform:arm64: PE32+, Machine ARM64, one read-only .text section, no imports, no
relocations, no exports, no entry point. Everything else (x64 code, unwind and GC info, fixups, .data, .reloc, ReadyToRun
header) is left out. Kept as well: the compiler's debug directory entries. Not kept: the Win32 version resource (Windows only).

What the runtime checks for such an image (PEDecoder::CheckILOnly, pedecoder.cpp): only the directories import, resource,
security, basereloc, debug, IAT and CLI header may exist (so EXCEPTION must be gone), and with an import table, relocations or
an entry point it wants the exact mscoree stub; without all three it asks for nothing more. A writable section would make it
copy the whole image into anonymous memory (PEImageLayout::LoadConverted).

.text ends with at least RESERVE unused bytes inside the section's last page, for dll_patch.py.
"""
import os
import struct
import sys

RESERVE = 0x1000
VA, RAW, SECT_ALIGN, FILE_ALIGN = 0x2000, 0x200, 0x2000, 0x200


class Refuse(Exception):
    pass


def need(ok, what):
    if not ok:
        raise Refuse(what)


def align(x, a):
    return (x + a - 1) & -a


def u16(d, o):
    return struct.unpack_from('<H', d, o)[0]


def u32(d, o):
    return struct.unpack_from('<I', d, o)[0]


class Image:
    """PE file with a CLI header: directories, sections, metadata tables that carry RVAs."""

    def __init__(self, d):
        self.d = d
        need(len(d) > 0x200 and d[:2] == b'MZ', 'not a PE file')
        pe = self.pe = u32(d, 0x3c)
        need(d[pe:pe + 4] == b'PE\0\0', 'not a PE file')
        self.machine, nsec, self.stamp = struct.unpack_from('<HHI', d, pe + 4)
        ohs, self.chars = struct.unpack_from('<HH', d, pe + 20)
        o = pe + 24
        self.magic = u16(d, o)
        need(self.magic in (0x10b, 0x20b), 'optional header %x' % self.magic)
        plus = self.magic == 0x20b
        self.entry = u32(d, o + 16)
        self.image_base = struct.unpack_from('<Q', d, o + 24)[0] if plus else u32(d, o + 28)
        self.subsystem, self.dllchars = struct.unpack_from('<HH', d, o + 68)
        at = o + (112 if plus else 96)
        n = u32(d, at - 4)
        need(n == 16, '%d data directories' % n)
        self.dirs = [struct.unpack_from('<II', d, at + 8 * i) for i in range(16)]
        self.secs = []
        for i in range(nsec):
            s = o + ohs + 40 * i
            vs, va, rs, ro = struct.unpack_from('<IIII', d, s + 8)
            self.secs.append((bytes(d[s:s + 8]).rstrip(b'\0').decode('latin1'), vs, va, rs, ro, u32(d, s + 36)))
        need(self.dirs[14][0], 'no CLI header (a native file)')
        c = self.cor = self.off(self.dirs[14][0], 72)
        cb, self.rt_major, self.rt_minor, mdr, mds, self.flags, self.token = struct.unpack_from('<IHHIIII', d, c)
        need(cb == 72, 'CLI header of %d bytes' % cb)
        self.metadata = (mdr, mds)
        self.resources, self.sn, self.cmt, self.vtfix, self.eat, self.mnh = [struct.unpack_from('<II', d, c + 24 + 8 * i) for i in range(6)]
        self.tables()

    def off(self, rva, size=1):
        for _, vs, va, rs, ro, _ in self.secs:
            if va <= rva and rva + size <= va + min(vs, rs):
                need(ro + rva - va + size <= len(self.d), 'section past the end of the file')
                return ro + rva - va
        raise Refuse('RVA %x+%x is in no section' % (rva, size))

    def blob_len(self, p):
        d = self.d
        if d[p] < 0x80:
            return d[p], p + 1
        if d[p] < 0xc0:
            return (d[p] & 0x3f) << 8 | d[p + 1], p + 2
        return (d[p] & 0x1f) << 24 | d[p + 1] << 16 | d[p + 2] << 8 | d[p + 3], p + 4

    def tables(self):
        d = self.d
        md = self.md = self.off(*self.metadata)
        need(d[md:md + 4] == b'BSJB', 'no metadata')
        p = md + 16 + u32(d, md + 12)
        n = u16(d, p + 2)
        p += 4
        self.streams = {}
        for _ in range(n):
            o, z = struct.unpack_from('<II', d, p)
            e = d.index(b'\0', p + 8)
            name = bytes(d[p + 8:e]).decode('latin1')
            need(name not in self.streams and o + z <= self.metadata[1], 'metadata stream ' + name)
            self.streams[name] = (md + o, z)
            p = p + 8 + ((e - p - 8 + 4) & ~3)
        need(set(self.streams) <= {'#~', '#Strings', '#US', '#GUID', '#Blob'} and '#~' in self.streams, 'metadata streams %s' % sorted(self.streams))
        p = self.streams['#~'][0]
        heap = d[p + 6]
        need(heap & ~7 == 0, 'heap sizes %x' % heap)
        valid, = struct.unpack_from('<Q', d, p + 8)
        p += 24
        self.rows = rows = {}
        for i in range(64):
            if valid >> i & 1:
                need(i <= 0x2c, 'metadata table %x' % i)
                rows[i] = u32(d, p)
                p += 4
        S, G, B = (4 if heap & 1 else 2), (4 if heap & 2 else 2), (4 if heap & 4 else 2)

        def T(t):
            return 4 if rows.get(t, 0) > 0xffff else 2

        def C(bits, *ts):
            return 4 if max(rows.get(t, 0) for t in ts) >= 1 << (16 - bits) else 2
        tdr = C(2, 2, 1, 0x1b)
        custom = C(5, 6, 4, 1, 2, 8, 9, 0xa, 0, 0xe, 0x17, 0x14, 0x11, 0x1a, 0x1b, 0x20, 0x23, 0x26, 0x27, 0x28, 0x2a, 0x2c, 0x2b)
        mdr, impl = C(1, 6, 0xa), C(2, 0x26, 0x23, 0x27)
        cols = {0: (2, S, G, G, G), 1: (C(2, 0, 0x1a, 0x23, 1), S, S), 2: (4, S, S, tdr, T(4), T(6)), 3: (T(4),), 4: (2, S, B), 5: (T(6),),
                6: (4, 2, 2, S, B, T(8)), 7: (T(8),), 8: (2, 2, S), 9: (T(2), tdr), 0xa: (C(3, 2, 1, 0x1a, 6, 0x1b), S, B), 0xb: (2, C(2, 4, 8, 0x17), B),
                0xc: (custom, C(3, 6, 0xa), B), 0xd: (C(1, 4, 8), B), 0xe: (2, C(2, 2, 6, 0x20), B), 0xf: (2, 4, T(2)), 0x10: (4, T(4)), 0x11: (B,),
                0x12: (T(2), T(0x14)), 0x13: (T(0x14),), 0x14: (2, S, tdr), 0x15: (T(2), T(0x17)), 0x16: (T(0x17),), 0x17: (2, S, B), 0x18: (2, T(6), C(1, 0x14, 0x17)),
                0x19: (T(2), mdr, mdr), 0x1a: (S,), 0x1b: (B,), 0x1c: (2, C(1, 4, 6), S, T(0x1a)), 0x1d: (4, T(4)), 0x20: (4, 2, 2, 2, 2, 4, B, S, S),
                0x23: (2, 2, 2, 2, 4, B, S, S, B), 0x26: (4, S, B), 0x27: (4, 4, S, S, impl), 0x28: (4, 4, S, impl), 0x29: (T(2), T(2)),
                0x2a: (2, 2, C(1, 2, 6), S), 0x2b: (mdr, B), 0x2c: (T(0x2a), tdr)}
        self.layout = {}                                       # table: file offset of the first row, row size, struct format
        for t in sorted(rows):
            need(t in cols, 'metadata table %x' % t)
            fmt = '<' + ''.join({2: 'H', 4: 'I'}[c] for c in cols[t])
            self.layout[t] = (p, struct.calcsize(fmt), fmt)
            p += struct.calcsize(fmt) * rows[t]
        s = self.streams['#~']
        need(p <= s[0] + s[1] and s[0] + s[1] - p < 8, 'metadata tables end %d bytes before the stream' % (s[0] + s[1] - p))

    def table(self, t):
        if t not in self.layout:
            return
        p, z, fmt = self.layout[t]
        for i in range(self.rows[t]):
            yield (i + 1,) + struct.unpack_from(fmt, self.d, p + z * i)

    def body(self, rva):
        """an IL body as ECMA-335 II.25.4 lays it out: header, code, exception clauses"""
        d, o = self.d, self.off(rva)
        kind = d[o] & 3
        if kind == 2:
            size = 1 + (d[o] >> 2)
        else:
            need(kind == 3 and rva % 4 == 0, 'IL body at %x: header %02x' % (rva, d[o]))
            flags, stack, code, sig = struct.unpack_from('<HHII', d, self.off(rva, 12))
            need(flags >> 12 == 3 and flags & 0xfe0 == 0 and code and (sig == 0 or sig >> 24 == 0x11), 'IL body at %x: header' % rva)
            size, more = 12 + code, flags & 8
            while more:
                size = align(size, 4)
                h = u32(d, self.off(rva + size, 4))
                k, n = h & 0xff, h >> 8 if h & 0x40 else h >> 8 & 0xff
                need(k & 0x3f == 1, 'IL body at %x: section kind %x' % (rva, k))
                clause = 24 if k & 0x40 else 12
                need(n % clause in (0, 4) and n >= clause, 'IL body at %x: %d bytes of clauses' % (rva, n))
                size += 4 + n // clause * clause
                more = k & 0x80
        o = self.off(rva, size)
        return bytes(d[o:o + size])

    def field_size(self, field):
        """size and alignment of the data behind an RVA field: a primitive, or a struct with a declared size"""
        p, z, fmt = self.layout[4]
        need(0 < field <= self.rows[4], 'field %x' % field)
        n, b = self.blob_len(self.streams['#Blob'][0] + struct.unpack_from(fmt, self.d, p + z * (field - 1))[2])
        d, end = self.d, b + n
        need(d[b] == 6, 'field %x: signature' % field)
        b += 1
        while d[b] in (0x1f, 0x20):                            # modifiers
            b = self.blob_len(b + 1)[1]
        e = d[b]
        prim = {2: 1, 3: 2, 4: 1, 5: 1, 6: 2, 7: 2, 8: 4, 9: 4, 10: 8, 11: 8, 12: 4, 13: 8}
        if e in prim:
            need(b + 1 == end, 'field %x: signature' % field)
            return prim[e], prim[e]
        need(e == 0x11, 'field %x: RVA data of element type %x' % (field, e))
        v, b = self.blob_len(b + 1)
        need(v & 3 == 0 and b == end, 'field %x: RVA data of a type from elsewhere' % field)
        need(v >> 2 in self.sizes, 'field %x: RVA data of a struct without a declared size' % field)
        return self.sizes[v >> 2]


def check_r2r(a):
    """is it exactly the kind of image crossgen2 makes from one IL assembly?"""
    d = a.d
    need(a.magic == 0x20b and a.machine == 0x8664, 'ReadyToRun image for machine %04x' % a.machine)
    need(a.flags in (4, 12), 'CLI header flags %x' % a.flags)
    need(a.token == 0 and a.entry == 0, 'an entry point')
    need(a.chars & 0x2002 == 0x2002, 'not a DLL')
    need(not any(a.cmt + a.vtfix + a.eat), 'code manager table, vtable fixups or export jumps')
    need({i for i in range(16) if a.dirs[i][0]} <= {2, 3, 5, 6, 14}, 'data directories %s' % [i for i in range(16) if a.dirs[i][0]])
    need([s[0] for s in a.secs] == ['.text', '.data', '.reloc'], 'sections %s' % [s[0] for s in a.secs])
    h = a.off(*a.mnh)
    sig, major, minor, flags, n = struct.unpack_from('<4sHHII', d, h)
    need(sig == b'RTR\0' and major == 16, 'native header %r %d.%d' % (sig, major, minor))
    # allowed: platform neutral source, skip type validation, partial, unshared P/Invoke stubs, larger version bubble.
    # Not: embedded MSIL, component of a composite image, unrelated code.
    need(flags & ~0x4f == 0, 'ReadyToRun flags %x' % flags)
    kinds = [u32(d, h + 16 + 12 * i) for i in range(n)]
    need(a.mnh[1] == 16 + 12 * n and all(100 <= k <= 123 and k not in (115, 116) for k in kinds), 'ReadyToRun sections %s' % kinds)
    return minor, flags


def convert(src):
    a = Image(src)
    if not a.mnh[0]:
        need(a.flags & 1, 'neither ILONLY nor a native header (flags %x)' % a.flags)
        return None, 'no ReadyToRun code'
    minor, r2r = check_r2r(a)
    a.sizes = {t: (size, pack or 1) for _, pack, size, t in a.table(0xf)}
    out = bytearray(72)                                        # the CLI header comes first

    def put(data, alignment):
        out.extend(bytes(align(len(out), alignment) - len(out)))
        out.extend(data)
        return VA + len(out) - len(data)

    # IL bodies in the order of the methods
    moved, methods, bodies = {}, [], 0
    for m, rva, impl, flags, *_ in a.table(6):
        if rva:
            need(impl & 7 == 0 and not flags & 0x2400, 'method %x: IL address, flags %x %x' % (m, impl, flags))   # IL; not abstract or P/Invoke
            bodies += rva not in moved
            if rva not in moved:
                moved[rva] = put(a.body(rva), 4)
        else:
            need(impl & 0x1003 or flags & 0x2400, 'method %x has no IL body (stripped?)' % m)     # runtime, internal call, abstract, P/Invoke
        methods.append(moved[rva] if rva else 0)
    # data of RVA fields; fields at one address share it
    want = {}
    for _, rva, field in a.table(0x1d):
        size, pack = a.field_size(field)
        s, k = want.get(rva, (0, 8))
        want[rva] = (max(s, size), max(k, pack))
    data = {}
    for rva in sorted(want):
        size, pack = want[rva]
        need(size and pack in (8, 16, 32, 64, 128), 'RVA data at %x: size %d, alignment %d' % (rva, size, pack))
        o = a.off(rva, size)
        data[rva] = put(src[o:o + size], pack)
    fields = [data[rva] for _, rva, _ in a.table(0x1d)]
    # metadata with the new addresses
    md = bytearray(src[a.md:a.md + a.metadata[1]])
    for t, column in ((6, methods), (0x1d, fields)):
        if t in a.layout:
            p, z, _ = a.layout[t]
            for i, rva in enumerate(column):
                struct.pack_into('<I', md, p - a.md + z * i, rva)
    md_rva = put(md, 16)
    res = sn = (0, 0)
    if a.resources[1]:
        o = a.off(*a.resources)
        res = (put(src[o:o + a.resources[1]], 8), a.resources[1])
    if a.sn[1]:
        o = a.off(*a.sn)
        sn = (put(src[o:o + a.sn[1]], 8), a.sn[1])
    need(bool(a.flags & 8) == bool(sn[1]), 'strong name flag and signature do not match')
    # the compiler's debug entries (CodeView, embedded PDB, PDB checksum, reproducible); crossgen2's own are dropped
    entries = []
    if a.dirs[6][1]:
        need(a.dirs[6][1] % 28 == 0, 'debug directory')
        o = a.off(*a.dirs[6])
        for i in range(a.dirs[6][1] // 28):
            c, stamp, major, minor_, kind, size, rva, _ = struct.unpack_from('<IIHHIIII', src, o + 28 * i)
            if kind in (2, 16, 17, 19):
                q = a.off(rva, size) if size else 0
                entries.append((c, stamp, major, minor_, kind, size, put(src[q:q + size], 4) if size else 0))
    dbg = (0, 0)
    if entries:
        table = b''.join(struct.pack('<IIHHIIII', *e, e[6] - VA + RAW if e[5] else 0) for e in entries)
        dbg = (put(table, 4), len(table))
    struct.pack_into('<IHHIIII', out, 0, 72, a.rt_major, a.rt_minor, md_rva, len(md), a.flags & ~4 | 1, 0)
    struct.pack_into('<IIII', out, 24, *res, *sn)

    room = align(len(out), SECT_ALIGN) - len(out)              # raw data may fill the last page of the section, not more
    if room < RESERVE:
        out.extend(bytes(room))
        room = SECT_ALIGN
    vsize = len(out)
    if room == SECT_ALIGN:                                     # keep the section's virtual size inside the page we fill
        out.extend(bytes(4))
        vsize = len(out)
    out.extend(bytes(align(len(out), SECT_ALIGN) - len(out)))
    dirs = [(0, 0)] * 16
    dirs[6], dirs[14] = dbg, (VA, 72)
    head = bytearray(RAW)
    head[:64] = struct.pack('<2s58xI', b'MZ', 0x80)
    opt = struct.pack('<HBBIIIII', 0x20b, 48, 0, len(out), 0, 0, 0, VA)
    opt += struct.pack('<QIIHHHHHHIIIIHHQQQQII', a.image_base, SECT_ALIGN, FILE_ALIGN, 4, 0, 0, 0, 4, 0, 0, VA + len(out), RAW, 0,
                       a.subsystem, 0x8540, 0x400000, 0x4000, 0x100000, 0x2000, 0, 16)
    opt += b''.join(struct.pack('<II', *x) for x in dirs)
    nt = b'PE\0\0' + struct.pack('<HHIIIHH', 0xAA64, 1, a.stamp, 0, 0, len(opt), a.chars) + opt
    nt += struct.pack('<8sIIIIIIHHI', b'.text', vsize, VA, len(out), RAW, 0, 0, 0, 0, 0x60000020)
    head[0x80:0x80 + len(nt)] = nt
    need(len(head) == RAW, 'headers do not fit')
    note = '%d methods, %d IL bodies, %d RVA fields; ReadyToRun 16.%d flags %x; %d -> %d bytes, %d free in .text' % (
        len(methods), bodies, len(fields), minor, r2r, len(src), RAW + len(out), len(out) - vsize)
    return bytes(head) + bytes(out), note


def main():
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    src, dst = sys.argv[1:]
    name = os.path.basename(src)
    with open(src, 'rb') as f:
        data = f.read()
    try:
        out, note = convert(data)
    except (Refuse, struct.error, IndexError, ValueError) as e:
        print('strip_r2r: refused %s: %s' % (name, e or type(e).__name__), file=sys.stderr)
        sys.exit(1)
    if out is None:
        print('strip_r2r: %s: %s' % (name, note))
        sys.exit(3)
    tmp = dst + '.tmp'
    with open(tmp, 'wb') as f:
        f.write(out)
    os.replace(tmp, dst)
    print('strip_r2r: %s: %s' % (name, note))


if __name__ == '__main__':
    main()
