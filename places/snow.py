"""Two winter places: northern lights over a frozen lake, and a terrace high in the Alps."""
import os
import sys
import numpy as np
from numba import njit, prange
import land
from land import polar, mesh, attribute, height_at
import stage as st
from stage import Mat, bpy, box, sweep, turn, add, plain, glow
from sky import direction, smooth, stars, splat, window, view
from sky import panorama as pano
import trees
from deck import planks, cloth, brushed, slab, WARM, at

EYE = 1.32


# --- northern lights ---------------------------------------------------------------

@njit(parallel=True, cache=True, fastmath=True)
def aurora(d, steps=170):
    """Light of hanging curtains 95 to 300 km up, followed along each line of sight."""
    n = d.shape[0]
    out = np.zeros((n, 3), np.float32)
    for i in prange(n):
        x, y, z = d[i, 0], d[i, 1], d[i, 2]
        if z < .015:
            continue
        zz = max(z, .03)
        for s in range(steps):
            t = (s + .5) / steps
            h = 95. + 215. * t ** 1.6
            dh = 215. * 1.6 * t ** .6 / steps
            # over a round Earth: from low down one doesn't see for ever
            far = h / zz
            far = far / (1 + far / 2600.)
            px, py = x / zz * far * zz, y / zz * far * zz
            # three curtains that wander about lines from left to right
            for c in range(3):
                off = (150., 330., 40.)[c]
                a = (.10, -.16, .55)[c]
                u = px * np.cos(a) + py * np.sin(a)
                v = -px * np.sin(a) + py * np.cos(a) - off
                w = 80. * land._noise(u / 260. + c * 7.3, v / 900. + 1.7, 5 + c) + 26. * land._noise(u / 74., v / 400. + c, 15 + c) \
                    + 7. * land._noise(u / 19., v / 160., 25 + c)
                q = v - w
                thick = 5.5 + 5. * abs(land._noise(u / 120., 3.1 + c, 35 + c))
                e = np.exp(-(q / thick) ** 2) + .16 * np.exp(-abs(q) / 38.) * (q > -60)
                if e < .004:
                    continue
                # rays: stripes along the curtain, the same at every height
                ray = .45 + .55 * land._noise(u / 7.5, c * 3.3, 45 + c) + .35 * land._noise(u / 2.3, c * 1.3, 55 + c)
                ray = max(.12, ray + .35)
                part = max(0., .34 + 1.25 * land._noise(u / 210. + 4.1 * c, .7, 65 + c))
                top = 30. + 48. * ray
                low = 1. / (1 + np.exp(-(h - 101.) / 1.7))
                body = low * np.exp(-(h - 100.) / top)
                k = e * part * ray * dh * (1., .75, .5)[c] / zz ** .35 * .0030
                g = body
                red = low * np.exp(-((h - 215.) / 55.) ** 2) * .30 * ray
                rim = np.exp(-((h - 99.) / 3.2) ** 2) * .55 * max(0., ray - .6)
                out[i, 0] += k * (g * .07 + red * 1.5 + rim * .9)
                out[i, 1] += k * (g * 1. + red * .10 + rim * .12)
                out[i, 2] += k * (g * .30 + red * 1.05 + rim * .72)
    return out


def night(d, pixel, project, wrap=True):
    out, v, flux, tint = stars(d, pixel, seed=41, density=.9, milky=(70, 28), band=.55)
    up = d[..., 2]
    # air: a little light low down
    out = out * smooth(-.02, .28, up)[..., None] + np.exp(-np.abs(up) / .13)[..., None] * np.array([.0011, .0024, .0036], np.float32)
    out += np.array([.0005, .0009, .0020], np.float32)
    a = aurora(d.reshape(-1, 3).astype(np.float64)).reshape(d.shape)
    out = out + a * (1 - .35 * np.exp(-np.clip(up, 0, 1) / .10))[..., None]
    if project is not None:
        keep = v[:, 2] > .01
        fade = smooth(.0, .30, v[:, 2])
        splat(out, v[keep], (flux * fade)[keep] * .16, tint[keep], project, wrap)
    return out.astype(np.float32)


# --- the lake -----------------------------------------------------------------------

def shore(x, y):
    """Metres from the lake's edge, + is land. The lake lies ahead."""
    r, a = np.hypot(x, y), np.arctan2(x, y)
    n = land.fbm(x, y, 60., 4, .5, 3)
    edge = np.interp(np.degrees(a), [-180, -100, -72, -50, -20, 0, 25, 45, 62, 80, 110, 180],
                     [0, 0, 12, 70, 135, 165, 150, 95, 34, 9, 0, 0])
    outer = r - edge * (1 + .16 * n)
    near = 4.6 - (y + .35 * x * np.sign(x) * .22 + 1.2 * land.noise(x, y, 7., 9))
    return np.maximum(outer, near)


def lake_ground(rings, spokes):
    near, far = .3, 9000.
    x, y, r, a, step = polar(rings, spokes, near, far)
    s = shore(x, y)
    rise = np.clip(s, 0, None)
    z = .42 * (1 - np.exp(-rise / 1.3)) + .028 * np.clip(rise - 4, 0, 200) + .5 * land.fbm(x, y, 13., 4, .5, 11, 0, step) * smooth(1, 9, s)
    z += .09 * land.fbm(x, y, 2.4, 3, .45, 12, 0, step) * smooth(-.3, 1.5, s) + .006 * land.fbm(x, y, .22, 3, .5, 13, 0, step)
    # hills
    for az, dist, high, wide, seed in ((-24, 5200, 520, 2300, 1), (16, 6200, 690, 2500, 2), (52, 4800, 430, 2100, 3), (-62, 5000, 470, 2400, 4),
                                       (100, 4600, 400, 2400, 5), (170, 4500, 380, 2600, 6), (-120, 4600, 420, 2300, 7)):
        c = direction(az, 0) * dist
        q = np.hypot(x - c[0], y - c[1]) / wide
        z += high * np.exp(-(q * 1.55) ** 2) * (1 + .33 * land.fbm(x + 77 * seed, y, 1500., 7, .47, 20 + seed, 0, step))
    ice = smooth(.10, -.25, s)
    z = z * (1 - ice) - .05 * ice
    # wind has left snow lying on the ice
    drift = land.fbm(x * .55 + y * .25, y * 1.5, 9., 5, .55, 31, 0, step) + .5 * land.noise(x, y, 34., 32)
    cover = smooth(-.10, .16, drift + .55 * smooth(-3., 0., s) + .35 * smooth(60, 160, r))
    z += ice * cover * (.028 + .02 * np.clip(drift, 0, 1))
    # the path to the cabin, trodden
    prints = np.zeros_like(z)
    rng = np.random.default_rng(3)
    line = np.array([(1.5, .4), (3.2, 1.0), (5.6, 2.1), (8.4, 3.4), (10.6, 4.4)])
    d = np.concatenate([[0], np.cumsum(np.linalg.norm(np.diff(line, axis=0), axis=1))])
    for k, q in enumerate(np.arange(0, d[-1], .23)):
        p = np.array([np.interp(q, d, line[:, i]) for i in (0, 1)]) + rng.normal(size=2) * .13
        dx, dy = x - p[0], y - p[1]
        m = np.exp(-((dx * .92 + dy * .39) / .17) ** 2 - ((dy * .92 - dx * .39) / .085) ** 2)
        prints = np.maximum(prints, m)
    z -= .085 * smooth(.25, .75, prints)
    z -= float(z[0].mean())
    return x, y, r, z.astype(np.float32), s, ice, cover, prints, near, far


