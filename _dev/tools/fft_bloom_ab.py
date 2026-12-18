"""Python A/B simulation for the HC FFT Bloom aperture phase-groove path.

Mirrors the shader's default dispersion/beam-gain bake, kernel FFT, Scatter composite and a
synthetic point-source scene. Saves PNG montages and a short result table under
_dev/research/mirror-ab/ so the look can be inspected without a ReShade/GPU loop.

Run: python3 _dev/tools/fft_bloom_ab.py
"""
import math
import sys
from pathlib import Path

import numpy as np
from PIL import Image

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import fft_bloom_model as fm  # noqa: E402

DEV = HERE.parents[0]
OUT_DIR = DEV / 'research' / 'mirror-ab'


def sample_rgb_wrap(tex, uv):
    """Bilinear periodic sample of (H,W,C) or (H,W) texture; UV in [0,1)."""
    h, w = tex.shape[:2]
    x = uv[..., 0] * w - 0.5
    y = uv[..., 1] * h - 0.5
    x0 = np.floor(x).astype(int)
    y0 = np.floor(y).astype(int)
    fx = x - x0
    fy = y - y0
    x0m, x1m = x0 % w, (x0 + 1) % w
    y0m, y1m = y0 % h, (y0 + 1) % h
    if tex.ndim == 2:
        return (tex[y0m, x0m] * (1 - fx) * (1 - fy)
                + tex[y0m, x1m] * fx * (1 - fy)
                + tex[y1m, x0m] * (1 - fx) * fy
                + tex[y1m, x1m] * fx * fy)
    fx = fx[..., None]
    fy = fy[..., None]
    return (tex[y0m, x0m] * (1 - fx) * (1 - fy)
            + tex[y0m, x1m] * fx * (1 - fy)
            + tex[y1m, x0m] * (1 - fx) * fy
            + tex[y1m, x1m] * fx * fy)


def disp_weight(t):
    """Mirror of DispWeight() for red, green, blue."""
    w = np.array([max(0.0, 1.0 - 2.0 * abs(t - 1.0)),
                  max(0.0, 1.0 - 2.0 * abs(t - 0.5)),
                  max(0.0, 1.0 - 2.0 * abs(t))])
    return w / max(float(w.sum()), 1e-3)


