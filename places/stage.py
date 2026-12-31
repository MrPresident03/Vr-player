"""Blender for the places: camera, light, pictures, and the way to the finished 360° picture."""
import math
import os
import numpy as np
import bpy
from mathutils import Vector, Matrix


def empty():
    bpy.ops.wm.read_factory_settings(use_empty=True)
    s = bpy.context.scene
    s.render.engine = 'CYCLES'
    c = s.cycles
    c.device = 'CPU'
    c.use_adaptive_sampling = True
    c.adaptive_threshold = .02
    c.max_bounces, c.diffuse_bounces, c.glossy_bounces = 6, 3, 3
    c.transmission_bounces, c.transparent_max_bounces = 6, 12
    c.caustics_reflective = c.caustics_refractive = False
    c.sample_clamp_indirect = 4
    s.view_settings.view_transform = 'Raw' if 'Raw' in [v.name for v in s.view_settings.bl_rna.properties['view_transform'].enum_items] else 'Standard'
    s.render.film_transparent = True
    s.world = bpy.data.worlds.new('sky')
    s.world.use_nodes = True
    return s


def camera(height, eyes=.064):
    """Looks straight ahead (+y) from the seat. Two eyes in the 360° picture."""
    cam = bpy.data.cameras.new('eye')
    o = bpy.data.objects.new('eye', cam)
    bpy.context.scene.collection.objects.link(o)
    o.location = (0, 0, height)
    o.rotation_euler = (math.pi / 2, 0, 0)
    cam.clip_start, cam.clip_end = .02, 1e6
    cam.stereo.interocular_distance = eyes
    cam.stereo.convergence_mode = 'PARALLEL'
    cam.stereo.use_spherical_stereo = True
    cam.stereo.use_pole_merge = True
    cam.stereo.pole_merge_angle_from = math.radians(55)
    cam.stereo.pole_merge_angle_to = math.radians(85)
    bpy.context.scene.camera = o
    return o


def look(o, az, el, fov):
    """An ordinary picture for a look at it."""
    o.data.type = 'PERSP'
    o.data.angle = math.radians(fov)
    o.rotation_euler = (math.radians(90 + el), 0, math.radians(-az))


def panorama(o):
    o.data.type = 'PANO'
    o.data.panorama_type = 'EQUIRECTANGULAR'
    o.rotation_euler = (math.pi / 2, 0, 0)


def sun(direction, strength, colour=(1, 1, 1), angle=.53):
    l = bpy.data.lights.new('sun', 'SUN')
    l.energy, l.color, l.angle = strength, colour, math.radians(angle)
    o = bpy.data.objects.new('sun', l)
    o.rotation_euler = Vector(direction).to_track_quat('Z', 'Y').to_euler()
    bpy.context.scene.collection.objects.link(o)
    return o


