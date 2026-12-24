# Helper of binres.sh (text -> binary resource conversion for the macOS build of 植物大战僵尸杂交重制版).
# Run with `python3 -I`. Uses pck_patch.py (read_pack / entry_bytes / cmd_patch) from the directory given by
# PCK_PATCH_DIR (hybrid_mac). Nothing here modifies an input pack.
#
#   binres.py list <pck> <exclude.txt> <out_dir>
#       out_dir/all.list     every .tres / .tscn of the pack whose bytes start with "[gd_" (Godot text resource) and
#                            that has no <path>.remap yet, minus exclude.txt; one res:// path per line, pack order
#       out_dir/scenes.list  the .tscn subset (instantiated by the gate)
#       out_dir/textprops.tsv  script path -> names the text files assign in [resource]/[sub_resource] sections, so
#                            the dumper also reads C# members that are not storage properties
#   binres.py override <pck> <autoload_line> <out.cfg>
#       res://override.cfg of the pack (empty if absent) with autoload_line added as the first [autoload] entry;
#       prints the pck_patch option that puts it into the pack (--replace or --add).
#   binres.py select <report.tsv> <out.list>
#       res:// paths of the converter report rows with status ok.
#   binres.py assemble <in.pck> <out.pck> <accepted.list> <bin_dir>
#       out.pck = in.pck + for every accepted path: .godot/exported/133200997/export-<md5(res path)>-<name>.<res|scn>
#       (the converter's binary file) and <path>.remap ('[remap]\n\npath="res://.godot/exported/..."\n', the form
#       Godot's exporter writes), appended by pck_patch.cmd_patch. The text originals stay in the pack (directory
#       listings and FileAccess reads keep working); ResourceLoader follows the .remap.
#   binres.py packcheck <in.pck> <out.pck> <accepted.list> <bin_dir>
#       Structural check of an assembled pack: every entry of in.pck unchanged (bytes and md5 recomputed), the only
#       extra entries are one exported binary + one .remap per accepted path, each remap points at an RSRC file
#       identical to the converter output. Exit 1 on any problem.
#   binres.py gate <dumpdir_A> <dumpdir_B> <work_dir> <accepted.list> <out_dir>
#       Compares the eq_dump.gd dumps of world A (original pack) and world B (pack assembled from accepted.list):
#       dump_res.txt (all listed resources) and dump_inst.txt (all listed scenes, instantiated), plus the dumper
#       stderr logs. Every differing key is classified:
#         allowed     deps_fmt   get_dependencies() strings differ only in format (uid prefix) or order
#                     deps_cs    B lists additional .cs script dependencies, nothing lost
#                     typed      container element typing (Array[T] / Dictionary[K,V]) differs; the elements are
#                                compared as separate keys, so a value difference is never hidden here
#         disallowed  deps_lost / deps_added (non-.cs), subpath (built-in sub-resource resource_path),
#                     sid (resource_scene_unique_id), VALUE (anything else: class, script, property values, sizes,
#                     sharing, missing/extra keys, uid, load failure, missing section)
#       Attribution of a disallowed difference in section P (state kept in work_dir/gate_state.json):
#         - P converted (in accepted.list) and its own resource dump differs: P goes back to text.
#         - P is a scene whose instantiation differs: if P or a converted resource in its dependency closure is
#           already being sent back to text this round, wait for the next round; else P goes back to text if it is
#           converted, otherwise as for a text P.
#         - P is text: the converted resources at the next dependency depth of P go back to text (depth 1 first,
#           deeper on later rounds while P still differs). If no converted dependency is left, the difference is
#           not explained by the conversion: the gate is invalid.
#       Writes out_dir/mismatches.tsv (path, conv|text, mode, category, key, A, B), out_dir/summary.txt and
#       out_dir/reject.list. Exit 0: no disallowed difference (fixed point); 3: reject.list is non-empty (rebuild
#       without those and run again); 2: the comparison itself is invalid (dumper did not finish, sections differ,
#       a dumper hit "Handle is not initialized", an unattributable difference).
import collections
import hashlib
import json
import os
import re
import sys
import tempfile

