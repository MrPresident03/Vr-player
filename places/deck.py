"""A lounge on a space station, all window to the front: Jupiter or Saturn outside."""
import os
import numpy as np
import stage as st
from stage import Mat, bpy, box, sweep, turn, add, plain, glow
from sky import direction, fbm

EYE = 1.18
MODELS = os.environ.get('MODELS', '/tmp/models')
WARM = (1., .62, .30)


def at(az, r, z=0.):
    d = direction(az, 0) * r
    return np.array([d[0], d[1], z])


# --- materials ----------------------------------------------------------------------

def planks(name, light, dark, width=.13):
    m = Mat(name)
    p = m.position
    xyz = m.node('SeparateXYZ', {0: p})
    x, y = xyz.node.outputs[0], xyz.node.outputs[1]
    col = m.math('DIVIDE', x, width)
    row = m.math('FLOOR', col)
    shift = m.node('TexWhiteNoise', {'W': row}, noise_dimensions='1D')
    along = m.math('ADD', m.math('DIVIDE', y, 1.7), m.math('MULTIPLY', shift, 7.))
    piece = m.math('FLOOR', along)
    each = m.node('TexWhiteNoise', {'Vector': m.node('CombineXYZ', {0: row, 1: piece, 2: 0.})}, noise_dimensions='2D')
    # grain: noise drawn out along the plank
    q = m.node('CombineXYZ', {0: m.math('MULTIPLY', x, 26.), 1: m.math('MULTIPLY', y, 1.5), 2: m.math('MULTIPLY', each, 40.)})
    ring = m.noise(1., 7, .62, q, .9)
    pores = m.noise(1., 3, .7, m.node('CombineXYZ', {0: m.math('MULTIPLY', x, 420.), 1: m.math('MULTIPLY', y, 14.), 2: each}))
    tone = m.math('ADD', m.math('MULTIPLY', m.ramp(ring, .3, .72), .62), m.math('MULTIPLY', each, .42))
    base = m.mix(tone, dark, light)
    base = m.mix(m.ramp(pores, .58, .72, 0, .5), base, dark)
    fx, fy = m.math('FRACT', col), m.math('FRACT', along)
    ex = m.math('MINIMUM', fx, m.math('SUBTRACT', 1., fx))
    ey = m.math('MINIMUM', fy, m.math('SUBTRACT', 1., fy))
    gap = m.math('MINIMUM', m.ramp(ex, .004, .022), m.ramp(ey, .0004, .0022))
    base = m.mix(gap, (.006, .004, .003), base)
    h = m.math('ADD', gap, m.math('MULTIPLY', pores, .06))
    rough = m.math('ADD', .20, m.math('ADD', m.math('MULTIPLY', ring, .16), m.math('MULTIPLY', pores, .10)))
    return m.surface(base=base, rough=rough, normal=m.bump(h, .0025, .7), coat=.25, coatrough=.12)


