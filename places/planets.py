"""The three skies: Earth from the Moon, Jupiter, Saturn."""
import numpy as np
from scipy import ndimage
from sky import *


def sharpen(img, sigma, amount):
    """More local contrast, less haze: maps are made to be flat."""
    blur = np.stack([ndimage.gaussian_filter(img[..., c], sigma, mode=('nearest', 'wrap')) for c in range(3)], -1)
    return np.clip(img * np.clip(img / np.maximum(blur, 1e-3), .4, 2.2) ** amount, 0, 1)


def paint(out, d, planet, colour, soft):
    """Lays a planet's colour over the sky with a clean edge."""
    o, q, t, miss = planet.hit(d)
    near = miss < soft * 3
    if not near.any():
        return
    cover = 1 - smooth(-soft, soft, miss)
    c = np.zeros_like(out)
    # just outside the edge the colour of the edge goes on
    c[near] = colour(o, q[near], np.where(np.isfinite(t[near]), t[near], -(q[near] @ o) / (q[near] ** 2).sum(-1)))
    out[...] = out * (1 - cover[..., None]) + c * cover[..., None]


def moon(out, d, pixel, az, el, across, sun, map_name, bright, spin=0.):
    m = load(map_name)
    p = Planet(az, el, across, sun, spin)
    # as coarse as it will be seen
    m = np.stack([ndimage.gaussian_filter(m[..., c], max(.01, pixel / p.r / np.pi * m.shape[0] * .45),
                                          mode=('nearest', 'wrap')) for c in range(3)], -1)

    def colour(o, q, t):
        _, n, u, v = p.surface(o, q, t)
        light = np.clip(n @ (p.basis @ p.sun), 0, 1) ** .85
        return sample(m, u, v) * (light * bright)[..., None]
    paint(out, d, p, colour, pixel / p.r)
    return p


def jupiter(d, pixel, az=0., el=24., across=62.):
    sun = direction(az - 78, el + 16) - direction(az, el) * 1.25
    out, *dots = stars(d, pixel, seed=11, density=.8, milky=(100, 35), band=.8)
    m = sharpen(load('jupiter.jpg'), 24, .55)
    # deeper, warmer than the map: closer to how eyes get used to it
    grey = m.mean(-1, keepdims=True)
    m = np.clip(grey + (m - grey) * 1.35, 0, 1)
    # the map's yellow is closer to orange and brown
    m[..., 1] -= .30 * np.clip(m[..., 0] - m[..., 2], 0, 1)
    m = np.clip(m, 0, 1) ** 1.42
    p = Planet(az, el, across, sun, spin=-66, roll=-8, nod=-5, squash=.0649)
    s = p.basis @ p.sun
    # Io passes in front, and its shadow lies on the clouds
    io_at = np.array([.50, 1.55, .30])
    toward = s

    def colour(o, q, t):
        pos, n, u, v = p.surface(o, q, t)
        # Finer clouds than the map holds: streaks drawn out along the winds
        lat = (0.5 - v) * np.pi
        unit = pos / np.linalg.norm(pos, axis=-1, keepdims=True)
        curl = fbm(unit * np.array([9, 9, 26]), 4, .55, 5)
        fine = fbm(unit * np.array([26, 26, 95]) + curl[..., None] * np.array([2.2, 2.2, 1.1]), 5, .62, 7)
        wisps = fbm(unit * np.array([60, 60, 170]) + curl[..., None] * 5 + fine[..., None] * 2.5, 4, .6, 8, ridged=True)
        warp = .0011
        c = sample(m, u + warp * fine, v + warp * .8 * curl)
        around = 1 + .20 * fine + .13 * (wisps - .25)
        c = c * np.clip(around, .5, 1.6)[..., None]
        mu0 = n @ s
        mu = np.clip(-(n * q).sum(-1), 1e-3, 1)
        light = smooth(-.05, .16, mu0) * np.clip(mu0 + .05, 0, 1) ** .82 * mu ** .16
        # Io's shadow
        w = io_at - pos
        along = w @ toward
        off = np.linalg.norm(w - along[..., None] * toward, axis=-1)
        light = light * (1 - .97 * (1 - smooth(.022, .034, off)) * (along > 0))
        c = c * light[..., None] * .92
        # thin haze towards the edge
        haze = (1 - mu) ** 4
        return c * (1 - .35 * haze[..., None]) + haze[..., None] * light[..., None] * np.array([.22, .20, .19])
    paint(out, d, p, colour, pixel / p.r)
    # The haze shines a little past the edge
    _, _, t, miss = p.hit(d)
    # Io and Europa. Where Io stands in our sky follows from where it is
    world = p.c + p.r * (p.basis.T @ io_at)
    where = world / np.linalg.norm(world)
    ioaz, ioel = np.degrees(np.arctan2(where[0], where[1])), np.degrees(np.arcsin(where[2]))
    moon(out, d, pixel, ioaz, ioel, np.degrees(2 * np.arcsin(p.r * .026 * 1.5 / np.linalg.norm(world))), sun, 'io.tif', 1.5, 30)
    moon(out, d, pixel, az + 47, el + 13, 2.1, sun, 'europa.tif', 1.35, 80)
    return out, dots, sun, [p]


