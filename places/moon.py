"""On the Moon, Earth in the sky and an Apollo lander nearby."""
import os
import numpy as np
from land import *
import stage as st
from stage import Mat, bpy
from sky import direction

EYE = 1.55
MODELS = os.environ.get('MODELS', '/tmp/models')


def ground(rings, spokes):
    near, far = .35, 26000.
    x, y, r, a, step = polar(rings, spokes, near, far)
    z = 7. * fbm(x, y, 420., 4, .5, 1, 0, step) * np.clip(r / 120, 0, 1)
    z += .55 * fbm(x, y, 46., 5, .5, 2, 0, step) * np.clip(r / 14, .12, 1)
    z += .05 * fbm(x, y, 2.6, 5, .55, 3, 0, step) + .011 * fbm(x, y, .32, 5, .62, 4, 0, step)
    # Mountains, rounded by billions of years of small impacts
    for az, dist, high, wide, seed in ((-48, 9200, 1750, 3600, 1), (-88, 12500, 1500, 4200, 2), (31, 10500, 2050, 3500, 3),
                                       (66, 8200, 1250, 2800, 4), (118, 12000, 1900, 4600, 5), (172, 10000, 1400, 4200, 6),
                                       (-138, 11000, 1950, 4300, 7), (-9, 17500, 1700, 4600, 8)):
        c = direction(az, 0) * dist
        q = np.hypot(x - c[0], y - c[1]) / wide
        lump = np.clip(1 - q * (1 + .45 * noise(x, y, wide * .7, 60 + seed)), 0, None)
        ridge = 1 + .40 * fbm(x + 999 * seed, y, wide * .62, 9, .43, 70 + seed, 0, step)
        z += high * (lump ** 1.35 / (lump ** 1.35 + .42)) * 1.42 * ridge
    z -= r ** 2 / (2 * 1737400.)
    rng = np.random.default_rng(12)
    lots = []

    def strew(count, lo, hi, reach, clear, soft):
        size = lo * (rng.random(count) * (1 - (lo / hi) ** 1.9) + (lo / hi) ** 1.9) ** (-1 / 1.9)
        size = lo * (1 - rng.random(count) * (1 - (lo / hi) ** 1.9)) ** (-1 / 1.9)
        d = np.sqrt(rng.random(count)) * reach
        t = rng.random(count) * 2 * np.pi
        for s, dd, tt in zip(size, d, t):
            if dd < s * .5 * 1.5 + clear:
                continue
            sf = np.clip(rng.beta(2.2, 1.5) + soft, 0, 1)
            lots.append((dd * np.sin(tt), dd * np.cos(tt), s / 2, s * (.17 - .11 * sf), sf))
    strew(5200, .16, 3., 34, .5, .15)
    strew(2600, 1.2, 26., 260, 3, 0)
    strew(2600, 9., 170., 2100, 24, 0)
    strew(5200, 90., 1500., 15000, 700, -.1)
    # Three that are where they look good
    lots += [(-8.5, 19., 5.2, 1.55, .12), (34., 82., 26., 6.2, .2), (-120., 210., 62., 13., .15)]
    lots.sort(key=lambda c: -c[2])
    z = z.astype(np.float64)
    ratio = np.log(far / near) / (rings - 1)
    craters(z, r, spokes, near, ratio, np.array(lots, np.float64))
    # Where somebody walked: from the lander to here, and around
    prints = np.zeros_like(z)
    for bx, by, ang, side in bootprints():
        ring = np.abs(r[:, 0] - np.hypot(bx, by)) < .4
        rows = np.nonzero(ring)[0]
        if not len(rows):
            continue
        s = slice(rows[0], rows[-1] + 1)
        dx, dy = x[s] - bx, y[s] - by
        u = dx * np.sin(ang) + dy * np.cos(ang)     # along the foot
        v = (dx * np.cos(ang) - dy * np.sin(ang)) * side
        wide = np.interp(u, [-.17, -.10, 0, .09, .17], [.040, .056, .049, .066, .040])
        inn = np.clip((wide - np.abs(v + .012 * np.sin(u * 9))) / .009, 0, 1) * np.clip((.172 - np.abs(u)) / .012, 0, 1)
        lip = np.exp(-(np.maximum(np.abs(v) - wide, np.abs(u) - .172) / .022) ** 2) * (inn < .5) * (np.hypot(u / .24, v / .12) < 1)
        tread = .5 + .5 * np.tanh(4 * np.sin(u * 2 * np.pi / .031))
        depth = inn * (.026 + .011 * tread) - lip * .008
        z[s] -= depth
        prints[s] = np.maximum(prints[s], inn)
    z -= z[0].mean()
    return x, y, r, z.astype(np.float32), prints, near, far


