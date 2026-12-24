#!/usr/bin/env python3
"""Smooth motion at 120 Hz: patch the hybrid edition's PlantsVsZombies.dll (the app's copy only).

usage: python3 -I dll_patch.py <in.dll> <out.dll>          (exit code 3: this version does not match, nothing written)

At the 120 fps setting the game presents 120 pictures a second, but two kinds of things did not move in each of them:

1. Walking zombies: 30 steps a second. AdobeAnimateRuntimeManager._Process advances the sprites in whole steps of 1/30 s, and
   the walk is read off the sprite's ground track at every physics tick (60 Hz). So a zombie moved on every second tick and
   the game's own interpolation between two ticks had nothing to do in the other one.
   New: the sprites advance by the time that has really passed, whenever at least 12.5 ms have. At 120 fps that is every
   second picture, once per physics tick; at 60 fps every picture. The poses between two frames are the game's own (it
   samples frameIndex + elapsedTimer).
   The walking speed stays the original's: at the end of every walk loop the game loses the movement of one animation step,
   which has become half as long, so on every second physics frame a loop's end now costs one more tick. Simulated with the
   game's own tracks: 1.000 of the original speed for normal zombies (without this 1.003), 1.007 for football zombies (1.025);
   measured in the game (0.35): 1.0004 and 1.0054.
2. Bullets: 60 steps a second. BulletField publishes them for every picture, but always at the position of the last tick.
   New: BulletField.GetRenderPos goes back from that position by the part of the tick that is still to come, along the
   velocities the simulation has just used (pos += vel * dt; z -= ySpeed * dt), i.e. it draws between the last two ticks,
   as the game does with zombies. Collisions and all other logic keep the real position. Not touched: bullets that are being
   absorbed, spawned by a tween, moved by something else or in the sky-drop sequence, and every bullet while the simulation
   stands still (paused): then the last tick is not the latest physics frame. The shadow follows the drawn position.

Known: 0.34.0 and 0.35.0. In 0.35.0 the motion itself is the same (30 and 60 steps a second), but:
- the simulation moves bullets through BulletField.AdvancePosition, and BulletField.Instance belongs to a "battle world";
- two methods of the simulation now ask GetRenderPos too (a hit that Boss Hong may throw back, landing in a pit). During a
  physics step the new code therefore gives the unchanged position ("edition 35" below);
- the file is a ReadyToRun image: it also has x64 machine code of all methods. The patch changes the IL only, so that code must
  not be used; strip_r2r.py takes it out before the build script runs this patch. The new code goes to the end of .text,
  between the section's VirtualSize and the end of its last page, which nothing refers to in either version.

Methods and instructions are found by name and pattern. If anything is not exactly as expected (a new game version), the
file is left alone; the game then runs as its authors shipped it.
"""
import hashlib
import os
import struct
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import cil  # noqa: E402


class Mismatch(Exception):
    pass


def need(ok, what):
    if not ok:
        raise Mismatch(what)