def lake_material():
    """Snow, and clear black ice where the wind has swept it."""
    i = Mat('lake')
    white = trees.snow_nodes(i, True)
    p = i.position
    crack = i.node('TexVoronoi', {'Vector': i.node('VectorMath', {0: p, 1: i.node('VectorMath', {0: i.noise(.7, 4, .6, p), 'Scale': 1.6}, operation='SCALE')}, operation='ADD'),
                                  'Scale': .42}, feature='DISTANCE_TO_EDGE')
    line = i.ramp(crack, .002, .016, 1., 0.)
    cloud = i.noise(1.1, 7, .65, p)
    bubble = i.ramp(i.node('TexVoronoi', {'Vector': p, 'Scale': 16.}), .10, .22, 1., 0.)
    base = i.mix(i.math('MAXIMUM', i.math('MULTIPLY', line, .75), i.math('MULTIPLY', bubble, i.ramp(cloud, .5, .62, 0, .55))),
                 i.mix(i.ramp(cloud, .35, .7), (.006, .016, .022), (.022, .050, .062)), (.42, .52, .58))
    h = i.math('ADD', i.math('MULTIPLY', cloud, .5), i.math('MULTIPLY', line, .3))
    ice = i.bsdf(base=base, rough=i.math('ADD', .045, i.math('MULTIPLY', i.ramp(cloud, .4, .8), .16)), spec=.55, normal=i.bump(h, .010, .22))
    edge = i.ramp(i.math('ADD', i.attr('ice'), i.math('MULTIPLY', i.math('SUBTRACT', i.noise(5., 5, .65, p), .5), .5)), .40, .60)
    i.l.new(i.node('MixShader', {0: edge, 1: white, 2: ice}), i.out.inputs[0])
    return i.m