def bootprints():
    rng = np.random.default_rng(5)
    path = [np.array(p, float) for p in ((7.2, 13.6), (4.6, 10.6), (2.6, 7.2), (1.5, 4.2), (1.05, 2.4))]
    more = [np.array(p, float) for p in ((-.95, 2.1), (-1.9, 4.6), (-4.2, 8.4), (-6.2, 11.8))]
    third = [np.array(p, float) for p in ((-1.4, 1.1), (-3.6, .6), (-7.5, 2.2), (-13., 6.5))]
    out = []
    for line in (path, more, third):
        d = np.concatenate([[0], np.cumsum([np.linalg.norm(b - a) for a, b in zip(line, line[1:])])])
        for k, s in enumerate(np.arange(0, d[-1], .47)):
            p = np.array([np.interp(s, d, [q[i] for q in line]) for i in (0, 1)])
            q = np.array([np.interp(min(s + .3, d[-1]), d, [q[i] for q in line]) for i in (0, 1)])
            a = np.arctan2(*(q - p)) if s + .1 < d[-1] else 0
            side = 1 if k % 2 else -1
            p = p + side * .12 * np.array([np.cos(a), -np.sin(a)]) + rng.normal(size=2) * .025
            out.append((p[0], p[1], a + side * .12 + rng.normal() * .08, side))
    return out


def regolith():
    m = Mat('regolith')
    p = m.position
    big, mid, fine = m.noise(.05, 3, .5, p), m.noise(1.3, 6, .6, p), m.noise(24, 5, .7, p)
    # far off only what is large can be seen
    away = m.ramp(m.far, 150., 1500.)
    big = m.node('MixRGB', {0: away, 1: big, 2: m.noise(.0011, 7, .62, p)})
    mid = m.node('MixRGB', {0: m.ramp(m.far, 60., 600.), 1: mid, 2: m.noise(.012, 5, .6, p)})
    fine = m.node('MixRGB', {0: m.ramp(m.far, 15., 120.), 1: fine, 2: (.5, .5, .5, 1)})
    tone = m.math('ADD', m.math('MULTIPLY', big, .35), m.math('ADD', m.math('MULTIPLY', mid, .40), m.math('MULTIPLY', fine, .25)))
    base = m.mix(m.ramp(tone, .36, .64), (.105, .101, .096), (.205, .198, .188))
    # pressed and turned over dust is darker
    base = m.mix(m.math('MULTIPLY', m.attr('print'), .35), base, (.07, .067, .063))
    near = m.ramp(m.far, 2., 26., 1., 0.)
    grit = m.noise(170, 4, .75, p)
    speck = m.node('TexVoronoi', {'Vector': p, 'Scale': 62.}, feature='F1')
    pebbles = m.math('MULTIPLY', m.ramp(speck, .05, .33, 1., 0.), m.ramp(m.noise(9, 3, .6, p), .52, .7))
    h = m.math('ADD', m.math('MULTIPLY', fine, .55), m.math('ADD', m.math('MULTIPLY', grit, .16), m.math('MULTIPLY', pebbles, .5)))
    n = m.bump(h, .016, m.math('MULTIPLY', near, .95))
    n = m.bump(mid, .10, m.ramp(m.far, 30., 400., .5, 0.), n)
    return m.surface(base=base, rough=1., normal=n, spec=0., dr=.45)