class Patcher:
    def __init__(self, path):
        self.a = cil.load(path)
        self.d = bytearray(self.a.d)
        self.methods = {}
        for m in range(1, len(self.a.t[6])):
            self.methods.setdefault(self.a.tname(self.a.mown[m]) + '::' + self.a.S(self.a.t[6][m][3]), []).append(m)

    def method(self, name):
        r = self.methods.get(name, [])
        need(len(r) == 1, '%s: %d methods' % (name, len(r)))
        return r[0]

    def code(self, m):
        """file offset and bytes of a method's IL"""
        off = self.a.off(self.a.t[6][m][0])
        return off + (1 if self.d[off] & 3 == 2 else 12), bytes(self.a.body(m))

    def field(self, name):
        t, f = name.split('::')
        r = [i for i in range(1, len(self.a.t[4])) if self.a.S(self.a.t[4][i][1]) == f and self.a.tname(self.a.fown[i]) == t]
        need(len(r) == 1, 'field ' + name)
        return 4 << 24 | r[0]

    def used(self, name, where):
        """token of an external member, taken from the methods that already use it"""
        found = set()
        for w in where:
            for q, op, kind, v in self.a.ins(self.a.body(self.method(w))):
                if kind == 'T' and self.a.tok(v) == name:
                    found.add(v)
        need(len(found) == 1, 'reference to %s (%d)' % (name, len(found)))
        return found.pop()

    def engine(self, name):
        """call of a static property of Godot.Engine"""
        full = 'Godot.Engine::' + name + '()'
        found = [0xa << 24 | i for i in range(1, len(self.a.t[0xa])) if self.a.tok(0xa << 24 | i) == full]
        need(len(found) == 1, full)
        return b'\x28' + struct.pack('<I', found[0])

    def il(self, name):
        """a method's code as [(instruction, operand)]: members by name, branches as the index of their target"""
        ins = list(self.a.ins(self.code(self.method(name))[1]))
        at = {x[0]: i for i, x in enumerate(ins)}
        return [(op, self.a.tok(v) if k == 'T' else at.get(v) if k in 'jJ' else v) for q, op, k, v in ins]

    def fingerprint(self, name):
        """of the code of all methods with this name: every instruction, members and strings by name, not by number"""
        text = []
        for m in self.methods.get(name, []):
            text.append(self.a.tok(6 << 24 | m))
            for q, op, k, v in self.a.ins(self.a.body(m)):
                text.append('%x %s %s' % (q, op, self.a.tok(v) if k == 'T' else ascii(self.a.U(v & 0xffffff)) if k == 'U' else v))
        return hashlib.sha256('\n'.join(text).encode()).hexdigest()[:16]

    def callers(self, m):
        """names of all methods whose code calls method number m"""
        call, found = b'\x28' + struct.pack('<I', 6 << 24 | m), set()
        for i in range(1, len(self.a.t[6])):
            body = self.a.body(i) if self.a.t[6][i][0] else b''
            if call in body and any(k == 'T' and v == 6 << 24 | m for q, op, k, v in self.a.ins(body)):
                found.add(self.a.tname(self.a.mown[i]) + '::' + self.a.S(self.a.t[6][i][3]))
        return found

    def own_body(self, *methods):
        """these bodies are changed in place or used as free room: no other method may share them"""
        rvas = [r[0] for r in self.a.t[6][1:]]
        need(all(rvas.count(self.a.t[6][m][0]) == 1 for m in methods), 'shared method body')


def assemble(items):
    """items: bytes, ('label', name) or (opcode byte, 'jump', label); all branches in the long form"""
    pos, at = 0, {}
    for x in items:
        if isinstance(x, bytes):
            pos += len(x)
        elif x[0] == 'label':
            at[x[1]] = pos
        else:
            pos += 5
    out = b''
    for x in items:
        if isinstance(x, bytes):
            out += x
        elif x[0] != 'label':
            out += bytes([x[0]]) + struct.pack('<i', at[x[2]] - (len(out) + 5))
    return out


