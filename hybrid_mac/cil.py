# Minimal reader of .NET assemblies (ECMA-335 metadata and IL); needs no .NET SDK.
# usage: python3 -I cil.py <dll> types <regex> | members <type regex> | dis <Type::Method regex> | xref <regex>
# Also the base of dll_patch.py.
import struct, sys, re, pickle, os
OPS = {}
def _o(s):
    for l in s.strip().splitlines():
        c, n, a = l.split()
        OPS[int(c, 16)] = (n, a)
_o('''00 nop -
01 break -
02 ldarg.0 -
03 ldarg.1 -
04 ldarg.2 -
05 ldarg.3 -
06 ldloc.0 -
07 ldloc.1 -
08 ldloc.2 -
09 ldloc.3 -
0a stloc.0 -
0b stloc.1 -
0c stloc.2 -
0d stloc.3 -
0e ldarg.s B
0f ldarga.s B
10 starg.s B
11 ldloc.s B
12 ldloca.s B
13 stloc.s B
14 ldnull -
15 ldc.i4.m1 -
16 ldc.i4.0 -
17 ldc.i4.1 -
18 ldc.i4.2 -
19 ldc.i4.3 -
1a ldc.i4.4 -
1b ldc.i4.5 -
1c ldc.i4.6 -
1d ldc.i4.7 -
1e ldc.i4.8 -
1f ldc.i4.s b
20 ldc.i4 i
21 ldc.i8 q
22 ldc.r4 f
23 ldc.r8 d
25 dup -
26 pop -
27 jmp T
28 call T
29 calli T
2a ret -
2b br.s j
2c brfalse.s j
2d brtrue.s j
2e beq.s j
2f bge.s j
30 bgt.s j
31 ble.s j
32 blt.s j
33 bne.un.s j
34 bge.un.s j
35 bgt.un.s j
36 ble.un.s j
37 blt.un.s j
38 br J
39 brfalse J
3a brtrue J
3b beq J
3c bge J
3d bgt J
3e ble J
3f blt J
40 bne.un J
41 bge.un J
42 bgt.un J
43 ble.un J
44 blt.un J
45 switch S
46 ldind.i1 -
47 ldind.u1 -
48 ldind.i2 -
49 ldind.u2 -
4a ldind.i4 -
4b ldind.u4 -
4c ldind.i8 -
4d ldind.i -
4e ldind.r4 -
4f ldind.r8 -
50 ldind.ref -
51 stind.ref -
52 stind.i1 -
53 stind.i2 -
54 stind.i4 -
55 stind.i8 -
56 stind.r4 -
57 stind.r8 -
58 add -
59 sub -
5a mul -
5b div -
5c div.un -
5d rem -
5e rem.un -
5f and -
60 or -
61 xor -
62 shl -
63 shr -
64 shr.un -
65 neg -
66 not -
67 conv.i1 -
68 conv.i2 -
69 conv.i4 -
6a conv.i8 -
6b conv.r4 -
6c conv.r8 -
6d conv.u4 -
6e conv.u8 -
6f callvirt T
70 cpobj T
71 ldobj T
72 ldstr U
73 newobj T
74 castclass T
75 isinst T
76 conv.r.un -
79 unbox T
7a throw -
7b ldfld T
7c ldflda T
7d stfld T
7e ldsfld T
7f ldsflda T
80 stsfld T
81 stobj T
82 conv.ovf.i1.un -
83 conv.ovf.i2.un -
84 conv.ovf.i4.un -
85 conv.ovf.i8.un -
86 conv.ovf.u1.un -
87 conv.ovf.u2.un -
88 conv.ovf.u4.un -
89 conv.ovf.u8.un -
8a conv.ovf.i.un -
8b conv.ovf.u.un -
8c box T
8d newarr T
8e ldlen -
8f ldelema T
90 ldelem.i1 -
91 ldelem.u1 -
92 ldelem.i2 -
93 ldelem.u2 -
94 ldelem.i4 -
95 ldelem.u4 -
96 ldelem.i8 -
97 ldelem.i -
98 ldelem.r4 -
99 ldelem.r8 -
9a ldelem.ref -
9b stelem.i -
9c stelem.i1 -
9d stelem.i2 -
9e stelem.i4 -
9f stelem.i8 -
a0 stelem.r4 -
a1 stelem.r8 -
a2 stelem.ref -
a3 ldelem T
a4 stelem T
a5 unbox.any T
b3 conv.ovf.i1 -
b4 conv.ovf.u1 -
b5 conv.ovf.i2 -
b6 conv.ovf.u2 -
b7 conv.ovf.i4 -
b8 conv.ovf.u4 -
b9 conv.ovf.i8 -
ba conv.ovf.u8 -
c2 refanyval T
c3 ckfinite -
c6 mkrefany T
d0 ldtoken T
d1 conv.u2 -
d2 conv.u1 -
d3 conv.i -
d4 conv.ovf.i -
d5 conv.ovf.u -
d6 add.ovf -
d7 add.ovf.un -
d8 mul.ovf -
d9 mul.ovf.un -
da sub.ovf -
db sub.ovf.un -
dc endfinally -
dd leave J
de leave.s j
df stind.i -
e0 conv.u -
fe00 arglist -
fe01 ceq -
fe02 cgt -
fe03 cgt.un -
fe04 clt -
fe05 clt.un -
fe06 ldftn T
fe07 ldvirtftn T
fe09 ldarg H
fe0a ldarga H
fe0b starg H
fe0c ldloc H
fe0d ldloca H
fe0e stloc H
fe0f localloc -
fe11 endfilter -
fe12 unaligned. B
fe13 volatile. -
fe14 tail. -
fe15 initobj T
fe16 constrained. T
fe17 cpblk -
fe18 initblk -
fe19 no. B
fe1a rethrow -
fe1c sizeof T
fe1d refanytype -
fe1e readonly. -''')
class Asm:
    def __init__(s, path):
        d = s.d = open(path, 'rb').read()
        pe = struct.unpack_from('<I', d, 0x3c)[0]
        nsec, = struct.unpack_from('<H', d, pe+6); oh, = struct.unpack_from('<H', d, pe+20)
        magic, = struct.unpack_from('<H', d, pe+24); dd = pe+24+(96 if magic == 0x10b else 112)
        so = pe+24+oh; s.secs = []
        for i in range(nsec):
            vs, va, rs, ro = struct.unpack_from('<IIII', d, so+40*i+8); s.secs.append((va, max(vs, rs), ro))
        clr = s.off(struct.unpack_from('<I', d, dd+14*8)[0])
        md = s.md = s.off(struct.unpack_from('<I', d, clr+8)[0])
        assert d[md:md+4] == b'BSJB'
        vl, = struct.unpack_from('<I', d, md+12); p = md+16+vl; ns, = struct.unpack_from('<H', d, p+2); p += 4
        st = {}
        for _ in range(ns):
            o, z = struct.unpack_from('<II', d, p); p += 8; e = d.index(b'\0', p); nm = d[p:e].decode(); p = p+((e-p+4) & ~3)
            st[nm] = (md+o, z)
        s.st = st; s.strs = st['#Strings'][0]; s.us = st['#US'][0]; s.blob = st['#Blob'][0]
        s.tables()
    def off(s, rva):
        for va, sz, ro in s.secs:
            if va <= rva < va+sz: return rva-va+ro
        raise ValueError(hex(rva))
    def S(s, i):
        e = s.d.index(b'\0', s.strs+i); return s.d[s.strs+i:e].decode('utf8', 'replace')
    def cint(s, p):
        b = s.d[p]
        if b < 0x80: return b, p+1
        if b < 0xc0: return ((b & 0x3f) << 8)|s.d[p+1], p+2
        return ((b & 0x1f) << 24)|(s.d[p+1] << 16)|(s.d[p+2] << 8)|s.d[p+3], p+4
    def B(s, i):
        n, p = s.cint(s.blob+i); return s.d[p:p+n]
    def U(s, i):
        n, p = s.cint(s.us+i); return s.d[p:p+n-1].decode('utf-16le', 'replace')
    def tables(s):
        d = s.d; p = s.st['#~'][0]; hs = d[p+6]; valid, = struct.unpack_from('<Q', d, p+8); p += 24
        rows = {}
        for i in range(64):
            if valid >> i & 1: rows[i], = struct.unpack_from('<I', d, p); p += 4
        R = lambda t: rows.get(t, 0)
        szS = 4 if hs & 1 else 2; szG = 4 if hs & 2 else 2; szB = 4 if hs & 4 else 2
        T = lambda t: 4 if R(t) > 0xffff else 2
        def C(bits, *ts): return 4 if max(R(t) for t in ts) >= (1 << (16-bits)) else 2
        TDR = ('C', 2, (2, 1, 0x1b)); HC = ('C', 2, (4, 8, 0x17)); HCA = ('C', 5, (6, 4, 1, 2, 8, 9, 0xa, 0, 0xe, 0x17, 0x14, 0x11, 0x1a, 0x1b, 0x20, 0x23, 0x26, 0x27, 0x28, 0x2a, 0x2c, 0x2b))
        HFM = ('C', 1, (4, 8)); HDS = ('C', 2, (2, 6, 0x20)); MRP = ('C', 3, (2, 1, 0x1a, 6, 0x1b)); HSm = ('C', 1, (0x14, 0x17))
        MDR = ('C', 1, (6, 0xa)); MF = ('C', 1, (4, 6)); IMP = ('C', 2, (0x26, 0x23, 0x27)); CAT = ('C', 3, (6, 0xa)); RS = ('C', 2, (0, 0x1a, 0x23, 1)); TMD = ('C', 1, (2, 6))
        sch = {0: [2, 'S', 'G', 'G', 'G'], 1: [RS, 'S', 'S'], 2: [4, 'S', 'S', TDR, ('T', 4), ('T', 6)], 3: [('T', 4)], 4: [2, 'S', 'B'], 5: [('T', 6)],
               6: [4, 2, 2, 'S', 'B', ('T', 8)], 7: [('T', 8)], 8: [2, 2, 'S'], 9: [('T', 2), TDR], 0xa: [MRP, 'S', 'B'], 0xb: [2, HC, 'B'], 0xc: [HCA, CAT, 'B'],
               0xd: [HFM, 'B'], 0xe: [2, HDS, 'B'], 0xf: [2, 4, ('T', 2)], 0x10: [4, ('T', 4)], 0x11: ['B'], 0x12: [('T', 2), ('T', 0x14)], 0x13: [('T', 0x14)], 0x14: [2, 'S', TDR],
               0x15: [('T', 2), ('T', 0x17)], 0x16: [('T', 0x17)], 0x17: [2, 'S', 'B'], 0x18: [2, ('T', 6), HSm], 0x19: [('T', 2), MDR, MDR], 0x1a: ['S'], 0x1b: ['B'],
               0x1c: [2, MF, 'S', ('T', 0x1a)], 0x1d: [4, ('T', 4)], 0x20: [4, 2, 2, 2, 2, 4, 'B', 'S', 'S'], 0x23: [2, 2, 2, 2, 4, 'B', 'S', 'S', 'B'],
               0x26: [4, 'S', 'B'], 0x27: [4, 4, 'S', 'S', IMP], 0x28: [4, 4, 'S', IMP], 0x29: [('T', 2), ('T', 2)], 0x2a: [2, 2, TMD, 'S'], 0x2b: [MDR, 'B'], 0x2c: [('T', 0x2a), TDR]}
        s.t = {}; s.at = {}   # table rows; file offset of the first row and row size
        for t in sorted(rows):
            cols = []
            for c in sch[t]:
                if isinstance(c, int): cols.append(c)
                elif c == 'S': cols.append(szS)
                elif c == 'G': cols.append(szG)
                elif c == 'B': cols.append(szB)
                elif c[0] == 'T': cols.append(T(c[1]))
                else: cols.append(C(c[1], *c[2]))
            f = '<'+''.join({2: 'H', 4: 'I'}[c] for c in cols); z = struct.calcsize(f)
            s.t[t] = [None]+[struct.unpack_from(f, d, p+z*i) for i in range(rows[t])]; s.at[t] = (p, z); p += z*rows[t]
        G = lambda t: s.t.get(t, [None])
        s.td = G(2); s.enc = {}
        for r in G(0x29)[1:]: s.enc[r[0]] = r[1]
        s.fown = [0]*(len(G(4))+1); s.mown = [0]*(len(G(6))+1)
        for i in range(1, len(s.td)):
            r = s.td[i]; n = s.td[i+1] if i+1 < len(s.td) else None
            for f_ in range(r[4], n[4] if n else len(G(4))): s.fown[f_] = i
            for m in range(r[5], n[5] if n else len(G(6))): s.mown[m] = i
        s._tn = {}
    def tname(s, i):
        if i in s._tn: return s._tn[i]
        r = s.td[i]; n = s.S(r[1]); ns = s.S(r[2])
        if i in s.enc: n = s.tname(s.enc[i])+'/'+n
        elif ns: n = ns+'.'+n
        s._tn[i] = n; return n
    def tdr(s, v): return s.tok([2, 1, 0x1b][v & 3] << 24|v >> 2)
    ET = {1: 'void', 2: 'bool', 3: 'char', 4: 'sbyte', 5: 'byte', 6: 'short', 7: 'ushort', 8: 'int', 9: 'uint', 10: 'long', 11: 'ulong', 12: 'float', 13: 'double', 14: 'string', 0x16: 'typedref', 0x18: 'nint', 0x19: 'nuint', 0x1c: 'object'}
    def sig(s, b, p):
        def ci(p):
            x = b[p]
            if x < 0x80: return x, p+1
            if x < 0xc0: return ((x & 0x3f) << 8)|b[p+1], p+2
            return ((x & 0x1f) << 24)|(b[p+1] << 16)|(b[p+2] << 8)|b[p+3], p+4
        e = b[p]; p += 1
        if e in s.ET: return s.ET[e], p
        if e in (0x11, 0x12): v, p = ci(p); return s.tdr(v).split('.')[-1], p
        if e == 0x10: t, p = s.sig(b, p); return 'ref '+t, p
        if e == 0xf: t, p = s.sig(b, p); return t+'*', p
        if e == 0x1d: t, p = s.sig(b, p); return t+'[]', p
        if e == 0x13: v, p = ci(p); return '!%d' % v, p
        if e == 0x1e: v, p = ci(p); return '!!%d' % v, p
        if e == 0x15:
            t, p = s.sig(b, p); n, p = ci(p); a = []
            for _ in range(n): x, p = s.sig(b, p); a.append(x)
            return t+'<'+','.join(a)+'>', p
        if e == 0x14:
            t, p = s.sig(b, p); r, p = ci(p); n, p = ci(p)
            for _ in range(n): _, p = ci(p)
            n, p = ci(p)
            for _ in range(n): _, p = ci(p)
            return t+'['+','*(r-1)+']', p
        if e in (0x1f, 0x20): v, p = ci(p); return s.sig(b, p)
        if e == 0x45: return s.sig(b, p)
        if e == 0x41: return s.sig(b, p)
        if e == 0x1b: return 'fnptr', p
        return '?%x' % e, p
    def msig(s, b):
        p = 0; cc = b[0]; p = 1
        if cc & 0x10: p += 1
        n = b[p]; p += 1
        try:
            r, p = s.sig(b, p); a = []
            for _ in range(n): x, p = s.sig(b, p); a.append(x)
            return r, a
        except Exception as e: return '?', ['?']
    def tok(s, t, full=True):
        k, i = t >> 24, t & 0xffffff
        try:
            if k == 1: r = s.t[1][i]; ns = s.S(r[2]); return (ns+'.' if ns else '')+s.S(r[1])
            if k == 2: return s.tname(i)
            if k == 0x1b: return s.sig(s.B(s.t[0x1b][i][0]), 0)[0]
            if k == 4:
                r = s.t[4][i]; return s.tname(s.fown[i])+'::'+s.S(r[1])
            if k == 6:
                r = s.t[6][i]; return s.tname(s.mown[i])+'::'+s.S(r[3])+'('+','.join(s.msig(s.B(r[4]))[1])+')'
            if k == 0xa:
                c, n, b = s.t[0xa][i]; b = s.B(b); par = s.tok([2, 1, 0x1a, 6, 0x1b][c & 7] << 24|c >> 3)
                if b[0] == 6: return par+'::'+s.S(n)
                return par+'::'+s.S(n)+'('+','.join(s.msig(b)[1])+')'
            if k == 0x2b:
                m, b = s.t[0x2b][i]; return s.tok([6, 0xa][m & 1] << 24|m >> 1)+'<inst>'
            if k == 0x70: return repr(s.U(i))
            if k == 0x11: return 'sig'
        except Exception as e: return '<%x:%s>' % (t, e)
        return '<%x>' % t
    def body(s, m):
        r = s.t[6][m]
        if not r[0]: return None
        o = s.off(r[0]); h = s.d[o]
        if h & 3 == 2: return s.d[o+1:o+1+(h >> 2)]
        fl, ms, cs, lt = struct.unpack_from('<HHII', s.d, o); return s.d[o+12:o+12+cs]
    def ins(s, c):
        p = 0; n = len(c)
        while p < n:
            q = p; op = c[p]; p += 1
            if op == 0xfe: op = 0xfe00|c[p]; p += 1
            nm, a = OPS.get(op, ('?%x' % op, '-')); v = None
            if a == 'B': v = c[p]; p += 1
            elif a == 'b': v, = struct.unpack_from('<b', c, p); p += 1
            elif a == 'H': v, = struct.unpack_from('<H', c, p); p += 2
            elif a == 'i': v, = struct.unpack_from('<i', c, p); p += 4
            elif a == 'q': v, = struct.unpack_from('<q', c, p); p += 8
            elif a == 'f': v, = struct.unpack_from('<f', c, p); p += 4
            elif a == 'd': v, = struct.unpack_from('<d', c, p); p += 8
            elif a in 'TU': v, = struct.unpack_from('<I', c, p); p += 4
            elif a == 'j': v, = struct.unpack_from('<b', c, p); p += 1; v += p
            elif a == 'J': v, = struct.unpack_from('<i', c, p); p += 4; v += p
            elif a == 'S':
                k, = struct.unpack_from('<I', c, p); p += 4; v = struct.unpack_from('<%di' % k, c, p); p += 4*k; v = [x+p for x in v]
            yield q, nm, a, v
    def pnames(s, m):
        r = s.t[6][m]; nx = s.t[6][m+1][5] if m+1 < len(s.t[6]) else len(s.t[8]); d = {}
        for i in range(r[5], nx):
            f, q, n = s.t[8][i]; d[q] = s.S(n)
        return d
    def dis(s, m):
        r = s.t[6][m]; ret, args = s.msig(s.B(r[4])); pn = s.pnames(m); st = r[2] & 0x10
        print('=== %06x %s%s %s::%s(%s)' % (m, 'static ' if st else '', ret, s.tname(s.mown[m]), s.S(r[3]), ', '.join('%s %s' % (a, pn.get(i+1, '')) for i, a in enumerate(args))))
        b = s.body(m)
        if b is None: print('   (no body)'); return
        for q, nm, a, v in s.ins(b):
            if a == 'T': x = s.tok(v)
            elif a == 'U': x = repr(s.U(v & 0xffffff))
            elif a in 'jJ': x = 'IL_%04x' % v
            elif a == 'S': x = ' '.join('%04x' % y for y in v)
            elif v is None: x = ''
            else: x = str(v)
            print('  IL_%04x %-12s %s' % (q, nm, x))