sys.dont_write_bytecode = True
sys.path.insert(0, os.environ['PCK_PATCH_DIR'])
import pck_patch  # noqa: E402

EXPORT_DIR = '.godot/exported/133200997'
ALLOWED = {'deps_fmt', 'deps_cs', 'typed'}


def read_list(fn):
    with open(fn, encoding='utf-8') as f:
        return [x for x in f.read().split('\n') if x]


def write_list(fn, items):
    with open(fn, 'w', encoding='utf-8') as o:
        o.write(''.join(x + '\n' for x in items))


# ---------------------------------------------------------------------------------------------------------- list
def cmd_list(pck, exclude, out_dir):
    skip = set()
    for line in open(exclude, encoding='utf-8'):
        line = line.split('#', 1)[0].strip()
        if line:
            skip.add(line.replace('res://', ''))
    keep, texts = [], {}
    nontext = remapped = excluded = 0
    with open(pck, 'rb') as f:
        pack = pck_patch.read_pack(f)
        paths = {e['path'] for e in pack['ents']}
        for e in pack['ents']:
            p = e['path']
            if not p.endswith(('.tres', '.tscn')):
                continue
            if p in skip:
                excluded += 1
                continue
            if p + '.remap' in paths:
                remapped += 1
                continue
            data = pck_patch.entry_bytes(f, pack, e)
            if data[:4] != b'[gd_':
                nontext += 1
                continue
            keep.append('res://' + p)
            texts['res://' + p] = data.decode('utf-8')
    os.makedirs(out_dir, exist_ok=True)
    write_list(os.path.join(out_dir, 'all.list'), keep)
    write_list(os.path.join(out_dir, 'scenes.list'), [p for p in keep if p.endswith('.tscn')])
    _textprops(keep, texts, os.path.join(out_dir, 'textprops.tsv'))
    print('binres list: %d text resources (%d scenes); excluded %d, already remapped %d, not text %d'
          % (len(keep), sum(p.endswith('.tscn') for p in keep), excluded, remapped, nontext))


def _textprops(paths, texts, out):
    names = collections.defaultdict(set)
    sec_re = re.compile(r'^\[(resource|sub_resource)\b')
    for p in paths:
        t = texts[p]
        ext = dict((m.group(2), m.group(1))
                   for m in re.finditer(r'\[ext_resource[^\]]*?path="([^"]+)"[^\]]*?id="([^"]+)"', t))
        ext.update((m.group(1), m.group(2))
                   for m in re.finditer(r'\[ext_resource[^\]]*?id="([^"]+)"[^\]]*?path="([^"]+)"', t))
        cur, keys, insec = None, [], False
        for line in t.split('\n') + ['[end]']:
            if line.startswith('['):
                if cur is not None and cur in ext:
                    names[ext[cur]].update(keys)
                cur, keys, insec = None, [], bool(sec_re.match(line))
                continue
            if not insec:
                continue
            m = re.match(r'^([A-Za-z_][A-Za-z0-9_/]*) = (.*)$', line)
            if m:
                if m.group(1) == 'script':
                    mm = re.match(r'ExtResource\("([^"]+)"\)', m.group(2))
                    cur = mm.group(1) if mm else None
                else:
                    keys.append(m.group(1))
    with open(out, 'w', encoding='utf-8') as o:
        for s in sorted(names):
            o.write('%s\t%s\n' % (s, ','.join(sorted(n for n in names[s] if not n.startswith('metadata/')))))


# ------------------------------------------------------------------------------------------------------ override
def cmd_override(pck, line, out):
    cur, had = '', False
    with open(pck, 'rb') as f:
        pack = pck_patch.read_pack(f)
        for e in pack['ents']:
            if e['path'] == 'override.cfg':
                cur, had = pck_patch.entry_bytes(f, pack, e).decode('utf-8'), True
    if '[autoload]\n' in cur:
        cur = cur.replace('[autoload]\n', '[autoload]\n\n' + line + '\n', 1)
    else:
        cur += '\n[autoload]\n\n' + line + '\n'
    with open(out, 'w', encoding='utf-8') as o:
        o.write(cur)
    print('--replace' if had else '--add')


