#!/usr/bin/env python3
"""
aperture2dds.py — bake a physically-based bloom kernel (DDS) from a procedural
aperture, following RealBloom's pipeline: diffraction (2D FFT) + dispersion.

    aperture A(x,y)            regular n-gon / circle, bladed, soft edges, hollow
         |                     ring, diffraction spikes, optional lens dirt
         v
    PSF_l = |FFT(A_l)|^2       Fraunhofer diffraction of the aperture at
         |                     wavelength l  (aperture radius scales as 1/l)
         v
    RGB = sum_l  w(l) * PSF_l  w(l) = CIE 1931 2-degree CMF -> linear sRGB,
         |                     normalised so every channel sums to 1
         v
    normalise + gamma 1/2.2 -> 8-bit BGRA DDS  (same writer as exr2dds)

Output never overwrites an existing file unless --force is given, so hand-edited
kernels stay safe.

Examples
    python3 tools/aperture2dds.py --preset octagon -o ~/Desktop/Kernels/generated/octagon8.dds
    python3 tools/aperture2dds.py --sides 6 --spikes 6 --spike-strength 0.4 --dispersion 0.6 \
        --dirt dirt1.png --dirt-strength 0.35 -o heptagon_spiked.dds
    python3 tools/aperture2dds.py --sides 7 --blades 0.5 --ring 0.45 --psf-radius 0.35 --preview

Needs numpy + Pillow (OpenEXR is not required).
"""

import argparse
import sys
from pathlib import Path

import numpy as np
from PIL import Image

sys.path.insert(0, str(Path(__file__).resolve().parent))
from exr2dds import write_dds_bgra8, verify_dds                      # noqa: E402

TAU = 6.28318530718
PRESETS = {"circle": 64, "hexagon": 6, "heptagon": 7, "octagon": 8,
           "nonagon": 9, "decagon": 10, "hendecagon": 11, "dodecagon": 12}


def cie_xyz(lmbda):
    """CIE 1931 2-degree CMFs, Wyman/Sloan/Shirley (2013) multi-lobe Gaussian fit."""
    def lobe(x, mu, s1, s2):
        s = np.where(x < mu, s1, s2)
        return np.exp(-0.5 * ((x - mu) / s) ** 2)

    X = 1.056 * lobe(lmbda, 599.8, 37.9, 31.0) + 0.362 * lobe(lmbda, 442.0, 16.0, 26.7) \
        - 0.065 * lobe(lmbda, 501.1, 20.4, 26.2)
    Y = 0.821 * lobe(lmbda, 568.8, 46.9, 40.5) + 0.286 * lobe(lmbda, 530.9, 16.3, 31.1)
    Z = 1.217 * lobe(lmbda, 437.0, 11.8, 36.0) + 0.681 * lobe(lmbda, 459.0, 26.0, 13.8)
    return np.stack([X, Y, Z], axis=-1)


XYZ_TO_SRGB = np.array([[3.2406, -1.5372, -0.4986],
                        [-0.9689, 1.8758, 0.0415],
                        [0.0557, -0.2040, 1.0570]])


def wavelength_weights(lambdas):
    """(N,3) linear-sRGB response per wavelength, normalised per channel to sum 1."""
    xyz = cie_xyz(np.asarray(lambdas, dtype=np.float64))
    rgb = np.clip(xyz @ XYZ_TO_SRGB.T, 0.0, None)
    s = rgb.sum(axis=0)
    return rgb / np.where(s > 1e-12, s, 1.0)


def gaussian_blur(img, sigma):
    """Separable Gaussian blur (numpy only)."""
    if sigma <= 0:
        return img
    r = max(int(sigma * 3), 1)
    x = np.arange(-r, r + 1)
    k = np.exp(-0.5 * (x / sigma) ** 2)
    k /= k.sum()
    out = np.apply_along_axis(lambda m: np.convolve(m, k, mode="same"), 0, img)
    return np.apply_along_axis(lambda m: np.convolve(m, k, mode="same"), 1, out)


def aperture(size, sides=6, curvature=0.0, softness=0.06, ring=0.0, rotation=0.0,
             spikes=0, spike_strength=0.0, spike_length=2.5, radius=0.5, blur=0.0):
    """Aperture mask matching the shader's ApertureMask(), on a size x size grid."""
    n = size
    idx = np.arange(n) + 0.5 - n * 0.5
    dx, dy = np.meshgrid(idx / (n * 0.5), idx / (n * 0.5))       # -1 .. 1
    r0 = np.hypot(dx, dy)
    th = np.arctan2(dy, dx) - np.radians(rotation)

    sides = float(np.clip(sides, 3, 64))
    sector = TAU / sides
    a = th - sector * np.floor(th / sector) - 0.5 * sector
    aa = a * (1.0 - 0.995 * np.clip(curvature, 0.0, 1.0))
    edge = np.cos(0.5 * sector) / np.maximum(np.cos(aa), 1e-3)

    rn = (r0 / max(radius, 1e-4)) / np.maximum(edge, 1e-4)

    soft = float(np.clip(softness, 1e-3, 0.9))
    t = np.clip((rn - (1.0 - soft)) / (1.5 * soft), 0.0, 1.0)
    mask = 1.0 - (t * t * (3.0 - 2.0 * t))

    if ring > 0.001:                                            # hollow centre
        t2 = np.clip((rn - ring * 0.85) / max(ring + 1e-4 - ring * 0.85, 1e-6), 0.0, 1.0)
        mask *= t2 * t2 * (3.0 - 2.0 * t2)

    if spikes > 0:                                              # diffraction spikes
        s_sector = TAU / float(np.clip(spikes, 1, 32))
        sa = th - s_sector * np.floor(th / s_sector + 0.5)
        tt = sa / (0.12 * s_sector)
        mask += float(np.clip(spike_strength, 0, 1)) * np.exp(-tt * tt) \
            * np.exp(-max(spike_length, 0.1) * r0)

    mask = np.clip(mask, 0.0, None)
    if blur > 0:
        mask = gaussian_blur(mask, blur)
    return mask


def psf_from_aperture(A):
    """Fraunhofer diffraction: |FFT(aperture)|^2, centred (the actual PSF)."""
    F = np.fft.fft2(np.fft.ifftshift(A))
    return np.fft.fftshift(np.abs(F) ** 2)


def zoom_psf(psf, out_size, core_radius=0.25):
    """Crop around the peak and resample so the pattern frames the kernel nicely."""
    h, w = psf.shape
    cy, cx = np.unravel_index(int(np.argmax(psf)), psf.shape)
    lum = psf / max(float(psf.max()), 1e-30)

    yy, xx = np.mgrid[0:h, 0:w]
    d = np.hypot(yy - cy, xx - cx)
    order = np.argsort(d.ravel())
    csum = np.cumsum(lum.ravel()[order])
    csum /= max(csum[-1], 1e-30)
    r90 = d.ravel()[order][min(np.searchsorted(csum, 0.90), d.size - 1)]
    half = int(np.clip(r90 / max(core_radius, 1e-3) * 0.5, 8, min(h, w) // 2))

    y0, y1 = max(cy - half, 0), min(cy + half, h)
    x0, x1 = max(cx - half, 0), min(cx + half, w)
    crop = np.ascontiguousarray(psf[y0:y1, x0:x1], dtype=np.float32)
    img = Image.fromarray(crop, mode="F").resize((out_size, out_size), Image.LANCZOS)
    return np.clip(np.asarray(img, dtype=np.float32), 0.0, None)