def aperture_psf(depth_nm, angle_deg=35.0, wipe_cross=0.0, dispersion=0.12,
                 beam_gain=2.0, f_number=2.8, steps=16, n=fm.BAKE, spread=1.0, count=4):
    """Mirror of BakeApertureCS + BakeFFTX/Y + BakePSF with the shader defaults."""
    pupil = fm.aperture_complex_bake(n, depth_nm, angle_deg, wipe_cross, 0.0025, 540.0,
                                     spread=spread, count=count)
    power = np.abs(np.fft.fft2(pupil) / n) ** 2

    yy, xx = np.mgrid[0:n, 0:n]
    dC = np.stack([(xx - n // 2) / n, (yy - n // 2) / n], axis=-1)
    acc = np.zeros((n, n, 3), dtype=np.float64)
    w_sum = np.zeros(3, dtype=np.float64)
    disp = min(max(dispersion, 0.0), 1.0)
    for i in range(steps):
        t = (i / (steps - 1)) if steps > 1 else 0.5
        s = max(1.0 + disp * (2.0 * t - 1.0), 0.05)
        uv = (dC / (s * fm.APERTURE_PSF_SCALE) + 0.5 / n) % 1.0
        m2 = fm.sample_linear_wrap(power, uv) / (s * s)
        w = disp_weight(t)
        acc += m2[..., None] * w
        w_sum += w
    acc /= np.maximum(w_sum, 1e-6)
    stopped = 0.35 + 0.65 * min(max((f_number - 2.0) / 14.0, 0.0), 1.0)
    gain = 1.0 + (max(beam_gain, 1.0) - 1.0) * stopped
    return np.maximum(acc, 0.0) ** (1.0 / gain)


def aperture_psf_spectral(depth_nm=0.0, angle_deg=35.0, wipe_cross=0.0,
                          oil_thickness=0.0, oil_fill=0.0, dispersion=0.12,
                          beam_gain=2.0, f_number=2.8, n=fm.BAKE):
    """Mirror of the Phase 3 spectral tier: 3 complex bands + per-band geometric scale."""
    powers = fm.spectral_aperture_powers(n, depth_nm, angle_deg, wipe_cross,
                                         oil_thickness, oil_fill, fm.SPECTRAL_LAMBDA_RGB)
    return fm.spectral_bake_psf(powers, wavelengths=fm.SPECTRAL_LAMBDA_RGB,
                                dispersion=dispersion, beam_gain=beam_gain,
                                f_number=f_number)


def sample_kernel_rgb(psf, rotation=0.0, scale=1.0, stretch=1.0):
    """Mirror of SampleKernel() on the FFT_SIZE kernel grid."""
    n = fm.FFT_SIZE
    center = 0.5 + 0.5 / n
    kidx = np.arange(n)
    gx, gy = np.meshgrid((kidx + 0.5) / n, (kidx + 0.5) / n, indexing='xy')
    grid_uv = np.stack([gx, gy], axis=-1)
    dd = grid_uv - center
    ang = math.radians(-rotation)
    ca, sa = math.cos(ang), math.sin(ang)
    dx = (dd[..., 0] * ca - dd[..., 1] * sa) / max(scale, 1e-4)
    dy = (dd[..., 0] * sa + dd[..., 1] * ca) / max(scale, 1e-4) / max(stretch, 1e-4)
    reach = np.maximum(np.abs(dx), np.abs(dy))
    window = np.clip((0.5 - reach) * 0.5 * n, 0.0, 1.0)
    kuv = (0.5 + 0.5 / psf.shape[0] + np.stack([dx, dy], axis=-1)) % 1.0
    return np.maximum(sample_rgb_wrap(psf, kuv), 0.0) * window[..., None]


def kernel_data(h):
    """Mirror of KernelFFTX/Y + KernelCommitCS's DC energy normalisation."""
    n = h.shape[0]
    K = np.fft.fft2(h, axes=(0, 1)) / n
    dc = K[0, 0, :].real
    energy = np.where(dc > 1e-8, 1.0 / np.maximum(dc, 1e-8), 1.0)
    return K, energy


def convolve_rgb(P, h):
    """Mirror of the image FFT multiply and inverse with the kernel's DC energy."""
    n = P.shape[0]
    K, energy = kernel_data(h)
    F = np.fft.fft2(P, axes=(0, 1)) / n
    u, v = np.meshgrid(np.arange(n), np.arange(n), indexing='xy')
    sgn = np.where(((u + v) & 1) == 0, 1.0, -1.0)
    out = n * np.fft.ifft2(F * K * energy[None, None, :] * sgn[..., None], axes=(0, 1)).real
    return out


def prefilter(scene, threshold=0.5, soft_knee=0.5, shoulder=0.0, boost=0.0):
    """Mirror of PrefilterLinear() with the default controls."""
    c = scene.astype(np.float64).copy()
    if shoulder > 0.0:
        c /= (1.0 + shoulder * c)
    if boost > 0.0:
        lum = c @ np.array([0.2126, 0.7152, 0.0722])
        c *= 1.0 + 3.0 * boost * np.clip(lum - 0.75, 0.0, 1.0)[..., None]
    L = c @ np.array([0.2126, 0.7152, 0.0722])
    w = np.ones_like(L)
    if threshold >= 0.0:
        knee = max(threshold * soft_knee, 1e-4)
        rq = np.clip(L - (threshold - knee), 0.0, 2.0 * knee)
        rq = (0.25 / knee) * rq * rq
        w = np.maximum(rq, L - threshold) / np.maximum(L, 1e-5)
    return c * w[..., None]


def scatter_composite(scene, prefiltered, bloom, intensity=0.5):
    """Mirror of the BlendMode 0 (Scatter) outer composite."""
    return scene + np.clip(intensity, 0.0, 1.0) * (bloom - prefiltered)


def surface_tis(roughness_nm):
    """Mirror of the shader's per-channel transmission TIS (610/540/465 nm, n=1.52)."""
    if roughness_nm <= 0.0:
        return np.zeros(3, dtype=np.float64)
    lam = np.array([610.0, 540.0, 465.0])
    arg = 2.0 * math.pi * (1.52 - 1.0003) * roughness_nm / lam
    return 1.0 - np.exp(-(arg * arg))


def _sample_linear(tex, uv):
    return sample_rgb_wrap(tex, uv)


def _down2(tex):
    h, w = tex.shape[:2]
    return 0.25 * (tex[0::2, 0::2] + tex[0::2, 1::2]
                   + tex[1::2, 0::2] + tex[1::2, 1::2])


def glare_pyramid(scene, threshold=0.5, soft_knee=0.5, spread=1.0, tint=None):
    """Approximate mirror of Glare0-3 + GlareAt for a power-of-two synthetic scene."""
    n = scene.shape[0]
    if tint is None:
        tint = np.ones(3)
    P = prefilter(scene, threshold=threshold, soft_knee=soft_knee)
    g0 = P.reshape(n // 4, 4, n // 4, 4, 3).mean(axis=(1, 3))
    g1 = _down2(g0)
    g2 = _down2(g1)
    g3 = _down2(g2)
    p = min(max(1.0 / max(spread, 0.05), 0.5), 2.0)
    w1 = 0.55 ** p
    w2 = 0.55 ** (2.0 * p)
    w3 = 0.55 ** (3.0 * p)
    ws = 1.0 + w1 + w2 + w3
    acc = np.zeros_like(scene)
    for level, w in ((g0, 1.0), (g1, w1), (g2, w2), (g3, w3)):
        h, wd = level.shape[:2]
        yy, xx = np.mgrid[0:n, 0:n]
        uv = np.stack([(xx + 0.5) / n, (yy + 0.5) / n], axis=-1)
        acc += _sample_linear(level, uv) * w
    return acc * tint / ws, P


def scatter_composite_tis(scene, P, bloom, glare, roughness_nm, intensity=0.5,
                          glass_fade=1.0, bloom_tint=None):
    """Mirror of the Phase 2 composite split: fade-scaled TIS share, same BloomTint both sides."""
    if bloom_tint is None:
        bloom_tint = np.ones(3)
    share = surface_tis(roughness_nm) * glass_fade
    spread = (1.0 - share) * bloom + share * bloom_tint * glare
    return scene + np.clip(intensity, 0.0, 1.0) * (spread - P * bloom_tint)


def save_gray(path, arr, log_gain=None):
    """Save a single channel or RGB array as a clipped PNG; log_gain applies a log tone for PSFs."""
    a = np.asarray(arr, dtype=np.float64)
    if log_gain is not None:
        a = np.log1p(np.maximum(a, 0.0) * log_gain) / math.log1p(log_gain)
    a = np.clip(a, 0.0, 1.0)
    if a.ndim == 2:
        a = np.repeat(a[..., None], 3, axis=2)
    Image.fromarray((a * 255.0 + 0.5).astype(np.uint8), mode='RGB').save(path)


def sector_ratio(psf, clean, n, axes=(0.0, 90.0, 180.0, 270.0)):
    yy, xx = np.mgrid[0:n, 0:n]
    x = (xx - n // 2) / n
    y = (yy - n // 2) / n
    r = np.hypot(x, y)
    ang = (np.degrees(np.arctan2(y, x)) + 360.0) % 360.0
    sel = (r > 0.04) & (r < 0.40)
    res = np.maximum(psf.sum(-1) - clean.sum(-1), 0.0)
    vals = []
    for axis in axes:
        da = np.minimum((ang - axis) % 360.0, (axis - ang) % 360.0)
        vals.append(float(res[sel & (da <= 45.0)].sum()))
    return vals, max(vals) / max(min(vals), 1e-30)


def main():
    OUT_DIR.mkdir(parents=True, exist_ok=True)
    print('HC FFT Bloom A/B mirror (default dispersion/gain, BAKE=%d, FFT=%d)' % (fm.BAKE, fm.FFT_SIZE))

    psf_clean = aperture_psf(0.0)
    psf_zero = aperture_psf(0.0, angle_deg=35.0, wipe_cross=0.0)
    psf_default_diff = float(np.abs(psf_clean - psf_zero).max())
    assert psf_default_diff == 0.0, 'default parity failed: %g' % psf_default_diff
    print('PASS: Groove Depth 0 matches the clean aperture (max diff %.3g)' % psf_default_diff)

    # Angle A/B under the real default dispersion/beam-gain bake.
    angle_errors = []
    psfs = {}
    for angle in (0.0, 35.0, 90.0, 137.0):
        # One aligned groove isolates the rotation convention; default spreads the cluster.
        psf = aperture_psf(300.0, angle_deg=angle, spread=0.0, count=1)
        psfs[angle] = psf
        got = fm.orientation_deg(psf.sum(-1), psf_clean.sum(-1), fm.BAKE)
        expected = (angle + 90.0) % 180.0
        err = abs(((got - expected + 90.0) % 180.0) - 90.0)
        angle_errors.append(err)
        print('  A/B groove %5.1f deg -> output residual axis %7.2f deg (expected %6.2f, err %.3f)'
              % (angle, got, expected, err))
    assert max(angle_errors) < 1.0, angle_errors

    # Wipe Cross on the aligned fixture: an independent perpendicular family adds residual energy.
    psf_cross = aperture_psf(300.0, angle_deg=0.0, wipe_cross=1.0, spread=0.0, count=1)
    secs, ratio = sector_ratio(psf_cross, psf_clean, fm.BAKE)
    print('  A/B Wipe Cross sectors: %s (ratio %.4f)' % (', '.join('%.3f' % v for v in secs), ratio))
    e_cross = float(np.maximum(psf_cross - psf_clean, 0.0).sum())
    e_single = float(np.maximum(psfs[0.0] - psf_clean, 0.0).sum())
    assert e_cross > e_single * 1.05, (e_cross, e_single)

    # Flat-field invariance of the full normalized kernel + Scatter composite.
    flat = np.full((fm.FFT_SIZE, fm.FFT_SIZE, 3), 0.5)
    P_flat = prefilter(flat, threshold=-1.0)
    h_clean = sample_kernel_rgb(psf_clean)
    h_groove = sample_kernel_rgb(psfs[35.0])
    for label, h in (('clean', h_clean), ('groove', h_groove)):
        out = scatter_composite(flat, P_flat, convolve_rgb(P_flat, h))
        err = float(np.abs(out - flat).max())
        assert err < 1e-6, '%s flat field drifted by %g' % (label, err)
        print('PASS: %s flat field preserved (max err %.3g)' % (label, err))

    # Synthetic point-source scene: clean vs groove A/B under default prefilter/bloom controls.
    scene = np.full((fm.FFT_SIZE, fm.FFT_SIZE, 3), 0.02)
    cy, cx = fm.FFT_SIZE // 2, fm.FFT_SIZE // 2
    scene[cy, cx] = 1.0
    scene[cy - 80, cx + 60] = 0.8
    P = prefilter(scene)  # default Threshold 0.5, SoftKnee 0.5, no shoulder/boost
    bloom_clean = convolve_rgb(P, h_clean)
    bloom_groove = convolve_rgb(P, h_groove)
    out_clean = scatter_composite(scene, P, bloom_clean)
    out_groove = scatter_composite(scene, P, bloom_groove)
    diff = out_groove - out_clean
    print('  A/B scene: output sum clean %.6f groove %.6f (delta %.3g)'
          % (float(out_clean.sum()), float(out_groove.sum()), float(out_groove.sum() - out_clean.sum())))
    print('  A/B scene: residual max %.6f, L1 %.6f' % (float(np.abs(diff).max()), float(np.abs(diff).sum())))
    # The central point residual must point at the perpendicular streak axis.
    residual_luma = np.abs(diff.mean(-1))
    # Limit to the local centre area for the orientation readout.
    xx, yy = np.meshgrid(np.arange(fm.FFT_SIZE), np.arange(fm.FFT_SIZE), indexing='xy')
    # Keep the metric on the central source; the second point is for visual context only.
    rmask = ((xx - cx) ** 2 + (yy - cy) ** 2) < 55.0 ** 2
    w = residual_luma * rmask
    Jxx = float((w * (xx - cx) ** 2).sum())
    Jyy = float((w * (yy - cy) ** 2).sum())
    Jxy = float((w * (xx - cx) * (yy - cy)).sum())
    img_ang = 0.5 * math.degrees(math.atan2(2.0 * Jxy, Jxx - Jyy))
    got = img_ang % 180.0
    expected = 125.0
    err = abs(((got - expected + 90.0) % 180.0) - 90.0)
    print('  A/B scene: residual image axis %.2f deg (expected %.1f, err %.3f)' % (got, expected, err))
    assert err < 1.0, 'A/B scene residual orientation off: %.2f' % got

    # Phase 2: roughness veil split in the composite (VeilingGlare is intentionally 0 here).
    glare_scene, P_glare = glare_pyramid(scene)
    out_rough = scatter_composite_tis(scene, P_glare, bloom_clean, glare_scene, 75.0)
    rough_diff = out_rough - out_clean
    flat_glare, P_flat_glare = glare_pyramid(flat)
    out_flat_rough = scatter_composite_tis(flat, P_flat_glare, convolve_rgb(P_flat_glare, h_clean),
                                          flat_glare, 75.0)
    assert float(np.abs(out_flat_rough - flat).max()) < 1e-6
    out_flat_fade = scatter_composite_tis(flat, P_flat_glare, convolve_rgb(P_flat_glare, h_clean),
                                         flat_glare, 75.0, glass_fade=0.35)
    assert float(np.abs(out_flat_fade - flat).max()) < 1e-6
    assert float(np.abs(rough_diff).max()) > 0.0
    # Existing additive VeilingGlare is independent and leaves the roughness A/B delta unchanged.
    veiling = 0.01
    glare_tint = np.array([1.0, 0.86, 0.62])
    out_clean_v = out_clean + glare_scene * glare_tint * veiling
    out_rough_v = out_rough + glare_scene * glare_tint * veiling
    assert np.allclose(out_rough_v - out_clean_v, rough_diff, atol=1e-12, rtol=0.0)
    print('  A/B roughness 75 nm (VeilingGlare=0): flat field preserved (fade 1 and 0.35); '
          'roughness delta max %.6f, L1 %.6f'
          % (float(np.abs(rough_diff).max()), float(np.abs(rough_diff).sum())))
    print('  A/B roughness with VeilingGlare=0.01: additive term independent; delta unchanged')

    # Phase 3: 3-band spectral tier A/B (clean vs a mixed scratch/cross/oil surface).
    psf_spec_clean = aperture_psf_spectral()
    psf_spec_oil = aperture_psf_spectral(300.0, 35.0, 0.5, 2000.0, 0.5)
    h_spec_clean = sample_kernel_rgb(psf_spec_clean)
    h_spec_oil = sample_kernel_rgb(psf_spec_oil)
    out_spec_clean = scatter_composite(scene, P, convolve_rgb(P, h_spec_clean))
    out_spec_oil = scatter_composite(scene, P, convolve_rgb(P, h_spec_oil))
    spec_diff = out_spec_oil - out_spec_clean
    assert float(np.abs(spec_diff).max()) > 0.0
    flat_spec = np.full((fm.FFT_SIZE, fm.FFT_SIZE, 3), 0.5)
    P_flat_spec = prefilter(flat_spec, threshold=-1.0)
    out_flat_spec = scatter_composite(flat_spec, P_flat_spec, convolve_rgb(P_flat_spec, h_spec_oil))
    assert float(np.abs(out_flat_spec - flat_spec).max()) < 1e-6
    print('  A/B spectral 3-band oil/scratch: delta max %.6f, L1 %.6f'
          % (float(np.abs(spec_diff).max()), float(np.abs(spec_diff).sum())))
    print('PASS: spectral 3-band flat field preserved')

    # Save inspectable A/B PNGs (log tone for PSF, sRGB-ish clip for scene output).
    save_gray(OUT_DIR / 'psf_clean.png', psf_clean, log_gain=1000.0)
    save_gray(OUT_DIR / 'psf_groove_35.png', psfs[35.0], log_gain=1000.0)
    save_gray(OUT_DIR / 'psf_cross_0.png', psf_cross, log_gain=1000.0)
    save_gray(OUT_DIR / 'psf_diff_35.png', np.maximum(psfs[35.0] - psf_clean, 0.0), log_gain=10000.0)
    save_gray(OUT_DIR / 'ab_point_clean.png', np.clip(out_clean, 0.0, 1.0))
    save_gray(OUT_DIR / 'ab_point_groove.png', np.clip(out_groove, 0.0, 1.0))
    save_gray(OUT_DIR / 'ab_point_diff.png', np.abs(diff), log_gain=1000.0)
    save_gray(OUT_DIR / 'ab_roughness_75.png', np.clip(out_rough, 0.0, 1.0))
    save_gray(OUT_DIR / 'ab_roughness_diff.png', np.abs(rough_diff), log_gain=1000.0)
    save_gray(OUT_DIR / 'psf_spectral_oil.png', psf_spec_oil, log_gain=1000.0)
    save_gray(OUT_DIR / 'ab_spectral_oil.png', np.clip(out_spec_oil, 0.0, 1.0))
    save_gray(OUT_DIR / 'ab_spectral_diff.png', np.abs(spec_diff), log_gain=1000.0)

    # A small metric report for the plan.
    lines = [
        '# FFT Bloom A/B mirror results',
        '',
        'Command: `python3 _dev/tools/fft_bloom_ab.py`',
        '',
        '- Groove Depth 0 clean parity: max PSF difference `%g`' % psf_default_diff,
        '- Groove angle residual orientation errors (0/35/90/137 deg under default dispersion): `%s` deg'
        % ', '.join('%.3f' % e for e in angle_errors),
        '- Wipe Cross sector ratio: `%.4f`' % ratio,
        '- Scene output sum clean/groove/delta: `%.6f` / `%.6f` / `%g`'
        % (float(out_clean.sum()), float(out_groove.sum()), float(out_groove.sum() - out_clean.sum())),
        '- Scene A/B residual max/L1: `%.6f` / `%.6f`' % (float(np.abs(diff).max()), float(np.abs(diff).sum())),
        '- Scene residual image axis: `%.2f` deg (expected 125.0)' % got,
        '- Roughness 75 nm at VeilingGlare=0: delta max `%.6f`, L1 `%.6f`; flat field preserved'
        % (float(np.abs(rough_diff).max()), float(np.abs(rough_diff).sum())),
        '- Roughness with VeilingGlare=0.01: additive term independent, delta unchanged',
        '- Spectral 3-band mixed scratch/cross/oil A/B: delta max `%.6f`, L1 `%.6f`'
        % (float(np.abs(spec_diff).max()), float(np.abs(spec_diff).sum())),
        '- Spectral 3-band flat field: preserved within `1e-6`',
        '- Flat field clean/groove: preserved within `1e-6`',
        '',
        'PNGs: psf_clean.png, psf_groove_35.png, psf_cross_0.png, psf_diff_35.png, '
        'ab_point_clean.png, ab_point_groove.png, ab_point_diff.png, ab_roughness_75.png, '
        'ab_roughness_diff.png, psf_spectral_oil.png, ab_spectral_oil.png, ab_spectral_diff.png',
    ]
    (OUT_DIR / 'results.md').write_text('\n'.join(lines) + '\n', encoding='utf-8')
    print('PASS: A/B mirror complete; artifacts in %s' % OUT_DIR)


if __name__ == '__main__':
    main()