def cabin(where, face, white, ground_z, bright=.26):
    """Round logs, small warm windows, a deep load of snow on the roof."""
    log = Mat('log')
    c = log.node('TexCoord', out=3)
    q = log.node('Mapping', {0: c, 'Scale': (1.2, 14, 14)})
    n = log.noise(1.6, 7, .62, q)
    ck = log.noise(1., 4, .7, log.node('Mapping', {0: c, 'Scale': (2., 60, 60)}))
    log = log.surface(base=log.mix(log.ramp(ck, .60, .72, 0, .7), log.mix(n, (.050, .026, .013), (.20, .115, .058)), (.012, .007, .004)), rough=.75,
                      normal=log.bump(log.math('ADD', n, ck), .008, .7))
    trim = planks('trim', (.16, .085, .042), (.05, .025, .012), .11)
    parts = []
    W, D, H, R = 5.6, 4.6, 2.25, .125
    rows = int(H / (R * 1.82)) + 1
    for k in range(rows):
        z = R + k * R * 1.82
        for y in (-D / 2, D / 2):
            for x0, x1 in (((-W / 2 - .32, W / 2 + .32),) if y > 0 or not (.72 < z < 1.72 or z < 1.95) else
                           ((-W / 2 - .32, -1.95), (-.95, .45), (1.35, W / 2 + .32)) if .72 < z < 1.72 else ((-W / 2 - .32, .45), (1.35, W / 2 + .32)) if z < 1.95 else ((-W / 2 - .32, W / 2 + .32),)):
                parts.append(sweep([(x0, y, z), (x0 + .01, y, z), (x1 - .01, y, z), (x1, y, z)], [R * .96, R, R, R * .96], log, 20))
        for x in (-W / 2, W / 2):
            o = sweep([(-D / 2 - .32, 0, 0), (-D / 2 - .31, 0, 0), (D / 2 + .31, 0, 0), (D / 2 + .32, 0, 0)], [R * .96, R, R, R * .96], log, 20)
            o.rotation_euler = (0, 0, np.pi / 2)
            o.location = (x, 0, z + R * .91)
            parts.append(o)
    # gables
    for x in (-W / 2, W / 2):
        parts.append(add('gable', [(x - .05, -D / 2, H + .1), (x - .05, D / 2, H + .1), (x - .05, 0, H + 1.62), (x + .05, -D / 2, H + .1), (x + .05, D / 2, H + .1), (x + .05, 0, H + 1.62)],
                         [(0, 1, 2), (3, 5, 4), (0, 3, 4, 1), (1, 4, 5, 2), (2, 5, 3, 0)], trim))
    y0 = -D / 2
    pane = Mat('pane')
    u = pane.node('TexCoord', out=3)
    v = pane.noise(1.7, 3, .5, u)
    xz = pane.node('SeparateXYZ', {0: u})
    ax, up = pane.math('ABSOLUTE', xz.node.outputs[0]), xz.node.outputs[2]
    # curtains to both sides, brighter towards the lamp within
    hang = pane.ramp(pane.math('ADD', ax, pane.math('MULTIPLY', up, -.10)), .23, .25)
    fold = pane.math('ADD', .62, pane.math('MULTIPLY', pane.math('SINE', pane.math('MULTIPLY', ax, 118.)), .30))
    lamp = pane.math('ADD', .30, pane.math('MULTIPLY', pane.ramp(up, -.45, .35), .75))
    room = pane.mix(pane.ramp(up, -.38, -.30), (.16, .055, .018), pane.mix(v, (1., .42, .13), (1., .60, .27)))
    light = pane.mix(hang, room, pane.mix(fold, (.10, .010, .004), (.75, .16, .045)))
    pane.l.new(pane.node('Emission', {'Color': light, 'Strength': pane.math('MULTIPLY', lamp, bright)}), pane.out.inputs[0])
    pane = pane.m
    for x, w, zc, h in ((-1.45, .96, 1.22, .96),):
        parts += [box((w, .02, h), (x, y0 + .05, zc), pane, 0, 0), box((w + .14, .06, .08), (x, y0 - .10, zc + h / 2 + .03), trim), box((w + .20, .12, .06), (x, y0 - .12, zc - h / 2 - .03), trim),
                  box((.08, .06, h + .1), (x - w / 2 - .02, y0 - .10, zc), trim), box((.08, .06, h + .1), (x + w / 2 + .02, y0 - .10, zc), trim),
                  box((.035, .04, h), (x, y0 - .02, zc), trim), box((w, .04, .035), (x, y0 - .02, zc + .06), trim)]
        parts.append(st.slab_snow((w + .16, .12), (x, y0 - .13, zc - h / 2 + .0), white, .05))
    door = planks('door', (.14, .072, .035), (.045, .022, .010), .16)
    parts += [box((.86, .06, 1.92), (.90, y0 + .0, .97), door, 0, .006), box((.10, .10, 2.0), (.42, y0 - .06, 1.0), trim), box((.10, .10, 2.0), (1.38, y0 - .06, 1.0), trim),
              box((1.1, .10, .10), (.90, y0 - .06, 2.0), trim), box((.24, .02, .34), (.90, y0 - .04, 1.45), pane, 0, 0)]
    # roof and its snow
    slope = np.arctan2(1.62, D / 2)
    for s in (-1, 1):
        o = box((W + 1.1, D / 2 / np.cos(slope) + .75, .10), (0, s * (D / 4 + .16), H + .92 - .02), trim, 0, .01)
        o.rotation_euler = (-s * slope, 0, 0)
        parts.append(o)
    nx, ny = 90, 90
    X, Y = np.meshgrid(np.linspace(-1, 1, nx), np.linspace(-1, 1, ny))
    hx, hy = W / 2 + .66, D / 2 + .62
    wx, wy = X * hx, Y * hy
    roof = H + 1.70 - np.sqrt(wy ** 2 + .03) * np.tan(slope)
    e = np.clip(np.minimum((1 - np.abs(X)) * hx, (1 - np.abs(Y)) * hy) / .30, 0, 1)
    lump = .52 * np.sqrt(np.clip(1 - (1 - e) ** 2.2, 0, 1)) * (1 + .22 * land.fbm(wx + 5, wy, 1.6, 4, .5, 71))
    Z = np.concatenate([(roof + .06 + lump).ravel(), (roof + .05).ravel()])
    V = np.stack([np.tile((wx * (1 + .012 * lump)).ravel(), 2), np.tile((wy * (1 + .02 * lump)).ravel(), 2), Z], 1)
    i = (np.arange(ny - 1)[:, None] * nx + np.arange(nx - 1)[None]).ravel()
    F = np.stack([i, i + 1, i + nx + 1, i + nx], 1)
    parts.append(add('roofsnow', V, np.concatenate([F, F[:, ::-1] + nx * ny]), white, smooth=True))
    ice = plain('icicle', (.75, .85, .92), .08, through=.8, ior=1.31)
    rng = np.random.default_rng(6)
    for k in range(46):
        x = rng.uniform(-W / 2 - .5, W / 2 + .5)
        L = rng.uniform(.05, .34) * (1 if rng.random() < .8 else 1.5)
        y = -D / 2 - .58
        z = H + 1.70 - np.sqrt(y ** 2 + .03) * np.tan(slope) + .05
        parts.append(sweep([(x, y, z), (x + rng.normal() * .004, y, z - L * .5), (x, y, z - L)], [.014, .008, .001], ice, 8))
    parts.append(box((.62, .62, 1.7), (-1.5, .9, H + 1.75), plain('chimney', (.16, .15, .15), .9), 0, .02))
    parts.append(st.slab_snow((.70, .70), (-1.5, .9, H + 2.6), white, .22))
    # a lantern by the door
    parts += lantern((.18, y0 - .26, 1.62), hung=True)
    holder = bpy.data.objects.new('cabin', None)
    bpy.context.scene.collection.objects.link(holder)
    for o in parts:
        o.parent = holder
    holder.location = (*where, ground_z)
    holder.rotation_euler = (0, 0, np.radians(-face + 180))
    return holder


def lantern(where, hung=False, size=1.):
    """A storm lantern with a candle's light."""
    m = bpy.data.materials.get('iron') or brushed('iron', (.045, .045, .05), .42, .85)
    f = bpy.data.materials.get('flame') or glow('flame', (1., .50, .17), 42.)
    wax = bpy.data.materials.get('wax') or plain('wax', (.80, .66, .46), .5, glow=(1., .5, .18), glows=.9)
    w = np.asarray(where, float)
    k = size
    out = [turn([(0, 0), (.075 * k, 0), (.078 * k, .012 * k), (.070 * k, .024 * k), (0, .024 * k)], m, 48, at=w),
           turn([(.078 * k, .215 * k), (.080 * k, .222 * k), (.045 * k, .265 * k), (.028 * k, .270 * k), (.028 * k, .292 * k), (.040 * k, .296 * k), (0, .310 * k)], m, 48, at=w),
           turn([(0, .024 * k), (.026 * k, .024 * k), (.027 * k, .10 * k), (.022 * k, .104 * k), (0, .098 * k)], wax, 32, at=w),
           turn([(0, .106 * k), (.0055 * k, .114 * k), (.0075 * k, .126 * k), (.004 * k, .146 * k), (0, .160 * k)], f, 24, at=w)]
    for a in range(4):
        q = a * np.pi / 2 + .6
        c, s = np.cos(q) * .072 * k, np.sin(q) * .072 * k
        out.append(sweep([w + (c, s, .02 * k), w + (c, s, .12 * k), w + (c, s, .22 * k)], .0035 * k, m, 8))
    t = np.linspace(0, np.pi, 20)
    out.append(sweep(w + np.stack([np.cos(t) * .066 * k, np.zeros(20), .26 * k + np.sin(t) * .11 * k], 1), .0028 * k, m, 8))
    return out


