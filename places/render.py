"""One place, or a strip of it, as a 360° picture for two eyes.

python render.py strip <place> <row> <rows> <out.npz> [width]     both eyes, linear light
python render.py join <out.jpg> <strip.npz> …                     left eye above right eye"""
import sys
import time
import numpy as np

EXPOSURE = {'moon': 1.05, 'jupiter': 1.1, 'saturn': 1.05, 'northern_lights': 7., 'alps': 2.7}
MARGIN = 24


def strip(place, row, rows, out, width):
    import stage as st
    from stage import bpy
    from sky import panorama
    height = width // 2
    t = time.time()
    k = width / 8192
    rings, spokes = int(2600 * max(k, .35)), int(4096 * max(k, .35))
    pixel = 2 * np.pi / width
    a, b = max(0, row - MARGIN), min(height, row + rows + MARGIN)
    d = panorama(width, (a, b))
    small = panorama(2048)

    def project(v):
        lon, lat = np.arctan2(v[:, 0], v[:, 1]), np.arcsin(np.clip(v[:, 2], -1, 1))
        x, y = (lon / (2 * np.pi) + .5) * width, (.5 - lat / np.pi) * height - a
        return x, y, (y > -8) & (y < b - a + 8)

    if place in ('moon', 'jupiter', 'saturn'):
        import planets
        light, sun = planets.render(place, small, 2 * np.pi / 2048, None)
        behind = planets.render(place, d, pixel, project)[0]
        if place == 'moon':
            import moon
            moon.build(rings, spokes, 1.)
            st.sky_light(light, 1.)
            st.sun(sun, 9., (1, .97, .93))
        else:
            import deck
            deck.build(place, sun)
            st.sky_light(light, 4.)
            st.sun(sun, 2.2, (1, .95, .88))
    elif place == 'northern_lights':
        import snow
        behind = snow.night(d, pixel, project)
        snow.build_lake(rings, spokes, 1.)
        snow.lake_light()
    else:
        import snow
        behind = snow.evening(d)
        snow.build_alps(rings, spokes, 1.)
        snow.alps_light()
    print('built', round(time.time() - t), 's', flush=True)
    st.panorama(bpy.context.scene.camera)
    path = out + '.exr'
    st.shoot(path, width, height, 144, .02, True, (a, b), True)
    eyes = []
    for e in 'LR':
        im = st.read(path.replace('.exr', f'_{e}.exr'))
        assert im.shape[:2] == (b - a, width), im.shape
        full = im[..., :3] + (1 - np.clip(im[..., 3:], 0, 1)) * behind
        eyes.append(full[row - a:row - a + rows].astype(np.float16))
    np.savez_compressed(out, eyes=np.stack(eyes), row=row, place=place, width=width)
    print('done', round(time.time() - t), 's', flush=True)


def tone(x, exposure, seed):
    """Light → an ordinary picture, with a grain of noise so that dark skies show no steps."""
    x = np.clip(x.astype(np.float32) * exposure, 0, None)
    x = np.clip((x * (2.51 * x + .03)) / (x * (2.43 * x + .59) + .14), 0, 1)
    x = np.where(x <= .0031308, x * 12.92, 1.055 * np.maximum(x, 1e-9) ** (1 / 2.4) - .055)
    noise = np.random.default_rng(seed).random(x.shape[:2] + (1,), np.float32)
    return np.clip(x * 255 + noise, 0, 255).astype(np.uint8)


def join(out, files):
    from PIL import Image
    Image.MAX_IMAGE_PIXELS = None
    parts = [np.load(f) for f in files]
    parts.sort(key=lambda p: int(p['row']))
    place, width = str(parts[0]['place']), int(parts[0]['width'])
    h = width // 2
    whole = np.zeros((2 * h, width, 3), np.uint8)
    at = 0
    for p in parts:
        assert int(p['row']) == at, (int(p['row']), at)
        e = p['eyes']
        for k in (0, 1):
            whole[k * h + at:k * h + at + e.shape[1]] = tone(e[k], EXPOSURE[place], at + k)
        at += e.shape[1]
    assert at == h, at
    Image.fromarray(whole).save(out, quality=95, subsampling=0, optimize=True)
    print(out, whole.shape)


if __name__ == '__main__':
    if sys.argv[1] == 'strip':
        strip(sys.argv[2], int(sys.argv[3]), int(sys.argv[4]), sys.argv[5], int(sys.argv[6]) if len(sys.argv) > 6 else 8192)
    else:
        join(sys.argv[2], sys.argv[3:])