def stone():
    m = Mat('stone')
    p = m.node('TexCoord', out=3)
    t = m.noise(3.2, 8, .68, p)
    base = m.mix(m.ramp(t, .35, .68), (.13, .126, .12), (.27, .262, .25))
    dust = m.ramp(m.node('SeparateXYZ', {0: m.node('NewGeometry', out=1)}, out=2), .35, .9)
    base = m.mix(m.math('MULTIPLY', dust, .55), base, (.17, .165, .157))
    n = m.bump(m.math('ADD', t, m.math('MULTIPLY', m.noise(21, 5, .7, p), .35)), .05, .8)
    return m.surface(base=base, rough=1., normal=n, spec=.1, dr=1.)


def foil(name, tone, dark, cells, rough):
    """Crinkled film as it was wrapped round the lander."""
    m = Mat(name)
    p = m.position
    wob = m.node('VectorMath', {0: p, 1: m.node('VectorMath', {0: m.noise(5, 3, .6, p, dims='3D'), 'Scale': .12}, operation='SCALE')}, operation='ADD')
    edge = m.node('TexVoronoi', {'Vector': wob, 'Scale': cells}, feature='DISTANCE_TO_EDGE')
    cell = m.node('TexVoronoi', {'Vector': wob, 'Scale': cells}, out=1)
    small = m.node('TexVoronoi', {'Vector': wob, 'Scale': cells * 3.3}, feature='F1')
    grey = m.node('SeparateColor', {0: cell})
    n = m.noise(cells * .45, 6, .65, p)
    base = m.mix(m.math('ADD', m.math('MULTIPLY', grey, .55), m.math('MULTIPLY', n, .5)), dark, tone)
    h = m.math('ADD', m.math('MULTIPLY', m.ramp(edge, 0, .32), .55), m.math('ADD', m.math('MULTIPLY', small, .35), m.math('MULTIPLY', n, .9)))
    return m.surface(base=base, metal=1., rough=m.math('ADD', rough, m.math('MULTIPLY', grey, .16)), normal=m.bump(h, .055, 1.))


def panels(name, light, dark, metal, rough):
    """Thin sheet, a little uneven, with stains and rows of seams."""
    m = Mat(name)
    p = m.position
    n = m.noise(2.2, 7, .62, p)
    brick = m.node('TexBrick', {'Vector': m.node('TexCoord', out=3), 'Color1': (1, 1, 1, 1), 'Color2': (.86, .86, .86, 1), 'Mortar': (.25, .25, .25, 1),
                                'Scale': 2.1, 'Mortar Size': .006, 'Brick Width': .5, 'Row Height': .33})
    base = m.mix(m.ramp(n, .35, .7), dark, light)
    base = m.mix(1., base, brick, 'MULTIPLY')
    h = m.math('ADD', m.math('MULTIPLY', n, .6), m.math('MULTIPLY', m.noise(9, 3, .5, p), .25))
    return m.surface(base=base, metal=metal, rough=m.math('ADD', rough, m.math('MULTIPLY', n, .2)), normal=m.bump(h, .03, .6))


def dress(holder):
    gold = foil('gold', (1., .60, .20), (.62, .27, .05), 7.5, .13)
    amber = foil('amber', (.72, .36, .09), (.30, .12, .03), 11, .18)
    black = foil('black', (.10, .10, .11), (.03, .03, .035), 6, .3)
    silver = panels('silver', (.80, .80, .81), (.52, .52, .54), .85, .28)
    white = panels('white', (.62, .61, .58), (.42, .41, .39), .0, .5)
    grey = panels('grey', (.28, .28, .29), (.12, .12, .125), .5, .4)
    use = {'blinn1': gold, 'blinn9': amber, 'blinn6': black, 'blinn2': grey, 'initial': black, 'blinn3': silver, 'blinn4': silver,
           'blinn5': gold, 'blinn7': white, 'blinn10': amber}
    def parts(o):
        yield o
        for c in o.children:
            yield from parts(c)
    for o in parts(holder):
        if o.type == 'MESH':
            for slot in o.material_slots:
                for k, v in use.items():
                    if slot.material and slot.material.name.startswith(k + 'SG') or slot.material and k == 'initial' and slot.material.name.startswith(k):
                        slot.material = v