# -------------------------------------------------------------------------------------------- select / assemble
def cmd_select(report, out):
    ok, status = [], collections.Counter()
    for line in open(report, encoding='utf-8'):
        row = line.rstrip('\n').split('\t')
        status[row[1]] += 1
        if row[1] == 'ok':
            ok.append(row[0])
    write_list(out, ok)
    print('binres select: converter report %s' % dict(sorted(status.items())))


def _exported(res):
    ext = '.scn' if res.endswith('.tscn') else '.res'
    return '%s/export-%s-%s%s' % (EXPORT_DIR, hashlib.md5(('res://' + res).encode('utf-8')).hexdigest(),
                                  os.path.basename(res).rsplit('.', 1)[0], ext), ext


def cmd_assemble(src, dst, accepted, bin_dir):
    tmp = tempfile.mkdtemp(prefix='remap.', dir=os.path.dirname(os.path.abspath(dst)))
    args, nbin = [], 0
    acc = read_list(accepted)
    for n, p in enumerate(acc):
        res = p.replace('res://', '')
        exported, ext = _exported(res)
        binf = os.path.join(bin_dir, res + ext)
        remap = os.path.join(tmp, '%d.remap' % n)
        with open(remap, 'w', encoding='utf-8') as o:
            o.write('[remap]\n\npath="res://%s"\n' % exported)
        args += ['--add', '%s=%s' % (exported, binf), '--add', '%s.remap=%s' % (res, remap)]
        nbin += os.path.getsize(binf)
    import contextlib
    import io
    with contextlib.redirect_stdout(io.StringIO()):          # pck_patch prints every added path
        pck_patch.cmd_patch(src, dst, args)
    for fn in os.listdir(tmp):
        os.remove(os.path.join(tmp, fn))
    os.rmdir(tmp)
    print('binres assemble: %d binaries (%.1f MB) + %d remaps -> %s (%d bytes)'
          % (len(acc), nbin / 1048576, len(acc), os.path.basename(dst), os.path.getsize(dst)))


def cmd_packcheck(orig, conv, accepted, bindir):
    ok = {p.replace('res://', '') for p in read_list(accepted)}
    problems = []
    with open(orig, 'rb') as fo, open(conv, 'rb') as fc:
        po, pc = pck_patch.read_pack(fo), pck_patch.read_pack(fc)
        eo = {e['path']: e for e in po['ents']}
        ec = {e['path']: e for e in pc['ents']}
        if len(eo) != len(po['ents']) or len(ec) != len(pc['ents']):
            problems.append('duplicate directory entries')
        for p, e in eo.items():
            c = ec.get(p)
            if c is None:
                problems.append('missing in converted: ' + p)
                continue
            b = pck_patch.entry_bytes(fc, pc, c)
            if pck_patch.entry_bytes(fo, po, e) != b:
                problems.append('bytes differ: ' + p)
            if hashlib.md5(b).digest() != c['md5']:
                problems.append('directory md5 wrong: ' + p)
        extra = [p for p in ec if p not in eo]
        remaps = [p for p in extra if p.endswith('.remap')]
        exported = [p for p in extra if p.startswith(EXPORT_DIR + '/export-')]
        other = [p for p in extra if p not in remaps and p not in exported]
        if other:
            problems.append('unexpected extra entries: %r' % other[:20])
        if {p[:-6] for p in remaps} != ok:
            problems.append('remapped set != accepted set')
        targets = set()
        for p in remaps:
            m = re.fullmatch(r'\[remap\]\n\npath="res://([^"]+)"\n', pck_patch.entry_bytes(fc, pc, ec[p]).decode('utf-8'))
            if not m:
                problems.append('bad remap text: ' + p)
                continue
            t, src = m.group(1), p[:-6]
            targets.add(t)
            want, ext = _exported(src)
            if t != want or t not in ec:
                problems.append('remap target missing/wrong: %s -> %s' % (p, t))
                continue
            data = pck_patch.entry_bytes(fc, pc, ec[t])
            if data[:4] != b'RSRC':
                problems.append('target not an uncompressed binary resource: ' + t)
            if hashlib.md5(data).digest() != ec[t]['md5']:
                problems.append('directory md5 wrong: ' + t)
            with open(os.path.join(bindir, src + ext), 'rb') as lf:
                if lf.read() != data:
                    problems.append('target differs from converter output: ' + t)
            if src not in eo or pck_patch.entry_bytes(fo, po, eo[src])[:4] != b'[gd_':
                problems.append('remapped source is not a text resource: ' + src)
        if targets != set(exported) or len(targets) != len(remaps):
            problems.append('exported entries not referenced by exactly one remap each')
    print('binres packcheck: %d -> %d entries (+%d remaps, +%d binaries, +%d other); problems %d'
          % (len(eo), len(ec), len(remaps), len(exported), len(other), len(problems)))
    for p in problems[:50]:
        print('  ' + p)
    sys.exit(1 if problems else 0)


