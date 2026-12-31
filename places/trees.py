"""Spruces under snow, needle by needle."""
import numpy as np
import stage as st
from stage import Mat, bpy


def _unit(v):
    return v / (np.linalg.norm(v, axis=-1, keepdims=True) + 1e-9)


def materials():
    m = Mat('needles')
    each = m.attr('tone')
    n = m.noise(1.2, 3, .6, m.node('TexCoord', out=3))
    base = m.mix(m.math('ADD', m.math('MULTIPLY', each, .6), m.math('MULTIPLY', n, .4)), (.012, .030, .016), (.045, .085, .035))
    # frost where snow has blown through
    up = m.node('SeparateXYZ', {0: m.node('NewGeometry', out=1)}, out=2)
    frost = m.math('MULTIPLY', m.ramp(m.noise(3.5, 4, .6, m.node('TexCoord', out=3)), .46, .64), .75)
    needles = m.surface(base=m.mix(frost, base, (.62, .68, .76)), rough=.6, spec=.3)
    bark = Mat('bark')
    n = bark.noise(9., 7, .65, bark.node('Mapping', {0: bark.node('TexCoord', out=3), 'Scale': (1, 1, .25)}))
    bark = bark.surface(base=bark.mix(n, (.018, .013, .010), (.095, .070, .052)), rough=.95, normal=bark.bump(n, .02, 1.))
    return needles, bark, snow('treesnow', .10)


def snow(name, deep=.0, print_=False):
    """Snow: white, soft, a little blue inside, with a glint here and there."""
    m = Mat(name)
    m.l.new(snow_nodes(m, print_), m.out.inputs[0])
    return m.m


def snow_nodes(m, print_=False):
    p = m.position
    n, f = m.noise(2.2, 5, .55, p), m.noise(70., 4, .7, p)
    near = m.ramp(m.far, 1.5, 22., 1., 0.)
    base = m.mix(n, (.74, .79, .86), (.86, .885, .92))
    if print_:
        base = m.mix(m.math('MULTIPLY', m.attr('print'), .22), base, (.60, .68, .80))
    # single crystals that face just right
    v = m.node('TexVoronoi', {'Vector': p, 'Scale': 420.}, out=1)
    spark = m.math('MULTIPLY', near, m.ramp(m.node('SeparateColor', {0: v}), .965, .99))
    h = m.math('ADD', m.math('MULTIPLY', f, .5), m.math('MULTIPLY', m.noise(320., 2, .7, p), .22))
    normal = m.bump(h, .009, m.math('MULTIPLY', near, .8))
    return m.bsdf(base=base, rough=m.math('SUBTRACT', .62, m.math('MULTIPLY', spark, .5)), normal=normal,
                  spec=m.math('ADD', .25, m.math('MULTIPLY', spark, 1.)))