def build(rings=900, spokes=1400, stones=1.):
    st.empty()
    x, y, r, z, prints, near, far = ground(rings, spokes)
    o = mesh('ground', x, y, z)
    attribute(o, 'print', prints)
    o.data.materials.append(regolith())
    st.camera(EYE)
    # Stones: many small, few big, more of them round the fresh crater
    rng = np.random.default_rng(8)
    mat = stone()
    kinds = [st.rock(20 + k, 5 if k < 5 else 4, mat, .8 if k % 3 else .6) for k in range(12)]
    def lay(count, lo, hi, reach, clear, centre=(0, 0), power=2.1):
        s = lo * (1 - rng.random(count) * (1 - (lo / hi) ** power)) ** (-1 / power)
        d = clear + np.sqrt(rng.random(count)) * (reach - clear)
        t = rng.random(count) * 2 * np.pi
        px, py = centre[0] + d * np.sin(t), centre[1] + d * np.cos(t)
        ok = (np.hypot(px, py) > 1.1 + s * 1.5) & (np.hypot(px - 9.2, py - 17.5) > 3.6)
        return np.stack([px, py, s], 1)[ok]
    n = lambda c: int(c * stones)
    where = np.concatenate([lay(n(9000), .018, .22, 13, .9), lay(n(5200), .06, .7, 60, 3), lay(n(3800), .25, 2.6, 380, 12),
                            lay(n(1800), 1.4, 9., 3200, 90), lay(n(900), .10, 1.15, 13, 5.2, (-8.5, 19.), 1.6),
                            np.array([[4.4, 5.6, .62], [5.1, 5.0, .34], [-3.4, 4.9, .42], [-16., 27., 2.3], [23., 31., 2.9]])])
    h = height_at(z, near, far, where[:, 0], where[:, 1])
    pick = rng.integers(0, len(kinds), len(where))
    pick[where[:, 2] > .3] = rng.integers(0, 5, (where[:, 2] > .3).sum())
    for k, thing in enumerate(kinds):
        w = where[pick == k]
        if len(w):
            st.scatter(f'stones{k}', thing, np.stack([w[:, 0], w[:, 1], h[pick == k] + w[:, 2] * rng.uniform(-.02, .16, len(w)), w[:, 2],
                                                      rng.random(len(w)) * 6.28, rng.normal(size=len(w)) * .3, rng.random(len(w)) * 6.28], 1))
    # The lander
    at = np.array([9.2, 17.5])
    holder, size = st.model(f'{MODELS}/apollo-lunar-module.glb', 7.0,
                            (*at, float(height_at(z, near, far, at[:1], at[1:])[0]) - .06), turn=238)
    dress(holder)
    print('lander', size)
    return z


if __name__ == '__main__':
    import sys, time
    from planets import render as sky, look as sky_look, panorama as pano
    t = time.time()
    build(1100, 1800, .6)
    d = pano(1024)
    light, sun = sky('moon', d, 2 * np.pi / 1024, None)
    st.sky_light(light, 1.)
    st.sun(sun, 9., (1, .97, .93))
    print('built', round(time.time() - t, 1))
    cam = bpy.context.scene.camera
    from sky import view
    for name, az, el, fov in [v for v in (('ahead', -2, 12, 95), ('left', -75, 3, 80), ('lander', 27, 4, 34), ('back', 165, 0, 90), ('down', -6, -28, 80)) if len(sys.argv) < 2 or v[0] in sys.argv[1:]]:
        t = time.time()
        st.look(cam, az, el, fov)
        st.shoot('/tmp/moon.exr', 960, 540, 40)
        im = st.read('/tmp/moon.exr')
        s = sky_look('moon', az, el, fov)
        view(f'/tmp/moon-{name}.png', im[..., :3] + (1 - im[..., 3:]) * s, 1.1)
        print(name, round(time.time() - t, 1))
