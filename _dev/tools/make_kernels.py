#!/usr/bin/env python3
"""
make_kernels.py - generate the kernel set that ships with reshade-phototools.

Each file is the archetype its name implies, so a fresh clone works without any
hand-authored PSFs:

    DecagonApertureDirty / HeptagonApertureDirty   n-blade aperture, dust-speckled
    DirtyStreak                                    dust-speckled, strong anamorphic
    HumanEye / MovieLens / PhoneCamera1 / 2        round or soft-bladed pupils
    Streak                                         square pupil, four-ray star

Dust is applied to the pupil before diffraction (as the shader does), and
dispersion integrates over wavelength with the CIE 1931 matching functions, so
the fringes are physical rather than a tint.

Usage
    python3 tools/make_kernels.py --out <repo>/reshade-shaders/Textures/Kernels

Requires numpy and Pillow.
"""

import argparse
import sys
from pathlib import Path

import numpy as np
from PIL import Image

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
from aperture2dds import aperture, psf_from_aperture, zoom_psf, wavelength_weights  # noqa: E402
from exr2dds import write_dds_bgra8, verify_dds                                    # noqa: E402

SIZE = 512
OUT = 512
DISP_SAMPLES = 15

# The writer max-normalises and gamma-encodes; a diffraction tail therefore lands at a
# few %/255, i.e. a visibly hazy kernel. Hand-authored PSFs keep their surround near
# black, so the linear data is contrast-shaped before encoding. 1.0 = untouched.
CONTRAST = 1.65


def radial_dust(size, seed=7):
    """Procedural dust, so the repository ships no third-party texture."""
    rng = np.random.default_rng(seed)
    y, x = np.mgrid[0:size, 0:size]
    field = np.zeros((size, size), dtype=np.float32)
    for _ in range(220):
        cx, cy = rng.uniform(0, size, 2)
        r = rng.uniform(1.0, 6.0)
        field += rng.uniform(0.25, 1.0) * np.exp(-(((x - cx) ** 2 + (y - cy) ** 2) / (2 * r * r)))
    field += 0.10 * rng.normal(size=(size, size)).astype(np.float32)
    return np.clip(0.22 + 0.55 * np.clip(field, 0.0, 1.0), 0.0, 1.0)


def pupil(size, dust=None, dust_strength=0.0, **ap_args):
    a = np.clip(aperture(size, **ap_args), 0.0, 1.0)
    if dust is not None and dust_strength > 0.0:
        d = np.asarray(Image.fromarray(dust).resize((size, size), Image.LANCZOS),
                       dtype=np.float32)
        a = a * ((1.0 - dust_strength) + dust_strength * d)
    return a


def chromatic_psf(size, dispersion=0.0, dust=None, dust_strength=0.0, **ap_args):
    """PSF integrated over wavelength; each sample sees a slightly different pupil."""
    base_radius = ap_args.pop('radius', 0.42)

    if dispersion <= 0.0:
        psf = psf_from_aperture(pupil(size, dust, dust_strength, radius=base_radius, **ap_args))
        psf /= max(float(psf.max()), 1e-30)
        return np.repeat(psf[..., None], 3, axis=-1)

    lambdas = np.linspace(400.0, 700.0, DISP_SAMPLES)
    weights = wavelength_weights(lambdas)
    acc = np.zeros((size, size, 3), dtype=np.float64)
    for i in range(DISP_SAMPLES):
        t = i / (DISP_SAMPLES - 1)
        scale = 1.0 + dispersion * (2.0 * t - 1.0)
        psf = psf_from_aperture(pupil(size, dust, dust_strength,
                                      radius=base_radius * scale, **ap_args))
        psf /= max(float(psf.max()), 1e-30)
        acc += psf[..., None] * weights[i]
    return acc


def horizontal_streak(psf, strength, width=0.10):
    """Anamorphic smear: convolve each row with an exponential kernel."""
    if strength <= 0.0:
        return psf
    n = psf.shape[0]
    idx = np.arange(n) - n // 2
    spread = np.exp(-np.abs(idx) / (n * width)).astype(np.float32)
    spread /= spread.sum()
    rows = np.apply_along_axis(lambda r: np.convolve(r, spread, mode='same'), 1, psf)
    return psf * (1.0 - strength) + rows * strength * (psf.sum() / max(rows.sum(), 1e-30))


KERNELS = {
    'DecagonApertureDirty':  (dict(sides=10, softness=0.04, radius=0.42), 0.00, 0.0, 0.55),
    'DirtyStreak':           (dict(sides=8,  softness=0.10, radius=0.40), 0.00, 0.8, 0.60),
    'HeptagonApertureDirty': (dict(sides=7,  softness=0.04, radius=0.42), 0.00, 0.0, 0.55),
    'HumanEye':              (dict(sides=24, softness=0.30, radius=0.30, ring=0.55), 0.00, 0.0, 0.00),
    'MovieLens':             (dict(sides=24, softness=0.12, radius=0.44), 0.18, 0.0, 0.00),
    'PhoneCamera1':          (dict(sides=5,  softness=0.35, radius=0.38), 0.05, 0.0, 0.00),
    'PhoneCamera2':          (dict(sides=4,  curvature=0.45, softness=0.30, radius=0.38), 0.05, 0.0, 0.00),
    'Streak':                (dict(sides=4,  softness=0.05, radius=0.40), 0.00, 0.9, 0.00),
}


def main():
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('--out', required=True, help='folder to write the .dds files to')
    ap.add_argument('--dust', help='dust map (PNG) for the *Dirty kernels; generated if omitted')
    ap.add_argument('--preview', action='store_true', help='also write a PNG preview')
    args = ap.parse_args()

    out_dir = Path(args.out).expanduser()
    out_dir.mkdir(parents=True, exist_ok=True)

    if args.dust:
        dust = np.asarray(Image.open(args.dust).convert('L'), dtype=np.float32) / 255.0
    else:
        dust = radial_dust(SIZE)

    for name, (ap_args, dispersion, streak, dust_strength) in KERNELS.items():
        psf = chromatic_psf(SIZE, dispersion=dispersion,
                            dust=dust, dust_strength=dust_strength, **ap_args)
        lum = psf.mean(axis=-1)
        lum = horizontal_streak(lum, streak)

        rgb = np.stack([zoom_psf(psf[..., c] + 1e-30 * lum, OUT) for c in range(3)], axis=-1)
        rgb = np.clip(rgb / max(float(rgb.max()), 1e-30), 0.0, 1.0)
        if CONTRAST != 1.0:
            rgb = np.power(rgb, CONTRAST)

        path = out_dir / (name + '.dds')
        write_dds_bgra8(str(path), rgb)
        verify_dds(str(path))
        if args.preview:
            Image.fromarray((np.clip(rgb ** (1 / 2.2), 0, 1) * 255).astype(np.uint8)).save(
                out_dir / (name + '.png'))
        print('%-24s dispersion %.2f  streak %.1f  dust %.2f' % (name, dispersion, streak, dust_strength))

    print('wrote %d kernels to %s' % (len(KERNELS), out_dir))


if __name__ == '__main__':
    main()
