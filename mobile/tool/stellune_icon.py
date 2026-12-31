"""Generate the Stellune iOS and Windows assets with NumPy and Pillow."""
from pathlib import Path

import numpy as np
from PIL import Image, ImageDraw

ROOT = Path(__file__).resolve().parents[2]
n = 1024
y, x = np.mgrid[0:n, 0:n].astype('float32') / n


def tone(hexcode):
    return np.array(list(bytes.fromhex(hexcode)), dtype='float32')


def mix(a, b, t):
    return a + (b - a) * np.clip(t, 0, 1)[..., None]


# Eight rays with a small open center, alternating long and short points.
dx, dy = x - .5, y - .5
r = np.hypot(dx, dy)
back = mix(tone('070711'), tone('372554'), np.exp(-19 * r * r))
angle = np.arctan2(dy, dx)
t = (angle + np.pi / 8) % (np.pi / 4) - np.pi / 8
u, v = r * np.cos(t), np.abs(r * np.sin(t))
length = .285 + .066 * np.cos(4 * (angle - t))
width = .043 * (1 - u / length)
shape = np.minimum(width - v, u - .035 + v * .3)
color = mix(tone('fffaff'), tone('9e8aff'), y * 1.6 - .31)
art = mix(back, color, .5 + shape * n)

icon = Image.fromarray(np.uint8(np.clip(art,0,255)))
icon.save(ROOT/'mobile/assets/branding/ios/Icon-1024.png')
alpha = Image.new('L',icon.size)
ImageDraw.Draw(alpha).rounded_rectangle((0,0,n-1,n-1),radius=225,fill=255)
icon.putalpha(alpha)
icon.save(ROOT/'desktop/windows/airwand.ico',sizes=[(s,s) for s in (16,24,32,48,64,128,256)])
(ROOT/'desktop/windows/tray.rgba').write_bytes(icon.resize((32,32), Image.Resampling.LANCZOS).tobytes())
icon.resize((320,320), Image.Resampling.LANCZOS).save(ROOT/'docs/brand/stellune.png')
