#!/usr/bin/env python3
"""gen_sensor_fpn.py - bake the sensor's fixed-pattern fingerprint.

Two PNGs, both deterministic (integer hashes, no RNG state) and both periodic, so the shader can wrap-sample
them without a seam and two runs of this script produce the same bytes.

    reshade-shaders/Textures/Sensor/fpn.png      128 x 128   RGBA8
        R  photo-response field, mean 0.5, spatially correlated
        G  dark-current field, mean 0.5 (the shader reads 0.5 + G as a 0.5-1.5x rate)
        B  a second, coarser photo-response octave
        A  unused, 1.0

    reshade-shaders/Textures/Sensor/strips.png   4096 x 2    RGBA8
        row 0  per-column series      R offset, G white, B slow drift
        row 1  per-row series         R offset, G white, B slow drift

Why bake these at all, when the shader already hashes the pixel: a hash makes *white* noise, and the fixed
pattern on a real die is not white. It is correlated over a few photosites, and the column-parallel readout
puts a whole column's worth of ADC offset into every frame. Those are structures, not numbers, so they are
generated here rather than invented per pixel in the shader.

The strips are 1D on purpose: the low-frequency part of fixed-pattern noise is what would visibly repeat if
it were baked into a 2D tile, which is why the note that prompted this asks for separate strips.

    python3 _dev/tools/gen_sensor_fpn.py             # write both
    python3 _dev/tools/gen_sensor_fpn.py --check     # fail if the files on disk differ from the generator
"""

import argparse
import sys
from pathlib import Path

import numpy as np
from PIL import Image

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[1]
OUT = REPO / 'reshade-shaders' / 'Textures' / 'Sensor'

FPN_W = FPN_H = 128
STRIP_W = 4096


def hash01(ix, iy, salt):
    """Integer hash -> [0, 1). Deliberately the same shape as the shader's PCG, so a value here and a value
    there are the same kind of thing: cheap, exact and reproducible on any machine."""
    h = (ix.astype(np.uint64) * np.uint64(374761393)
         + iy.astype(np.uint64) * np.uint64(668265263)
         + np.uint64(salt) * np.uint64(2246822519)) & np.uint64(0xFFFFFFFF)
    h = (h ^ (h >> np.uint64(13))) * np.uint64(1274126177) & np.uint64(0xFFFFFFFF)
    h = h ^ (h >> np.uint64(16))

    return h.astype(np.float64) / 4294967296.0


