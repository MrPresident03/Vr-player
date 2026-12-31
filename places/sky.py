"""The far away part of the places: stars and planets, worked out exactly for each
pixel of a 360° picture (nothing here is near enough to look different to the two eyes).

Directions: x right, y ahead, z up. Colours are linear light."""
import os
import numpy as np
from PIL import Image
from scipy import ndimage

Image.MAX_IMAGE_PIXELS = None
MAPS = os.environ.get('MAPS', '/tmp/maps')
rad = np.radians


def direction(az, el):
    """Degrees to the right of straight ahead, and up."""
    a, e = rad(az), rad(el)
    return np.array([np.sin(a) * np.cos(e), np.cos(a) * np.cos(e), np.sin(e)])


def panorama(width, rows=None):
    """Directions of the pixels of a 2:1 picture with straight ahead in its middle."""
    height = width // 2
    rows = rows or (0, height)
    lon = ((np.arange(width) + .5) / width - .5) * 2 * np.pi
    lat = (.5 - (np.arange(*rows) + .5) / height) * np.pi
    lon, lat = np.meshgrid(lon.astype(np.float32), lat.astype(np.float32))
    return np.stack([np.sin(lon) * np.cos(lat), np.cos(lon) * np.cos(lat), np.sin(lat)], -1)


def window(az, el, fov, width, height):
    """Directions of an ordinary picture, for looking at the result."""
    f, u = direction(az, el), direction(az, el + 90)
    r = np.cross(f, u)
    t = np.tan(rad(fov) / 2)
    x = ((np.arange(width) + .5) / width * 2 - 1) * t
    y = (1 - (np.arange(height) + .5) / height * 2) * t * height / width
    x, y = np.meshgrid(x, y)
    d = f + x[..., None] * r + y[..., None] * u
    return (d / np.linalg.norm(d, axis=-1, keepdims=True)).astype(np.float32)


def linear(c):
    c = np.asarray(c, np.float32)
    return np.where(c <= .04045, c / 12.92, ((c + .055) / 1.055) ** 2.4).astype(np.float32)


def load(name):
    im = np.asarray(Image.open(os.path.join(MAPS, name)).convert('RGB'), np.float32) / 255
    return linear(im)


def smooth(a, b, x):
    t = np.clip((x - a) / (b - a), 0, 1)
    return t * t * (3 - 2 * t)


def sample(img, u, v, order=3):
    """u, v in 0…1; round and round sideways."""
    h, w = img.shape[:2]
    pad = 4
    img = np.concatenate([img[:, -pad:], img, img[:, :pad]], 1)
    x = (u % 1) * w - .5 + pad
    y = np.clip(v * h - .5, 0, h - 1)
    coords = np.stack([y.ravel(), x.ravel()])
    if img.ndim == 2:
        return ndimage.map_coordinates(img, coords, order=order, mode='nearest', prefilter=False if order < 2 else True).reshape(u.shape)
    return np.stack([ndimage.map_coordinates(img[..., c], coords, order=order, mode='nearest').reshape(u.shape)
                     for c in range(img.shape[2])], -1)


# --- noise on a sphere or in space ------------------------------------------------

def noise3(p, seed=0):
    """Smooth random values around 0 (about -1…1) at points p."""
    rng = np.random.default_rng(seed)
    perm = np.concatenate([rng.permutation(256)] * 3).astype(np.int32)
    g = rng.normal(size=(256, 3)).astype(np.float32)
    g /= np.linalg.norm(g, axis=1, keepdims=True)
    i = np.floor(p).astype(np.int32)
    f = (p - i).astype(np.float32)
    i &= 255
    w = f * f * f * (f * (f * 6 - 15) + 10)
    out = 0
    for dx in (0, 1):
        wx = w[..., 0] if dx else 1 - w[..., 0]
        for dy in (0, 1):
            wy = w[..., 1] if dy else 1 - w[..., 1]
            for dz in (0, 1):
                wz = w[..., 2] if dz else 1 - w[..., 2]
                h = perm[perm[perm[(i[..., 0] + dx) & 255] + ((i[..., 1] + dy) & 255)] + ((i[..., 2] + dz) & 255)]
                q = g[h & 255]
                out = out + wx * wy * wz * (q[..., 0] * (f[..., 0] - dx) + q[..., 1] * (f[..., 1] - dy) + q[..., 2] * (f[..., 2] - dz))
    return out * 1.6


def fbm(p, octaves, gain=.5, seed=0, ridged=False):
    out, a, total = 0, 1., 0.
    for o in range(octaves):
        n = noise3(p * 2 ** o + 17.3 * o, seed + o)
        out = out + a * ((1 - 2 * np.abs(n)) if ridged else n)
        total += a
        a *= gain
    return out / total


# --- stars ------------------------------------------------------------------------

