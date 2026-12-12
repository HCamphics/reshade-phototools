#!/usr/bin/env python3
"""
make_dust.py - RETIRED. The dust map is synthesised in HC_LensDirt.fxh now, baked on the GPU when a control moves,
so there is no PNG to ship and nothing to regenerate. Kept only so a reader who remembers dust.png can find out what
replaced it; running it still writes a valid map, which nothing reads.

make_dust.py - procedural lens-dust map for the FFT bloom's pupil.

The map multiplies the aperture before diffraction, so it should look like dirt on a front element:
mostly clear, a few thousand specks, some defocused blobs, a couple of fibres and a faint wipe.
It must also tile: the shader samples it with WRAP and lets Dust Tiling repeat it up to 4x, so
every layer here is periodic by construction - integer-frequency sinusoids, positions wrapped with
mod, and anything drawn near an edge repeated on the opposite side.

Everything is synthetic, so the repository ships no third-party texture.

Usage
    python3 tools/make_dust.py -o <repo>/reshade-shaders/Textures/LensDirt/dust.png
    python3 tools/make_dust.py -o /tmp/dust.png --preview /tmp/dust_preview.png
"""
import argparse
from pathlib import Path

import numpy as np
from PIL import Image

# The shader treats this map as *transmission*: `dirt = lerp(1, saturate(dust * Gain), Strength)`
# multiplies the pupil, so bright means a clean lens and dark means dirt. Real dirt is sparse, so
# the map should be mostly bright with a small dark tail. (The first version of this map was a
# smooth blotch field with p50 0.23 - with Dust Gain 4 nearly everything saturated to "clean" and
# the result read as uniform dimming rather than specks.)
TARGET = dict(p50=0.85, p10=0.55, dirty=0.06)   # p50 at least, p10 at least, fraction below 0.5 at most


def periodic_field(size, rng, count=14, octaves=(1, 2, 3, 5)):
    """Sum of integer-frequency cosines - exactly periodic over `size`, so it tiles seamlessly."""
    y, x = np.mgrid[0:size, 0:size] / float(size)
    field = np.zeros((size, size), dtype=np.float64)
    for _ in range(count):
        f = octaves[rng.integers(len(octaves))]
        fx, fy = rng.integers(-f, f + 1), rng.integers(-f, f + 1)
        if fx == 0 and fy == 0:
            continue
        field += rng.uniform(0.3, 1.0) * np.cos(2.0 * np.pi * (fx * x + fy * y)
                                                + rng.uniform(0, 2 * np.pi))
    field -= field.min()
    return field / max(field.max(), 1e-9)


