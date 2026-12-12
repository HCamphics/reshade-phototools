#!/usr/bin/env python3
"""capture_check.py - measure DoF captures taken by the dof_probe add-on.

Every round of tuning so far ended in "looks better but not quite perfect", which is not something a
mirror can settle and not something a screenshot can settle by eye either. The probe sweeps the shader
through its own uniforms and saves a PNG per setting; this measures them.

The CoC debug view is the reference: it says where the shader *intends* to be blurred, so the colour
captures can be scored against it.

  sharp in blur    mean luma gradient inside the blurred region. Sharp islands - the jagged silhouette
                   the last two rounds were chasing - land here, so lower is better up to the point
                   where a genuinely blurred region should be flat anyway.
  islands          fraction of the blurred region far sharper than the rest of it. This is the
                   jaggedness metric: a clean blur has none.
  sharp in focus   the same gradient where the CoC says sharp. Must stay high: this is the detail the
                   effect is not allowed to spend.
  seam             mean gradient on the boundary between the two, which is where a hard cut shows.

Usage:
  python3 capture_check.py <folder>              # every capture that has a coc reference
  python3 capture_check.py <folder> --coc ref.png  # one capture against a named CoC reference
  python3 capture_check.py <folder> --diff a b   # also write a difference heat map
  python3 capture_check.py --selftest            # prove the metrics discriminate
"""
import glob
import os
import sys

import numpy as np
from PIL import Image

LUMA = np.array([0.2126, 0.7152, 0.0722])


def load(path):
    return np.asarray(Image.open(path).convert('RGB'), dtype=np.float64) / 255.0


def luma(img):
    return img @ LUMA


def gradient(l):
    """Central-difference gradient magnitude."""
    gy, gx = np.gradient(l)
    return np.hypot(gx, gy)


def coc_view(img):
    """Debug view 1 packs near CoC in red and far CoC in green, each scaled by its cap."""
    return np.maximum(img[:, :, 0], img[:, :, 1])


def measure(colour, coc, blur_at=0.25, focus_at=0.05):
    if coc.ndim == 3:                     # tolerate a raw RGB CoC image too
        coc = coc_view(coc)
    l = luma(colour)
    g = gradient(l)
    blur = coc > blur_at
    focus = coc < focus_at

    if blur.sum() < 500 or focus.sum() < 500:
        return None

    gb = g[blur]
    sharp_in_blur = float(gb.mean())

    # Islands: blurred pixels far sharper than the blurred region is *typically*, measured against its
    # median rather than a percentile. A percentile was the first attempt and it normalised itself away:
    # adding specks raises the distribution, so the fraction above a percentile stays put and the metric
    # goes blind. The median is unmoved by a minority of specks, so the threshold holds still.
    med = float(np.median(gb))
    islands = float((gb > 4.0 * max(med, 5e-4)).mean())

    # The seam: the ring where the CoC crosses the blur threshold.
    ring = np.zeros_like(blur)
    ring[1:-1, 1:-1] = ((blur[1:-1, 1:-1] & ~blur[:-2, 1:-1]) | (blur[1:-1, 1:-1] & ~blur[2:, 1:-1]) |
                        (blur[1:-1, 1:-1] & ~blur[1:-1, :-2]) | (blur[1:-1, 1:-1] & ~blur[1:-1, 2:]))
    seam = float(g[ring].mean()) if ring.sum() > 100 else float('nan')

    return dict(sharp_in_blur=sharp_in_blur, islands=islands,
                sharp_in_focus=float(g[focus].mean()), seam=seam,
                blur_fraction=float(blur.mean()))


