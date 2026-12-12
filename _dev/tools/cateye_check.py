#!/usr/bin/env python3
"""cateye_check.py - verify the Cat Eye clip and render what it does.

The shader clips the pupil with an offset circle of the same radius (mechanical vignetting), so what
survives is the overlap of two equal circles: a vesica, whose area has a closed form. That is what the
mirror below is checked against. The gallery exists because the shape is the point.

Calibration comes from lenssimulator.photo, which ray-traces published patents and reports how round
the bokeh is in the 90% corner: Helios 44-2 at f/2 is 61%, Noct 58/0.95 is 55%, Canon RF 85/1.2 is
48%, Plena 135/1.8 is 100%. The slider range covers all three: 0.62 radii is the Helios corner, 0.72 the Noct, 0.85 the RF 85/1.2.

Usage
    python3 _dev/tools/cateye_check.py [--preview out.png]
"""
import sys
import numpy as np
from PIL import Image

SIZE       = 512        # bake grid the shader mirrors
FFT_SIZE   = 512
APERTURE   = 0.35       # ApertureSize default
SOFTNESS   = 0.03       # ApertureSoftness default
FACTOR     = 0.85       # shader: offset in pupil radii at Cat Eye 1
CLAMP      = 0.90


def pupil(cat_eye, angle_deg=0.0):
    """Mirror of ApertureMask with a circular pupil, so the analytic vesica applies exactly."""
    y, x = np.mgrid[0:SIZE, 0:SIZE] / float(SIZE) - 0.5
    radius = np.hypot(x, y) * 2.0 / APERTURE

    pix_soft = 3.0 / max(APERTURE * FFT_SIZE, 1.0)
    soft = min(max(SOFTNESS, pix_soft), 0.9)

    def ramp(v, s):
        return 1.0 - np.clip((v - (1.0 - s)) / (s * 1.5), 0.0, 1.0)

    mask = ramp(radius, soft)
    u = 0.0
    if cat_eye > 0.0:
        ap = APERTURE / 0.35
        u = min(FACTOR * cat_eye * ap * ap, CLAMP)
        rim_soft = min(max(3.0 * soft, 0.01), 0.35)
        a = np.radians(angle_deg)
        qx = x * (2.0 / APERTURE) - np.cos(a) * u
        qy = y * (2.0 / APERTURE) - np.sin(a) * u
        mask = mask * ramp(np.hypot(qx, qy), rim_soft)
    return mask, u


def vesica(d):
    """Area fraction left when two unit circles have their centres d apart."""
    d = min(d, 2.0)
    return (2.0 * np.arccos(d / 2.0) - (d / 2.0) * np.sqrt(max(4.0 - d * d, 0.0))) / np.pi


def main():
    out = sys.argv[sys.argv.index('--preview') + 1] if '--preview' in sys.argv else '_dev/cateye_preview.png'
    disc = np.pi * (APERTURE * SIZE / 2.0) ** 2
    ok = True

    print('%-8s %-6s %-9s %-9s %-7s %-7s' % ('CatEye', 'u', 'numeric', 'vesica', 'err', 'aspect'))
    prev = 2.0
    for c in (0.0, 0.25, 0.5, 0.75, 1.0):
        mask, u = pupil(c)
        numeric = mask.sum() / disc
        expect = vesica(u) if u > 0 else 1.0
        ys, xs = np.nonzero(mask > 0.5)
        aspect = (xs.max() - xs.min()) / max(ys.max() - ys.min(), 1) if len(xs) else 1.0
        err = abs(numeric - expect)
        ok &= err < 0.045 and numeric <= prev + 1e-9
        prev = numeric
        print('%-8.2f %-6.3f %-9.3f %-9.3f %-7.3f %-7.3f' % (c, u, numeric, expect, err, aspect))

    # Default must be inert: no clip is identical whatever the angle says.
    a, _ = pupil(0.0, 0.0)
    b, _ = pupil(0.0, 137.0)
    same = bool(np.array_equal(a, b))
    print('\ndefault is independent of angle (bit-inert):', same)
    ok &= same

    print('\nlenssimulator.photo reference (90% corner, area) vs the shader mapping')
    for name, offset in (('Helios 44-2 f/2', 0.62), ('Noct 58/0.95', 0.72), ('Canon RF 85/1.2', 0.85)):
        share = min(offset / FACTOR, 1.0)
        got = pupil(share)[0].sum() / disc
        print('  %-16s offset %.2f -> shader %.0f%% (trace %.0f%%)'
              % (name, offset, 100 * got, 100 * vesica(offset)))

    cells = []
    for c in (0.0, 0.25, 0.5, 0.75, 1.0):
        mask, _ = pupil(c)
        psf = np.abs(np.fft.fftshift(np.fft.fft2(mask))) ** 2
        psf = np.log1p(psf * 3e3)
        psf = (psf / max(psf.max(), 1e-12)) ** (1.0 / 2.2)
        cells.append((Image.fromarray((mask * 255).astype(np.uint8)).resize((256, 256)),
                      Image.fromarray((psf * 255).astype(np.uint8)).resize((256, 256))))

    sheet = np.zeros((512, 256 * len(cells)), dtype=np.uint8)
    for i, (p, q) in enumerate(cells):
        sheet[:256, i * 256:(i + 1) * 256] = np.asarray(p)
        sheet[256:, i * 256:(i + 1) * 256] = np.asarray(q)
    Image.fromarray(sheet).save(out)
    print('\nwrote %s (CatEye 0 .25 .5 .75 1; pupil above, PSF below)' % out)
    print('PASS' if ok else 'FAIL')
    return 0 if ok else 1


if __name__ == '__main__':
    sys.exit(main())
