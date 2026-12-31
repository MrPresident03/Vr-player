"""Ground for a fixed place to look from: a mesh whose points are evenly spread as
seen from there, fine underfoot and coarse far away. Heights are numpy functions."""
import numpy as np
from numba import njit, prange


@njit(cache=True, fastmath=True)
def _hash(ix, iy, seed):
    h = (ix * 374761393 + iy * 668265263 + seed * 1274126177) & 0xffffffff
    h = ((h ^ (h >> 13)) * 1274126177) & 0xffffffff
    return (h ^ (h >> 16)) & 0xffffffff


@njit(cache=True, fastmath=True)
def _grad(ix, iy, fx, fy, seed):
    a = _hash(ix, iy, seed) * (6.283185307179586 / 4294967296.0)
    return np.cos(a) * fx + np.sin(a) * fy


@njit(cache=True, fastmath=True)
def _noise(x, y, seed):
    ix, iy = int(np.floor(x)), int(np.floor(y))
    fx, fy = x - ix, y - iy
    u = fx * fx * fx * (fx * (fx * 6 - 15) + 10)
    v = fy * fy * fy * (fy * (fy * 6 - 15) + 10)
    a = _grad(ix, iy, fx, fy, seed) * (1 - u) + _grad(ix + 1, iy, fx - 1, fy, seed) * u
    b = _grad(ix, iy + 1, fx, fy - 1, seed) * (1 - u) + _grad(ix + 1, iy + 1, fx - 1, fy - 1, seed) * u
    return (a * (1 - v) + b * v) * 1.5


@njit(parallel=True, cache=True, fastmath=True)
def noise(x, y, size, seed=0):
    """Smooth random values, about -1…1, with features of a size in metres."""
    out = np.empty(x.shape, np.float32)
    fx, fy, fo = x.ravel(), y.ravel(), out.ravel()
    for i in prange(fx.size):
        fo[i] = _noise(fx[i] / size, fy[i] / size, seed)
    return out


@njit(parallel=True, cache=True, fastmath=True)
def fbm(x, y, size, octaves, gain=.5, seed=0, ridged=0, finest=None):
    """Noise on noise. finest: what is smaller than the mesh there is left out."""
    out = np.empty(x.shape, np.float32)
    fx, fy, fo = x.ravel(), y.ravel(), out.ravel()
    ff = None if finest is None else finest.ravel()
    for i in prange(fx.size):
        s, a, total, w = size, 1.0, 0.0, 1.0
        for o in range(octaves):
            if ff is not None and s < 2 * ff[i]:
                break
            c, d = np.cos(1.1 * o), np.sin(1.1 * o)
            n = _noise((fx[i] * c - fy[i] * d) / s + 31.7 * o, (fx[i] * d + fy[i] * c) / s - 11.3 * o, seed + o)
            if ridged:
                n = 1 - abs(n) * 1.6
                n = n * n * w
                w = min(1.0, max(0.0, n * 1.8))
                n -= .35
            total += a * n
            a *= gain
            s *= .5
        fo[i] = total
    return out


def polar(rings, spokes, near, far, power=1.0):
    """Points around the viewer: spokes evenly round, rings even in proportion."""
    t = np.linspace(0, 1, rings)
    r = near * (far / near) ** t
    a = np.arange(spokes) / spokes * 2 * np.pi
    r, a = np.meshgrid(r, a, indexing='ij')
    x, y = (r * np.sin(a)), (r * np.cos(a))
    step = np.maximum(r * 2 * np.pi / spokes, np.gradient(r, axis=0))
    return x, y, r, a, step.astype(np.float32)