def rings():
    """Brightness and thickness of Saturn's rings from 1.2 to 2.35 radii."""
    n = 16384
    r = np.linspace(1.2, 2.35, n)
    rng = np.random.default_rng(4)
    grain = np.zeros(n)
    for size, a in ((7, .22), (20, .26), (60, .26), (200, .2), (700, .13)):
        grain += a * ndimage.gaussian_filter1d(rng.normal(size=n), size) * np.sqrt(size * 3.5)
    tau = np.zeros(n)

    def band(lo, hi, t0, t1, rough, edge=.0012):
        k = smooth(lo - edge, lo + edge, r) * (1 - smooth(hi - edge, hi + edge, r))
        x = (r - lo) / (hi - lo)
        return k * np.clip((t0 + (t1 - t0) * x) * (1 + rough * grain), 0, None)
    tau += band(1.239, 1.526, .05, .14, .9, .004)                 # C
    tau += band(1.526, 1.66, .75, 1.2, .55) + band(1.66, 1.95, 2.0, 2.1, .38)  # B
    tau += band(1.95, 2.027, .10, .07, .9)                       # Cassini division
    tau += band(2.027, 2.270, .75, .5, .16)                      # A
    tau *= 1 - .97 * np.exp(-((r - 2.2145) / .0024) ** 4)        # Encke's gap
    tau *= 1 - .8 * np.exp(-((r - 2.263) / .0007) ** 4)
    tau += .1 * np.exp(-((r - 2.326) / .0011) ** 2)              # F
    warm = np.stack([np.interp(r, [1.2, 1.5, 1.6, 1.9, 2.0, 2.1, 2.35], c) for c in
                     ([.50, .55, .86, .93, .62, .80, .78], [.45, .49, .74, .82, .56, .72, .71], [.40, .43, .57, .66, .50, .61, .62])], -1)
    warm = warm * (1 + .11 * grain[:, None])
    return r, tau, np.clip(linear(np.clip(warm, 0, 1)), 0, 1)