def load(path):
    return Asm(path)
if __name__ == '__main__':
    a = load(sys.argv[1]); cmd = sys.argv[2]; arg = sys.argv[3:]
    if cmd == 'types':
        rx = re.compile(arg[0])
        for i in range(1, len(a.td)):
            if rx.search(a.tname(i)): print('%05x %s : %s' % (i, a.tname(i), a.tdr(a.td[i][3]) if a.td[i][3] else '-'))
    elif cmd == 'members':
        rx = re.compile(arg[0])
        for i in range(1, len(a.td)):
            if not rx.search(a.tname(i)): continue
            print('##', a.tname(i), ':', a.tdr(a.td[i][3]) if a.td[i][3] else '-')
            for f in range(1, len(a.t[4])):
                if a.fown[f] == i: print('   F', a.sig(a.B(a.t[4][f][2]), 1)[0], a.S(a.t[4][f][1]))
            for m in range(1, len(a.t[6])):
                if a.mown[m] == i:
                    r = a.t[6][m]; ret, ar = a.msig(a.B(r[4])); print('   M %06x %s %s(%s)' % (m, ret, a.S(r[3]), ','.join(ar)))
    elif cmd == 'dis':
        rx = re.compile(arg[0])
        for m in range(1, len(a.t[6])):
            if rx.search(a.tname(a.mown[m])+'::'+a.S(a.t[6][m][3])): a.dis(m)
    elif cmd == 'xref':
        # methods whose IL references a member/type/string matching the regex
        rx = re.compile(arg[0]); cache = {}
        nofilter = re.compile(arg[1]) if len(arg) > 1 else None
        for m in range(1, len(a.t[6])):
            b = a.body(m)
            if b is None: continue
            hits = []
            try:
                for q, nm, k, v in a.ins(b):
                    if k == 'T' or k == 'U':
                        if v not in cache: x = a.tok(v) if k == 'T' else repr(a.U(v & 0xffffff)); cache[v] = x if rx.search(x) else None
                        if cache[v]: hits.append('%s@%x %s' % (nm, q, cache[v]))
            except Exception as e: print('ERR', m, e)
            if hits:
                n = a.tname(a.mown[m])+'::'+a.S(a.t[6][m][3])
                if nofilter and nofilter.search(n): continue
                print('%06x %s' % (m, n)); [print('      ', h) for h in dict.fromkeys(hits)]