def report(folder, coc_override=None):
    coc_path = coc_override
    for p in glob.glob(os.path.join(folder, '*.png')):
        if 'coc' in os.path.basename(p).lower():
            coc_path = p
            break
    if coc_path is None:
        print('no CoC capture (a "coc" label in the plan) - nothing to measure against')
        return 1

    coc = coc_view(load(coc_path))
    print('reference: %s' % os.path.basename(coc_path))
    print('%-16s %12s %9s %14s %8s %8s' %
          ('capture', 'sharp/blur', 'islands', 'sharp/focus', 'seam', 'blurred'))

    rows = []
    for p in sorted(glob.glob(os.path.join(folder, '*.png'))):
        name = os.path.basename(p)
        if 'coc' in name.lower():
            continue
        img = load(p)
        if img.shape[:2] != coc.shape[:2]:
            continue
        m = measure(img, coc)
        if m is None:
            continue
        rows.append((name, m))
        print('%-16s %12.5f %9.4f %14.5f %8.4f %7.1f%%' %
              (name[:16], m['sharp_in_blur'], m['islands'], m['sharp_in_focus'],
               m['seam'], 100.0 * m['blur_fraction']))

    if not rows:
        print('no captures matched the CoC shape')
        return 1

    # The ranking the round trips were missing: sharp islands inside the blur are the artefact, detail
    # in the focus region is the thing that must not be traded away to remove it.
    best = min(rows, key=lambda r: (r[1]['islands'], -r[1]['sharp_in_focus']))
    print('\nlowest island count: %s (detail %.5f)' % (best[0], best[1]['sharp_in_focus']))
    return 0


def diff(folder, a, b):
    pa = glob.glob(os.path.join(folder, '*%s*.png' % a))
    pb = glob.glob(os.path.join(folder, '*%s*.png' % b))
    if not pa or not pb:
        print('diff needs both labels')
        return 1
    ia, ib = load(pa[0]), load(pb[0])
    if ia.shape != ib.shape:
        print('shapes differ')
        return 1
    d = np.abs(ia - ib)
    out = np.clip(d * 6.0, 0.0, 1.0)
    path = os.path.join(folder, 'diff_%s_%s.png' % (a, b))
    Image.fromarray((out * 255).astype(np.uint8)).save(path)
    print('mean |diff| %.5f, max %.3f -> %s' % (d.mean(), d.max(), path))
    return 0


def selftest():
    """A blurred disc with sharp specks inside it must score worse than the same disc without them."""
    from PIL import ImageFilter

    h, w = 240, 240
    yy, xx = np.mgrid[0:h, 0:w].astype(float)
    inside = ((xx - 120) ** 2 + (yy - 120) ** 2) < 70 ** 2

    clean = np.full((h, w, 3), 0.15)
    clean[inside] = 0.6
    clean = np.asarray(Image.fromarray((clean * 255).astype(np.uint8))
                       .filter(ImageFilter.GaussianBlur(6)), dtype=np.float64) / 255.0

    coc = np.where(inside, 0.8, 0.0)
    coc_rgb = np.dstack([coc, np.zeros_like(coc), np.zeros_like(coc)])

    speckled = clean.copy()
    rng = np.random.default_rng(1)
    for _ in range(260):
        y, x = int(rng.integers(50, 190)), int(rng.integers(50, 190))
        if inside[y, x]:
            speckled[y:y + 2, x:x + 2] = 0.95

    a = measure(clean, coc_rgb)
    b = measure(speckled, coc_rgb)
    print('selftest')
    print('  clean    islands %.4f  sharp/blur %.5f' % (a['islands'], a['sharp_in_blur']))
    print('  speckled islands %.4f  sharp/blur %.5f' % (b['islands'], b['sharp_in_blur']))
    ok = b['islands'] > a['islands'] and b['sharp_in_blur'] > a['sharp_in_blur']
    print('  ranks the artefact above the clean blur:', ok)
    return 0 if ok else 1


if __name__ == '__main__':
    if '--selftest' in sys.argv:
        sys.exit(selftest())
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    folder = sys.argv[1]
    if '--coc' in sys.argv:
        i = sys.argv.index('--coc')
        sys.exit(report(folder, sys.argv[i + 1]))
    if '--diff' in sys.argv:
        i = sys.argv.index('--diff')
        sys.exit(diff(folder, sys.argv[i + 1], sys.argv[i + 2]))
    sys.exit(report(folder))