def slab_snow(size, where, material, thick=.08, seed=1):
    """A pillow of snow on something flat."""
    nx, ny = 40, 40
    X, Y = np.meshgrid(np.linspace(-1, 1, nx), np.linspace(-1, 1, ny))
    hx, hy = size[0] / 2, size[1] / 2
    e = np.clip(np.minimum((1 - np.abs(X)) * hx, (1 - np.abs(Y)) * hy) / min(thick * .9, hx, hy), 0, 1)
    z = thick * np.sqrt(np.clip(1 - (1 - e) ** 2, 0, 1)) * (1 + .25 * land.fbm(X * hx + where[0] * 3 + seed, Y * hy + where[1], .22, 3, .5, 5))
    V = np.stack([(X * hx).ravel(), (Y * hy).ravel(), z.ravel()], 1)
    i = (np.arange(ny - 1)[:, None] * nx + np.arange(nx - 1)[None]).ravel()
    return add('pillow', V, np.stack([i, i + 1, i + nx + 1, i + nx], 1), material, smooth=True, at=where)


st.slab_snow = slab_snow


def build_lake(rings, spokes, dense=1.):
    st.empty()
    st.camera(EYE)
    x, y, r, z, s, ice, cover, prints, near, far = lake_ground(rings, spokes)
    white = trees.snow('snow')
    o = mesh('ground', x, y, z)
    attribute(o, 'print', smooth(.25, .75, prints))
    attribute(o, 'ice', ice * (1 - cover))
    o.data.materials.append(lake_material())
    zat = lambda px, py: height_at(z, near, far, np.asarray(px, float), np.asarray(py, float))

    # Trees
    mats = trees.materials()
    kinds = [trees.spruce(1, 9.5, mats, 1.15), trees.spruce(2, 7.2, mats, 1.), trees.spruce(3, 11.5, mats, .9), trees.spruce(4, 4.2, mats, 1.3), trees.spruce(5, 2.0, mats, 1.5)]
    small = [trees.spruce(11, 9., mats, 1., .42), trees.spruce(12, 11., mats, .9, .42)]
    rng = np.random.default_rng(17)

    def grow(count, lo, hi, gap, edge=2.):
        out = []
        tries = 0
        while len(out) < count and tries < count * 40:
            tries += 1
            d = np.exp(rng.uniform(np.log(lo), np.log(hi)))
            a = rng.uniform(-np.pi, np.pi)
            px, py = d * np.sin(a), d * np.cos(a)
            if shore(np.array([px]), np.array([py]))[0] < edge:
                continue
            if np.hypot(px - 12.2, py - 6.0) < 5.4 or (abs(py - .42 * px) < 1.6 and 0 < px < 11):
                continue
            if any((px - q[0]) ** 2 + (py - q[1]) ** 2 < (gap * (1 + d / 60)) ** 2 for q in out):
                continue
            out.append((px, py))
        return np.array(out)
    a = grow(int(130 * dense), 7.5, 75, 1.9)
    trees.forest('near', kinds, np.stack([a[:, 0], a[:, 1], zat(a[:, 0], a[:, 1]), rng.uniform(.75, 1.2, len(a))], 1))
    def woods(count, lo, hi, test):
        t = rng.uniform(-np.pi, np.pi, count)
        d = np.exp(rng.uniform(np.log(lo), np.log(hi), count))
        px, py = d * np.sin(t), d * np.cos(t)
        pz = zat(px, py)
        ok = test(px, py, pz)
        return np.stack([px, py, pz, rng.uniform(.9, 1.75, count)], 1)[ok]
    thick = lambda px, py, size, seed: land.fbm(px, py, size, 3, .5, seed)
    b = woods(int(15000 * dense), 75, 1100, lambda px, py, pz: (shore(px, py) > 1.) & (thick(px, py, 160., 93) > -.30 + .1 * rng.random(len(px))))
    trees.forest('far', small, b)
    c = woods(int(60000 * dense), 900, 5600, lambda px, py, pz: (pz > 4) & (pz < 170 + 190 * rng.random(len(px))) & (thick(px, py, 700., 91) > -.22))
    trees.forest('hills', small, c)

    cabin((12.2, 6.0), 244, white, float(zat([12.2], [6.0])[0]) - .02)
    # Where one sits: a few boards at the water's edge, with a bench of split logs
    wood = planks('boards', (.27, .20, .145), (.10, .070, .048), .145)
    box((2.9, 2.5, .05), (0, .55, .20), wood, 0, .004)
    for py in (-.6, .5, 1.7):
        box((2.8, .10, .14), (0, py, .105), wood, 0, .004)
    seat = planks('bench', (.33, .22, .13), (.13, .08, .045), .3)
    box((1.7, .42, .07), (0, -.05, .62), seat, 0, .02)
    for px in (-.62, .62):
        box((.09, .36, .37), (px, -.05, .405), seat, 0, .01)
    fur = cloth('blanket', (.34, .06, .045), 260.)
    slab([(-.27, .52), (-.24, .665), (.0, .672), (.22, .668), (.25, .50), (.255, .38)], .62, .022, fur, (.0, -.05, 0), 0, name='blanket', bulge=.0)
    for (px, py, k) in ((-1.08, 1.30, 1.25), (1.16, 1.42, 1.0)):
        lantern((px, py, .226), size=k)
    for p in ((3.4, .55), (5.9, 1.55), (8.6, 2.75)):
        lantern((*p, float(zat([p[0]], [p[1]])[0]) - .02), size=1.15)
    cup = plain('cup', (.10, .16, .22), .35)
    turn([(0, .004), (.036, .004), (.040, .012), (.043, .085), (.040, .086), (.037, .014), (0, .012)], cup, 48, at=(.62, .02, .655), name='cup')
    turn([(0, .072), (.040, .072)], plain('cocoa', (.05, .02, .010), .15), 48, at=(.62, .02, .655), name='cocoa')
    # stones and small things under the snow
    kinds = [st.rock(60 + k, 4, white, .55) for k in range(4)]
    q = np.array([[-3.1, 3.2, 1.1], [-4.6, 4.3, 1.7], [-2.2, 4.4, .6], [3.4, 4.2, .9], [4.6, 5.0, 1.4], [-6.8, 3.4, 1.3], [-1.6, 5.2, .45]])
    for k, thing in enumerate(kinds):
        w = q[k::4]
        st.scatter(f'mounds{k}', thing, np.stack([w[:, 0], w[:, 1], zat(w[:, 0], w[:, 1]) + w[:, 2] * .03, w[:, 2], w[:, 0] * 3, w[:, 0] * 0, w[:, 0] * 0], 1))


MOON = direction(150, 38)


def lake_light(strength=1.):
    st.sky_light(night(pano(1024), 2 * np.pi / 1024, None), 1. * strength)
    st.sun(MOON, .17 * strength, (.62, .76, 1.), 1.2)