def tiles(name, light, dark, size=.34):
    """Six-sided stone tiles with thin metal joints."""
    m = Mat(name)
    p = m.node('VectorMath', {0: m.position, 'Scale': 1 / size}, operation='SCALE')
    xyz = m.node('SeparateXYZ', {0: p})
    x, y = xyz.node.outputs[0], xyz.node.outputs[1]
    s = 1.7320508

    def cell(ox, oy):
        gx = m.math('SUBTRACT', m.math('FLOORED_MODULO', m.math('ADD', x, ox), 1.), .5)
        gy = m.math('SUBTRACT', m.math('FLOORED_MODULO', m.math('ADD', y, oy), s), s / 2)
        return gx, gy, m.math('ADD', m.math('MULTIPLY', gx, gx), m.math('MULTIPLY', gy, gy))
    a, b = cell(0., 0.), cell(.5, s / 2)
    which = m.math('LESS_THAN', a[2], b[2])
    pick = lambda u, v: m.math('ADD', m.math('MULTIPLY', which, u), m.math('MULTIPLY', m.math('SUBTRACT', 1., which), v))
    gx, gy = pick(a[0], b[0]), pick(a[1], b[1])
    ax, ay = m.math('ABSOLUTE', gx), m.math('ABSOLUTE', gy)
    hexd = m.math('MAXIMUM', ax, m.math('ADD', m.math('MULTIPLY', ax, .5), m.math('MULTIPLY', ay, .8660254)))
    joint = m.ramp(hexd, .484, .490)
    ident = m.node('TexWhiteNoise', {'Vector': m.node('CombineXYZ', {0: m.math('ROUND', m.math('MULTIPLY', m.math('SUBTRACT', x, gx), 2.)),
                                                                     1: m.math('ROUND', m.math('MULTIPLY', m.math('SUBTRACT', y, gy), 2.)), 2: 0.})}, noise_dimensions='2D')
    vein = m.noise(1.1, 9, .66, m.node('VectorMath', {0: p, 1: m.node('CombineXYZ', {0: m.math('MULTIPLY', ident, 90.), 1: 0., 2: 0.})}, operation='ADD'), 1.4)
    tone = m.math('ADD', m.math('MULTIPLY', m.ramp(vein, .38, .66), .6), m.math('MULTIPLY', ident, .4))
    base = m.mix(joint, m.mix(tone, dark, light), (.60, .44, .24))
    h = m.math('SUBTRACT', 1., joint)
    return m.surface(base=base, metal=joint, rough=m.math('ADD', .18, m.math('MULTIPLY', vein, .16)), normal=m.bump(h, .002, .5))


def brushed(name, base, rough=.32, metal=1.):
    m = Mat(name)
    c = m.node('TexCoord', out=3)
    n = m.noise(4., 5, .6, c)
    fine = m.noise(180., 2, .6, c)
    return m.surface(base=m.mix(m.math('MULTIPLY', m.ramp(n, .3, .75), .3), base, tuple(b * .55 for b in base)), metal=metal,
                     rough=m.math('ADD', rough - .06, m.math('MULTIPLY', n, .14)), normal=m.bump(fine, .0004, .5))


def cloth(name, base, scale=520.):
    m = Mat(name)
    c = m.node('TexCoord', out=3)
    u = m.node('TexWave', {'Vector': c, 'Scale': scale / 20, 'Distortion': .6, 'Detail': 1.}, wave_type='BANDS', bands_direction='X')
    v = m.node('TexWave', {'Vector': c, 'Scale': scale / 20, 'Distortion': .6, 'Detail': 1.}, wave_type='BANDS', bands_direction='Y')
    n = m.noise(5., 5, .6, c)
    k = m.math('MULTIPLY', m.math('ADD', u, v), .5)
    col = m.mix(m.math('ADD', m.math('MULTIPLY', k, .4), m.math('MULTIPLY', n, .5)), tuple(b * .55 for b in base), tuple(min(1, b * 1.25) for b in base))
    return m.surface(base=col, rough=.95, sheen=.35, normal=m.bump(m.math('ADD', k, m.math('MULTIPLY', n, 2.)), .0012, .8), spec=.15)


def leather(name, base):
    m = Mat(name)
    c = m.node('TexCoord', out=3)
    v = m.node('TexVoronoi', {'Vector': c, 'Scale': 150.}, feature='DISTANCE_TO_EDGE')
    n = m.noise(7., 6, .62, c)
    col = m.mix(m.ramp(n, .3, .75), tuple(b * .6 for b in base), base)
    h = m.math('ADD', m.math('MULTIPLY', m.ramp(v, 0, .2), .5), n)
    return m.surface(base=col, rough=m.math('ADD', .30, m.math('MULTIPLY', n, .25)), normal=m.bump(h, .0022, .7))