def value_noise(w, h, cell, salt):
    """Tileable value noise on a lattice of `cell` pixels, in [0, 1).

    The lattice wraps at w / cell and h / cell, which is what makes the map periodic - a tile that did not
    wrap would show its edge as a hard line on every repeat.
    """
    xs = np.arange(w) / float(cell)
    ys = np.arange(h) / float(cell)

    ix = np.floor(xs).astype(np.int64)
    iy = np.floor(ys).astype(np.int64)
    tx = xs - ix
    ty = ys - iy
    tx = tx * tx * (3.0 - 2.0 * tx)          # smoothstep, so the field has no lattice creases
    ty = ty * ty * (3.0 - 2.0 * ty)

    nx = max(w // cell, 1)
    ny = max(h // cell, 1)
    ix0 = np.mod(ix, nx)
    ix1 = np.mod(ix + 1, nx)
    iy0 = np.mod(iy, ny)
    iy1 = np.mod(iy + 1, ny)

    def corner(cx, cy):
        gx, gy = np.meshgrid(cx, cy)
        return hash01(gx, gy, salt)

    a = corner(ix0, iy0)
    b = corner(ix1, iy0)
    c = corner(ix0, iy1)
    d = corner(ix1, iy1)

    fx = tx[None, :]
    fy = ty[:, None]

    return (a * (1.0 - fx) + b * fx) * (1.0 - fy) + (c * (1.0 - fx) + d * fx) * fy


def white_field(w, h, salt):
    """Per-photosite white noise, the part of a fixed pattern that has no correlation at all."""
    gx, gy = np.meshgrid(np.arange(w), np.arange(h))
    return hash01(gx, gy, salt)


def fpn_map():
    """Photo-response (R), dark-current (G) and a coarser second octave (B), all centred on exactly 0.5.

    Centring is not cosmetic: the shader reads (R - 0.5) as a gain and (0.5 + G) as a rate, so a field that
    averaged 0.55 would lift every pixel's dark current by 10% - a fixed pattern map that changes exposure is
    an exposure control wearing the wrong name.

    The mix matters as much as the centring. Photo-response is mostly white - it is one photosite's own gain -
    with a little correlation from microlens crosstalk, so it is weighted toward the per-pixel term and only
    brushed by the coarse ones. Dark current is the opposite: it is a leakage path, so it varies in patches and
    along columns, which is what the wider lattice gives it.
    """
    def centred(field, spread):
        f = 0.5 + spread * (field - field.mean())
        return np.clip(f, 0.0, 1.0)

    prnu = centred(0.55 * white_field(FPN_W, FPN_H, 5)
                   + 0.25 * value_noise(FPN_W, FPN_H, 4, 11)
                   + 0.12 * value_noise(FPN_W, FPN_H, 16, 23)
                   + 0.08 * value_noise(FPN_W, FPN_H, 64, 37), 1.9)

    dark = centred(0.40 * white_field(FPN_W, FPN_H, 43)
                   + 0.30 * value_noise(FPN_W, FPN_H, 8, 51)
                   + 0.30 * value_noise(FPN_W, FPN_H, 32, 67), 1.5)

    second = centred(value_noise(FPN_W, FPN_H, 48, 83), 1.2)

    img = np.zeros((FPN_H, FPN_W, 4), np.uint8)
    img[..., 0] = np.round(prnu * 255.0)
    img[..., 1] = np.round(dark * 255.0)
    img[..., 2] = np.round(second * 255.0)
    img[..., 3] = 255

    return img


def strip_row(salt):
    """One 1D series: R correlated offset, G white, B slow drift. All centred on exactly 0.5."""
    idx = np.arange(STRIP_W)

    correlated = 0.7 * value_noise(STRIP_W, 1, 16, salt)[0] \
               + 0.3 * value_noise(STRIP_W, 1, 128, salt + 1)[0]
    white = hash01(idx, np.zeros(STRIP_W, np.int64), salt + 2)
    drift = value_noise(STRIP_W, 1, 1024, salt + 3)[0]

    def to8(v):
        v = 0.5 + 1.6 * (v - v.mean())
        return np.round(np.clip(v, 0.0, 1.0) * 255.0)

    out = np.zeros((STRIP_W, 3), np.uint8)
    out[:, 0] = to8(correlated)
    out[:, 1] = to8(white)
    out[:, 2] = to8(drift)
    return out


def strips():
    img = np.zeros((2, STRIP_W, 4), np.uint8)
    img[0, :, :3] = strip_row(101)
    img[1, :, :3] = strip_row(211)
    img[..., 3] = 255
    return img


def main():
    ap = argparse.ArgumentParser(description='bake the sensor fixed-pattern fingerprint')
    ap.add_argument('--out', default=str(OUT), help='folder for fpn.png and strips.png')
    ap.add_argument('--check', action='store_true', help='only compare against what is on disk')
    args = ap.parse_args()

    out = Path(args.out)
    jobs = {'fpn.png': (fpn_map(), (FPN_W, FPN_H)), 'strips.png': (strips(), (STRIP_W, 2))}

    bad = 0
    for name, (img, size) in jobs.items():
        path = out / name
        if args.check:
            if not path.is_file():
                print('missing: %s' % path)
                bad += 1
                continue
            same = np.array_equal(np.asarray(Image.open(path).convert('RGBA')), img)
            print('%s: %s' % (name, 'up to date' if same else 'DIFFERS from the generator'))
            bad += 0 if same else 1
            continue

        out.mkdir(parents=True, exist_ok=True)
        Image.fromarray(img, 'RGBA').save(path, optimize=True)
        print('wrote %s (%dx%d, %d bytes)' % (path, size[0], size[1], path.stat().st_size))

    if args.check and bad:
        sys.exit('%d asset(s) are stale - run %s' % (bad, Path(__file__).name))


if __name__ == '__main__':
    main()
