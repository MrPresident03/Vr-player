# The same chart as an ordinary, an HLG and a PQ picture (16-bit PPM): hdrclip.py folder
# On top colours that have to look the same in all three, below ever brighter light
import math, struct, sys

W, H = 1280, 720
TOP = [(.7, .2, .2), (.2, .6, .25), (.15, .25, .7), (.7, .55, .45), (.3, .5, .65), (.7, .7, .2), (.2, .2, .2), (.5, .5, .5)]
BELOW = [.25, .5, .75, 1, 1.5, 2, 3, 4.9]  # times as bright as white paper

def wide(l):
    r, g, b = l
    return (.627404 * r + .329283 * g + .043313 * b, .069097 * r + .919540 * g + .011362 * b, .016391 * r + .088013 * g + .895595 * b)

def hlg(l):
    l = [x * .203 for x in wide(l)]
    y = .2627 * l[0] + .6780 * l[1] + .0593 * l[2]
    e = [x * y ** (1 / 1.2 - 1) for x in l]
    return [math.sqrt(3 * x) if x <= 1 / 12 else .17883277 * math.log(12 * x - .28466892) + .55991073 for x in e]

def pq(l):
    p = [(x * 203 / 10000) ** .1593017578125 for x in wide(l)]
    return [((.8359375 + 18.8515625 * x) / (1 + 18.6875 * x)) ** 78.84375 for x in p]

def ordinary(l):
    return [min(x, 1) ** (1 / 2.4) for x in l]

for name, how in (("ordinary", ordinary), ("hlg", hlg), ("pq", pq)):
    rows = []
    for light in ([tuple(x ** 2.4 for x in c) for c in TOP], [(x, x, x) for x in BELOW]):
        cells = [struct.pack(">3H", *(round(min(max(x, 0), 1) * 65535) for x in how(l))) for l in light]
        rows.append(b"".join(c * (W // len(cells)) for c in cells) * (H // 2))
    with open(f"{sys.argv[1]}/{name}.ppm", "wb") as f:
        f.write(b"P6 %d %d 65535\n" % (W, H) + b"".join(rows))