# ---------------------------------------------------------------------------------------------------------- gate
def sections(fn):
    """Yield (path, lines) per '@@ path' section, then ('@@END', [n])."""
    cur, lines = None, []
    with open(fn, encoding='utf-8', errors='surrogateescape') as f:
        for line in f:
            line = line.rstrip('\n')
            if line.startswith('@@'):
                if cur is not None:
                    yield cur, lines
                if line.startswith('@@END'):
                    cur, lines = None, []
                    yield '@@END', [line[6:]]
                    continue
                cur, lines = line[3:], []
            else:
                lines.append(line)
    if cur is not None:
        yield cur, lines
        yield '@@TRUNCATED', []


def kv(lines):
    d = collections.OrderedDict()
    for x in lines:
        k, _, v = x.partition('\t')
        d[k] = d[k] + '\n' + v if k in d else v
    return d


def dep_paths(v):
    return {x.split('::')[-1] for x in v.split(' | ') if x} if v else set()


def classify(k, va, vb):
    if k == 'deps' and va != '<missing>' and vb != '<missing>':
        a, b = dep_paths(va), dep_paths(vb)
        if a == b:
            return 'deps_fmt'
        if a - b:
            return 'deps_lost'
        return 'deps_cs' if all(x.endswith('.cs') for x in b - a) else 'deps_added'
    if k.endswith('.@typed') and va != '<missing>' and vb != '<missing>':
        return 'typed'
    if k.endswith('.@path'):
        return 'subpath'
    if k.endswith('.@sid'):
        return 'sid'
    return 'VALUE'


def compare_mode(mode, fa, fb, acc, mm, cats, res_cats, deps_out):
    """Stream both dumps; return (n_sections, identical, bad_paths, problems, section_names, end_count)."""
    bad, problems, names = set(), [], []
    n = same = 0
    n_end = None
    ga, gb = sections(fa), sections(fb)
    for (pa, la), (pb, lb) in zip(ga, gb):
        if pa != pb:
            problems.append('%s: section order differs: %s vs %s' % (mode, pa, pb))
            break
        if pa == '@@END':
            if la != lb:
                problems.append('%s: END counts differ %s vs %s' % (mode, la, lb))
            n_end = la[0] if la else None
            continue
        if pa == '@@TRUNCATED':
            problems.append('%s: dump truncated' % mode)
            break
        n += 1
        names.append(pa)
        c = 'conv' if pa in acc else 'text'
        if deps_out is not None:
            for x in la[:4]:
                if x.startswith('deps\t'):
                    deps_out[pa] = dep_paths(x[5:])
        if la == lb:
            same += 1
            continue
        da, db = kv(la), kv(lb)
        for k in list(da) + [k for k in db if k not in da]:
            va, vb = da.get(k, '<missing>'), db.get(k, '<missing>')
            if va == vb:
                continue
            cat = classify(k, va, vb)
            cats[(mode, cat, c)] += 1
            res_cats[(mode, cat, c)].add(pa)
            if cat not in ALLOWED:
                bad.add(pa)
            mm.write('%s\t%s\t%s\t%s\t%s\t%s\t%s\n' % (pa, c, mode, cat, k, va[:300].replace('\n', '\\n'),
                                                     vb[:300].replace('\n', '\\n')))
    else:
        if next(ga, None) is not None or next(gb, None) is not None:
            problems.append('%s: section counts differ' % mode)
    return n, same, bad, problems, names, n_end