def leafy(name, base):
    m = Mat(name)
    a = m.attr('vein')
    n = m.noise(8., 4, .6, m.position)
    col = m.mix(a, m.mix(n, tuple(b * .55 for b in base), base), tuple(min(1, b * 1.8 + .02) for b in base))
    return m.surface(base=col, rough=.38, sss=.25, sssr=(.4, 1., .2), ssss=.01, normal=m.bump(a, .002, -.6))


# --- furniture ------------------------------------------------------------------------

def slab(profile, width, thick, material, where, face, tuft=0., name='slab', bulge=.012, rows=30):
    """A cushion along a side view (y back, z up), as wide as told; tuft: ribs across it."""
    from scipy.interpolate import splprep, splev
    p = np.asarray(profile, float)
    tck, _ = splprep(p.T, s=0, k=min(3, len(p) - 1))
    u = np.linspace(0, 1, 90)
    c = np.stack(splev(u, tck), 1)
    t = np.gradient(c, axis=0)
    t /= np.linalg.norm(t, axis=1, keepdims=True)
    n = np.stack([-t[:, 1], t[:, 0]], 1)
    length = np.concatenate([[0], np.cumsum(np.linalg.norm(np.diff(c, axis=0), axis=1))])
    rows_ = rows
    sec = np.linspace(0, 2 * np.pi, 4 * rows_, endpoint=False)
    # cross-section: a rounded box
    e = .16
    sx = np.sign(np.cos(sec)) * np.abs(np.cos(sec)) ** e
    sy = np.sign(np.sin(sec)) * np.abs(np.sin(sec)) ** e
    v = []
    for k in range(len(c)):
        end = min(1, (min(length[k], length[-1] - length[k]) + .001) / (thick * .5))
        round_ = np.sqrt(max(0, 1 - (1 - end) ** 2))
        rib = 1 - (np.exp(-((length[k] % tuft - tuft / 2) / (tuft * .10)) ** 2) * .30 if tuft else 0)
        for a, b in zip(sx, sy):
            up = b * thick / 2 * round_ * (rib if b > 0 else 1) + (bulge * (1 - a * a) if b > 0 else 0)
            v.append((a * (width / 2 - .012 * (1 - round_)), c[k, 0] + n[k, 0] * up, c[k, 1] + n[k, 1] * up))
    m = len(sec)
    f = [(k * m + s, k * m + (s + 1) % m, (k + 1) * m + (s + 1) % m, (k + 1) * m + s) for k in range(len(c) - 1) for s in range(m)]
    f += [tuple(range(m))[::-1], tuple((len(c) - 1) * m + s for s in range(m))]
    o = add(name, v, f, material, smooth=True, at=where)
    o.rotation_euler = (0, 0, np.radians(-face))
    return o


def chair(where, face, seat, shell, leg):
    """A low lounge chair looking towards `face`."""
    back = [(-.04 - .40, .40), (-.12, .385), (.18, .33), (.34, .36), (.44, .56), (.56, .86), (.63, 1.02)]
    p = [(-y, z) for y, z in back]
    slab([(y, z + .055) for y, z in p], .60, .11, seat, where, face, tuft=.135, name='seat')
    slab([(y - .005, z - .03) for y, z in p], .66, .035, shell, where, face, name='shell', bulge=0)
    w = np.asarray(where, float)
    c, s = np.cos(np.radians(-face)), np.sin(np.radians(-face))
    place = lambda x, y, z: w + np.array([x * c - y * s, x * s + y * c, z])
    turn([(0, .0), (.27, .0), (.28, .008), (.26, .018), (.05, .03), (.028, .05), (.028, .33), (.0, .33)], leg, 64, at=place(0, -.02, 0), name='foot')
    for x in (-.36, .36):
        sweep([place(x, .28, .36), place(x, .30, .52), place(x, .22, .575), place(x, -.10, .575), place(x, -.24, .55), place(x, -.27, .42)], .014, leg)
        slab([(.24, .592), (.0, .598), (-.18, .586)], .062, .026, shell, place(x, 0, 0), face, name='arm', bulge=.004, rows=8)