# Methods whose working the patch relies on beyond the patterns below: fingerprints of their code (members by name) in the
# two known versions. After a game update: compare the code of a method named here (cil.py ... dis) before adding a value.
RELIED_ON = {
    'AdobeAnimateRuntimeManager::_Process': ('234517fc03784e63', 'f35d39c85652afee'),
    'AdobeAnimateRuntimeManager::ProcessActive': ('1fd8301a08a9272d', '1fd8301a08a9272d'),
    'AdobeAnimateRuntimeManager::ProcessDisplayVisualCandidates': ('243cda74ed62bc7f', '243cda74ed62bc7f'),
    'AdobeAnimateRuntimeManager::AdvanceVisualCadence': ('124b41384409aa60', '124b41384409aa60'),
    'AdobeAnimateSprite::BatchProcessUpdate': ('460216432b354d0f', '62687f685b20b6a5'),
    'AdobeAnimateSprite::TryFastLoopProcessUpdate': ('93c1af5c5edd967e', 'b285262d1e156f35'),
    'AdobeAnimateSprite::EmitFastLoopCallbacks': ('12375b9a38515f09', 'd39a396e6143f787'),
    'GroundMoveComponent::BatchUpdateValidated': ('1744e760758a3300', '2ea0aea4697e1849'),
    'GroundMoveComponent::ResetGroundTracking': ('de80fb8596d5e2a9', '550efcdf6885e5ce'),
    'GroundMoveComponent::ConnectGroundNodeSignals': ('ef48ec2c316e8969', 'ef48ec2c316e8969'),
    'Global::ApplyEffectiveFrameRate': ('3bf71961646d65f6', '5e8ad9078c690370'),
    'BulletField::UpdateSimulation': ('67cf5cc37561d927', '83d635ad4b235eb0'),
    'BulletField::TryProcessParallelNoInteractionMotion': ('76802bcd8aac01c9', '182597315e0b8c6c'),
    'BulletField::PublishRenderState': ('53d598662035f420', '53d598662035f420'),
    'BulletField::ProcessTrackData': ('d89199917602e0e9', '7b085c2ba8e50ea9'),
    'BulletField::SubmitBulletShadow': ('fbef295c6cd41b74', 'fbef295c6cd41b74'),
    'BulletField::BuildAnimatedMeshTransform': ('9d136fba09e30651', '32d80d007193e533'),
    'BulletField::WriteStaticInstance': ('05f1d7bb8bfbcbaa', '57956eded1b6d75a'),
    'BulletField::GetRenderPos': ('33f175c2d3cb26c1', '33f175c2d3cb26c1'),
    'BulletField::BeginAbsorb': ('37bccb19698479b3', '70e95ba07dacd5c9'),
    'ProjectileUpdateManager::_Process': ('45ca07453dacf2d0', '45ca07453dacf2d0'),
    'ProjectileUpdateManager::_PhysicsProcess': ('6a6c3b98d2d97be8', '6a6c3b98d2d97be8'),
}


def check_version(p):
    """which known version this is (34 or 35); all fingerprints must belong to the same one"""
    column = 1 if 'BulletField::AdvancePosition' in p.methods else 0
    for name, known in RELIED_ON.items():
        need(p.fingerprint(name) == known[column], name + ': unknown code')
    return (34, 35)[column]


def patch_walk(p):
    m = p.method('AdobeAnimateRuntimeManager::_Process')
    p.own_body(m, p.method('BulletField::GetRenderPos'), p.method('BulletField::SubmitBulletShadow'))
    base, body = p.code(m)
    ins = list(p.a.ins(body))
    hits = [i for i, x in enumerate(ins) if x[1] == 'ldc.r8' and abs(x[3] - 1 / 30) < 1e-12]
    need(len(hits) == 3, '_Process: %d constants 1/30' % len(hits))
    after = [ins[i + 1][1] for i in hits]
    need(after[0] in ('blt.un.s', 'blt.un') and after[1:] == ['div', 'mul'], '_Process: %s' % after)
    fields = [p.a.tok(ins[i - 1][3]) for i in hits[:2] if ins[i - 1][1] == 'ldfld']
    need(fields == ['AdobeAnimateRuntimeManager::_animationLogicAccumulator'] * 2, '_Process: %s' % fields)
    # The threshold; then the unit the passed time is counted in, and the unit it is handed on in. The second is a millionth
    # longer, so that 1/30 s stays at least 1/30 s: parts attached to a sprite are refreshed when time * frame rate >= 1.
    for i, value in zip(hits, (0.0125, 1e-8, 1.000001e-8)):
        struct.pack_into('<d', p.d, base + ins[i][0] + 1, value)