@njit(parallel=False, cache=True, fastmath=True)
def craters(h, r, spokes, near, ratio, list_):
    """Adds craters (x, y, radius, depth of the bowl, softness 0…1) to a polar grid."""
    rings = r.shape[0]
    for k in range(list_.shape[0]):
        cx, cy, R, depth, soft = list_[k]
        reach = R * 3.2
        dist = np.hypot(cx, cy)
        lo, hi = max(near, dist - reach), dist + reach
        i0 = max(0, int(np.log(lo / near) / ratio) - 1)
        i1 = min(rings, int(np.log(hi / near) / ratio) + 2)
        if dist > reach:
            half = np.arcsin(min(1.0, reach / dist)) + .002
            mid = np.arctan2(cx, cy)
            j0, j1 = int(np.floor((mid - half) / 6.283185307 * spokes)), int(np.ceil((mid + half) / 6.283185307 * spokes))
        else:
            j0, j1 = 0, spokes - 1
        rim = depth * .24 * (1 - .75 * soft)
        for i in range(i0, i1):
            ri = r[i, 0]
            for jj in range(j0, j1 + 1):
                j = jj % spokes
                a = j / spokes * 6.283185307
                dx, dy = ri * np.sin(a) - cx, ri * np.cos(a) - cy
                q = np.sqrt(dx * dx + dy * dy) / R
                if q > 3.2:
                    continue
                q *= 1 + .06 * _noise(cx + dx / R * 1.7, cy + dy / R * 1.7, 77) * (1 - .5 * soft)
                p = 2.0 + soft * .4
                bowl = -(depth + rim) * (1 - min(q, 1.0) ** p) + rim if q < 1 else rim * q ** -3.2 * (1 - max(0.0, (q - 2.2)))
                if q > 1 and q > 3.19:
                    bowl = 0.0
                # rounded lip
                e = .10 + .28 * soft
                if abs(q - 1) < e:
                    t = (q - 1 + e) / (2 * e)
                    t = t * t * (3 - 2 * t)
                    inside = -(depth + rim) * (1 - min(q, 1.0) ** p) + rim
                    outside = rim * max(q, .6) ** -3.2
                    bowl = (inside * (1 - t) + outside * t) - rim * .35 * (1 - ((q - 1) / e) ** 2)
                h[i, j] += bowl


def mesh(name, x, y, z, collection=None):
    """The grid as a Blender mesh, closed all round and under the viewer."""
    import bpy
    rings, spokes = x.shape
    n = rings * spokes
    co = np.stack([x, y, z], -1).reshape(-1, 3).astype(np.float32)
    co = np.concatenate([co, [[0, 0, float(z[0].mean())]]]).astype(np.float32)
    i = np.arange(rings - 1)[:, None] * spokes + np.arange(spokes)[None]
    j = np.arange(rings - 1)[:, None] * spokes + (np.arange(spokes)[None] + 1) % spokes
    quads = np.stack([i, i + spokes, j + spokes, j], -1).reshape(-1, 4)
    fan = np.stack([np.full(spokes, n), np.arange(spokes), (np.arange(spokes) + 1) % spokes], -1)
    loops = np.concatenate([quads.ravel(), fan.ravel()]).astype(np.int32)
    starts = np.concatenate([np.arange(len(quads)) * 4, len(quads) * 4 + np.arange(spokes) * 3]).astype(np.int32)
    m = bpy.data.meshes.new(name)
    m.vertices.add(len(co))
    m.vertices.foreach_set('co', co.ravel())
    m.loops.add(len(loops))
    m.loops.foreach_set('vertex_index', loops)
    m.polygons.add(len(starts))
    m.polygons.foreach_set('loop_start', starts)
    m.polygons.foreach_set('use_smooth', np.ones(len(starts), bool))
    m.update(calc_edges=True)
    o = bpy.data.objects.new(name, m)
    (collection or bpy.context.scene.collection).objects.link(o)
    return o


def attribute(o, name, values):
    """A number per point, for the material."""
    a = o.data.attributes.new(name, 'FLOAT', 'POINT')
    v = np.concatenate([values.ravel(), [float(values.ravel()[0])]]).astype(np.float32)
    a.data.foreach_set('value', v)


def height_at(z, near, far, x, y):
    """The height of the grid at places x, y (nearest four points)."""
    rings, spokes = z.shape
    r = np.maximum(np.hypot(x, y), near)
    i = np.clip(np.log(r / near) / np.log(far / near) * (rings - 1), 0, rings - 1.001)
    j = (np.arctan2(x, y) / (2 * np.pi) % 1) * spokes
    i0, j0 = i.astype(int), j.astype(int)
    fi, fj = i - i0, j - j0
    a = z[i0, j0 % spokes] * (1 - fj) + z[i0, (j0 + 1) % spokes] * fj
    b = z[i0 + 1, j0 % spokes] * (1 - fj) + z[i0 + 1, (j0 + 1) % spokes] * fj
    return a * (1 - fi) + b * fi