def table(where, top, leg, lamp=True):
    w = np.asarray(where, float)
    turn([(0, .455), (.255, .455), (.268, .462), (.268, .474), (.258, .48), (0, .48)], top, 96, at=w, name='top')
    turn([(0, 0), (.17, 0), (.175, .006), (.165, .014), (.02, .022), (.016, .05), (.016, .455), (0, .455)], leg, 48, at=w, name='leg')
    if lamp:
        l = w + np.array([-.10, .06, .48])
        turn([(0, 0), (.05, 0), (.052, .006), (.02, .012), (.0135, .03), (.0135, .20), (0, .20)], leg, 48, at=l, name='stand')
        turn([(.0, .245), (.03, .243), (.065, .225), (.085, .195), (.088, .182), (.082, .180), (.0, .186)], glow('shade', WARM, 5.5), 64, at=l, name='shade')
    cup = plain('cup', (.72, .69, .63), .25)
    c = w + np.array([.11, -.05, .48])
    turn([(0, .004), (.031, .004), (.036, .012), (.040, .05), (.041, .088), (.038, .089), (.036, .05), (.032, .014), (0, .012)], cup, 48, at=c, name='cup')
    turn([(0, .076), (.0375, .076)], plain('coffee', (.03, .012, .005), .08), 48, at=c, name='coffee')
    a = np.linspace(-1.2, 1.2, 12)
    sweep(c + np.stack([.036 + .026 * np.cos(a), np.zeros(12), .047 + .026 * np.sin(a)], 1), .005, cup, 8)
    box((.15, .21, .022), w + np.array([.02, -.15, .491]), leather('cover', (.05, .10, .11)), 24, .003)
    box((.146, .204, .016), w + np.array([.023, -.15, .4915]), plain('pages', (.75, .70, .60), .9), 24, .001)


def plant(where, pot, green, size=1., seed=1, leaves=34, high=1.25):
    """A pot with long stems and broad leaves that hang."""
    rng = np.random.default_rng(seed)
    w = np.asarray(where, float)
    turn([(0, 0), (.15, 0), (.17, .02), (.205, .36), (.21, .38), (.195, .385), (.185, .34), (0, .33)], pot, 64, at=w, name='pot')
    turn([(0, .345), (.187, .335)], plain('soil', (.02, .013, .008), 1.), 32, at=w, name='soil')
    stem = plain('stem', (.07, .13, .035), .5)
    V, F, A = [], [], []
    for k in range(leaves):
        a = k * 2.39996 + rng.normal() * .2
        lift = rng.uniform(.35, 1.)
        out = np.array([np.cos(a), np.sin(a), 0])
        reach, top = size * (.18 + .42 * (1 - lift) + .12 * rng.random()), size * high * (.38 + .62 * lift)
        t = np.linspace(0, 1, 14)[:, None]
        base = w + np.array([0, 0, .34]) + out * .05
        path = base + out * (reach * t ** 1.7) + np.array([0, 0, 1]) * (top * (t - .16 * t ** 3))
        sweep(path, np.linspace(.0085, .004, 14) * size, stem, 7)
        tip, dirn = path[-1], out * .85 + np.array([0, 0, .15 + .3 * lift])
        dirn /= np.linalg.norm(dirn)
        side = np.cross(dirn, [0, 0, 1])
        side /= np.linalg.norm(side)
        L, W = size * rng.uniform(.30, .46), size * rng.uniform(.085, .13)
        n0 = len(V)
        nu, nv = 22, 11
        for i in range(nu):
            s = i / (nu - 1)
            wide = W * np.sin(np.pi * s ** .72) ** .8 * (1 - .12 * s)
            droop = -.62 * s ** 1.9
            mid = tip + L * (dirn * s) + np.array([0, 0, L * droop])
            for j in range(nv):
                q = (j / (nv - 1) - .5) * 2
                wave = .012 * size * np.sin(s * 17 + k) * abs(q) ** 2
                V.append(mid + side * wide * q + np.array([0, 0, 1]) * (.33 * wide * abs(q) + wave))
                rib = np.exp(-(q / .05) ** 2) + .55 * max(0, np.cos((s * 11 - abs(q) * 1.9) * 2 * np.pi)) ** 14 * (abs(q) > .04)
                A.append(min(1, rib))
        for i in range(nu - 1):
            for j in range(nv - 1):
                F.append((n0 + i * nv + j, n0 + i * nv + j + 1, n0 + (i + 1) * nv + j + 1, n0 + (i + 1) * nv + j))
    o = add('leaves', V, F, green, smooth=True)
    a = o.data.attributes.new('vein', 'FLOAT', 'POINT')
    a.data.foreach_set('value', np.array(A, np.float32))