def patch_loop_end(p, at, rva, size):
    """at the end of a walk loop, on every second physics frame: one tick more without movement (at, rva, size: free room)"""
    G, R = 'GroundMoveComponent::', 'GroundMoveComponent::ResetGroundTracking(bool)'
    il = p.il
    m = p.method(G + 'GroundNodeAnimationCompleted')
    old = p.code(m)[1]
    need(il(G + 'GroundNodeAnimationCompleted') == [('ldarg.0', None), ('call', 'CharacterComponentRuntime::get_Lifecycle()'),
         ('ldc.i4.2', None), ('bne.un.s', 7), ('ldarg.0', None), ('ldc.i4.1', None), ('call', R), ('ret', None)], 'loop end: other code')
    # What it relies on: a delay above 0 costs one tick (the delay sinks by the tick, the tracking starts again), nothing else
    # sets a delay while a zombie walks, and the tracking is not running during a blend or a delay.
    part = [('ldarg.0', None), ('ldfld', G + 'delay'), ('ldc.r4', 0.0), ('ble.un.s',), ('ldarg.0', None), ('ldarg.0', None),
            ('ldfld', G + 'delay'), ('ldarg.1', None), ('conv.r4', None), ('sub', None), ('stfld', G + 'delay'), ('ldarg.0', None),
            ('ldc.i4.0', None), ('call', R), ('ret', None)]
    walk = il(G + 'BatchUpdateValidated')
    hits = [i for i in range(len(walk)) if [x if x[0] != 'ble.un.s' else x[:1] for x in walk[i:i + len(part)]] == part]
    need(len(hits) == 1 and walk[hits[0] + 3][1] == hits[0] + len(part), 'BatchUpdateValidated: other delay')
    need(('stfld', G + 'groundPosInit') in il(G + 'ResetGroundTracking'), 'ResetGroundTracking: other code')
    T = lambda t: struct.pack('<I', t)
    brfalse, brtrue, bgt, bne = 0x39, 0x3a, 0x3d, 0x40
    items = [old[:7], (bne, 'jump', 'end'),                                                   # Lifecycle == 2, as before
             b'\x02\x7b' + T(p.field(G + 'groundPosInit')), (brfalse, 'jump', 'reset'),       # walking until now
             p.engine('GetPhysicsFrames') + b'\x17\x6a\x5f', (brtrue, 'jump', 'reset'),        # frames & 1
             p.engine('get_TimeScale') + b'\x23' + struct.pack('<d', 1.25), (bgt, 'jump', 'reset'),   # sped up: a tick is long enough
             b'\x02\x22' + struct.pack('<f', 1e-6) + b'\x7d' + T(p.field(G + 'delay')),
             ('label', 'reset'), old[9:16], ('label', 'end'), b'\x2a']
    body = assemble(items)
    blob = struct.pack('<HHII', 0x3003, 8, len(body), 0) + body
    need(rva % 4 == 0 and len(blob) <= size, 'no room for the loop end')
    p.d[at:at + size] = blob + bytes(size - len(blob))
    first, width = p.a.at[6]
    struct.pack_into('<I', p.d, first + width * (m - 1), rva)