def stderr_kinds(fn):
    kinds = collections.Counter()
    if not os.path.exists(fn):
        return kinds
    for line in open(fn, encoding='utf-8', errors='replace'):
        if 'Handle is not initialized' in line:		# counted on any line, as for the converter
            kinds['Handle is not initialized'] += 1
        elif line.startswith(('ERROR:', 'WARNING:', 'SCRIPT ERROR:')):
            kinds[re.sub(r'0x[0-9a-f]+|\d+', '#', line.strip())] += 1
    return kinds


def closure(p, deps, maxdepth=None):
    """{dep: depth} over the listed dependency graph of p (p itself excluded)."""
    seen, frontier, d = {}, [p], 0
    while frontier and (maxdepth is None or d < maxdepth):
        d += 1
        nxt = []
        for q in frontier:
            for x in deps.get(q, ()):
                if x != p and x not in seen:
                    seen[x] = d
                    nxt.append(x)
        frontier = nxt
    return seen


def cmd_gate(da, db, work, accepted, out):
    os.makedirs(out, exist_ok=True)
    acc = set(read_list(accepted))
    state_fn = os.path.join(work, 'gate_state.json')
    state = json.load(open(state_fn)) if os.path.exists(state_fn) else {'blame': {}}
    problems = []
    for d in (da, db):
        for m in ('res', 'inst'):
            if not os.path.exists(os.path.join(d, 'out', 'DONE_' + m)):
                problems.append('%s: dumper %s did not finish' % (d, m))
    cats, res_cats, deps = collections.Counter(), collections.defaultdict(set), {}
    summary = []
    bad = {}
    with open(os.path.join(out, 'mismatches.tsv'), 'w', encoding='utf-8') as mm:
        for m in ('res', 'inst'):
            if problems:
                break
            n, same, b, pr, names, n_end = compare_mode(m, os.path.join(da, 'out', 'dump_%s.txt' % m),
                                          os.path.join(db, 'out', 'dump_%s.txt' % m), acc, mm, cats, res_cats,
                                          deps if m == 'res' else None)
            problems += pr
            # Both dumps could be equally short (an unreadable list gives two empty, matching dumps): the sections
            # must be exactly the listed paths, in list order, or nothing was proven.
            want = read_list(os.path.join(work, 'lists', 'all.list' if m == 'res' else 'scenes.list'))
            if names != want:
                problems.append('%s: dumped sections (%d) are not the listed paths (%d)' % (m, len(names), len(want)))
            if str(n_end) != str(len(want)):
                problems.append('%s: END count %s, expected %d' % (m, n_end, len(want)))
            if m == 'res' and not acc <= set(want):
                problems.append('res: %d accepted paths are not in all.list' % len(acc - set(want)))
            bad[m] = b
            summary.append('%s: %d sections compared, %d byte-identical, %d with disallowed differences'
                           % (m, n, same, len(b)))
    handle = {}
    new_kinds = collections.Counter()
    for m in ('res', 'inst'):
        ka, kb = stderr_kinds(os.path.join(da, 'stderr_%s.log' % m)), stderr_kinds(os.path.join(db, 'stderr_%s.log' % m))
        for w, k in (('A', ka), ('B', kb)):
            handle['%s/%s' % (w, m)] = sum(v for x, v in k.items() if 'Handle is not initialized' in x)
        for x, v in kb.items():
            if v > ka.get(x, 0):
                new_kinds['%s: %s' % (m, x)] += v - ka.get(x, 0)
    if any(handle.values()):
        problems.append('dumper stderr has "Handle is not initialized": %s' % handle)
    summary.append('stderr "Handle is not initialized" counts: %s' % handle)
    summary.append('stderr message kinds more frequent in B than in A: %d' % len(new_kinds))
    for x, v in new_kinds.most_common(20):
        summary.append('  +%d %s' % (v, x[:200]))
    summary.append('difference categories (mode, category, conv|text: keys / resources):')
    for key in sorted(cats):
        summary.append('  %-4s %-10s %-4s %8d keys %6d resources %s' % (key + (cats[key], len(res_cats[key]),
                                                                              '' if key[1] in ALLOWED else 'DISALLOWED')))
    reject, why = set(), {}
    if not problems:
        res_bad, inst_bad = bad['res'], bad['inst']
        for p in sorted(res_bad):
            if p in acc:
                reject.add(p)
                why[p] = 'own resource dump differs'
        blame = state['blame']

        def escalate(p, mode):
            k = '%s|%s' % (mode, p)
            blame[k] = blame.get(k, 0) + 1
            cl = closure(p, deps)
            conv = {x: dd for x, dd in cl.items() if x in acc}
            if not conv:
                problems.append('unattributable %s difference in text resource %s (no converted dependency)' % (mode, p))
                return
            want = max(blame[k], min(conv.values()))
            for x, dd in conv.items():
                if dd <= want and x not in reject:
                    reject.add(x)
                    why[x] = '%s difference in dependent %s (depth %d)' % (mode, p, dd)
        for p in sorted(res_bad):
            if p not in acc:
                escalate(p, 'res')
        pending = set(reject)
        for p in sorted(inst_bad):
            cl = set(closure(p, deps)) | {p}
            if cl & (res_bad | pending):
                continue
            if p in acc:
                reject.add(p)
                why[p] = 'instantiation differs'
            else:
                escalate(p, 'inst')
        json.dump(state, open(state_fn, 'w'))
    write_list(os.path.join(out, 'reject.list'), sorted(reject))
    with open(os.path.join(out, 'reject.tsv'), 'w', encoding='utf-8') as o:
        for p in sorted(reject):
            o.write('%s\t%s\n' % (p, why[p]))
    disallowed = sum(v for k, v in cats.items() if k[1] not in ALLOWED)
    if disallowed and not reject and not problems:
        problems.append('%d disallowed difference keys but nothing sent back to text' % disallowed)
    summary.append('rejected this round (back to text): %d' % len(reject))
    for p in problems:
        summary.append('INVALID: ' + p)
    verdict = 'INVALID' if problems else ('REJECT' if reject else 'CLEAN')
    summary.append('gate verdict: %s (%d accepted, %d disallowed difference keys)' % (verdict, len(acc), disallowed))
    with open(os.path.join(out, 'summary.txt'), 'w', encoding='utf-8') as o:
        o.write('\n'.join(summary) + '\n')
    print('\n'.join('  ' + s for s in summary))
    sys.exit(2 if problems else (3 if reject else 0))


def main(a):
    if len(a) == 5 and a[1] == 'list':
        cmd_list(a[2], a[3], a[4])
    elif len(a) == 5 and a[1] == 'override':
        cmd_override(a[2], a[3], a[4])
    elif len(a) == 4 and a[1] == 'select':
        cmd_select(a[2], a[3])
    elif len(a) == 6 and a[1] == 'assemble':
        cmd_assemble(a[2], a[3], a[4], a[5])
    elif len(a) == 6 and a[1] == 'packcheck':
        cmd_packcheck(a[2], a[3], a[4], a[5])
    elif len(a) == 7 and a[1] == 'gate':
        cmd_gate(a[2], a[3], a[4], a[5], a[6])
    else:
        sys.exit('usage: see the header of binres.py')


if __name__ == '__main__':
    main(sys.argv)