def add_speck(cover, cx, cy, radius, strength, blur=0.15, lobes=0.0, phase=0.0):
    """One occulting particle: a disc with a narrow soft edge, tiled so a disc crossing an edge is
    not clipped. A particle is a disc, not a Gaussian - only defocus softens its edge, and that
    crispness is most of what makes a map read as dirt rather than as airbrush."""
    size = cover.shape[0]
    reach = min(int(np.ceil(radius * 1.6)) + 1, size // 2)

    xs = np.arange(cx - reach, cx + reach + 1) % size
    ys = np.arange(cy - reach, cy + reach + 1) % size
    dx = (np.arange(cx - reach, cx + reach + 1) - cx)[None, :]
    dy = (np.arange(cy - reach, cy + reach + 1) - cy)[:, None]

    r = np.hypot(dy, dx)
    edge = radius * (1.0 + lobes * np.cos(3.0 * np.arctan2(dy, dx) + phase))
    ramp = max(blur * radius, 0.6)                    # sub-pixel particles keep a soft ramp
    blob = strength * np.clip((edge - r) / ramp + 0.5, 0.0, 1.0)

    sub = cover[np.ix_(ys, xs)]
    cover[np.ix_(ys, xs)] = 1.0 - (1.0 - sub) * (1.0 - blob)


def add_fibre(cover, x0, y0, x1, y1, bend, width, strength):
    """A short hair: a quadratic Bezier walked in small steps, each a tiny speck."""
    mx, my = (x0 + x1) * 0.5 - (y1 - y0) * bend, (y0 + y1) * 0.5 + (x1 - x0) * bend
    steps = int(max(abs(x1 - x0), abs(y1 - y0)) * 1.5) + 8
    for i in range(steps + 1):
        t = i / steps
        bx = (1 - t) ** 2 * x0 + 2 * (1 - t) * t * mx + t * t * x1
        by = (1 - t) ** 2 * y0 + 2 * (1 - t) * t * my + t * t * y1
        taper = strength * (0.35 + 0.65 * np.sin(np.pi * t))
        add_speck(cover, int(round(bx)), int(round(by)), width, taper, blur=0.5)


def grain(size, rng, cell=2):
    """Periodic bilinear value noise at `cell` texels - the fine texture every real surface has,
    and the thing that stops a synthetic map from looking painted."""
    n = max(size // cell, 2)
    g = rng.random((n, n))
    i = np.arange(size) / float(cell)
    i0 = np.floor(i).astype(int) % n
    i1 = (i0 + 1) % n
    f = i - np.floor(i)
    fy, fx = f[:, None], f[None, :]
    a, b = g[np.ix_(i0, i0)], g[np.ix_(i0, i1)]
    c, d = g[np.ix_(i1, i0)], g[np.ix_(i1, i1)]
    return (a * (1 - fx) + b * fx) * (1 - fy) + (c * (1 - fx) + d * fx) * fy


def make_dust(size=1024, seed=7):
    rng = np.random.default_rng(seed)
    cover = np.zeros((size, size), dtype=np.float64)

    # 1. specks: log-uniform sizes so pinpricks dominate. Dust does not fall evenly - it collects
    #    in clusters along wipe marks and in corners, with a scatter of loners between them.
    for _ in range(38):
        gx, gy = rng.integers(size), rng.integers(size)
        spread = rng.uniform(18, 90)
        for _ in range(rng.integers(10, 45)):
            add_speck(cover, int(gx + rng.normal(0, spread)) % size,
                      int(gy + rng.normal(0, spread)) % size,
                      0.5 * (7.0 ** rng.random()), rng.uniform(0.45, 1.0),
                      blur=rng.uniform(0.10, 0.30), phase=rng.uniform(0.0, 2.0 * np.pi))

    for _ in range(1100):
        r = 0.5 * (9.0 ** rng.random())                    # 0.5 .. 4.5 px
        add_speck(cover, rng.integers(size), rng.integers(size), r,
                  rng.uniform(0.30, 0.90), blur=rng.uniform(0.10, 0.35),
                  lobes=(rng.uniform(0.0, 0.10) if r > 3.0 else 0.0),
                  phase=rng.uniform(0.0, 2.0 * np.pi))

    # 2. smudges: the same particles seen far out of focus - large, faint, barely there
    for _ in range(6):
        add_speck(cover, rng.integers(size), rng.integers(size), rng.uniform(90, 260),
                  rng.uniform(0.05, 0.13), blur=1.0,
                  lobes=rng.uniform(0.0, 0.2), phase=rng.uniform(0.0, 2.0 * np.pi))

    # 3. hairs: thin and faint - a strong hair draws an obvious arc across every bokeh ball
    for _ in range(9):
        x0, y0 = rng.integers(size), rng.integers(size)
        add_fibre(cover, x0, y0, x0 + rng.integers(-260, 260), y0 + rng.integers(-260, 260),
                  rng.uniform(-0.4, 0.4), rng.uniform(0.4, 0.8), rng.uniform(0.25, 0.55))

    cover = np.clip(cover, 0.0, 1.0)

    # 4. transmission: what is not occluded, dimmed by a faint wipe pattern and fine grain
    wipe = 0.86 + 0.14 * periodic_field(size, rng, count=10)
    dust = (1.0 - cover) * wipe
    dust *= 1.0 - 0.05 * grain(size, rng, cell=2)
    return np.clip(dust, 0.0, 1.0)


def check(dust, verbose=True):
    flat = dust.ravel()
    p10, p50, p90 = np.percentile(flat, [10, 50, 90])
    dirty = float((flat < 0.5).mean())

    seam_v = np.abs(dust[:, 0] - dust[:, -1]).mean()
    seam_h = np.abs(dust[0, :] - dust[-1, :]).mean()
    step_v = np.abs(np.diff(dust, axis=1)).mean()
    step_h = np.abs(np.diff(dust, axis=0)).mean()

    ok = (p50 >= TARGET['p50'] and p10 >= TARGET['p10']
          and 0.003 <= dirty <= TARGET['dirty']
          and max(seam_v, seam_h) < 2.0 * max(step_v, step_h))

    if verbose:
        print('  p10 %.3f  p50 %.3f  p90 %.3f  min %.3f  max %.3f'
              % (p10, p50, p90, flat.min(), flat.max()))
        print('  dirty (<0.5): %.2f%%   seam %.4f/%.4f vs neighbour step %.4f/%.4f'
              % (100 * dirty, seam_v, seam_h, step_v, step_h))
        print('  %s' % ('PASS' if ok else 'FAIL - outside the targets'))
    return ok


def preview(dust, path):
    """Contact sheet: the map, a 1:1 crop, the dusted pupil, and the PSF it would produce."""
    size = dust.shape[0]
    half = size // 2
    crop = dust[half - 128:half + 128, half - 128:half + 128]

    y, x = np.mgrid[0:size, 0:size] / size - 0.5
    pupil = (np.hypot(x, y) < 0.34).astype(float) * dust
    psf = np.abs(np.fft.fftshift(np.fft.fft2(pupil))) ** 2
    psf = np.log1p(psf * 4000.0)
    psf = (psf / psf.max()) ** (1 / 2.2)
    psf = psf[::2, ::2][:half, :half]

    def fit(a):
        out = np.zeros((half, half))
        h, w = min(half, a.shape[0]), min(half, a.shape[1])
        out[:h, :w] = a[:h, :w]
        return out

    sheet = np.zeros((size, size))
    sheet[:, :half] = dust[:, :half]
    sheet[:half, half:] = np.tile(crop, (2, 2))            # 1:1 pixels, and shows the tiling
    sheet[half:, half:] = fit(psf)
    sheet[half:, :half] = fit(pupil[::2, ::2])

    Image.fromarray((np.clip(sheet, 0, 1) * 255).astype(np.uint8)).save(path)


def main():
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('-o', '--out', required=True, help='dust.png to write')
    ap.add_argument('--size', type=int, default=1024, help='edge length (power of two)')
    ap.add_argument('--seed', type=int, default=7)
    ap.add_argument('--preview', help='write a PNG contact sheet: map, crop, pupil and its PSF')
    args = ap.parse_args()

    dust = make_dust(args.size, args.seed)
    print('dust %dx%d' % (args.size, args.size))
    if not check(dust):
        raise SystemExit('refusing to write a map outside the targets')

    out = Path(args.out)
    out.parent.mkdir(parents=True, exist_ok=True)
    Image.fromarray((np.clip(dust, 0, 1) * 255).astype(np.uint8)).save(out, optimize=True)
    print('wrote %s (%.0f KB)' % (out, out.stat().st_size / 1024))

    if args.preview:
        preview(dust, args.preview)
        print('wrote %s' % args.preview)


if __name__ == '__main__':
    main()