def patch_bullets(p, edition):
    m = p.method('BulletField::GetRenderPos')
    row = p.a.t[6][m]
    need(row[2] & 0x10 and p.a.msig(p.a.B(row[4])) == ('Vector2', ['ref BulletData']), 'GetRenderPos: signature')
    _, old = p.code(m)
    B, V = 'BulletData::', 'Godot.Vector2::'
    # Two known editions: who draws at GetRenderPos, how the position is advanced, and where the field is kept.
    draw = {'BulletField::' + x for x in ('BeginAbsorb', 'BuildAnimatedMeshTransform', 'WriteStaticInstance', '_Draw')}
    asked, instance = p.callers(m), p.il('BulletField::get_Instance')
    if edition == 34:
        need(asked == draw, 'GetRenderPos is used by ' + ' '.join(sorted(asked)))
        need(instance == [('ldsfld', 'BulletField::<Instance>k__BackingField'), ('ret', None)], 'get_Instance: other code')
        step = ['dup', 'Godot.Vector2', 'ldloc.0', B + 'vel', 'ldarg.1', 'conv.r4', V + 'op_Multiply(Vector2,float)',
                V + 'op_Addition(Vector2,Vector2)', 'Godot.Vector2']
    else:
        need(asked == draw | {'BulletField::HitCharacterData', 'BulletField::LandData'}, 'GetRenderPos is used by ' + ' '.join(sorted(asked)))
        need(instance == [('call', 'TowerDefenseBattleWorld::get_Current()'), ('ldfld', 'TowerDefenseBattleWorld::BulletField'), ('ret', None)],
             'get_Instance: other code')
        W = 'TowerDefenseBattleWorld::'
        need(p.il(W + 'get_Current') == [('ldsfld', W + '_callback'), ('dup', None), ('brtrue.s', 9), ('pop', None), ('ldsfld', W + '_group'),
             ('dup', None), ('brtrue.s', 9), ('pop', None), ('ldsfld', W + 'Main'), ('ret', None)], 'battle world: other code')
        N, cast = 'System.Numerics.Vector2::', ('call', 'System.Runtime.CompilerServices.Unsafe::BitCast(!!0)<inst>')
        need(p.a.msig(p.a.B(p.a.t[6][p.method('BulletField::AdvancePosition')][4])) == ('Vector2', ['Vector2', 'Vector2', 'float'])
             and p.il('BulletField::AdvancePosition') == [('ldarg.0', None), cast, ('ldarg.1', None), cast, ('ldarg.2', None),
             ('call', N + 'op_Multiply(Vector2,float)'), ('call', N + 'op_Addition(Vector2,Vector2)'), cast, ('ret', None)], 'AdvancePosition: other code')
        step = ['ldloc.0', B + 'vel', 'ldarg.1', 'conv.r4', 'BulletField::AdvancePosition(Vector2,Vector2,float)', B + 'pos']
    # The four kinds of flight integrate the way the correction assumes.
    for name in ('ProcessShooterData', 'ProcessCatapultData', 'ProcessGravityData', 'ProcessFallData'):
        s = [p.a.tok(v) if k == 'T' else op for q, op, k, v in p.a.ins(p.code(p.method('BulletField::' + name))[1])]
        move = [B + 'pos'] + step
        rise = [B + 'z', 'dup', 'ldind.r8', 'ldloc.0', B + 'ySpeed', 'ldarg.1', 'mul', 'sub', 'stind.r8']
        has = lambda part: any(s[i:i + len(part)] == part for i in range(len(s)))
        need(has(move) and (name == 'ProcessShooterData' or has(rise)), name + ': other motion')

    T = lambda t: struct.pack('<I', t)
    F = lambda f: b'\x02\x7b' + T(p.field(B + f))                      # ldarg.0 ldfld
    ref = lambda n: p.used(n, where)
    where = ('BulletField::GetRenderPos', 'BulletField::ProcessShooterData', 'BulletField::BuildAnimatedMeshTransform')
    vec = lambda f, c: b'\x02\x7c' + T(p.field(B + f)) + b'\x7b' + c    # ldarg.0 ldflda Vector2 ldfld component
    X, Y = T(ref(V + 'X')), T(ref(V + 'Y'))
    new = b'\x73' + T(ref(V + '.ctor(float,float)'))
    add, times = b'\x28' + T(ref(V + 'op_Addition(Vector2,Vector2)')), b'\x28' + T(ref(V + 'op_Multiply(Vector2,float)'))

    r8 = lambda v: b'\x23' + struct.pack('<d', v)
    brtrue, blt, bne, br = 0x3a, 0x3f, 0x40, 0x38
    items = [F('absorbOpen'), (brtrue, 'jump', 'old'), F('catapultSkyDrop'), (brtrue, 'jump', 'old'), F('externalControlled'), (brtrue, 'jump', 'old'),
             F('spawnTweenTimer') + F('spawnTweenDuration'), (blt, 'jump', 'old'),
             b'\x28' + T(6 << 24 | p.method('BulletField::get_Instance')) + b'\x25', (brtrue, 'jump', 'field'), b'\x26', (br, 'jump', 'old'),
             ('label', 'field'), b'\x7b' + T(p.field('BulletField::_collisionPhysicsFrameForUpdate')) + p.engine('GetPhysicsFrames'), (bne, 'jump', 'old')]
    if edition == 35:
        items += [p.engine('IsInPhysicsFrame'), (brtrue, 'jump', 'old')]     # asked by the simulation, not for a picture
    items += [
             F('catapultOpen'), (brtrue, 'jump', 'thrown'), F('useGravity'), (brtrue, 'jump', 'thrown'), F('useFall'), (brtrue, 'jump', 'thrown'),
             F('pos') + F('vel'), (br, 'jump', 'scale'),
             ('label', 'thrown'), vec('pos', X) + vec('pos', Y) + b'\x6c' + F('catapultOpen'), (brtrue, 'jump', 'height'),
             F('height') + b'\x58' + r8(20.0) + b'\x58',
             ('label', 'height'), F('z') + b'\x59\x6b' + new + vec('vel', X) + vec('vel', Y) + b'\x6c' + F('ySpeed') + b'\x58\x6b' + new,
             ('label', 'scale'), p.engine('GetPhysicsInterpolationFraction') + r8(1.0) + b'\x59' + p.engine('get_TimeScale') + b'\x5a'
             + p.engine('get_PhysicsTicksPerSecond') + b'\x6c\x5b\x6b' + times + add + b'\x2a',
             ('label', 'old')]
    body = assemble(items) + old
    head = struct.pack('<HHII', 0x3013, 8, len(body), 0)               # fat header, InitLocals as in the original, no locals
    blob = head + body

    # Room for it: the unused end of the .text section.
    d = p.d
    pe, = struct.unpack_from('<I', d, 60)
    sec = pe + 24 + struct.unpack_from('<H', d, pe + 20)[0]
    need(bytes(d[sec:sec + 5]) == b'.text', 'first section')
    vsize, va, rsize, raw = struct.unpack_from('<IIII', d, sec + 8)
    rva = (va + vsize + 3) & ~3
    at = raw + rva - va
    end = rva + len(blob)
    need(at + len(blob) <= raw + rsize and not any(d[at:at + len(blob)]), 'no room in .text (%d bytes needed)' % len(blob))
    # Nothing else lives there: no other section and no data directory.
    count, = struct.unpack_from('<H', d, pe + 6)
    need(all(struct.unpack_from('<I', d, sec + 40 * i + 12)[0] >= end for i in range(1, count)), 'sections overlap')
    need(struct.unpack_from('<H', d, pe + 24)[0] == 0x20b, 'not PE32+')
    number, = struct.unpack_from('<I', d, pe + 24 + 108)
    for i in range(min(number, 16)):
        start, length = struct.unpack_from('<II', d, pe + 24 + 112 + 8 * i)
        need(i == 4 or not length or start >= end or start + length <= rva, 'data directory %d in the free room' % i)
    d[at:at + len(blob)] = blob
    struct.pack_into('<I', d, sec + 8, rva - va + len(blob))
    first, size = p.a.at[6]
    before = row[0]
    struct.pack_into('<I', d, first + size * (m - 1), rva)

    # The shadow lies under the drawn bullet: ldflda pos -> call GetRenderPos, both on the bullet's address.
    base, body = p.code(p.method('BulletField::SubmitBulletShadow'))
    ins = [(q, op, p.a.tok(v) if k == 'T' else v) for q, op, k, v in p.a.ins(body)]
    hit = [i for i in range(len(ins) - 2) if [x[1:] for x in ins[i:i + 3]] == [('ldarg.2', None), ('ldflda', B + 'pos'), ('ldfld', V + 'X')]]
    need(len(hit) == 1, 'SubmitBulletShadow')
    q = base + ins[hit[0] + 1][0]
    d[q:q + 5] = b'\x28' + T(6 << 24 | m)
    start = p.a.off(before)                                             # the old body is free now
    need(d[start] & 3 == 3, 'GetRenderPos: small header')
    return len(blob), (start, before, 12 + len(old))


def main():
    src, dst = sys.argv[1:3]
    p = Patcher(src)
    try:
        edition = check_version(p)
        patch_walk(p)
        used, room = patch_bullets(p, edition)
        patch_loop_end(p, *room)
    except Mismatch as e:
        print('dll_patch: not applied (%s)' % e)
        sys.exit(3)
    with open(dst, 'wb') as f:
        f.write(p.d)
    print('dll_patch: walking and bullets at the display rate (0.%d.0; %d bytes added inside .text)' % (edition, used))


if __name__ == '__main__':
    main()