def sky_light(picture, strength=1.):
    """The sky as light (linear, straight ahead in the middle), only for what it lights."""
    h, w = picture.shape[:2]
    im = bpy.data.images.new('skylight', w, h, float_buffer=True, is_data=True)
    rgba = np.ones((h, w, 4), np.float32)
    rgba[..., :3] = np.roll(picture, -w // 4, 1)[::-1]  # Blender has +y a quarter from the left
    im.pixels.foreach_set(rgba.ravel())
    im.update()
    nodes, links = bpy.context.scene.world.node_tree.nodes, bpy.context.scene.world.node_tree.links
    nodes.clear()
    t, b, out = nodes.new('ShaderNodeTexEnvironment'), nodes.new('ShaderNodeBackground'), nodes.new('ShaderNodeOutputWorld')
    t.image = im
    b.inputs['Strength'].default_value = strength
    links.new(t.outputs[0], b.inputs[0])
    links.new(b.outputs[0], out.inputs[0])


# --- materials ----------------------------------------------------------------------

class Mat:
    """A material written down as a short sum of nodes."""

    def __init__(self, name):
        self.m = bpy.data.materials.new(name)
        self.m.use_nodes = True
        self.n, self.l = self.m.node_tree.nodes, self.m.node_tree.links
        self.n.clear()
        self.out = self.n.new('ShaderNodeOutputMaterial')

    def node(self, kind, inputs=None, out=0, **props):
        node = self.n.new('ShaderNode' + kind)
        for k, v in props.items():
            setattr(node, k, v)
        for k, v in (inputs or {}).items():
            self.put(node.inputs[k], v)
        return node.outputs[out]

    def put(self, socket, v):
        if isinstance(v, bpy.types.NodeSocket):
            self.l.new(v, socket)
        else:
            if isinstance(v, (tuple, list)) and len(v) == 3 and socket.type == 'RGBA':
                v = (*v, 1)
            socket.default_value = v

    def math(self, op, a, b=0., c=None, clamp=False):
        node = self.n.new('ShaderNodeMath')
        node.operation, node.use_clamp = op, clamp
        self.put(node.inputs[0], a)
        self.put(node.inputs[1], b)
        if c is not None:
            self.put(node.inputs[2], c)
        return node.outputs[0]

    def mix(self, f, a, b, mode='MIX'):
        node = self.n.new('ShaderNodeMix')
        node.data_type, node.blend_type = 'RGBA', mode
        self.put(node.inputs[0], f)
        self.put(node.inputs[6], a)
        self.put(node.inputs[7], b)
        return node.outputs[2]

    def ramp(self, v, lo, hi, a=0., b=1.):
        return self.node('MapRange', {0: v, 1: lo, 2: hi, 3: a, 4: b}, interpolation_type='SMOOTHSTEP')

    def noise(self, scale, detail=4., rough=.55, coords=None, distort=0., dims='3D'):
        return self.node('TexNoise', {'Vector': coords or self.position, 'Scale': scale, 'Detail': detail,
                                      'Roughness': rough, 'Distortion': distort}, noise_dimensions=dims)

    @property
    def position(self):
        return self.node('NewGeometry')

    @property
    def far(self):
        return self.node('CameraData', out=2)

    def attr(self, name):
        return self.node('Attribute', out=2, attribute_name=name)

    def bump(self, height, distance, strength=1., normal=None):
        i = {'Strength': strength, 'Distance': distance, 'Height': height}
        if normal is not None:
            i['Normal'] = normal
        return self.node('Bump', i)

    def surface(self, **i):
        self.l.new(self.bsdf(**i), self.out.inputs[0])
        return self.m

    def bsdf(self, **i):
        names = {'base': 'Base Color', 'rough': 'Roughness', 'metal': 'Metallic', 'normal': 'Normal', 'glow': 'Emission Color',
                 'glows': 'Emission Strength', 'through': 'Transmission Weight', 'ior': 'IOR', 'coat': 'Coat Weight',
                 'coatrough': 'Coat Roughness', 'sss': 'Subsurface Weight', 'sssr': 'Subsurface Radius', 'ssss': 'Subsurface Scale',
                 'spec': 'Specular IOR Level', 'alpha': 'Alpha', 'sheen': 'Sheen Weight', 'dr': 'Diffuse Roughness'}
        return self.node('BsdfPrincipled', {names[k]: v for k, v in i.items()})


def plain(name, base, rough=.5, metal=0., **more):
    return Mat(name).surface(base=base, rough=rough, metal=metal, **more)


def glow(name, colour, strength):
    m = Mat(name)
    m.l.new(m.node('Emission', {'Color': colour, 'Strength': strength}), m.out.inputs[0])
    return m.m


# --- things -------------------------------------------------------------------------

def add(name, verts, faces, material=None, smooth=False, bevel=0., at=None):
    me = bpy.data.meshes.new(name)
    me.from_pydata([tuple(map(float, v)) for v in verts], [], [tuple(map(int, f)) for f in faces])
    me.update()
    if smooth:
        me.polygons.foreach_set('use_smooth', np.ones(len(me.polygons), bool))
    o = bpy.data.objects.new(name, me)
    if material:
        me.materials.append(material)
    if at is not None:
        o.location = at
    bpy.context.scene.collection.objects.link(o)
    if bevel:
        b = o.modifiers.new('bevel', 'BEVEL')
        b.width, b.segments, b.limit_method = bevel, 3, 'ANGLE'
    return o


def box(size, at=(0, 0, 0), material=None, turn=0., bevel=.004, name='box'):
    x, y, z = (s / 2 for s in size)
    v = [(a, b, c) for a in (-x, x) for b in (-y, y) for c in (-z, z)]
    f = [(0, 1, 3, 2), (4, 6, 7, 5), (0, 4, 5, 1), (2, 3, 7, 6), (0, 2, 6, 4), (1, 5, 7, 3)]
    o = add(name, v, f, material, bevel=bevel, at=at)
    o.rotation_euler = (0, 0, math.radians(turn))
    return o


def sweep(path, radius, material=None, sides=12, closed=False, name='tube'):
    """A tube along points."""
    p = np.asarray(path, float)
    n = len(p)
    t = np.roll(p, -1, 0) - np.roll(p, 1, 0) if closed else np.gradient(p, axis=0)
    t /= np.linalg.norm(t, axis=1, keepdims=True)
    up = np.array([0, 0, 1.]) if abs(t[0][2]) < .9 else np.array([1., 0, 0])
    v = []
    u = np.cross(t[0], up)
    for k in range(n):
        u = u - t[k] * (u @ t[k])
        u /= np.linalg.norm(u)
        w = np.cross(t[k], u)
        for s in range(sides):
            a = s / sides * 2 * np.pi
            rr = radius[k] if hasattr(radius, '__len__') else radius
            v.append(p[k] + rr * (np.cos(a) * u + np.sin(a) * w))
    f = []
    for k in range(n if closed else n - 1):
        for s in range(sides):
            a, b = k * sides + s, k * sides + (s + 1) % sides
            c, d = ((k + 1) % n) * sides + (s + 1) % sides, ((k + 1) % n) * sides + s
            f.append((a, b, c, d))
    if not closed:
        f += [tuple(range(sides))[::-1], tuple((n - 1) * sides + s for s in range(sides))]
    return add(name, v, f, material, smooth=True)


def turn(profile, material=None, steps=128, arc=(0, 360), name='turned', smooth=True, at=None):
    """A profile (r, z) turned about the upright axis; angles from straight ahead to the right."""
    full = arc[1] - arc[0] >= 360
    a = np.radians(np.linspace(arc[0], arc[1], steps + (0 if full else 1), endpoint=not full))
    m, k = len(profile), len(a)
    v = [(r * np.sin(t), r * np.cos(t), z) for t in a for r, z in profile]
    f = [(i * m + j, i * m + j + 1, ((i + 1) % k) * m + j + 1, ((i + 1) % k) * m + j)
         for i in range(k if full else k - 1) for j in range(m - 1)]
    return add(name, v, f, material, smooth=smooth, at=at)


def scatter(name, thing, places):
    """Copies of a thing: (x, y, z, size, turn, lean, lean direction) each, without their cost."""
    p = np.asarray(places, float)
    s = p[:, 3] * .5
    ca, sa = np.cos(p[:, 4]), np.sin(p[:, 4])
    nx, ny = np.sin(p[:, 5]) * np.cos(p[:, 6]), np.sin(p[:, 5]) * np.sin(p[:, 6])
    nz = np.cos(p[:, 5])
    n = np.stack([nx, ny, nz], 1)
    u = np.stack([ca, sa, np.zeros(len(p))], 1)
    u -= n * (u * n).sum(1, keepdims=True)
    u /= np.linalg.norm(u, axis=1, keepdims=True)
    w = np.cross(n, u)
    c = p[:, :3]
    v = np.stack([c - s[:, None] * u - s[:, None] * w, c + s[:, None] * u - s[:, None] * w,
                  c + s[:, None] * u + s[:, None] * w, c - s[:, None] * u + s[:, None] * w], 1).reshape(-1, 3)
    o = add(name, v, np.arange(len(v)).reshape(-1, 4))
    o.instance_type = 'FACES'
    o.use_instance_faces_scale = True
    o.instance_faces_scale = 1.
    o.show_instancer_for_render = o.show_instancer_for_viewport = False
    if thing.parent is not None:  # already copied elsewhere
        again = bpy.data.objects.new(thing.name, thing.data)
        bpy.context.scene.collection.objects.link(again)
        thing = again
    thing.parent = o
    return o


def rock(seed, detail=4, material=None, flat=.7):
    """A stone about 1 across: a ball, knocked flat here and there, and rough."""
    from sky import fbm
    rng = np.random.default_rng(seed)
    import bmesh
    b = bmesh.new()
    bmesh.ops.create_icosphere(b, subdivisions=detail, radius=.5)
    v = np.array([x.co[:] for x in b.verts])
    d = v / np.linalg.norm(v, axis=1, keepdims=True)
    k = d.copy()
    stretch = np.array([1, rng.uniform(.65, 1), rng.uniform(.5, .8) * flat / .7])
    for _ in range(rng.integers(9, 16)):
        n = rng.normal(size=3)
        n /= np.linalg.norm(n)
        cut = rng.uniform(.62, .92)
        over = np.maximum(k @ n - cut, 0)
        k -= over[:, None] * n * .93
    k *= (1 + .13 * fbm(d * 1.6 + seed, 5, .55, seed) + .03 * fbm(d * 9 + seed, 3, .5, seed + 9))[:, None]
    k *= .5 * stretch
    for x, c in zip(b.verts, k):
        x.co = c
    me = bpy.data.meshes.new(f'rock{seed}')
    b.to_mesh(me)
    b.free()
    me.polygons.foreach_set('use_smooth', np.ones(len(me.polygons), bool))
    if material:
        me.materials.append(material)
    o = bpy.data.objects.new(f'rock{seed}', me)
    bpy.context.scene.collection.objects.link(o)
    return o


def model(path, height=None, at=(0, 0, 0), turn=0., tilt=(0, 0)):
    """One of NASA's models, sized by its height (or length) and stood on a place."""
    before = set(bpy.data.objects)
    bpy.ops.import_scene.gltf(filepath=path)
    new = [o for o in bpy.data.objects if o not in before]
    bpy.context.view_layer.update()
    pts = np.array([tuple(o.matrix_world @ Vector(c)) for o in new if o.type == 'MESH' for c in o.bound_box])
    lo, hi = pts.min(0), pts.max(0)
    k = height / (hi - lo)[2] if height else 1.
    holder = bpy.data.objects.new('model', None)
    bpy.context.scene.collection.objects.link(holder)
    base = Matrix.Scale(k, 4) @ Matrix.Translation((-(lo[0] + hi[0]) / 2, -(lo[1] + hi[1]) / 2, -lo[2]))
    for o in new:
        if o.parent is None:
            o.matrix_world = base @ o.matrix_world
            m = o.matrix_world.copy()
            o.parent = holder
            o.matrix_world = m
    holder.location = at
    holder.rotation_euler = (math.radians(tilt[0]), math.radians(tilt[1]), math.radians(-turn))
    return holder, (hi - lo) * k


# --- pictures -----------------------------------------------------------------------

def shoot(path, width, height, samples, noise=.02, denoise=True, rows=None, stereo=False):
    s = bpy.context.scene
    r = s.render
    r.resolution_x, r.resolution_y, r.resolution_percentage = width, height, 100
    s.cycles.samples, s.cycles.adaptive_threshold = samples, noise
    s.cycles.use_denoising = denoise
    if denoise:
        s.cycles.denoiser = 'OPENIMAGEDENOISE'
        s.cycles.denoising_input_passes = 'RGB_ALBEDO_NORMAL'
        s.cycles.denoising_prefilter = 'ACCURATE'
    r.use_persistent_data = True
    r.image_settings.file_format = 'OPEN_EXR'
    r.image_settings.color_mode = 'RGBA'
    r.image_settings.color_depth = '16'
    r.image_settings.exr_codec = 'ZIP'
    r.use_border = rows is not None
    if rows:
        r.use_crop_to_border = True
        r.border_min_x, r.border_max_x = 0, 1
        r.border_min_y, r.border_max_y = 1 - rows[1] / height, 1 - rows[0] / height
    r.use_multiview = stereo
    if stereo:
        r.views_format = 'STEREO_3D'
        r.image_settings.views_format = 'INDIVIDUAL'
    r.filepath = path
    bpy.ops.render.render(write_still=True)


def read(path):
    import OpenEXR
    with OpenEXR.File(path) as f:
        c = f.parts[0].channels
        if 'RGBA' in c:
            return c['RGBA'].pixels.astype(np.float32)
        return np.stack([c[k].pixels for k in 'RGBA'], -1).astype(np.float32)