def look_night(az, el, fov, w=960, h=540):
    d = window(az, el, fov, w, h)
    f, u = direction(az, el), direction(az, el + 90)
    r = np.cross(f, u)
    k = w / 2 / np.tan(np.radians(fov) / 2)

    def project(v):
        c = v @ f
        return w / 2 + v @ r / np.maximum(c, 1e-3) * k, h / 2 - v @ u / np.maximum(c, 1e-3) * k, c > .05
    return night(d, 1 / k, project, False)


# --- the Alps ------------------------------------------------------------------------

@njit(cache=True)
def _erode(h, up, fixed, cell, steps, k, dt, creep):
    """Mountains pushed up while rivers cut them down (each step solved at once,
    from the valleys upwards)."""
    ny, nx = h.shape
    n = nx * ny
    H, U, B = h.ravel().copy(), up.ravel(), fixed.ravel()
    rec, dist = np.empty(n, np.int64), np.empty(n)
    for step in range(steps):
        for i in range(n):
            y, x = i // nx, i % nx
            rec[i], dist[i] = i, cell
            if B[i]:
                continue
            best = 0.
            for dy in range(-1, 2):
                for dx in range(-1, 2):
                    yy, xx = y + dy, x + dx
                    if (dy == 0 and dx == 0) or yy < 0 or xx < 0 or yy >= ny or xx >= nx:
                        continue
                    d = cell * (1.4142135 if dx and dy else 1.)
                    j = yy * nx + xx
                    q = (H[i] - H[j]) / d
                    if q > best:
                        best, rec[i], dist[i] = q, j, d
        order = np.argsort(H)
        area = np.full(n, cell * cell)
        for a in order[::-1]:
            if rec[a] != a:
                area[rec[a]] += area[a]
        for a in order:
            if B[a]:
                continue
            H[a] += U[a] * dt
            if rec[a] != a:
                f = k * dt * area[a] ** .48 / dist[a]
                H[a] = (H[a] + f * H[rec[a]]) / (1 + f)
        G = H.copy()
        for y in range(1, ny - 1):
            for x in range(1, nx - 1):
                i = y * nx + x
                if not B[i]:
                    G[i] += creep * (H[i - 1] + H[i + 1] + H[i - nx] + H[i + nx] - 4 * H[i])
                    # what is too steep falls
        H = G
    return H.reshape(ny, nx)


def range_of_mountains(cells=1000):
    """A 40 km square with a valley across it, kept in a file: it takes a while."""
    path = os.path.join(os.environ.get('CACHE', '/tmp'), f'alps{cells}.npy')
    if os.path.exists(path):
        return np.load(path)
    cell = 40000. / cells
    X, Y = np.meshgrid((np.arange(cells) + .5) * cell - 20000, (np.arange(cells) + .5) * cell - 14000)
    valley = np.abs(Y - 2900 - 900 * np.sin(X / 4300. + .4) - 500 * np.sin(X / 1900.))
    side = np.abs(X - 1500 - (Y - 2900) * .42 - 700 * np.sin(Y / 2300.)) + 1e5 * (Y < 2500) + 1e5 * (Y > 12500)
    fixed = (valley < 260) | (side < 130)
    fixed[0], fixed[-1], fixed[:, 0], fixed[:, -1] = True, True, True, True
    up = 1. + .9 * land.fbm(X, Y, 7000., 4, .5, 201) + .8 * np.exp(-(((X + 5200) / 3600) ** 2 + ((Y - 9500) / 3000) ** 2)) \
        + 1.0 * np.exp(-(((X - 5600) / 3000) ** 2 + ((Y - 8600) / 2800) ** 2))
    up = np.clip(up, .3, None) * smooth(0, 1800, np.minimum(valley, side) + 300)
    # everything slopes towards a valley from the start, or water would stand in hollows
    from scipy import ndimage
    away = ndimage.distance_transform_edt(~fixed) * cell
    h = (.05 * away * (1 + .6 * land.fbm(X, Y, 5000., 3, .5, 203)) + 26. * (land.fbm(X, Y, 900., 6, .6, 202) + 1)) * (~fixed)
    h = _erode(h.astype(np.float64), up.astype(np.float64), fixed, cell, 220, 2.2e-2, 1., .010)
    h = h / np.percentile(h[(Y > 5000) & (Y < 14000)], 99.8) * 3250
    np.save(path, h.astype(np.float32))
    return h.astype(np.float32)


SUN = direction(152, 6.5)
SEAT = 1750.   # metres above the valley


def alps_ground(rings, spokes):
    from scipy import ndimage
    near, far = .3, 24000.
    x, y, r, a, step = polar(rings, spokes, near, far)
    g = range_of_mountains()
    n = g.shape[0]
    cell = 40000. / n
    c = [np.clip((y + 14000) / cell - .5, 0, n - 1).ravel(), np.clip((x + 20000) / cell - .5, 0, n - 1).ravel()]
    z = ndimage.map_coordinates(g, c, order=3, mode='nearest').reshape(x.shape) - SEAT
    # the great peaks: pyramids with three or four sharp edges
    for az, dist, high, wide, arms, turn_, seed in ((-37, 7600, 3150, 1900, 3, .5, 1), (-57, 9800, 2700, 2300, 4, 1.1, 2), (7, 11800, 3000, 2300, 4, .2, 3),
                                                   (37, 8300, 2650, 1900, 3, 1.9, 4), (60, 9200, 3050, 2200, 4, .8, 5), (-78, 9000, 2600, 2400, 3, .3, 6),
                                                   (83, 9500, 2500, 2400, 4, 1.4, 7), (-10, 15500, 2700, 2600, 3, 1., 8), (20, 17000, 2900, 2600, 4, .4, 9)):
        c = direction(az, 0) * dist
        dx, dy = x - c[0], y - c[1]
        bend = 240. * land.fbm(x, y, 1700., 4, .5, 240 + seed)
        q, t = np.hypot(dx + bend, dy - bend), np.arctan2(dx + bend, dy - bend)
        facet = 1 + .42 * np.abs(np.sin(arms / 2 * (t - turn_))) ** .8
        horn = high * np.exp(-(q * facet / wide) ** 1.04)
        flute = land.fbm(x + 31 * seed, y, 620., 7, .55, 250 + seed, 1, step)
        z += horn * (1 + .075 * flute) * 1.02
    z += 17. * land.fbm(x, y, 210., 6, .60, 271, 1, step) * smooth(3000, 6000, r)
    z -= 250.
    z += (28. * land.fbm(x, y, 420., 7, .52, 211, 1, step) + 9. * land.fbm(x, y, 70., 5, .5, 212, 1, step)) * smooth(300, 2500, r)
    # the valley ahead is deep, whatever the rivers made of it
    wide = smooth(100, 62, np.abs(np.degrees(np.arctan2(x, y))))
    floor = -40 - .52 * np.clip(r - 130, 0, 2100) + 70 * land.fbm(x, y, 700., 5, .5, 261, 0, step)
    lift = 1e4 * smooth(3600, 9000, r) + 1e4 * (1 - wide)
    z = np.minimum(z, floor + lift)
    # our shoulder of the mountain: falls away ahead, rises behind
    own = -.10 * np.clip(y - 3, 0, None) - .020 * np.clip(y - 7, 0, None) ** 1.80 + .20 * np.clip(-y - 8, 0, None) - .0011 * np.minimum(np.abs(x), 200) ** 1.9
    own += .9 * land.fbm(x, y, 34., 5, .5, 213, 0, step) * smooth(4, 24, r) + .12 * land.fbm(x, y, 3.2, 4, .5, 214, 0, step) * smooth(2.5, 5, r)
    own += .008 * land.fbm(x, y, .3, 3, .5, 215, 0, step)
    k = smooth(110, 620, r)
    z = own * (1 - k) + np.minimum(z, 1e9) * k
    return x, y, r, z.astype(np.float32), near, far