def telescope(where, az, el, brass, dark, wood):
    w = np.asarray(where, float)
    top = w + np.array([0, 0, 1.12])
    for k in range(3):
        a = k * 2 * np.pi / 3 + .4
        foot = w + np.array([np.cos(a) * .36, np.sin(a) * .36, 0])
        sweep([foot, foot * .45 + top * .55, top - np.array([0, 0, .06])], [.010, .014, .017], wood, 10)
        sweep([foot, foot + (top - foot) * .03], .013, brass, 10)
    turn([(0, -.07), (.03, -.07), (.035, -.03), (.022, .0), (.022, .05), (0, .05)], brass, 32, at=top, name='head')
    d = direction(az, el)
    c = top + np.array([0, 0, .09])
    tube = lambda a, b, r, m: sweep([c + d * a, c + d * (a + .002), c + d * (b - .002), c + d * b], [r * .985, r, r, r * .985], m, 48)
    tube(-.30, .52, .040, dark)
    tube(.50, .60, .047, brass)
    tube(-.32, -.27, .044, brass)
    tube(-.10, -.04, .0435, brass)
    tube(-.45, -.30, .020, brass)
    tube(-.52, -.44, .025, dark)
    tube(-.20, .05, .011, brass)


def books(where, width, seed):
    rng = np.random.default_rng(seed)
    colours = [(.22, .05, .04), (.05, .10, .16), (.09, .13, .08), (.45, .36, .24), (.03, .03, .035), (.30, .19, .08), (.50, .47, .42), (.12, .07, .13)]
    mats = [bpy.data.materials.get(f'book{k}') or plain(f'book{k}', c, .6) for k, c in enumerate(colours)]
    return rng, mats


# --- the room ---------------------------------------------------------------------------