def saturn(d, pixel, az=0., el=27., across=37.):
    sun = direction(az + 58, el + 30) - direction(az, el) * .75
    out, *dots = stars(d, pixel, seed=23, density=.8, milky=(-80, 40), band=.8)
    m = sharpen(load('saturn.jpg'), 30, .5)
    grey = m.mean(-1, keepdims=True)
    m = np.clip((grey + (m - grey) * 1.12) * np.array([1.06, .97, .95]), 0, 1)
    m[..., 1] -= .16 * np.clip(m[..., 0] - m[..., 2], 0, 1)
    m = np.clip(m, 0, 1) ** 1.3
    p = Planet(az, el, across, sun, spin=0, roll=-19, nod=17, squash=.098)
    s = p.basis @ p.sun
    r, tau, tint = rings()

    def at(radius, blur=None):
        x = (radius - r[0]) / (r[-1] - r[0]) * (len(r) - 1)
        return x

    # The profile at several blurs: far parts of the rings are seen at a slant
    levels = [1, 4, 16, 64, 256]
    taus = [ndimage.gaussian_filter1d(tau, k * .5) for k in levels]
    tints = [ndimage.gaussian_filter1d(tint, k * .5, axis=0) for k in levels]

    def ring(radius, foot):
        x = at(radius)
        lod = np.clip(np.log2(np.maximum(foot * (len(r) - 1) / (r[-1] - r[0]), 1)) / 2, 0, len(levels) - 1.001)
        i = lod.astype(int)
        f = lod - i
        T, C = 0, 0
        for k in range(len(levels)):
            w = np.where(i == k, 1 - f, 0) + np.where(i + 1 == k, f, 0)
            if not w.any():
                continue
            T = T + w * np.interp(x, np.arange(len(r)), taus[k], left=0, right=0)
            C = C + w[..., None] * np.stack([np.interp(x, np.arange(len(r)), tints[k][:, c]) for c in range(3)], -1)
        return T, C

    def colour(o, q, t):
        pos, n, u, v = p.surface(o, q, t)
        unit = pos / np.linalg.norm(pos, axis=-1, keepdims=True)
        curl = fbm(unit * np.array([7, 7, 30]), 4, .5, 5)
        fine = fbm(unit * np.array([18, 18, 110]) + curl[..., None], 5, .6, 7)
        c = sample(m, u, v + .0012 * curl) * np.clip(1 + .10 * fine, .6, 1.5)[..., None]
        mu0, mu = n @ s, np.clip(-(n * q).sum(-1), 1e-3, 1)
        light = smooth(-.05, .18, mu0) * np.clip(mu0 + .05, 0, 1) ** .85 * mu ** .2
        # The rings' shadow
        k = -pos[..., 2] / s[2]
        cross = np.hypot(pos[..., 0] + k * s[0], pos[..., 1] + k * s[1])
        T, _ = ring(cross, np.full(cross.shape, .004))
        light = light * np.where(k > 0, .06 + .94 * np.exp(-T / abs(s[2])), 1)
        # light from the rings on the dark side
        glow = .035 * smooth(-.6, .3, mu0) * smooth(0, .5, np.abs(unit[..., 2]) + .2)
        return c * (light * 1.2 + glow)[..., None]
    paint(out, d, p, colour, pixel / p.r)

    # The rings, in front of the ball or behind it
    o, q, t, miss = p.hit(d)
    k = -o[2] / np.where(np.abs(q[..., 2]) < 1e-9, 1e-9, q[..., 2])
    hx, hy = o[0] + k * q[..., 0], o[1] + k * q[..., 1]
    radius = np.hypot(hx, hy)
    inside = (k > 0) & (radius > 1.2) & (radius < 2.35) & (k < t)
    if inside.any():
        R, K, Q = radius[inside], k[inside], q[inside]
        slant = np.abs(Q[:, 2])
        # one pixel, along the radius
        rx, ry = hx[inside] / R, hy[inside] / R
        across_r = np.abs(Q[:, 0] * rx + Q[:, 1] * ry)
        foot = K * pixel / p.r * np.sqrt(1 + (across_r / slant) ** 2) * .5
        T, C = ring(R, foot)
        pos = np.stack([hx[inside], hy[inside], np.zeros(len(R))], -1)
        # Saturn's shadow on them
        e = np.array([1, 1, 1 / p.squash])
        a, b, c = ((s * e) ** 2).sum(), (pos * s * e * e).sum(-1), ((pos * e) ** 2).sum(-1) - 1
        depth = np.sqrt(np.maximum(c + 1 - b * b / a, 0)) - 1
        lit = np.where(b < 0, smooth(-.012, .012, depth), 1)
        lit = .012 + .988 * lit
        same = np.sign(s[2]) == np.sign(o[2])
        cover = 1 - np.exp(-T / slant)
        bright = (1 - np.exp(-T / slant - T / abs(s[2]))) if same else T * np.exp(-T / abs(s[2])) * 1.2
        col = C * (bright * lit * .86)[:, None] * np.array([1.03, .98, .93])
        out[inside] = out[inside] * (1 - cover)[:, None] + col
    moon(out, d, pixel, az - 52, el - 9, 1.5, sun, 'europa.tif', 1.1, 10)
    moon(out, d, pixel, az + 57, el + 21, .8, sun, 'europa.tif', 1.1, 200)
    return out, dots, sun, [p]


