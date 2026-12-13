#!/usr/bin/env python3
"""loca_check.py - verify the longitudinal-CA pass and render what it does.

Red and blue focus at a different distance from green, so at green's focus their whole pattern sits
further out. The shader stretches the finished PSF radially for red and blue (green untouched) and
divides by d^2 to keep the energy, which is what stops a neutral core drifting in tint.

Checks: the default is a bit-exact copy, the energy stays balanced, green is untouched, and the
energy-weighted mean radius of red and blue really does scale with d while green's does not.
"""
import sys
import numpy as np
from PIL import Image

N = 512
SIDES, CURV, SIZE, BEAM = 6, 0.0, 0.35, 2.0
STRETCH = 0.15


def pupil(shape):
    y, x = np.mgrid[0:N, 0:N] / float(N) - 0.5
    r = np.hypot(x, y) * 2.0 / SIZE
    if shape == 'circle':
        return (r < 0.985).astype(float)
    th = np.arctan2(y, x)
    sector = 2 * np.pi / SIDES
    a = th - sector * np.floor(th / sector) - 0.5 * sector
    edge = np.cos(0.5 * sector) / np.maximum(np.cos(a * (1.0 - 0.995 * CURV)), 1e-3)
    soft = 0.03
    return 1.0 - np.clip((r / np.maximum(edge, 1e-4) - (1.0 - soft)) / (soft * 1.5), 0.0, 1.0)


def psf(shape):
    s = np.abs(np.fft.fftshift(np.fft.fft2(pupil(shape)))) ** 2
    s = (s / s.max()) ** (1.0 / BEAM)
    return np.repeat(s[:, :, None], 3, axis=2)


def bilinear(img, yy, xx):
    """tex2Dlod with WRAP, which is what sApertureSrc does."""
    y0 = np.floor(yy).astype(int)
    x0 = np.floor(xx).astype(int)
    fy, fx = yy - y0, xx - x0
    y0m, x0m = y0 % N, x0 % N
    y1m, x1m = (y0 + 1) % N, (x0 + 1) % N
    out = np.empty(img.shape[:2] + (3,))
    for c in range(3):
        a, b = img[y0m, x0m, c], img[y0m, x1m, c]
        d, e = img[y1m, x0m, c], img[y1m, x1m, c]
        out[:, :, c] = (a * (1 - fx) + b * fx) * (1 - fy) + (d * (1 - fx) + e * fx) * fy
    return out


def loca(img, amount):
    if amount <= 0.0:
        return img.copy()
    d = 1.0 + STRETCH * amount
    yy, xx = np.mgrid[0:N, 0:N]
    s = bilinear(img, (yy - N / 2.0) / d + N / 2.0, (xx - N / 2.0) / d + N / 2.0)
    out = img.copy()
    out[:, :, 0] = s[:, :, 0] / (d * d)
    out[:, :, 2] = s[:, :, 2] / (d * d)
    return out


def mean_radius(img, channel):
    c = img[:, :, channel]
    yy, xx = np.mgrid[0:N, 0:N]
    r = np.hypot(yy - N / 2.0, xx - N / 2.0)
    return float((r * c).sum() / max(c.sum(), 1e-30))


ok = True
for shape in ('hexagon', 'circle'):
    base = psf(shape)
    r0 = mean_radius(base, 1)
    print('\n%s pupil' % shape)
    print('  %-6s %-7s %-12s %-26s %-10s' % ('LoCA', 'd', 'energy drift', 'mean radius R/G/B', 'R/G, B/G'))
    for amount in (0.0, 0.5, 1.0):
        out = loca(base, amount)
        drift = max(abs(out[:, :, i].sum() / base[:, :, i].sum() - 1) for i in range(3))
        rr, rg, rb = (mean_radius(out, i) for i in range(3))
        green_same = bool(np.array_equal(out[:, :, 1], base[:, :, 1]))
        ok &= drift < 0.01 and green_same
        if amount > 0:
            d = 1.0 + STRETCH * amount
            ok &= abs(rr / rg - d) < 0.03 and abs(rb / rg - d) < 0.03
        print('  %-6.2f %-7.3f %-12.4f %.3f/%.3f/%.3f%s  %.3f, %.3f'
              % (amount, 1.0 + STRETCH * amount, drift, rr, rg, rb,
                 '' if green_same else '  GREEN CHANGED',
                 rr / max(rg, 1e-9), rb / max(rg, 1e-9)))

base = psf('hexagon')
same = bool(np.array_equal(loca(base, 0.0), base))
print('\nLoCA 0 is a bit-exact copy: %s' % same)
ok &= same

cells = []
for shape, amount in (('hexagon', 0.0), ('hexagon', 0.5), ('hexagon', 1.0),
                      ('circle', 0.0), ('circle', 1.0)):
    out = loca(psf(shape), amount)
    img = np.log1p(out * 2e3)
    img = img / max(img.max(), 1e-12)
    crop = (img ** (1 / 2.2))[N // 2 - 80:N // 2 + 80, N // 2 - 80:N // 2 + 80]
    cells.append(Image.fromarray((crop * 255).astype(np.uint8)).resize((260, 260)))

sheet = np.zeros((260, 260 * len(cells), 3), dtype=np.uint8)
for i, im in enumerate(cells):
    sheet[:, i * 260:(i + 1) * 260] = np.asarray(im)
Image.fromarray(sheet).save('_dev/artefacts/loca_preview.png')
print('wrote _dev/artefacts/loca_preview.png (hex 0/0.5/1, circle 0/1)')
print('PASS' if ok else 'FAIL')
sys.exit(0 if ok else 1)