def alps_sky(width=2048):
    """Clear evening air (Blender's own sky), with thin high cloud painted in."""
    path = os.path.join(os.environ.get('CACHE', '/tmp'), 'alpsky.npy')
    if not os.path.exists(path):
        s = st.empty()
        cam = st.camera(0)
        st.panorama(cam)
        s.render.film_transparent = False
        nodes, links = s.world.node_tree.nodes, s.world.node_tree.links
        nodes.clear()
        t, b, out = nodes.new('ShaderNodeTexSky'), nodes.new('ShaderNodeBackground'), nodes.new('ShaderNodeOutputWorld')
        kinds = [k.identifier for k in t.bl_rna.properties['sky_type'].enum_items]
        t.sky_type = 'MULTIPLE_SCATTERING' if 'MULTIPLE_SCATTERING' in kinds else 'NISHITA'
        t.sun_disc = False
        t.sun_elevation = np.radians(6.5)
        t.sun_rotation = np.radians(152)
        t.altitude = 2300
        links.new(t.outputs[0], b.inputs[0])
        links.new(b.outputs[0], out.inputs[0])
        st.shoot('/tmp/alpsky.exr', width, width // 2, 16, .001, False)
        np.save(path, st.read('/tmp/alpsky.exr')[..., :3])
    return np.load(path) * .034


def evening(d):
    from sky import sample
    s = alps_sky()
    lon, lat = np.arctan2(d[..., 0], d[..., 1]), np.arcsin(np.clip(d[..., 2], -1, 1))
    c = sample(s, lon / (2 * np.pi) + .5, .5 - np.maximum(lat, .001) / np.pi, 1)
    k = c[..., 1].mean()
    # high thin cloud, drawn out by the wind, lit from below
    z = np.maximum(d[..., 2], .02)
    px, py = (d[..., 0] / (z + .08)).astype(np.float64), (d[..., 1] / (z + .08)).astype(np.float64)
    w = land.fbm(px * .8 + py * .35, py * 2.6 - px * .7, 2.4, 7, .58, 221)
    w2 = land.fbm(px, py, 5.5, 4, .5, 222)
    thin = smooth(.02, .62, w + .55 * w2) * smooth(.03, .22, d[..., 2]) * .62
    facing = np.clip(d @ SUN, -1, 1)
    tint = np.array([1., .62, .47]) * (1.35 + 1.5 * np.clip(facing, 0, 1) ** 3)[..., None] * AIR
    return (c * (1 - thin[..., None]) + tint * thin[..., None]).astype(np.float32)


AIR = .16      # how bright sunlit cloud is in this sky


def mountain_material():
    m = Mat('mountain')
    p = m.position
    rock = m.attr('rock')
    xyz = m.node('SeparateXYZ', {0: p})
    px, py, pz = (xyz.node.outputs[i] for i in range(3))
    big, mid, fine = m.noise(.0021, 6, .6, p), m.noise(.013, 8, .68, p), m.noise(.075, 7, .72, p)
    # beds of rock, tilted and broken: ledges where snow stays lying
    tilt = m.math('ADD', pz, m.math('ADD', m.math('MULTIPLY', px, .10), m.math('MULTIPLY', py, -.06)))
    tilt = m.math('ADD', tilt, m.math('MULTIPLY', mid, 130.))
    beds = m.noise(1., 6, .74, m.node('CombineXYZ', {0: m.math('MULTIPLY', px, .0021), 1: m.math('MULTIPLY', py, .0021), 2: m.math('MULTIPLY', tilt, .030)}))
    # gullies: streaks that run down
    fall = m.noise(1., 6, .7, m.node('CombineXYZ', {0: m.math('MULTIPLY', px, .020), 1: m.math('MULTIPLY', py, .020), 2: m.math('MULTIPLY', pz, .0032)}))
    tone = m.math('ADD', m.math('MULTIPLY', beds, .45), m.math('ADD', m.math('MULTIPLY', fine, .35), m.math('MULTIPLY', fall, .20)))
    tone = m.ramp(tone, .36, .64)
    stone = m.mix(tone, (.016, .016, .018), (.125, .112, .104))
    stone = m.mix(m.ramp(big, .42, .66, 0, .45), stone, (.150, .108, .080))
    white = m.mix(mid, (.72, .76, .83), (.87, .885, .91))
    lie = m.math('ADD', rock, m.math('ADD', m.math('MULTIPLY', m.math('SUBTRACT', beds, .5), -1.5),
                                     m.math('ADD', m.math('MULTIPLY', m.math('SUBTRACT', fall, .5), 1.3), m.math('MULTIPLY', m.math('SUBTRACT', fine, .5), .7))))
    k = m.ramp(lie, .86, 1.04)
    base = m.mix(k, white, stone)
    rough = m.math('ADD', m.math('MULTIPLY', beds, 1.), m.math('ADD', m.math('MULTIPLY', fine, .55), m.math('MULTIPLY', fall, .6)))
    bump = m.bump(rough, 26., m.math('ADD', .16, m.math('MULTIPLY', k, .84)))
    s = m.bsdf(base=base, rough=.9, spec=.1, normal=bump)
    # air between here and there
    haze = m.math('SUBTRACT', 1., m.node('Math', {0: m.math('DIVIDE', m.far, -30000.)}, operation='EXPONENT'))
    air = m.node('Emission', {'Color': (.42, .50, .70), 'Strength': AIR * .62})
    m.l.new(m.node('MixShader', {0: haze, 1: s, 2: air}), m.out.inputs[0])
    return m.m


def cloud_sea(rings, spokes, g_z):
    """The valley full of cloud, seen from above."""
    near, far = 500., 24000.
    x, y, r, a, step = polar(rings, spokes, near, far)
    z = -560. + 95. * land.fbm(x, y, 2600., 4, .5, 231) + 70. * (1 - np.abs(land.fbm(x, y, 900., 6, .52, 232, 0, step))) ** 2 \
        + 34. * (1 - np.abs(land.fbm(x + 99, y, 260., 5, .55, 233, 0, step))) ** 2
    ground = height_at(*g_z, x.astype(float), y.astype(float))
    o = mesh('cloud', x, y, z.astype(np.float32))
    attribute(o, 'thick', np.clip((z - ground) / 170., 0, 1).astype(np.float32))
    # nothing under the viewer: the middle fan is dropped
    m = Mat('cloud')
    t = m.ramp(m.math('ADD', m.attr('thick'), m.math('MULTIPLY', m.math('SUBTRACT', m.noise(.004, 6, .6, m.position), .5), .5)), .12, .75)
    s = m.node('AddShader', {0: m.node('BsdfDiffuse', {0: (.62, .62, .64, 1)}), 1: m.node('BsdfTranslucent', {0: (.26, .26, .27, 1)})})
    haze = m.math('SUBTRACT', 1., m.node('Math', {0: m.math('DIVIDE', m.far, -26000.)}, operation='EXPONENT'))
    s = m.node('MixShader', {0: haze, 1: s, 2: m.node('Emission', {'Color': (.44, .52, .70), 'Strength': AIR * .66})})
    m.l.new(m.node('MixShader', {0: t, 1: m.node('BsdfTransparent'), 2: s}), m.out.inputs[0])
    o.data.materials.append(m.m)
    import bmesh
    b = bmesh.new()
    b.from_mesh(o.data)
    b.verts.ensure_lookup_table()
    bmesh.ops.delete(b, geom=[b.verts[-1]], context='VERTS')
    b.to_mesh(o.data)
    b.free()
    return o


def build_alps(rings, spokes, dense=1.):
    alps_sky()
    st.empty()
    st.camera(EYE)
    x, y, r, z, near, far = alps_ground(rings, spokes)
    # rock where it is steep
    dzr = np.gradient(z, axis=0) / np.maximum(np.gradient(r, axis=0), 1e-3)
    dza = (np.roll(z, -1, 1) - np.roll(z, 1, 1)) / (2 * r * 2 * np.pi / spokes)
    slope = np.hypot(dzr, dza)
    # ribs stand bare, hollows hold their snow
    from scipy import ndimage
    rel = (z - ndimage.uniform_filter(z, (9, 13), mode=('nearest', 'wrap'))) / np.maximum(r * 2 * np.pi / spokes * 6, 1)
    rock = (smooth(.85, 1.9, slope) + .55 * np.clip(rel, -.9, .9)) * smooth(500, 1500, r)
    split = int(np.searchsorted(r[:, 0], 420.))
    white = trees.snow('snow')
    o = mesh('ground', x, y, z)
    attribute(o, 'rock', rock)
    attribute(o, 'print', np.zeros_like(z))
    o.data.materials.append(white)
    o.data.materials.append(mountain_material())
    f = np.zeros(len(o.data.polygons), np.int32)
    f[:(rings - 1) * spokes] = (np.arange(rings - 1)[:, None] >= split).repeat(spokes, 1).ravel()
    o.data.polygons.foreach_set('material_index', f)
    cloud_sea(max(rings // 2, 300), spokes, (z, near, far))
    zat = lambda px, py: height_at(z, near, far, np.asarray(px, float), np.asarray(py, float))

    mats = trees.materials()
    kinds = [trees.spruce(1, 9.5, mats, 1.15), trees.spruce(2, 7.2, mats, 1.), trees.spruce(3, 11.5, mats, .9), trees.spruce(4, 4.2, mats, 1.3), trees.spruce(5, 2.0, mats, 1.5)]
    rng = np.random.default_rng(29)
    out = []
    for _ in range(9000):
        d, a = np.exp(rng.uniform(np.log(6.5), np.log(420))), rng.uniform(-np.pi, np.pi)
        px, py = d * np.sin(a), d * np.cos(a)
        deg = abs(np.degrees(a))
        if deg < 46 and d < 60 or deg < 30 or (deg > 128 and d < 17) or (py > -9 and abs(px) < 5.6 and py < 3.4):
            continue
        if land.noise(np.array([px]), np.array([py]), 38., 5)[0] < -.22 + .2 * (d < 16):
            continue
        if any((px - q[0]) ** 2 + (py - q[1]) ** 2 < (2.3 * (1 + d / 70)) ** 2 for q in out):
            continue
        out.append((px, py))
        if len(out) >= 420 * dense:
            break
    q = np.array(out)
    trees.forest('near', kinds, np.stack([q[:, 0], q[:, 1], zat(q[:, 0], q[:, 1]), rng.uniform(.7, 1.25, len(q))], 1))

    # The terrace
    wood = planks('boards', (.36, .235, .145), (.15, .088, .050), .14)
    beam = planks('beam', (.30, .185, .105), (.12, .066, .036), .5)
    box((9.4, 6.4, .06), (0, -.35, .20), wood, 0, .004)
    box((9.5, .16, .30), (0, 2.80, .09), beam, 0, .01)
    for sx in (-1, 1):
        for py in (-3.0, -1.1, .8, 2.6):
            box((.12, .12, 1.02), (sx * 4.6, py, .66), beam, 0, .012)
            slab_snow((.17, .17), (sx * 4.6, py, 1.215), white, .085, int(py * 9))
        for h, w in ((1.10, .15), (.74, .035), (.52, .035)):
            box((w, 5.8, .055 if w > .1 else .10), (sx * 4.6, -.1, h + .06), beam, 0, .008)
        slab_snow((.155, 5.75), (sx * 4.6, -.1, 1.185), white, .075, 5 + sx)
    # snow swept to the edges
    slab_snow((9.1, .62), (0, 2.46, .225), white, .15, 11)
    slab_snow((.7, 4.6), (-4.2, .2, .225), white, .22, 12)
    slab_snow((.7, 4.6), (4.2, .2, .225), white, .20, 13)
    seat = planks('bench', (.40, .26, .155), (.17, .10, .055), .3)
    box((1.7, .44, .07), (0, -.05, .62), seat, 0, .02)
    for px in (-.62, .62):
        box((.09, .36, .37), (px, -.05, .405), seat, 0, .01)
    fur = cloth('blanket', (.55, .50, .43), 260.)
    st.slab = slab
    slab([(-.27, .52), (-.24, .665), (.0, .672), (.22, .668), (.25, .50), (.255, .38)], .66, .024, fur, (.0, -.05, 0), 0, name='blanket', bulge=.0)
    # a fire bowl that has burnt down, and a little table
    iron = brushed('iron', (.05, .047, .045), .5, .85)
    bowl = np.array([-2.35, 1.05, .23])
    turn([(0, .30), (.16, .31), (.30, .36), (.40, .46), (.415, .465), (.41, .445), (.31, .335), (.16, .285), (0, .275)], iron, 96, at=bowl, name='bowl')
    turn([(.10, .29), (.13, .15), (.20, .02), (.24, .0), (.10, .0), (.06, .15), (.05, .28)], iron, 64, at=bowl, name='foot')
    ember = Mat('ember')
    n = ember.noise(16., 6, .7, ember.position)
    hot = ember.ramp(n, .47, .66)
    ember = ember.surface(base=(.02, .017, .016), rough=1., glow=ember.mix(hot, (1., .10, .01), (1., .42, .10)), glows=ember.math('MULTIPLY', hot, 9.))
    for k in range(9):
        a, b = rng.random() * 6.3, rng.uniform(.05, .24)
        c = bowl + (np.cos(a) * b, np.sin(a) * b, .36 + .10 * rng.random() - .15 * b)
        t = rng.random() * 3.1
        u = np.array([np.cos(t), np.sin(t), rng.uniform(-.25, .25)]) * rng.uniform(.10, .19)
        sweep([c - u, c - u * .5, c + u * .4, c + u], [.026, .034, .032, .022], ember, 14, name='log')
    lantern((1.75, 1.55, .23), size=1.3)
    lantern((-3.6, 1.9, .39), size=1.1)
    cup = plain('cup', (.58, .13, .08), .35)
    turn([(0, .004), (.036, .004), (.040, .012), (.043, .085), (.040, .086), (.037, .014), (0, .012)], cup, 48, at=(.62, .02, .655), name='cup')
    turn([(0, .072), (.040, .072)], plain('cocoa', (.05, .02, .010), .15), 48, at=(.62, .02, .655), name='cocoa')
    # skis against the rail
    ski = plain('ski', (.10, .20, .34), .22, coat=.8)
    for k, py_ in enumerate((-.55, -.40)):
        t = np.linspace(0, 1, 40)
        path = np.stack([4.22 + .26 * t - 16 * np.clip(t - .93, 0, 1) ** 2, np.full(40, py_), .23 + 1.72 * t], 1)
        V = [(q[0] + s, q[1] + e, q[2]) for q, w in zip(path, .045 + .006 * np.cos(t * 6.28)) for e, s in ((-w, 0), (w, 0), (w, .012), (-w, .012))]
        F = [(i * 4 + e, i * 4 + (e + 1) % 4, i * 4 + 4 + (e + 1) % 4, i * 4 + 4 + e) for i in range(39) for e in range(4)]
        add('ski', V, F, ski)
    cabin((.4, -6.4), 0, white, .0, .55)


def alps_light(strength=1.):
    st.sky_light(evening(pano(1024)), .85 * strength)
    st.sun(SUN, 3.6 * strength, (1., .53, .27), .6)


if __name__ == '__main__':
    import time
    if sys.argv[1] == 'alpsky':
        s = alps_sky()
        print('sky', s[200, 1024], s[480, 1024], s[480, 1890], s.mean((0, 1)))
        view('/tmp/alpsky.png', evening(window(0, 22, 100, 960, 540)), 4.)
        t = time.time()
        g = range_of_mountains()
        print('range', round(time.time() - t), g.min(), g.max(), np.percentile(g, [10, 50, 90]))
        sh = np.clip((np.gradient(g, axis=1) * -.7 + np.gradient(g, axis=0) * -.5) / 40 * .6 + .5, 0, 1)
        from PIL import Image
        Image.fromarray((sh[::-1] * 255).astype(np.uint8)).save('/tmp/range.png')
        sys.exit()
    if sys.argv[1] == 'alps':
        t = time.time()
        build_alps(1100, 1800, .6)
        alps_light()
        print('built', round(time.time() - t, 1), len(bpy.data.objects))
        cam = bpy.context.scene.camera
        for name, az, el, fov in (('ahead', 0, 6, 104), ('left', -75, 4, 90), ('right', 72, 4, 90), ('back', 180, 6, 95), ('down', 0, -40, 90)):
            if len(sys.argv) > 2 and name not in sys.argv[2:]:
                continue
            t = time.time()
            st.look(cam, az, el, fov)
            st.shoot('/tmp/alps.exr', 960, 540, 64, .03)
            im = st.read('/tmp/alps.exr')
            view(f'/tmp/alps-{name}.png', im[..., :3] + (1 - im[..., 3:]) * evening(window(az, el, fov, 960, 540)), 3.)
            print(name, round(time.time() - t, 1))
        sys.exit()
    if sys.argv[1] == 'sky':
        view('/tmp/aurora.png', look_night(0, 28, 110), 7.)
        sys.exit()
    t = time.time()
    build_lake(1100, 1800, .6)
    lake_light()
    print('built', round(time.time() - t, 1), len(bpy.data.objects))
    cam = bpy.context.scene.camera
    for name, az, el, fov in (('ahead', 0, 9, 104), ('left', -75, 6, 90), ('right', 62, 5, 90), ('back', 180, 6, 95), ('down', 0, -40, 90)):
        if len(sys.argv) > 2 and name not in sys.argv[2:]:
            continue
        t = time.time()
        st.look(cam, az, el, fov)
        st.shoot('/tmp/lake.exr', 960, 540, 64, .03)
        im = st.read('/tmp/lake.exr')
        view(f'/tmp/lake-{name}.png', im[..., :3] + (1 - im[..., 3:]) * look_night(az, el, fov), 7.)
        print(name, round(time.time() - t, 1))