def build(theme, sun):
    shine = np.degrees(np.arctan2(sun[0], sun[1]))
    st.empty()
    st.camera(EYE)
    jup = theme == 'jupiter'
    metal = brushed('metal', (.50, .50, .52), .34)
    dark = brushed('dark', (.055, .058, .065), .38, .9)
    brass = brushed('brass', (.80, .56, .27), .24)
    white = Mat('white')
    n = white.noise(3., 5, .6, white.node('TexCoord', out=3))
    white = white.surface(base=white.mix(n, (.58, .575, .56), (.70, .695, .68)), rough=.42, normal=white.bump(white.noise(260., 2, .5, white.position), .0004, .4))
    walnut = planks('walnut', (.23, .115, .052), (.060, .027, .012)) if jup else tiles('stone', (.085, .09, .10), (.018, .02, .025))
    wood = planks('panel', (.30, .165, .080), (.12, .056, .025), .24)
    seat = leather('tan', (.36, .155, .055)) if jup else cloth('wool', (.30, .31, .33))
    rug = cloth('rug', (.36, .33, .29) if jup else (.10, .13, .19), 240.)
    strip = glow('strip', WARM if jup else (1., .74, .48), 6.5)
    faint = glow('faint', WARM if jup else (.95, .80, .62), 2.2)

    # Floor, with a lip and light under it, and a lower walk along the window
    R = 3.7
    turn([(0, 0), (R, 0)], walnut, 160, name='floor', smooth=False)
    turn([(R - .02, .002), (R + .03, .002), (R + .035, -.005), (R + .035, -.05), (R - .06, -.055)], brass, 200, name='lip')
    turn([(R - .05, -.075), (R - .05, -.105)], strip, 200, name='lipstrip')
    turn([(R - .06, -.055), (R - .06, -.24), (4.75, -.24)], walnut if not jup else dark, 200, name='walk', smooth=False)
    # The ledge under the window
    turn([(4.72, -.24), (4.72, .16), (4.735, .18), (5.16, .20), (5.2, .19), (5.2, -.3)], white, 200, (-112, 112), name='ledge')
    turn([(4.70, .125), (4.70, .145)], faint, 200, (-112, 112), name='ledgestrip')
    turn([(4.92, .20), (4.92, .262), (4.94, .274), (5.20, .274), (5.24, .25), (5.24, .19)], dark, 200, (-112, 112), name='sill')

    # The dome: ribs of a ball round a point low in the room
    B, zc = 5.35, -.15
    for a in (-112, -84, -56, 56, 84, 112):
        e = np.radians(np.linspace(4, 66, 60))
        rib = np.stack([np.zeros(60), np.cos(e) * B, zc + np.sin(e) * B], 1)
        nn = np.stack([np.zeros(60), np.cos(e), np.sin(e)], 1)
        V, F = [], []
        for k in range(60):
            for sx, sn in ((-.038, -.10), (-.046, -.092), (-.046, .02), (.046, .02), (.046, -.092), (.038, -.10)):
                V.append(rib[k] + nn[k] * sn + np.array([sx, 0, 0]))
        for k in range(59):
            for s in range(6):
                F.append((k * 6 + s, k * 6 + (s + 1) % 6, (k + 1) * 6 + (s + 1) % 6, (k + 1) * 6 + s))
        o = add('rib', V, F, white, bevel=0)
        o.rotation_euler = (0, 0, np.radians(-a))
        # a thin line of light on its inner side
        V = [rib[k] + nn[k] * -.1015 + np.array([sx, 0, 0]) for k in range(4, 56) for sx in (-.006, .006)]
        l = add('riblight', V, [(2 * k, 2 * k + 1, 2 * k + 3, 2 * k + 2) for k in range(51)], faint)
        l.rotation_euler = (0, 0, np.radians(-a))
        for k in range(5, 58, 6):
            for sx in (-.03, .03):
                q = rib[k] + nn[k] * -.096 + np.array([sx, 0, 0])
                c, s = np.cos(np.radians(-a)), np.sin(np.radians(-a))
                b = turn([(0, .004), (.006, .003), (.008, 0)], metal, 12, at=(q[0] * c - q[1] * s, q[0] * s + q[1] * c, q[2]), name='bolt')
                b.rotation_euler = st.Vector(-np.array([nn[k][0] * c - nn[k][1] * s, nn[k][0] * s + nn[k][1] * c, nn[k][2]])).to_track_quat('Z', 'Y').to_euler()
    ring = lambda e, r=B: (np.cos(np.radians(e)) * r, zc + np.sin(np.radians(e)) * r)
    top = [ring(64.5, B - .13), ring(66, B - .16), ring(69, B - .15), ring(69.5, B - .10), ring(69, B + .03), ring(64, B + .03), ring(64.5, B - .13)]
    turn(top, white, 200, name='crown')
    turn([ring(66.6, B - .158), ring(68.2, B - .156)], faint, 200, name='crownlight')
    turn([ring(e, B - .09) for e in np.linspace(69, 90, 14)], dark, 160, name='roof')
    for e in (74, 80):
        turn([ring(e - .25, B - .12), ring(e, B - .125), ring(e + .25, B - .12)], brass, 160, name='roofline')

    # Behind: a curved wall with a door, shelves and plants
    turn([(5.34, -.3), (5.34, 3.2)], white, 120, (110.5, 249.5), name='shellwall')
    for a in (111.5, 248.5):
        box((.9, .10, 3.6), at(a, 5.16, 1.35), white, a, .012)
    H = 3.05
    for k, a in enumerate(np.arange(120, 241, 12.)):
        p = at(a, 4.95, 1.38)
        if abs(a - 180) < 1:
            continue
        if abs(a - 180) < 13:
            box((1.0, .09, H), p, wood, a, .012)
            continue
        shelf = a in (144., 156., 204., 216.)
        if not shelf:
            box((1.0, .09, H), p, wood if k % 2 == 0 else white, a, .012)
        else:
            box((1.0, .05, H), at(a, 5.22, 1.38), dark, a, .006)
            for s in (-.49, .49):
                c, si = np.cos(np.radians(-a)), np.sin(np.radians(-a))
                q = at(a, 5.06, 1.38) + np.array([s * c, s * si, 0])
                box((.03, .34, H), q, wood, a, .004)
            rng, mats = books(None, 1, int(a))
            for lvl in range(7):
                z = -.10 + lvl * .43
                box((.97, .33, .028), at(a, 5.05, z), wood, a, .004)
                box((.90, .012, .010), at(a, 4.905, z - .019), faint, a, 0)
                x = -.45
                while x < .43:
                    if rng.random() < .16:
                        x += rng.uniform(.08, .26)
                        continue
                    t, h, dd = rng.uniform(.016, .05), rng.uniform(.19, .30), rng.uniform(.14, .2)
                    c, si = np.cos(np.radians(-a)), np.sin(np.radians(-a))
                    q = at(a, 4.93 + dd / 2, z + .014 + h / 2) + np.array([(x + t / 2) * c, (x + t / 2) * si, 0])
                    b = box((t * .95, dd, h), q, mats[rng.integers(len(mats))], a, .0015)
                    if rng.random() < .12:
                        b.rotation_euler = (0, np.radians(rng.uniform(-9, 9)), b.rotation_euler[2])
                    x += t
    for a in np.arange(114, 247, 12.):
        if abs(a - 180) > 13:
            box((.022, .012, H - .1), at(a, 4.93, 1.38), faint if round(a) % 24 == 18 else dark, a, 0)
    turn([(4.8, 2.9), (4.86, 2.93), (5.3, 2.96), (5.3, 3.1), (4.2, 4.2), (3., 4.62)], white, 120, (113, 247), name='soffit')
    turn([(4.80, 2.885), (4.84, 2.905)], strip, 120, (120, 240), name='soffitstrip')
    box((1.36, .16, 2.5), at(180, 4.99, 1.02), dark, 180, .02)
    box((1.02, .17, 2.22), at(180, 4.985, .87), metal, 180, .03)
    box((.012, .18, 2.2), at(180, 4.98, .87), dark, 180, 0)
    box((1.16, .02, .02), at(180, 4.90, 2.14), strip, 180, 0)

    # Where one sits: a round cushion seat; a rug
    turn([(0, .008), (2.0, .008), (2.03, .004), (2.04, 0)], rug, 160, name='rug')
    turn([(0, .40), (.55, .405), (.72, .40), (.80, .375), (.83, .33), (.82, .22), (.80, .16), (.74, .14), (.70, .02), (0, .02)], seat, 160, name='pouf')
    turn([(.805, .30), (.838, .297), (.805, .292)], brass, 160, name='poufline')
    green = leafy('leaf', (.045, .16, .035))
    pot = plain('pot', (.62, .60, .56) if jup else (.05, .055, .065), .55)
    shell = wood if jup else white
    chair(at(-68, 2.45), -20, seat, shell, brass if jup else metal)
    chair(at(66, 2.55), 18, seat, shell, brass if jup else metal)
    table(at(-47, 2.45), walnut if jup else dark, brass if jup else metal)
    table(at(92, 2.3), walnut if jup else dark, brass if jup else metal, lamp=False)
    plant(at(-100, 3.25), pot, green, 1.15, 3)
    plant(at(103, 3.2), pot, green, 1.3, 5, 40)
    plant(at(163, 4.35, 0), pot, green, .95, 8, 26)
    telescope(at(41, 3.2), 8, 30, brass if jup else metal, dark if not jup else white, wood)

    # Outside: the station's wings and a visitor
    cells = Mat('cells')
    c = cells.node('TexCoord', out=3)
    grid = cells.node('TexBrick', {'Vector': c, 'Color1': (.010, .014, .045, 1), 'Color2': (.016, .022, .060, 1), 'Mortar': (.38, .36, .33, 1),
                                   'Scale': 1., 'Mortar Size': .012, 'Brick Width': .5, 'Row Height': .5}, offset=0.)
    cells = cells.surface(base=grid, rough=.22, metal=.4, coat=1., coatrough=.05)
    hull = Mat('hull')
    c = hull.node('TexCoord', out=3)
    n = hull.noise(.6, 6, .6, c)
    br = hull.node('TexBrick', {'Vector': c, 'Color1': (.62, .61, .59, 1), 'Color2': (.50, .50, .49, 1), 'Mortar': (.12, .12, .12, 1),
                                'Scale': .7, 'Mortar Size': .008, 'Brick Width': .7, 'Row Height': .4})
    hull = hull.surface(base=hull.mix(hull.ramp(n, .3, .8, 0, .4), br, (.25, .245, .24)), rough=.5, metal=.2, normal=hull.bump(br, .02, .4))
    for side in (-1, 1):
        o = at(side * 100, 17, -4.5)
        out = direction(side * 84, 4)
        sweep([o * .35 + np.array([0, 0, -4.]), o + out * 2, o + out * 46], .42, hull, 20)
        for k in range(6):
            c0 = o + out * (8 + k * 7.)
            for up in (-1, 1):
                box((5.6, .07, 13.), c0 + np.array([0, 0, up * 7.6]), cells, shine, .01)
    turn([(0, -1.0), (5.3, -1.0), (5.6, -1.3), (5.6, -2.6), (4.6, -3.6), (4.6, -7), (6, -8), (6, -14), (4, -16), (0, -16)], hull, 96, name='hull')
    if jup:
        st.model(f'{MODELS}/juno-a-.glb', None, tuple(direction(-52, 6) * 62), turn=30, tilt=(62, 20))
    else:
        st.model(f'{MODELS}/cassini-huygens-a-.glb', None, tuple(direction(50, 5) * 34), turn=-40, tilt=(18, 24))


if __name__ == '__main__':
    import sys, time
    from planets import render as sky, look as sky_look, panorama as pano
    from sky import view
    theme = sys.argv[1]
    t = time.time()
    light, sun = sky(theme, pano(1024), 2 * np.pi / 1024, None)
    build(theme, sun)
    st.sky_light(light, 4.)
    st.sun(sun, 2.2, (1, .95, .88))
    print('built', round(time.time() - t, 1), len(bpy.data.objects))
    cam = bpy.context.scene.camera
    for name, az, el, fov in (('ahead', 0, 8, 104), ('left', -75, 2, 90), ('right', 72, 2, 90), ('back', 180, 2, 95), ('down', 0, -40, 90)):
        if len(sys.argv) > 2 and name not in sys.argv[2:]:
            continue
        t = time.time()
        st.look(cam, az, el, fov)
        st.shoot('/tmp/deck.exr', 960, 540, 64, .03)
        im = st.read('/tmp/deck.exr')
        s = sky_look(theme, az, el, fov)
        view(f'/tmp/{theme}-{name}.png', im[..., :3] + (1 - im[..., 3:]) * s, 1.1)
        print(name, round(time.time() - t, 1))
