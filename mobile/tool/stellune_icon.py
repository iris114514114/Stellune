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


# A tilted crescent and a single small satellite. Leave the rest dark.
back = mix(tone('111625'), tone('05060c'), y)
outer = np.hypot(x-.501, y-.49)-.279
inner = np.hypot(x-.590, y-.397)-.255
arc = np.maximum(outer, -inner)
dot = np.hypot(x-.627, y-.358)-.055
silver = mix(tone('edf5ff'),tone('849af7'), .82*x + .82*y - .35)
art = mix(back, silver, .5-arc*n/1.4)
art = mix(art, tone('bccdff'), .5-dot*n/1.4)

icon = Image.fromarray(np.uint8(np.clip(art,0,255)))
icon.save(ROOT/'mobile/assets/branding/ios/Icon-1024.png')
alpha = Image.new('L',icon.size)
ImageDraw.Draw(alpha).rounded_rectangle((0,0,n-1,n-1),radius=225,fill=255)
icon.putalpha(alpha)
icon.save(ROOT/'desktop/windows/airwand.ico',sizes=[(s,s) for s in (16,24,32,48,64,128,256)])
(ROOT/'desktop/windows/tray.rgba').write_bytes(icon.resize((32,32), Image.Resampling.LANCZOS).tobytes())
icon.resize((320,320), Image.Resampling.LANCZOS).save(ROOT/'docs/brand/stellune.png')