def spruce(seed, high, mats, load=1., twigs=1.):
    """One tree; stands at the origin."""
    rng = np.random.default_rng(seed)
    needles, bark, white = mats
    lean = rng.normal(size=2) * .012 * high
    axis = lambda z: np.array([lean[0] * (z / high) ** 2, lean[1] * (z / high) ** 2, z])
    zz = np.linspace(0, high, 24)
    parts = [st.sweep([axis(z) for z in zz], .018 * high ** .9 * (1 - zz / high) ** .85 + .006, bark, 12, name='trunk')]
    Q, tone, SV, SF, BV, BF = [], [], [], [], [], []
    z = .07 * high
    k = 0
    while z < high * .985:
        s = z / high
        reach = high * (.225 * (1 - s) ** .78 + .008) * rng.uniform(.72, 1.12)
        count = 7 if s < .6 else 6 if s < .85 else 4
        for b in range(count):
            a = b / count * 6.283 + k * 1.1 + rng.normal() * .22
            L = reach * rng.uniform(.68, 1.1)
            out = np.array([np.cos(a), np.sin(a), 0.])
            side = np.array([-out[1], out[0], 0.])
            pitch = np.interp(s, [0, .5, .85, 1], [-.36, -.22, .12, .75]) - .10 * load * (1 - s) + rng.normal() * .06
            t = np.linspace(0, 1, 9)
            # out, down under the snow, tip turned up again
            drop = np.tan(pitch) * t + (.10 * t ** 3.2 - .16 * t ** 1.6 * load) * (1 - .6 * s)
            path = axis(z) + (out[None] * t[:, None] + np.array([0, 0, 1.])[None] * drop[:, None]) * L
            BV.append(path)
            # twigs to both sides, longest a third of the way out
            n = max(3, int(L / .052 * twigs))
            u = np.linspace(.10, 1., n)
            p = np.stack([np.interp(u, t, path[:, i]) for i in range(3)], 1)
            d = _unit(np.stack([np.interp(np.clip(u + .05, 0, 1), t, path[:, i]) - np.interp(np.clip(u - .05, 0, 1), t, path[:, i]) for i in range(3)], 1))
            spread = L * .36 * np.clip(1.12 - u, .10, 1) ** .7 * np.clip(u / .22, .35, 1)
            for sgn in (-1, 1):
                q = _unit(d * .75 + sgn * side * 1. + np.array([0, 0, -.32]) * rng.uniform(.5, 1.6, (n, 1)) + rng.normal(size=(n, 3)) * .11)
                ln = np.maximum(spread * rng.uniform(.65, 1.15, n), .035)
                # needles along each twig
                m = 13
                w = (np.arange(m) + .5) / m
                base = p[:, None] + q[:, None] * (ln[:, None] * w)[..., None]
                sag = np.array([0, 0, -1.]) * (ln[:, None] * w ** 2 * .22)[..., None]
                base = base + sag
                across = _unit(np.cross(q, [0, 0, 1.]))[:, None]
                for g in (-1, 1):
                    dirn = _unit(q[:, None] * .8 + across * g + np.array([0, 0, .15]) + rng.normal(size=(n, m, 3)) * .22)
                    long = np.minimum(.030, ln[:, None] * .4) * (1 - .35 * w)[None] * rng.uniform(.8, 1.2, (n, m))
                    tip = base + dirn * long[..., None]
                    wide = _unit(np.cross(dirn, [0, 0, 1.])) * .0032
                    Q.append(np.stack([base - wide, base + wide, tip + wide * .35, tip - wide * .35], 2).reshape(-1, 4, 3))
                    tone.append(np.repeat(rng.random(n), m))
                # the twig itself, as a thin leaf
                wd = across[:, 0] * .0032
                e = p + q * ln[:, None] + np.array([0, 0, -1.]) * (ln * .22)[:, None]
                Q.append(np.stack([p - wd, p + wd, e + wd * .4, e - wd * .4], 1))
                tone.append(np.full(n, .1))
            # the snow lying on it
            if rng.random() < .80:
                nu, nv = 15, 7
                uu = np.linspace(.12 + rng.random() * .12, min(1.02, .9 + rng.random() * .14), nu)
                c = np.stack([np.interp(uu, t, path[:, i]) for i in range(3)], 1)
                lumps = .62 + .38 * np.sin(uu * rng.uniform(9, 17) + rng.random() * 6.3) * rng.uniform(.4, 1.) + rng.normal(size=nu) * .10
                w = L * .215 * np.clip(1.10 - uu, .10, 1) ** .7 * np.clip((uu - uu[0]) / .10 + .15, 0, 1) * np.clip(lumps, .15, 1.2) * (.75 + .35 * load)
                w[-1] *= .3
                th = (.012 + .30 * w) * load * np.clip(lumps, .2, 1.2)
                i0 = len(SV)
                for i in range(nu):
                    for j in range(nv):
                        x = (j / (nv - 1) - .5) * 2
                        bump_ = rng.normal() * .10
                        SV.append(c[i] + side * w[i] * x * (1 + .5 * bump_) + np.array([0, 0, 1.]) * (th[i] * (1 - abs(x) ** 2.4) * (1 + bump_) - abs(x) ** 2 * w[i] * .34 + .004))
                for i in range(nu - 1):
                    for j in range(nv - 1):
                        q0 = i0 + i * nv + j
                        SF.append((q0, q0 + 1, q0 + nv + 1, q0 + nv))
        z += high * rng.uniform(.017, .027) * (1.25 - .55 * s)
        k += 1
    # boughs
    for path in BV:
        L = np.linalg.norm(path[-1] - path[0])
        i0 = len(BF)
    V = np.concatenate(Q).reshape(-1, 3)
    n = len(V) // 4
    me = bpy.data.meshes.new('needles')
    me.vertices.add(len(V))
    me.vertices.foreach_set('co', V.astype(np.float32).ravel())
    me.loops.add(len(V))
    me.loops.foreach_set('vertex_index', np.arange(len(V), dtype=np.int32))
    me.polygons.add(n)
    me.polygons.foreach_set('loop_start', np.arange(n, dtype=np.int32) * 4)
    me.update(calc_edges=True)
    a = me.attributes.new('tone', 'FLOAT', 'FACE')
    a.data.foreach_set('value', np.concatenate([np.asarray(x).ravel() for x in tone]).astype(np.float32))
    me.materials.append(needles)
    o = bpy.data.objects.new('needles', me)
    bpy.context.scene.collection.objects.link(o)
    parts.append(o)
    wood_v, wood_f = [], []
    for path in BV:
        r = np.linspace(.0052, .0012, len(path)) * high ** .8 * .5
        i0 = len(wood_v)
        for q, rr in zip(path, r):
            for e in range(4):
                an = e * np.pi / 2
                wood_v.append(q + np.array([np.cos(an) * rr, 0, np.sin(an) * rr]) + np.array([0, np.cos(an) * rr, 0]))
        for i in range(len(path) - 1):
            for e in range(4):
                wood_f.append((i0 + i * 4 + e, i0 + i * 4 + (e + 1) % 4, i0 + (i + 1) * 4 + (e + 1) % 4, i0 + (i + 1) * 4 + e))
    parts.append(st.add('boughs', wood_v, wood_f, bark))
    parts.append(st.add('load', SV, SF, white, smooth=True))
    # one thing to copy
    with bpy.context.temp_override(active_object=parts[0], selected_editable_objects=parts, object=parts[0], selected_objects=parts):
        bpy.ops.object.join()
    parts[0].name = f'spruce{seed}'
    return parts[0]


def forest(name, trees, places):
    """places: x, y, z, scale. Each place gets one of the trees, turned at random."""
    rng = np.random.default_rng(len(places))
    places = np.asarray(places, float)
    pick = rng.integers(0, len(trees), len(places))
    for k, tree in enumerate(trees):
        w = places[pick == k]
        if len(w):
            st.scatter(f'{name}{k}', tree, np.stack([w[:, 0], w[:, 1], w[:, 2] - .05, w[:, 3], rng.random(len(w)) * 6.28,
                                                     np.zeros(len(w)), np.zeros(len(w))], 1))