def earth(d, pixel, az=-20., el=32., across=14.):
    """The Apollo 10 crew's photograph of Earth, in the Moon's black sky."""
    sun = direction(az - 108, 15)
    out = np.zeros(d.shape, np.float32)
    _, *dots = stars(d[:2, :2], pixel, seed=31, density=.55, band=0)
    m = load('earth-apollo10.tif')
    # its place in the photograph
    lum = m.sum(-1)
    ys, xs = np.nonzero(ndimage.uniform_filter(lum, 9) > .06)
    x0, x1, y0, y1 = np.percentile(xs, .02), np.percentile(xs, 99.98), np.percentile(ys, .02), np.percentile(ys, 99.98)
    cx, cy, R = (x0 + x1) / 2, (y0 + y1) / 2, ((x1 - x0) + (y1 - y0)) / 4 * .992
    f, up = direction(az, el), direction(az, el + 90)
    right = np.cross(f, up)
    k = R / np.tan(rad(across) / 2)
    ahead = d @ f
    near = ahead > np.cos(rad(across))
    q = d[near] / ahead[near][:, None]
    x, y = q @ right * k, q @ up * k
    # turned so that the lit side faces the sun
    turn = rad(-22)
    px, py = x * np.cos(turn) - y * np.sin(turn), x * np.sin(turn) + y * np.cos(turn)
    step = pixel * k
    blur = max(step * .42, .01)
    small = np.stack([ndimage.gaussian_filter(m[..., c], blur) for c in range(3)], -1)
    c = np.stack([ndimage.map_coordinates(small[..., i], [cy - py, cx + px], order=1, mode='constant') for i in range(3)], -1)
    rr = np.hypot(x, y) / R
    keep = 1 - smooth(1.0, 1.03, rr)
    # The photograph is of a nearly full Earth; here the sun stands more to the side
    z = np.sqrt(np.clip(1 - rr ** 2, 0, 1))
    facing = x / R * (sun @ right) + y / R * (sun @ up) - z * (sun @ f)
    c = np.clip(c - .004, 0, None) * keep[:, None] * 1.05
    c *= smooth(-.12, .5, facing)[:, None]
    # thin blue air around it
    air = np.exp(-np.clip(rr - 1, 0, None) / .012) * (rr > .97) * keep
    side = smooth(-.1, .8, (x * -.9 + y * .25) / R)
    c += (air * side * .05)[:, None] * np.array([.35, .6, 1.])
    halo = np.exp(-np.clip(rr - 1, 0, None) / .06) * (rr > .995) * .004
    c += (halo * side)[:, None] * np.array([.5, .7, 1.])
    out[near] = c
    return out, dots, sun, [Planet(az, el, across * 1.02, sun)]


SKIES = {'jupiter': jupiter, 'saturn': saturn, 'moon': earth}


def render(name, d, pixel, project, wrap=True, **how):
    """A sky at the directions d. wrap: the picture goes all the way round."""
    out, (v, flux, tint), sun, balls = SKIES[name](d, pixel, **how)
    if project is None:  # as a light, without its stars
        return out, sun
    # No stars in front of a planet or its rings
    free = np.ones(len(v), bool)
    for p in balls:
        o, q, t, miss = p.hit(v)
        free &= miss > .002
        if name == 'saturn':
            k = -o[2] / q[..., 2]
            R = np.hypot(o[0] + k * q[..., 0], o[1] + k * q[..., 1])
            free &= ~((k > 0) & (R > 1.45) & (R < 2.28))
    splat(out, v[free], flux[free] * (.35 if name == 'moon' else .6), tint[free], project, wrap)
    return out, sun


def look(name, az, el, fov, w=960, h=540, **how):
    d = window(az, el, fov, w, h)
    f, u = direction(az, el), direction(az, el + 90)
    r = np.cross(f, u)
    k = w / 2 / np.tan(rad(fov) / 2)

    def project(v):
        z = v @ f
        return w / 2 + v @ r / np.maximum(z, 1e-3) * k, h / 2 - v @ u / np.maximum(z, 1e-3) * k, z > .05
    return render(name, d, 1 / k, project, wrap=False, **how)[0]


if __name__ == '__main__':
    import sys, time
    for name, az, el, fov in (('jupiter', 0, 22, 90), ('saturn', 0, 24, 110), ('moon', -21, 34, 24),
                              ('jupiter', -8, 16, 44), ('saturn', 12, 18, 44)):
        if len(sys.argv) > 1 and name not in sys.argv[1:]:
            continue
        t = time.time()
        view(f'/tmp/sky-{name}-{fov}.png', look(name, az, el, fov), 1.1)
        print(name, round(time.time() - t, 1), 's')