def stars(d, pixel, seed=3, density=1., milky=(25, 50), band=1.):
    """Star field for directions d (h, w, 3). pixel: angle of one pixel in radians.
    Every star is a small soft dot, as wide as a pixel, so that it neither
    flickers nor shows corners."""
    rng = np.random.default_rng(seed)
    out = np.zeros(d.shape, np.float32)
    pole = direction(*milky)
    # The Milky Way: a soft band with dark lanes
    s = d @ pole
    n1 = fbm(d * 3.1, 5, .55, seed + 40)
    n2 = fbm(d * 7.3 + n1[..., None], 6, .6, seed + 50)
    glow = np.exp(-(s / .17) ** 2) * (.75 + .9 * n1) + .8 * np.exp(-(s / .07) ** 2) * (.6 + n2)
    core = np.exp(-((d - direction(milky[0] + 95, -10)) ** 2).sum(-1) / .5)
    lanes = smooth(.02, .35, fbm(d * 4.7 + 9, 6, .58, seed + 60) + .55 * np.exp(-((s - .02) / .05) ** 2) - .12)
    glow = np.clip(glow, 0, None) * (1 - .85 * lanes) * (.55 + 1.2 * core) * band
    out += glow[..., None] * np.array([.0100, .0092, .0098], np.float32) + (core * np.exp(-(s / .1) ** 2) * (1 - .8 * lanes) * band)[..., None] * np.array([.0075, .0046, .0024], np.float32)
    # Stars: many faint ones, few bright ones, denser along the band
    count = int(110000 * density)
    v = rng.normal(size=(count * 3, 3))
    v /= np.linalg.norm(v, axis=1, keepdims=True)
    keep = rng.random(len(v)) < .22 + .78 * np.exp(-((v @ pole) / .22) ** 2)
    v = v[keep][:count]
    flux = .0042 * (rng.random(len(v)) + 1e-5) ** (-1 / 1.25)
    flux = np.minimum(flux, 3.5)
    temp = rng.beta(2, 2, len(v))
    tint = np.stack([1.25 - .5 * temp, np.full(len(v), 1.) - .08 * np.abs(temp - .5), .62 + .78 * temp], -1)
    return out, v, flux, tint


def splat(image, v, flux, tint, project, wrap, spread=.62):
    # a 360° picture is drawn wider towards its poles, and so are its stars
    wide = np.minimum(1 / np.maximum(np.sqrt(1 - v[:, 2] ** 2), .03), 30) if wrap else np.ones(len(v))
    """Puts stars into a picture. project: directions → x, y in pixels, ok."""
    x, y, ok = project(v)
    h, w = image.shape[:2]
    for xi, yi, f, t, k in zip(x[ok], y[ok], flux[ok], tint[ok], wide[ok]):
        r = spread * (1 + .35 * np.log10(1 + f * 60))
        n = int(np.ceil(r * 3.2))
        cx, cy = int(np.floor(xi)), int(np.floor(yi))
        ys, xs = np.arange(cy - n, cy + n + 1), np.arange(cx - int(n * k), cx + int(n * k) + 1)
        ys = ys[(ys >= 0) & (ys < h)]
        if not wrap:
            xs = xs[(xs >= 0) & (xs < w)]
        if not len(ys) or not len(xs):
            continue
        g = np.exp(-((ys[:, None] + .5 - yi) ** 2 + ((xs[None] + .5 - xi) / k) ** 2) / (2 * r * r))
        image[ys[:, None], xs[None] % w] += (f * g)[..., None] * t.astype(np.float32)


# --- planets ----------------------------------------------------------------------

class Planet:
    """A ball at distance 1 in a direction (degrees), angular size across."""

    def __init__(self, az, el, across, sun, spin=0., roll=0., nod=0., squash=0.):
        self.c = direction(az, el)
        self.r = np.sin(rad(across) / 2)
        self.sun = sun / np.linalg.norm(sun)
        self.squash = 1 - squash
        # Its axis: up in the view, rolled clockwise and nodding towards us
        f = self.c
        up = direction(az, el + 90)
        right = np.cross(f, up)
        axis = up * np.cos(rad(roll)) + right * np.sin(rad(roll))
        axis = axis * np.cos(rad(nod)) - f * np.sin(rad(nod))
        front = -f - axis * (-f @ axis)
        front /= np.linalg.norm(front)
        self.basis = np.stack([np.cross(axis, front), front, axis])  # east, to us, north
        self.spin = rad(spin)

    def hit(self, d):
        """How far to the surface (inf: past it), in the planet's own axes."""
        o = -(self.basis @ self.c) / self.r
        q = d @ self.basis.T
        s = np.array([1, 1, 1 / self.squash])
        os_, qs = o * s, q * s
        a, b, c = (qs * qs).sum(-1), qs @ os_, os_ @ os_ - 1
        disc = b * b - a * c
        t = np.where(disc > 0, (-b - np.sqrt(np.maximum(disc, 0))) / a, np.inf)
        # how close the ray passes to the edge, in radii: for soft edges and air
        miss = np.sqrt(np.maximum(c + 1 - b * b / a, 0)) - 1
        return o, q, t, miss

    def surface(self, o, q, t):
        p = o + q * np.where(np.isfinite(t), t, 0)[..., None]
        n = p / np.array([1, 1, self.squash ** 2])
        n /= np.linalg.norm(n, axis=-1, keepdims=True) + 1e-9
        lon = np.arctan2(p[..., 0], p[..., 1]) + self.spin
        lat = np.arctan2(p[..., 2] / self.squash ** 2, np.hypot(p[..., 0], p[..., 1]))
        return p, n, lon / (2 * np.pi) + .5, .5 - lat / np.pi


def view(name, picture, exposure=1.):
    """Saves linear light as an ordinary picture."""
    x = np.clip(picture * exposure, 0, None)
    x = np.clip((x * (2.51 * x + .03)) / (x * (2.43 * x + .59) + .14), 0, 1)
    x = np.where(x <= .0031308, x * 12.92, 1.055 * np.maximum(x, 1e-9) ** (1 / 2.4) - .055)
    Image.fromarray((x * 255 + .5).astype(np.uint8)).save(name)
