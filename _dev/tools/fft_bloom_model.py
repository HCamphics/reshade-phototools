"""Python mirror of the procedural-aperture FFT bloom math (current shader).

Checks the invariant chain:
  pupil mask -> FFT/power -> BakePSF -> SampleKernel -> kernel FFT -> convolution.
Run: python3 /tmp/fft_bloom_model.py
"""
import math
import numpy as np

FFT_SIZE = 512
BAKE = 2 * FFT_SIZE
PUPIL_BAKE_SCALE = 3.0
APERTURE_PSF_SCALE = 1.0
PUPIL_SIZE = 0.35
SOFTNESS = 0.03
PIX_SOFT = 3.0 / max(PUPIL_SIZE * FFT_SIZE, 1.0)
SOFT = min(max(max(SOFTNESS, PIX_SOFT), 0.002), 0.9)


def smoothstep(a, b, x):
    t = np.clip((x - a) / (b - a), 0.0, 1.0)
    return t * t * (3.0 - 2.0 * t)


def mask_vals(d):
    rn = np.hypot(d[..., 0], d[..., 1]) * 2.0 / PUPIL_SIZE
    return 1.0 - smoothstep(1.0 - SOFT, 1.0 + 0.5 * SOFT, rn)


def sample_linear_wrap(tex, uv):
    H, W = tex.shape
    x = uv[..., 0] * W - 0.5
    y = uv[..., 1] * H - 0.5
    x0 = np.floor(x).astype(int)
    y0 = np.floor(y).astype(int)
    fx = x - x0
    fy = y - y0
    x0m, x1m = x0 % W, (x0 + 1) % W
    y0m, y1m = y0 % H, (y0 + 1) % H
    return (tex[y0m, x0m] * (1 - fx) * (1 - fy)
            + tex[y0m, x1m] * fx * (1 - fy)
            + tex[y1m, x0m] * (1 - fx) * fy
            + tex[y1m, x1m] * fx * fy)


# ---------------------------------------------------------------- advanced mirror helpers
#
# These mirror the implemented Phase 1-3 optics and the remaining Phase 4 checks. They are
# intentionally independent of the shader so every claimed number can be reproduced from Python.

def srgb_encode(x):
    """Exact sRGB OETF for non-negative linear values."""
    x = np.maximum(np.asarray(x, dtype=np.float64), 0.0)
    return np.where(x <= 0.0031308, 12.92 * x, 1.055 * np.power(x, 1.0 / 2.4) - 0.055)


def sellmeier_bk7(lam_nm):
    """SCHOTT N-BK7 Sellmeier index; wavelength in nm, coefficients use micrometres."""
    l2 = (np.asarray(lam_nm, dtype=np.float64) / 1000.0) ** 2
    b = (1.03961212, 0.231792344, 1.01046945)
    c = (0.00600069867, 0.0200179144, 103.560653)
    n2 = 1.0 + sum(bi * l2 / (l2 - ci) for bi, ci in zip(b, c))
    return np.sqrt(n2)


def cauchy_oil_index(lam_nm):
    """Draft's [EMPIRICAL] oil dispersion approximation, wavelength in nm."""
    lm = np.asarray(lam_nm, dtype=np.float64) / 1000.0
    return 1.454 + 0.0055 / (lm * lm)


def fresnel_normal(n_g):
    """Uncoated air-glass single-surface reflectance, incoherent slab transmittance and two-bounce ratio."""
    r1 = (n_g - 1.0) / (n_g + 1.0)
    R1 = r1 * r1
    T = (1.0 - R1) / (1.0 + R1)
    two_bounce = R1 * R1 * (1.0 - R1) * (1.0 - R1)
    return R1, T, two_bounce


def protector_slab(n_g):
    """Incoherent uncoated slab: single-surface R, slab T, slab R and two-bounce intensity."""
    R1, T, two_bounce = fresnel_normal(n_g)
    R_slab = 2.0 * R1 / (1.0 + R1)
    return R1, T, R_slab, two_bounce


def protector_tilt_uv(tilt_deg, angle_deg, focal_mm=50.0, gate=(36.0, 24.0)):
    """Mirror of ProtectorTiltUv: uniform field shift from a tilted flat protector."""
    tilt = math.radians(max(tilt_deg, 0.0))
    ang = math.radians(angle_deg)
    return (focal_mm * math.tan(2.0 * tilt) / gate[0] * math.cos(ang),
            focal_mm * math.tan(2.0 * tilt) / gate[1] * math.sin(ang))


def protector_thickness_uv(uv, thickness_mm, n_g=1.52, focal_mm=50.0, gate=(36.0, 24.0)):
    """Mirror of ProtectorThicknessUv: small field-dependent lateral back-surface shift."""
    rel_x = (uv[0] - 0.5) * gate[0]
    rel_y = (uv[1] - 0.5) * gate[1]
    r = math.hypot(rel_x, rel_y)
    sin_ti = r / math.sqrt(r * r + focal_mm * focal_mm)
    sin_tt = sin_ti / max(n_g, 1.01)
    tan_tt = sin_tt / math.sqrt(max(1.0 - sin_tt * sin_tt, 1e-4))
    if r <= 1e-5:
        return (0.0, 0.0)
    shift_mm = 2.0 * thickness_mm * tan_tt
    return (shift_mm * (rel_x / r) / gate[0], shift_mm * (rel_y / r) / gate[1])


def shifted_grid(n):
    """Centered bake coordinate d (the shader's psx/psy wrapped-origin grid)."""
    p = np.arange(n)
    X, Y = np.meshgrid(p, p, indexing='xy')
    psx = (X + n // 2) & (n - 1)
    psy = (Y + n // 2) & (n - 1)
    return np.stack([psx / n - 0.5, psy / n - 0.5], axis=-1)


def aperture_mask(n, softness=SOFT, pupil_size=PUPIL_SIZE, pupil_scale=PUPIL_BAKE_SCALE):
    """Mirror of BakeApertureCS's real circular mask (no blade geometry)."""
    d = shifted_grid(n)
    d_mask = d * pupil_scale
    o = 0.25 / n * pupil_scale
    vals = np.zeros((n, n), dtype=np.float64)
    for sx in (-o, o):
        for sy in (-o, o):
            dd = d_mask + np.array([sx, sy])
            rn = np.hypot(dd[..., 0], dd[..., 1]) * 2.0 / pupil_size
            vals += 1.0 - smoothstep(1.0 - softness, 1.0 + 0.5 * softness, rn)
    return vals * 0.25, d


def fft_power_shifted(pupil):
    """Mirror of the bake FFT: total 1/N scaling, squared modulus, fftshift."""
    N = pupil.shape[0]
    return np.fft.fftshift(np.abs(np.fft.fft2(pupil) / N) ** 2)


def groove_height(q, angle_deg, depth_nm, sigma):
    """Gaussian glass groove in normalized grid coordinates; negative height."""
    th = math.radians(angle_deg)
    nx, ny = -math.sin(th), math.cos(th)
    perp = q[..., 0] * nx + q[..., 1] * ny
    return -depth_nm * np.exp(-0.5 * (perp / sigma) ** 2)


def _surface_hash(v):
    """32-bit stateless hash, mirroring HC_Surface.fxh SurfaceHash."""
    v = (v * 747796405 + 2891336453) & 0xFFFFFFFF
    v = (((v >> ((v >> 28) + 4)) ^ v) * 277803737) & 0xFFFFFFFF
    return ((v >> 22) ^ v) & 0xFFFFFFFF


def surface_hash4(cell_x, cell_y, salt):
    h0 = _surface_hash(((cell_x * 1597334673) & 0xFFFFFFFF)
                       ^ ((cell_y * 3812015801) & 0xFFFFFFFF) ^ (salt & 0xFFFFFFFF))
    h1 = _surface_hash(h0 ^ 0x9E3779B9)
    h2 = _surface_hash(h1 ^ 0x85EBCA6B)
    h3 = _surface_hash(h2 ^ 0xC2B2AE35)
    return np.array([h0, h1, h2, h3], dtype=np.float64) / 4294967295.0


def _surface_hash_grid(v):
    v = np.asarray(v, dtype=np.uint64) & np.uint64(0xFFFFFFFF)
    v = (v * np.uint64(747796405) + np.uint64(2891336453)) & np.uint64(0xFFFFFFFF)
    v = (((v >> ((v >> np.uint64(28)) + np.uint64(4))) ^ v) * np.uint64(277803737)) & np.uint64(0xFFFFFFFF)
    return ((v >> np.uint64(22)) ^ v) & np.uint64(0xFFFFFFFF)


def surface_hash4_grid(cell_x, cell_y, salt):
    """Vectorized mirror of SurfaceHash4 for the value-noise grid."""
    ux = np.asarray(cell_x, dtype=np.int64).astype(np.uint64) & np.uint64(0xFFFFFFFF)
    uy = np.asarray(cell_y, dtype=np.int64).astype(np.uint64) & np.uint64(0xFFFFFFFF)
    s = np.uint64(int(salt) & 0xFFFFFFFF)
    h0 = _surface_hash_grid(((ux * np.uint64(1597334673)) & np.uint64(0xFFFFFFFF))
                            ^ ((uy * np.uint64(3812015801)) & np.uint64(0xFFFFFFFF)) ^ s)
    h1 = _surface_hash_grid(h0 ^ np.uint64(0x9E3779B9))
    h2 = _surface_hash_grid(h1 ^ np.uint64(0x85EBCA6B))
    h3 = _surface_hash_grid(h2 ^ np.uint64(0xC2B2AE35))
    return np.stack([h0, h1, h2, h3], axis=-1).astype(np.float64) / 4294967295.0


def surface_value_noise(p, salt):
    """Mirror of SurfaceValueNoise: non-wrapping smooth value noise."""
    fl = np.floor(p)
    i0 = fl.astype(np.int64)
    i1 = i0 + 1
    f = p - fl
    f = f * f * (3.0 - 2.0 * f)
    a = surface_hash4_grid(i0[..., 0], i0[..., 1], salt)[..., 0]
    b = surface_hash4_grid(i1[..., 0], i0[..., 1], salt)[..., 0]
    c = surface_hash4_grid(i0[..., 0], i1[..., 1], salt)[..., 0]
    d = surface_hash4_grid(i1[..., 0], i1[..., 1], salt)[..., 0]
    return (a * (1.0 - f[..., 0]) + b * f[..., 0]) * (1.0 - f[..., 1]) \
         + (c * (1.0 - f[..., 0]) + d * f[..., 0]) * f[..., 1]


def scratch_family(q, width=0.0025, width_scale=1.0, length_scale=1.0, spread=1.0,
                   seed=7, count=4, salt_offset=0):
    """Mirror of SurfaceScratchFamily: hashed curved Gaussian scratches in the local frame."""
    h = np.zeros_like(q[..., 0])
    salt = (int(min(max(seed, 1), 999)) * 193 + int(salt_offset)) & 0xFFFFFFFF
    for i in range(int(min(max(count, 0), 16))):
        rA = surface_hash4(i, 1, (salt + 7) & 0xFFFFFFFF)
        rB = surface_hash4(i, 2, (salt + 101) & 0xFFFFFFFF)
        rC = surface_hash4(i, 3, (salt + 211) & 0xFFFFFFFF)
        jitter = math.radians((rA[2] - 0.5) * 10.0 * spread)
        stray = (rC[0] - 0.5) * 6.2831853 * min(max(spread, 0.0), 1.0) if rB[3] >= 0.6 else 0.0
        ang = stray + jitter
        pos_scale = 0.25 + 0.75 * max(spread, 0.0)
        center = (rA[0] - 0.5) * 0.06 * pos_scale
        center_v = (rA[1] - 0.5) * 0.06 * pos_scale
        length = max((0.012 + 0.020 * max(rA[3], 1e-4) ** 1.5) * length_scale, 1e-4)
        dx, dy = math.cos(ang), math.sin(ang)
        p0 = np.array([center - length * dx, center_v - length * dy])
        p2 = np.array([center + length * dx, center_v + length * dy])
        bend = (rB[2] - 0.5) * 0.8 * length * min(max(spread, 0.0), 1.0)
        p1 = np.array([center - bend * dy, center_v + bend * dx])
        sigma = max(width * width_scale * (0.65 + 0.70 * rB[1]), 1e-5)
        margin = 5.0 * sigma

        lo = np.minimum(p0, np.minimum(p1, p2))
        hi = np.maximum(p0, np.maximum(p1, p2))
        near = np.all((q >= lo - margin) & (q <= hi + margin), axis=-1)
        if not np.any(near):
            continue

        qn = q[near]
        minD = np.full(qn.shape[0], 1e9)
        bestT = np.zeros(qn.shape[0])
        q0 = p0
        for k in range(4):
            t0 = k * 0.25
            t1 = t0 + 0.25
            q1 = (1.0 - t1) ** 2 * p0 + 2.0 * (1.0 - t1) * t1 * p1 + t1 * t1 * p2
            ab = q1 - q0
            t = np.clip(((qn[:, 0] - q0[0]) * ab[0] + (qn[:, 1] - q0[1]) * ab[1])
                        / max(float(ab @ ab), 1e-10), 0.0, 1.0)
            d = np.hypot(qn[:, 0] - (q0[0] + ab[0] * t), qn[:, 1] - (q0[1] + ab[1] * t))
            better = d < minD
            minD = np.where(better, d, minD)
            bestT = np.where(better, t0 + 0.25 * t, bestT)
            q0 = q1

        taper = np.clip(np.sin(math.pi * bestT), 0.0, 1.0)
        taper = taper * taper
        groove = (0.35 + 0.65 * rB[0]) * taper * np.exp(-0.5 * (minD / sigma) ** 2)
        h[near] = 1.0 - (1.0 - h[near]) * (1.0 - groove)
    return h


def surface_height_nm(d, depth_nm, angle_deg, wipe_cross, sigma=0.0025,
                      width_scale=1.0, length_scale=1.0, spread=1.0, seed=7, count=4):
    """Mirror of SurfaceGrooveHeightNm: curved unmirrored family, soft crossing and chatter."""
    if depth_nm <= 0.0:
        return np.zeros_like(d[..., 0])
    th = math.radians(angle_deg)
    ct, st = math.cos(th), math.sin(th)
    q = np.stack([d[..., 0] * ct + d[..., 1] * st,
                  -d[..., 0] * st + d[..., 1] * ct], axis=-1)
    h = scratch_family(q, sigma, width_scale, length_scale, spread, seed, count, 0)
    if wipe_cross > 0.0:
        qc = np.stack([q[..., 1], -q[..., 0]], axis=-1)
        cross = min(max(wipe_cross, 0.0), 1.0) * scratch_family(qc, sigma, width_scale, length_scale,
                                                               spread, seed, count, 1301)
        h = 1.0 - (1.0 - h) * (1.0 - cross)
    out = np.zeros_like(h)
    pos = h > 0.0
    if np.any(pos):
        chatter = 0.75 + 0.25 * surface_value_noise(q[pos] * 96.0,
                                                    (int(min(max(seed, 1), 999)) * 193 + 577) & 0xFFFFFFFF)
        out[pos] = h[pos] * chatter
    return -depth_nm * np.clip(out, 0.0, 1.0)


def surface_groove_transmission(height_nm):
    """Mirror of SurfaceGrooveTransmission: weak absorption proportional to groove height."""
    return 1.0 - np.clip(-height_nm * 0.0002, 0.0, 1.0)


def phase_from_height_nm(height_nm, lam_nm, n_mat, n_air=1.0003):
    """Transmission phase in radians from a height in nm and wavelength in nm."""
    return 2.0 * math.pi * (n_mat - n_air) * height_nm / lam_nm


def aperture_complex_bake(n, depth_nm, angle_deg, wipe_cross, sigma=0.0025,
                          lam_nm=540.0, n_glass=1.52, n_air=1.0003,
                          width_scale=1.0, length_scale=1.0, spread=1.0, seed=7, count=4):
    """Mirror of the proposed BakeApertureCS: four-tap complex pupil average."""
    d = shifted_grid(n)
    d_off = 0.25 / n
    out = np.zeros((n, n), dtype=np.complex128)
    for sx in (-d_off, d_off):
        for sy in (-d_off, d_off):
            dt = d + np.array([sx, sy])
            dm = dt * PUPIL_BAKE_SCALE
            rn = np.hypot(dm[..., 0], dm[..., 1]) * 2.0 / PUPIL_SIZE
            amp = 1.0 - smoothstep(1.0 - SOFT, 1.0 + 0.5 * SOFT, rn)
            h = surface_height_nm(dt, depth_nm, angle_deg, wipe_cross, sigma,
                                  width_scale, length_scale, spread, seed, count)
            phi = phase_from_height_nm(h, lam_nm, n_glass, n_air)
            # Match the explicit zero-phase branch in the shader: do not route 0 through cos/sin.
            if depth_nm <= 0.0:
                out += amp
            else:
                out += amp * np.exp(1j * phi)
    return out * 0.25


SPECTRAL_LAMBDA_RGB = (610.0, 540.0, 465.0)


def surface_oil_nm(d, oil_thickness, pupil_size=PUPIL_SIZE):
    """Mirror of SurfaceOilNm: deterministic ripple, peak equal to OilThickness."""
    if oil_thickness <= 0.0:
        return np.zeros_like(d[..., 0])
    q = d * (2.0 * PUPIL_BAKE_SCALE / max(pupil_size, 1e-4))
    ripple = 0.8 + 0.2 * np.cos(2.0 * math.pi * q[..., 0]
                                + 0.5 * np.sin(2.0 * math.pi * q[..., 1]))
    return oil_thickness * ripple


def spectral_surface_phase(d, depth_nm, angle_deg, wipe_cross, oil_thickness, oil_fill,
                           lam_nm, sigma=0.0025, pupil_size=PUPIL_SIZE):
    """Mirror of SurfacePhaseRGB for one wavelength (glass + oil groove fill + rippled film)."""
    h = surface_height_nm(d, depth_nm, angle_deg, wipe_cross, sigma)
    t = surface_oil_nm(d, oil_thickness, pupil_size)
    fill = min(max(oil_fill, 0.0), 1.0) if oil_thickness > 0.0 else 0.0
    n_glass = float(sellmeier_bk7(lam_nm))
    n_oil = float(cauchy_oil_index(lam_nm))
    n_air = 1.0003
    contrast = (n_glass - n_air) * (1.0 - fill) + (n_glass - n_oil) * fill
    opd = contrast * h + (n_oil - n_air) * t
    return 2.0 * math.pi * opd / lam_nm


def spectral_aperture_powers(n, depth_nm, angle_deg, wipe_cross, oil_thickness, oil_fill,
                             wavelengths, sigma=0.0025, pupil_size=PUPIL_SIZE):
    """Mirror of the spectral BakeApertureCS: unshifted |FFT|^2 per band after four complex taps."""
    d = shifted_grid(n)
    d_off = 0.25 / n
    active = depth_nm > 0.0 or oil_thickness > 0.0
    powers = []
    for lam in wavelengths:
        out = np.zeros((n, n), dtype=np.complex128)
        for sx in (-d_off, d_off):
            for sy in (-d_off, d_off):
                dt = d + np.array([sx, sy])
                dm = dt * PUPIL_BAKE_SCALE
                rn = np.hypot(dm[..., 0], dm[..., 1]) * 2.0 / pupil_size
                amp = 1.0 - smoothstep(1.0 - SOFT, 1.0 + 0.5 * SOFT, rn)
                if active:
                    ph = spectral_surface_phase(dt, depth_nm, angle_deg, wipe_cross,
                                                oil_thickness, oil_fill, lam, sigma, pupil_size)
                    out += amp * np.exp(1j * ph)
                else:
                    out += amp
        out *= 0.25
        powers.append(np.abs(np.fft.fft2(out) / n) ** 2)
    return powers


def spectral_bake_psf(powers, wavelengths=SPECTRAL_LAMBDA_RGB, dispersion=0.12,
                      beam_gain=2.0, f_number=2.8):
    """Mirror of spectral BakePSFCS: per-band radial scale and common beam gain."""
    n = powers[0].shape[0]
    yy, xx = np.mgrid[0:n, 0:n]
    dC = np.stack([(xx - n // 2) / n, (yy - n // 2) / n], axis=-1)
    disp = min(max(dispersion, 0.0), 1.0)
    ratio = np.asarray(wavelengths, dtype=np.float64) / 540.0
    scale = np.maximum(1.0 + (ratio - 1.0) * (disp / 0.12), 0.05)
    acc = np.zeros((n, n, len(wavelengths)), dtype=np.float64)
    for i in range(len(wavelengths)):
        s = scale[i]
        uv = (dC / (s * APERTURE_PSF_SCALE) + 0.5 / n) % 1.0
        acc[..., i] = sample_linear_wrap(powers[i], uv) / (s * s)
    stopped = 0.35 + 0.65 * min(max((f_number - 2.0) / 14.0, 0.0), 1.0)
    gain = 1.0 + (max(beam_gain, 1.0) - 1.0) * stopped
    return np.maximum(acc, 0.0) ** (1.0 / gain)


def orientation_deg(psf, clean, n, r0=0.04, r1=0.40):
    """Energy-weighted major-axis orientation of the positive residual inside an annulus."""
    yy, xx = np.mgrid[0:n, 0:n]
    x = (xx - n // 2) / n
    y = (yy - n // 2) / n
    r = np.hypot(x, y)
    sel = (r > r0) & (r < r1)
    w = np.maximum(psf - clean, 0.0)[sel]
    xs, ys = x[sel], y[sel]
    Jxx = float((w * xs * xs).sum())
    Jyy = float((w * ys * ys).sum())
    Jxy = float((w * xs * ys).sum())
    return math.degrees(0.5 * math.atan2(2.0 * Jxy, Jxx - Jyy)) % 180.0


def resample_center_wrap(psf, scale):
    """Bilinear periodic radial resampling around the centered PSF, matching BakePSF's uvS."""
    n = psf.shape[0]
    yy, xx = np.mgrid[0:n, 0:n]
    x = n // 2 + (xx - n // 2) / scale
    y = n // 2 + (yy - n // 2) / scale
    x0 = np.floor(x).astype(int)
    y0 = np.floor(y).astype(int)
    fx = x - x0
    fy = y - y0
    x0m, x1m = x0 % n, (x0 + 1) % n
    y0m, y1m = y0 % n, (y0 + 1) % n
    return (psf[y0m, x0m] * (1 - fx) * (1 - fy)
            + psf[y0m, x1m] * fx * (1 - fy)
            + psf[y1m, x0m] * (1 - fx) * fy
            + psf[y1m, x1m] * fx * fy)


def _wyman_xyz(lam_nm):
    """Analytic CIE 1931 2-deg colour matching approximations (Wyman et al. 2013)."""
    l = np.asarray(lam_nm, dtype=np.float64)
    x = (0.362 * np.exp(-0.5 * ((l - 442.0) * np.where(l < 442.0, 0.0624, 0.0374)) ** 2)
         + 1.056 * np.exp(-0.5 * ((l - 599.8) * np.where(l < 599.8, 0.0264, 0.0323)) ** 2)
         - 0.065 * np.exp(-0.5 * ((l - 501.1) * np.where(l < 501.1, 0.0490, 0.0382)) ** 2))
    y = (0.821 * np.exp(-0.5 * ((l - 568.8) * np.where(l < 568.8, 0.0213, 0.0247)) ** 2)
         + 0.286 * np.exp(-0.5 * ((l - 530.9) * np.where(l < 530.9, 0.0613, 0.0322)) ** 2))
    z = (1.217 * np.exp(-0.5 * ((l - 437.0) * np.where(l < 437.0, 0.0845, 0.0278)) ** 2)
         + 0.681 * np.exp(-0.5 * ((l - 459.0) * np.where(l < 459.0, 0.0385, 0.0725)) ** 2))
    return x, y, z


_XYZ_FROM_LINEAR_SRGB = np.array([[0.4124564, 0.3575761, 0.1804375],
                                  [0.2126729, 0.7151522, 0.0721750],
                                  [0.0193339, 0.1191920, 0.9503041]])
_RGB_FROM_XYZ = np.linalg.inv(_XYZ_FROM_LINEAR_SRGB)


def srgb_spectral_weights(lam_nm):
    """Non-negative linear-sRGB channel weights for a wavelength; mirror-only spectral weighting."""
    xyz = np.array(_wyman_xyz(lam_nm))
    return np.maximum(_RGB_FROM_XYZ @ xyz, 0.0)


def phase_groove_checks():
    """Phase 1 mirror: complex pupil, single-groove orientation, zero-phase parity and sub-texel averaging."""
    print('advanced: phase / complex pupil')
    n = BAKE
    mask, d = aperture_mask(n)
    psf_clean = fft_power_shifted(mask)
    lam_nm = 540.0
    n_glass = 1.52
    depth_nm = 300.0
    sigma = 0.0025

    # h < 0 with n_glass > n_air must produce a negative phase; record the convention.
    h = surface_height_nm(d, depth_nm, 35.0, 0.0, sigma)
    phi = phase_from_height_nm(h, lam_nm, n_glass)
    assert float(phi.min()) < 0.0 and float(phi.max()) <= 0.0

    # Zero phase must reproduce the clean real aperture exactly (explicit branch in the shader).
    psf_zero = fft_power_shifted(mask.astype(np.complex128))
    assert np.allclose(psf_zero, psf_clean, rtol=0.0, atol=1e-12)

    errors = []
    residual_energies = []
    for angle in (0.0, 35.0, 90.0, 137.0):
        # A single groove on the base axis isolates the rotation convention; spread=0 aligns it
        # and the default spread mixes in 40% stray angles by design.
        pupil = aperture_complex_bake(n, depth_nm, angle, 0.0, sigma, lam_nm, n_glass,
                                      spread=0.0, count=1)
        psf = fft_power_shifted(pupil)
        # The complex sub-texel mean obeys |mean(amp*cis(phi))| <= mean(amp), so total energy may
        # drop at steep phase gradients but cannot exceed the clean aperture energy.
        assert psf.sum() <= psf_clean.sum() * (1.0 + 1e-12)
        got = orientation_deg(psf, psf_clean, n)
        expected = (angle + 90.0) % 180.0
        diff = abs(((got - expected + 90.0) % 180.0) - 90.0)
        errors.append(diff)
        residual_energies.append(float(np.maximum(psf - psf_clean, 0.0).sum() / psf.sum()))
        print('  groove %5.1f deg -> residual axis %7.2f deg (expected %6.2f, err %.3f); residual energy %.3f%%'
              % (angle, got, expected, diff, 100.0 * residual_energies[-1]))
    assert max(errors) < 1.0, 'groove orientation mirrored wrong: %s' % errors
    assert min(residual_energies) > 0.005, 'groove residual too weak to measure'

    # Wipe Cross = 1 adds an independent perpendicular family (its own salt), so exact four-fold
    # equality is gone; the aligned single family still has a dominant axis, and the cross adds energy.
    yy, xx = np.mgrid[0:n, 0:n]
    rx = (xx - n // 2) / n
    ry = (yy - n // 2) / n
    rr = np.hypot(rx, ry)
    ang = (np.degrees(np.arctan2(ry, rx)) + 360.0) % 360.0
    sel = (rr > 0.04) & (rr < 0.40)
    sector_totals = {}
    for label, cross in (('single', 0.0), ('cross', 1.0)):
        p = fft_power_shifted(aperture_complex_bake(n, depth_nm, 0.0, cross, sigma, lam_nm, n_glass,
                                                    spread=0.0))
        res = np.maximum(p - psf_clean, 0.0)
        secs = []
        for axis in (0.0, 90.0, 180.0, 270.0):
            da = np.minimum((ang - axis) % 360.0, (axis - ang) % 360.0)
            secs.append(float(res[sel & (da <= 45.0)].sum()))
        sector_totals[label] = secs
        print('  %s groove sector energies: %s' % (label, ' '.join('%.3f' % s for s in secs)))
    cross_ratio = max(sector_totals['cross']) / max(min(sector_totals['cross']), 1e-30)
    single_ratio = max(sector_totals['single']) / max(min(sector_totals['single']), 1e-30)
    assert single_ratio > 5.0, 'single groove unexpectedly symmetric: %.4f' % single_ratio
    print('  wipe cross sector ratio: %.4f (independent family, not a rotated clone)' % cross_ratio)
    p_single = fft_power_shifted(aperture_complex_bake(n, depth_nm, 35.0, 0.0, sigma, lam_nm, n_glass))
    p_cross = fft_power_shifted(aperture_complex_bake(n, depth_nm, 35.0, 1.0, sigma, lam_nm, n_glass))
    e_single = float(np.maximum(p_single - psf_clean, 0.0).sum())
    e_cross = float(np.maximum(p_cross - psf_clean, 0.0).sum())
    assert e_cross > e_single * 1.2, 'wipe cross did not add residual energy: %.3f vs %.3f' % (e_cross, e_single)
    print('  wipe cross default spread: residual %.1f -> %.1f' % (e_single, e_cross))

    # Sub-texel complex average: |mean(amp*cis(phi))| drops below mean(amp) when phase varies steeply.
    d_off = 0.25 / n
    amp_mean = np.zeros((n, n), dtype=np.float64)
    cplx_mean = np.zeros((n, n), dtype=np.complex128)
    for sx in (-d_off, d_off):
        for sy in (-d_off, d_off):
            dt = d + np.array([sx, sy])
            dm = dt * PUPIL_BAKE_SCALE
            rn = np.hypot(dm[..., 0], dm[..., 1]) * 2.0 / PUPIL_SIZE
            amp = 1.0 - smoothstep(1.0 - SOFT, 1.0 + 0.5 * SOFT, rn)
            hh = surface_height_nm(dt, 400.0, 35.0, 0.0, 0.0012)
            pp = phase_from_height_nm(hh, lam_nm, n_glass)
            amp_mean += amp
            cplx_mean += amp * np.exp(1j * pp)
    amp_mean *= 0.25
    cplx_mean *= 0.25
    mag_mean = np.abs(cplx_mean)
    inside = amp_mean > 1e-3
    assert np.all(mag_mean[inside] <= amp_mean[inside] + 1e-12)
    low = float(np.min(mag_mean[inside] / amp_mean[inside]))
    print('  sub-texel complex average: min |mean(amp*cis(phi))|/mean(amp) = %.4f (band-limited attenuation)'
          % low)

    # Zero-phase sub-texel branch must be bit-exact real and equal mean amplitude.
    zero = np.zeros((n, n))
    amp0 = np.zeros((n, n))
    for sx in (-d_off, d_off):
        for sy in (-d_off, d_off):
            dt = d + np.array([sx, sy])
            dm = dt * PUPIL_BAKE_SCALE
            rn = np.hypot(dm[..., 0], dm[..., 1]) * 2.0 / PUPIL_SIZE
            amp0 += 1.0 - smoothstep(1.0 - SOFT, 1.0 + 0.5 * SOFT, rn)
            zero += phase_from_height_nm(np.zeros((n, n)), lam_nm, n_glass)
    amp0 *= 0.25
    zero *= 0.25
    assert np.all(zero == 0.0)
    assert np.allclose(amp0, amp_mean, rtol=0.0, atol=0.0)
    print('  zero-phase transition is exactly real (imag == 0, phase == 0)')

    # Phase-gradient bound at the bake grids the shader supports (FFT_SIZE 256/512/1024).
    for n_b in (512, 1024, 2048):
        dd = shifted_grid(n_b)
        hh = surface_height_nm(dd, 400.0, 35.0, 1.0, sigma)
        for lam_check, mat_check in ((lam_nm, n_glass), (465.0, float(sellmeier_bk7(465.0)))):
            pp = phase_from_height_nm(hh, lam_check, mat_check)
            step = max(float(np.abs(np.diff(pp, axis=1)).max()),
                       float(np.abs(np.diff(pp, axis=0)).max()))
            print('  phase-gradient bound at BAKE_SIZE=%d, %.0f nm (400 nm, cross=1): '
                  'max adjacent step %.3f rad (limit pi)' % (n_b, lam_check, step))
            assert step < math.pi, 'phase step exceeds Nyquist bound at BAKE_SIZE=%d: %.3f' % (n_b, step)


    # Multi-groove controls: hashed populations, shapes and seed all change the pupil; count 0 is clean.
    p_default = aperture_complex_bake(n, depth_nm, 35.0, 0.0, sigma, width_scale=1.0,
                                      length_scale=1.0, spread=1.0, seed=7, count=4)
    p_seed = aperture_complex_bake(n, depth_nm, 35.0, 0.0, sigma, seed=13, count=4)
    p_count1 = aperture_complex_bake(n, depth_nm, 35.0, 0.0, sigma, count=1)
    p_count8 = aperture_complex_bake(n, depth_nm, 35.0, 0.0, sigma, count=8)
    p_wide = aperture_complex_bake(n, depth_nm, 35.0, 0.0, sigma, width_scale=1.8)
    p_long = aperture_complex_bake(n, depth_nm, 35.0, 0.0, sigma, length_scale=1.8)
    p_spread = aperture_complex_bake(n, depth_nm, 35.0, 0.0, sigma, spread=0.0)
    p_zero = aperture_complex_bake(n, depth_nm, 35.0, 0.0, sigma, count=0)
    for label, pupil in (('seed', p_seed), ('count1', p_count1), ('count8', p_count8),
                         ('width', p_wide), ('length', p_long), ('spread', p_spread)):
        assert not np.allclose(pupil, p_default), 'surface control %s did not change the pupil' % label
    assert np.allclose(fft_power_shifted(p_zero), psf_clean, atol=1e-12)
    e1 = float(np.maximum(fft_power_shifted(p_count1) - psf_clean, 0.0).sum())
    e8 = float(np.maximum(fft_power_shifted(p_count8) - psf_clean, 0.0).sum())
    assert e8 > e1
    print('  multi-groove controls: seed/count/width/length/spread change the pupil; count 0 is clean '
          '(count1/count8 residual %.1f / %.1f)' % (e1, e8))

    # The inversion mirror is gone, and the weak absorption is a bounded linear function of height.
    hq = surface_height_nm(d, 300.0, 35.0, 0.0, sigma)
    hm = surface_height_nm(-d, 300.0, 35.0, 0.0, sigma)
    assert not np.allclose(hq, hm), 'surface grooves are still 180-degree cloned'
    assert float(hq.min()) >= -300.0 - 1e-9 and float(hq.max()) <= 0.0
    assert np.isclose(float(surface_groove_transmission(0.0)), 1.0)
    assert np.isclose(float(surface_groove_transmission(-400.0)), 0.92, atol=1e-9)
    assert np.allclose(surface_groove_transmission(hq), 1.0 - np.clip(-hq * 0.0002, 0.0, 1.0))
    print('  unmirrored grooves and weak absorption: min transmission %.3f at 300 nm' %
          float(surface_groove_transmission(hq).min()))

    # WipeCross uses the independent 1301 salt, not the primary pattern rotated 90 degrees.
    th = math.radians(35.0)
    ct, st = math.cos(th), math.sin(th)
    q = np.stack([d[..., 0] * ct + d[..., 1] * st, -d[..., 0] * st + d[..., 1] * ct], axis=-1)
    qc = np.stack([q[..., 1], -q[..., 0]], axis=-1)
    cross_independent = scratch_family(qc, sigma, 1.0, 1.0, 1.0, 7, 4, 1301)
    cross_clone = scratch_family(qc, sigma, 1.0, 1.0, 1.0, 7, 4, 0)
    assert not np.allclose(cross_independent, cross_clone), 'wipe cross still clones the primary salt'
    print('  wipe cross salt is independent (max diff %.4f)' %
          float(np.abs(cross_independent - cross_clone).max()))



def oil_spectral_checks():
    """Phase 2/3 mirror: oil-film chromatic phase, 3-band vs 9-band, green reuse and radial scaling."""
    print('advanced: oil-film spectral phase')
    n = BAKE
    mask, d = aperture_mask(n)
    q = d * (2.0 * PUPIL_BAKE_SCALE / PUPIL_SIZE)  # aperture radius 1 at the pupil edge
    # Deterministic 2.0 um rippled oil film; ripple is a mirror test fixture, not a shader formula.
    t_nm = 2000.0 * (1.0 + 0.25 * np.cos(2.0 * math.pi * 1.5 * q[..., 0]
                                         + 0.7 * np.sin(2.0 * math.pi * 1.2 * q[..., 1])))
    n_air = 1.0003

    def oil_psf(lam_nm):
        phi = phase_from_height_nm(t_nm, lam_nm, cauchy_oil_index(lam_nm), n_air)
        return fft_power_shifted(mask * np.exp(1j * phi))

    # Verify the draft's phase span on a 2.0 um film (constant thickness, class-typical index).
    for lam in (610.0, 540.0, 465.0):
        n_oil = float(cauchy_oil_index(lam))
        waves = (n_oil - n_air) * 2000.0 / lam
        print('  oil 2.0 um @ %.0f nm: n=%.4f, phase=%.2f waves' % (lam, n_oil, waves))
    span = 2.0 * math.pi * ((float(cauchy_oil_index(465.0)) - n_air) * 2000.0 / 465.0
                            - (float(cauchy_oil_index(610.0)) - n_air) * 2000.0 / 610.0)
    assert abs(span - 3.30) < 0.05, 'unexpected oil phase divergence %.3f rad' % span

    # 9-band quadrature truth over 440-660 nm, weighted by the analytic sRGB colour matching approximation.
    bands9 = np.linspace(440.0, 660.0, 9)
    weights9 = np.array([srgb_spectral_weights(l) for l in bands9])
    psf9 = {l: oil_psf(l) for l in bands9}
    truth_psf = sum(weights9[i, 0] * psf9[l] for i, l in enumerate(bands9))
    truth_psf /= truth_psf.sum()

    lam3 = (610.0, 540.0, 465.0)
    weights3 = np.array([srgb_spectral_weights(l) for l in lam3])
    psf3 = {l: oil_psf(l) for l in lam3}
    red3 = weights3[0, 0] * psf3[610.0]
    red3 /= red3.sum()
    green_psf = psf3[540.0] / psf3[540.0].sum()
    green_scaled = resample_center_wrap(psf3[540.0], 610.0 / 540.0)
    green_scaled /= green_scaled.sum()
    l1_3 = float(np.abs(red3 - truth_psf).sum())
    l1_green = float(np.abs(green_psf - truth_psf).sum())
    l1_radial = float(np.abs(green_scaled - truth_psf).sum())
    print('  red-channel PSF L1 vs 9-band truth: 3-band %.4f, green reuse %.4f, radial-scaled green %.4f'
          % (l1_3, l1_green, l1_radial))
    assert l1_3 < l1_green and l1_green < l1_radial
    assert l1_3 < 0.10, '3-band oil test unexpectedly poor: %.4f' % l1_3

    # Physical grid: each band's PSF is resampled by lambda/lambda_ref before spectral combination,
    # as the Phase 3 BakePSF must do. This is separate from the fixed-grid phase-isolation test above.
    lam_ref = 540.0
    phys9 = {l: resample_center_wrap(psf9[l], l / lam_ref) for l in bands9}
    truth_phys = sum(weights9[i, 0] * phys9[l] for i, l in enumerate(bands9))
    truth_phys /= truth_phys.sum()
    red3_phys = weights3[0, 0] * resample_center_wrap(psf3[610.0], 610.0 / lam_ref)
    red3_phys /= red3_phys.sum()
    green_phys = psf3[540.0] / psf3[540.0].sum()
    green_phys_scaled = resample_center_wrap(psf3[540.0], 610.0 / lam_ref)
    green_phys_scaled /= green_phys_scaled.sum()
    l1_3_phys = float(np.abs(red3_phys - truth_phys).sum())
    l1_green_phys = float(np.abs(green_phys - truth_phys).sum())
    l1_radial_phys = float(np.abs(green_phys_scaled - truth_phys).sum())
    print('  physical-grid red-channel L1: 3-band %.4f, green reuse %.4f, radial-scaled green %.4f'
          % (l1_3_phys, l1_green_phys, l1_radial_phys))

    # Oil fill: a filled groove reduces the index contrast from (n_glass-n_air) to (n_glass-n_oil).
    n_glass = 1.52
    n_oil = float(cauchy_oil_index(540.0))
    sigma = 0.0025
    psf_clean = fft_power_shifted(mask)
    groove = groove_height(d, 35.0, 300.0, sigma)
    dry_phase = phase_from_height_nm(groove, 540.0, n_glass)
    wet_phase = 2.0 * math.pi * (n_glass - n_oil) * groove / 540.0
    dry_psf = fft_power_shifted(mask * np.exp(1j * dry_phase))
    wet_psf = fft_power_shifted(mask * np.exp(1j * wet_phase))
    e_dry = float(np.maximum(dry_psf - psf_clean, 0.0).sum() / dry_psf.sum())
    e_wet = float(np.maximum(wet_psf - psf_clean, 0.0).sum() / wet_psf.sum())
    print('  oil-filled groove residual energy: dry %.4f, filled %.4f, suppression %.1f%%'
          % (e_dry, e_wet, 100.0 * (1.0 - e_wet / max(e_dry, 1e-12))))
    assert e_dry > 0.005 and e_wet < 0.2 * e_dry


def spectral_tier_checks():
    """Phase 3 mirror: shader-shaped 3-band complex bake, oil fill and 3-band vs 9-band trend."""
    print('advanced: spectral tier (3-band complex bake)')
    lams = np.array(SPECTRAL_LAMBDA_RGB)
    glass = sellmeier_bk7(lams)
    oil = cauchy_oil_index(lams)
    shader_glass = np.array([1.515909, 1.519039, 1.524012])
    shader_oil = np.array([1.468781, 1.472861, 1.479436])
    assert np.allclose(glass, shader_glass, atol=1e-5, rtol=0.0)
    assert np.allclose(oil, shader_oil, atol=1e-5, rtol=0.0)
    print('  N-BK7 RGB: %s; Cauchy oil RGB: %s'
          % (' '.join('%.6f' % n for n in glass), ' '.join('%.6f' % n for n in oil)))

    n = 512
    d = shifted_grid(n)
    t = surface_oil_nm(d, 2000.0)
    assert abs(t.max() - 2000.0) < 1e-6 and t.min() >= 1199.999
    print('  oil ripple (OilThickness 2000 nm): min %.1f, max %.1f nm' % (t.min(), t.max()))

    # Oil ripple phase-gradient bound at 465 nm and the slider maximum, all bake grids.
    for n_b in (512, 1024, 2048):
        dd = shifted_grid(n_b)
        tt = surface_oil_nm(dd, 2500.0)
        pp = 2.0 * math.pi * (float(cauchy_oil_index(465.0)) - 1.0003) * tt / 465.0
        step = max(float(np.abs(np.diff(pp, axis=1)).max()),
                   float(np.abs(np.diff(pp, axis=0)).max()))
        print('  oil phase-gradient bound at BAKE_SIZE=%d, 465 nm (2500 nm peak): '
              'max adjacent step %.3f rad (limit pi)' % (n_b, step))
        assert step < math.pi, 'oil phase step exceeds Nyquist bound at BAKE_SIZE=%d: %.3f' % (n_b, step)

    # OilFill is only active when oil is present and reduces the groove contrast.
    clean = spectral_aperture_powers(n, 0.0, 35.0, 0.0, 0.0, 0.0, (540.0,))[0]
    dry = spectral_aperture_powers(n, 300.0, 35.0, 0.0, 1.0, 0.0, (540.0,))[0]
    filled = spectral_aperture_powers(n, 300.0, 35.0, 0.0, 1.0, 1.0, (540.0,))[0]
    dry_e = float(np.maximum(dry - clean, 0.0).sum() / dry.sum())
    wet_e = float(np.maximum(filled - clean, 0.0).sum() / filled.sum())
    print('  oil fill (1 nm film): dry residual %.4f, filled %.4f, suppression %.1f%%'
          % (dry_e, wet_e, 100.0 * (1.0 - wet_e / max(dry_e, 1e-12))))
    assert dry_e > 0.005 and wet_e < dry_e
    inactive = spectral_aperture_powers(n, 300.0, 35.0, 0.0, 0.0, 1.0, (540.0,))
    ref = spectral_aperture_powers(n, 300.0, 35.0, 0.0, 0.0, 0.0, (540.0,))
    assert np.allclose(inactive[0], ref[0])
    print('  OilFill without OilThickness is inert')

    # Dispersion=0 disables the geometric band scale; the spectral phase still differs per band.
    clean_p = spectral_aperture_powers(n, 0.0, 35.0, 0.0, 0.0, 0.0, SPECTRAL_LAMBDA_RGB)
    psf_no_disp = spectral_bake_psf(clean_p, dispersion=0.0)
    assert np.allclose(psf_no_disp[..., 0], psf_no_disp[..., 1], atol=1e-12, rtol=0.0)
    assert np.allclose(psf_no_disp[..., 0], psf_no_disp[..., 2], atol=1e-12, rtol=0.0)

    # Shader spectral bake vs a 9-band physical-grid truth on a combined groove/cross/oil fixture.
    depth, angle, cross, thick, fill = 300.0, 35.0, 0.5, 2000.0, 0.5
    p3 = spectral_aperture_powers(n, depth, angle, cross, thick, fill, SPECTRAL_LAMBDA_RGB)
    psf3 = spectral_bake_psf(p3, dispersion=0.12)
    # Direct formula check: spectral_bake_psf must equal explicit per-band physical resampling.
    ratio = lams / 540.0
    yy, xx = np.mgrid[0:n, 0:n]
    dC = np.stack([(xx - n // 2) / n, (yy - n // 2) / n], axis=-1)
    for i in range(3):
        s = ratio[i]
        uv = (dC / (s * APERTURE_PSF_SCALE) + 0.5 / n) % 1.0
        got = np.maximum(sample_linear_wrap(p3[i], uv) / (s * s), 0.0) ** (1.0 / (
            1.0 + (2.0 - 1.0) * (0.35 + 0.65 * min(max((2.8 - 2.0) / 14.0, 0.0), 1.0))))
        assert np.allclose(psf3[..., i], got, atol=1e-12, rtol=0.0)

    bands9 = np.linspace(440.0, 660.0, 9)
    w9 = np.array([srgb_spectral_weights(l) for l in bands9])
    p9 = spectral_aperture_powers(n, depth, angle, cross, thick, fill, bands9)
    psf9 = [spectral_bake_psf([p9[i]], (bands9[i],), dispersion=0.12)[..., 0] for i in range(len(bands9))]
    truth_red = sum(w9[i, 0] * psf9[i] for i in range(len(bands9)))
    truth_red /= truth_red.sum()
    truth_green = sum(w9[i, 1] * psf9[i] for i in range(len(bands9)))
    truth_green /= truth_green.sum()
    red3 = psf3[..., 0] / psf3[..., 0].sum()
    green3 = psf3[..., 1] / psf3[..., 1].sum()
    l1_red = float(np.abs(red3 - truth_red).sum())
    l1_green = float(np.abs(green3 - truth_green).sum())
    l1_green_reuse = float(np.abs(green3 - truth_red).sum())
    green_scaled = resample_center_wrap(green3, 610.0 / 540.0)
    green_scaled /= green_scaled.sum()
    l1_green_radial = float(np.abs(green_scaled - truth_red).sum())
    print('  mixed groove/cross/oil fixture @512: red L1 %.4f, green L1 %.4f; '
          'green reuse %.4f, radial-scaled green %.4f'
          % (l1_red, l1_green, l1_green_reuse, l1_green_radial))
    assert l1_red < 0.25, '3-band spectral fixture unexpectedly poor: %.4f' % l1_red
    assert l1_red < l1_green_reuse and l1_red < l1_green_radial
    assert l1_green < 0.35


def fp16_range_checks():
    """Check stored bake power range after the shader's 1/N per-axis FFT scaling."""
    print('advanced: FP16 range')
    n = 1024
    yy, xx = np.mgrid[0:n, 0:n]
    x = (xx + 0.5) / n - 0.5
    y = (yy + 0.5) / n - 0.5
    active = int(((x * x + y * y) <= 0.22 ** 2).sum())
    dc_power = active * active
    # BakeFFTX/Y multiply by INV_SQRT_BAKE on each axis, so the stored |FFT|^2 is active^2 / N^2
    # (not / N^4). That normalized peak fits FP16; the raw unnormalized DC does not.
    peak = dc_power / float(n) ** 2
    wing = peak * 1e-6
    with np.errstate(over='ignore'):
        raw16 = np.float16(dc_power)
        norm16 = np.float16(peak)
        wing16 = np.float16(wing)
    assert np.isinf(raw16), 'raw unnormalized DC unexpectedly fits FP16'
    assert np.isfinite(norm16) and abs(float(norm16) - peak) < 64.0
    assert np.isfinite(wing16) and float(wing16) > 0.0
    print('  active pixels %d, raw DC power %.4g overflows FP16; stored /N^2 %.4g -> FP16 %.4g; '
          '1e-6 wing %.4g -> FP16 %.4g (retained, not flushed)'
          % (active, dc_power, peak, float(norm16), wing, float(wing16)))


def tis_checks():
    """Verify the exponential transmission TIS and the composite-only energy split."""
    print('advanced: TIS and energy split')
    lam_nm = 550.0
    n_air = 1.0003
    n_mat = 1.52
    rng = np.random.default_rng(20261217)
    samples = 600000
    z = rng.standard_normal(samples)
    print('  sigma_h(nm)  theory_TIS  coherence_drop  delta')
    for sh in (10.0, 25.0, 50.0, 100.0, 150.0):
        arg = 2.0 * math.pi * (n_mat - n_air) * sh / lam_nm
        theory = 1.0 - math.exp(-(arg * arg))
        phi = arg * z
        measured = 1.0 - abs(np.mean(np.exp(1j * phi))) ** 2
        print('  %10.1f  %.6f   %.6f       %+.5f' % (sh, theory, measured, measured - theory))
        assert abs(measured - theory) < 0.005

    # A normalized coherent PSF stays unit-energy; the split must be in the composite, not the bake.
    h = np.zeros((8, 8))
    h[4, 4] = 0.5
    h[4, 5] = 0.5
    coh = h / h.sum()
    veil = np.ones_like(coh) / coh.size
    tis = 0.30
    blended = (1.0 - tis) * coh + tis * veil
    assert abs(blended.sum() - 1.0) < 1e-12
    scaled_before_norm = np.sqrt(1.0 - tis) * coh
    normalized_after = scaled_before_norm / scaled_before_norm.sum()
    assert np.allclose(normalized_after, coh)
    print('  coherent+veil composite sums to %.12f; pre-normalising by sqrt(1-TIS) is undone by DC normalisation'
          % blended.sum())

    # Shader-model SurfaceTIS: representative sRGB wavelengths, same 1.52/1.0003 prior as the shader.
    lams = np.array([610.0, 540.0, 465.0])

    def shader_tis(roughness_nm):
        arg = 2.0 * math.pi * (1.52 - 1.0003) * max(roughness_nm, 0.0) / lams
        return 1.0 - np.exp(-(arg * arg))

    assert np.all(shader_tis(0.0) == 0.0)
    prev = shader_tis(25.0)
    for r in (50.0, 75.0, 150.0):
        cur = shader_tis(r)
        assert np.all(cur > prev), 'SurfaceTIS is not monotonic'
        prev = cur
    print('  shader SurfaceTIS (roughness 25/75/150 nm): %s / %s / %s'
          % tuple(' '.join('%.4f' % v for v in shader_tis(r)) for r in (25.0, 75.0, 150.0)))

    # Composite scatter split: the surface share uses the same BloomTint and fade as the coherent
    # side, and GlareTint only colors VeilingGlare; flat stays flat with default tint and filter fade.
    flat = np.full((4, 4, 3), 0.5)
    tis = shader_tis(75.0)
    for bloom_tint in (np.ones(3), np.array([1.0, 0.8, 0.6])):
        for fade in (1.0, 0.35):
            share = tis * fade
            spread = (1.0 - share) * flat * bloom_tint + share * bloom_tint * flat
            out = flat + 0.5 * (spread - flat * bloom_tint)
            assert np.allclose(out, flat), 'flat field drifted with tint/fade'
    veil = np.full((4, 4, 3), 0.8)
    out2 = flat + 0.5 * ((1.0 - tis) * flat + tis * veil - flat)
    assert np.any(out2 > flat), 'roughness veil is dead at VeilingGlare == 0'
    print('  composite scatter split: flat field preserved with BloomTint and HCFilterVeil fade; '
          'GlareTint stays on VeilingGlare; surface veil is live with VeilingGlare = 0')


def hdr_visibility_checks():
    """Verify the draft's 8-bit HDR wing visibility table."""
    print('advanced: HDR wing visibility (Reinhard + sRGB)')
    expected = []
    for core in (1.0, 10.0, 100.0, 1000.0):
        wing = 1e-4 * core
        out = wing / (1.0 + wing)
        code = float(srgb_encode(out) * 255.0)
        expected.append(code)
        print('  core %7.1f -> wing %.1e -> %6.2f / 255' % (core, wing, code))
    for got, want in zip(expected, (0.33, 3.29, 25.30, 85.03)):
        assert abs(got - want) < 0.02, (got, want)


def fresnel_and_glass_checks():
    """Verify the protector-glass Fresnel numbers and N-BK7 dispersion references."""
    print('advanced: protector Fresnel / glass')
    R1, T, two_bounce = fresnel_normal(1.52)
    print('  n=1.52: R1=%.5f, T=%.5f, two-bounce=%.6f' % (R1, T, two_bounce))
    assert abs(R1 - 0.04258) < 5e-4
    assert abs(T - 0.918318) < 5e-4
    assert abs(two_bounce - 0.001662) < 5e-5
    for lam, want in ((656.3, 1.51432), (486.1, 1.52238), (435.8, 1.52668)):
        got = float(sellmeier_bk7(lam))
        print('  N-BK7 @ %.1f nm = %.5f (reference %.5f)' % (lam, got, want))
        assert abs(got - want) < 1e-4
    # Phase-gradient bounds at 465 nm.
    for label, delta_n in (('glass', 1.52 - 1.0003), ('oil', float(cauchy_oil_index(465.0)) - 1.0003)):
        bound = 465.0 / (2.0 * delta_n)
        print('  phase-gradient bound (%s, 465 nm): %.1f nm/texel' % (label, bound))


def protector_checks():
    """Phase 4: uncoated slab Fresnel energy, default inertness and flat-ghost geometry."""
    print('advanced: protector slab and flat ghost')
    R1, T, R_slab, two_bounce = protector_slab(1.52)
    assert abs(R1 - 0.04258) < 5e-4
    assert abs(T - 0.918318) < 5e-4
    assert abs(R_slab - 0.081682) < 5e-4
    assert abs(two_bounce - 0.001662) < 5e-5
    assert abs(T + R_slab - 1.0) < 1e-12
    print('  n=1.52: R1 %.5f, slab T %.5f, slab R %.5f, two-bounce %.6f' %
          (R1, T, R_slab, two_bounce))

    # Direct scene transmission: Protector=0 is exactly identity, Protector=1 loses 1-T.
    assert 1.0 + (T - 1.0) * 0.0 == 1.0
    assert abs((1.0 + (T - 1.0) * 0.5) - (0.5 + 0.5 * T)) < 1e-15
    assert abs((1.0 + (T - 1.0) * 1.0) - T) < 1e-15
    print('  direct transmission mix: Protector 0 -> 1.000, 1 -> %.5f (%.2f%% loss)' %
          (T, 100.0 * (1.0 - T)))

    # Flat ghost: tilt creates a uniform field shift; thickness adds only a small radial offset.
    tx, ty = protector_tilt_uv(1.0, 0.0)
    assert abs(tx - 50.0 * math.tan(math.radians(2.0)) / 36.0) < 1e-12 and abs(ty) < 1e-12
    ux, uy = protector_tilt_uv(1.0, 90.0)
    assert abs(ux) < 1e-12 and abs(uy - 50.0 * math.tan(math.radians(2.0)) / 24.0) < 1e-12
    th = protector_thickness_uv((0.8, 0.8), 0.5)
    th_center = protector_thickness_uv((0.5, 0.5), 0.5)
    assert th_center == (0.0, 0.0) and 0.0 < math.hypot(*th) < 0.01
    print('  tilt 1 deg shift uv (x, y): %.4f / %.4f; thickness 0.5 mm corner shift %.5f'
          % (tx, ty, math.hypot(*th)))


def main():
    p = np.arange(BAKE)
    X, Y = np.meshgrid(p, p, indexing='xy')
    psx = (X + BAKE // 2) & (BAKE - 1)
    psy = (Y + BAKE // 2) & (BAKE - 1)
    d = np.stack([psx / BAKE - 0.5, psy / BAKE - 0.5], axis=-1)
    d_mask = d * PUPIL_BAKE_SCALE
    o = 0.25 / BAKE * PUPIL_BAKE_SCALE
    mask = np.zeros((BAKE, BAKE), dtype=np.float64)
    for sx in (-o, o):
        for sy in (-o, o):
            mask += mask_vals(d_mask + np.array([sx, sy]))
    mask *= 0.25

    # Forward FFT: each axis scaled by 1/sqrt(N), so total 1/N; column pass stores power.
    S = np.fft.fft2(mask) / BAKE
    power = np.abs(S) ** 2
    direct_psf = np.fft.fftshift(power)

    # BakePSFCS, dispersion 0, gain 1, full spectrum (APERTURE_PSF_SCALE = 1).
    ox, oy = np.meshgrid(np.arange(BAKE), np.arange(BAKE), indexing='xy')
    dC = np.stack([(ox - BAKE // 2) / BAKE, (oy - BAKE // 2) / BAKE], axis=-1)
    uv = (dC / APERTURE_PSF_SCALE + 0.5 / BAKE) % 1.0
    baked_psf = sample_linear_wrap(power, uv)
    assert np.abs(baked_psf - direct_psf).max() < 1e-9, 'BakePSF deviates from direct shifted power spectrum'
    assert np.unravel_index(np.argmax(baked_psf), baked_psf.shape) == (BAKE // 2, BAKE // 2)
    print('PASS: BakePSF equals fftshift(|FFT(mask)/N|^2), peak at (%d,%d)' % (BAKE // 2, BAKE // 2))

    # SampleKernel mirror.
    def sample_kernel(grid_uv, rotation=0.0, scale=1.0):
        N = FFT_SIZE
        center = 0.5 + 0.5 / N
        dd = grid_uv - center
        ang = math.radians(-rotation)
        ca, sa = math.cos(ang), math.sin(ang)
        dx = dd[..., 0] * ca - dd[..., 1] * sa
        dy = dd[..., 0] * sa + dd[..., 1] * ca
        dx /= max(scale, 1e-4)
        dy /= max(scale, 1e-4)
        reach = np.maximum(np.abs(dx), np.abs(dy))
        window = np.clip((0.5 - reach) * 0.5 * N, 0.0, 1.0)
        kuv = (0.5 + 0.5 / BAKE + np.stack([dx, dy], axis=-1)) % 1.0
        return np.maximum(sample_linear_wrap(baked_psf, kuv), 0.0) * window

    kidx = np.arange(FFT_SIZE)
    gx, gy = np.meshgrid((kidx + 0.5) / FFT_SIZE, (kidx + 0.5) / FFT_SIZE, indexing='xy')
    grid_uv = np.stack([gx, gy], axis=-1)
    for rot in (0.0, 90.0, 180.0, -90.0, 30.0):
        for sc in (1.0, 3.0):
            h = sample_kernel(grid_uv, rot, sc)
            peak = np.unravel_index(np.argmax(h), h.shape)
            assert peak == (FFT_SIZE // 2, FFT_SIZE // 2), 'kernel pivot wrong at rot=%s scale=%s' % (rot, sc)
    print('PASS: kernel peak stays at FFT_SIZE/2 for rotations 0/90/180/-90/30 and scales 1/3')

    h = sample_kernel(grid_uv, 0.0, 1.0)
    K = np.fft.fft2(h) / FFT_SIZE
    dc = K[0, 0].real
    energy = 1.0 / dc
    assert abs(energy * h.sum() - FFT_SIZE) < 1e-6
    print('PASS: kernel DC normalization energy=1/DC')

    u, v = np.meshgrid(np.arange(FFT_SIZE), np.arange(FFT_SIZE), indexing='xy')
    sgn = np.where(((u + v) & 1) == 0, 1.0, -1.0)

    def conv(P):
        F = np.fft.fft2(P) / FFT_SIZE
        return FFT_SIZE * np.fft.ifft2(F * K * energy * sgn).real

    P = np.zeros((FFT_SIZE, FFT_SIZE))
    P[200, 100] = 1.0
    out = conv(P)
    assert np.unravel_index(np.argmax(out), out.shape) == (200, 100), 'delta convolution shifted'
    assert abs(out.sum() - 1.0) < 1e-6, 'delta convolution energy not 1'
    print('PASS: delta convolution lands at the source pixel with unit energy')

    P = np.ones((FFT_SIZE, FFT_SIZE))
    out = conv(P)
    assert np.abs(out - 1.0).max() < 1e-6, 'flat field not preserved'
    print('PASS: flat field is preserved by Scatter convolution')

    rng = np.random.default_rng(1)
    P = rng.random((FFT_SIZE, FFT_SIZE))
    out = conv(P)
    assert abs(out.mean() - P.mean()) < 1e-9, 'mean energy not preserved'
    print('PASS: random field mean preserved (%.9f)' % P.mean())

    # Kernel footprint / radial sanity.
    yy, xx = np.ogrid[:BAKE, :BAKE]
    rr = np.hypot(xx - BAKE // 2, yy - BAKE // 2)
    eff_d = PUPIL_SIZE / PUPIL_BAKE_SCALE
    print('effective pupil diameter %.4f -> expected Airy first zero %.2f bake texels'
          % (eff_d, 1.22 / eff_d))
    print('PSF energy within r=10/20/50 bake texels: %.3f / %.3f / %.3f'
          % tuple(baked_psf[rr <= r].sum() / baked_psf.sum() for r in (10, 20, 50)))

    # DehazeKernel: the fixed path normalizes the PSF by its peak before the Levels curve.
    # Confirm the old saturate(raw) path clips the core, while the normalized path keeps its gradient.
    def levels_midtone(u, midtone):
        return np.power(np.clip(u, 0.0, 1.0), 1.0 / max(midtone, 0.05))

    def dehaze_curve(k, dehaze):
        if dehaze <= 0.0:
            return k
        mid = 1.0 - 0.5 * np.clip(dehaze, 0.0, 1.0)
        d = np.power(np.clip(k, 0.0, 1.0), 1.0 / 2.2)
        d = levels_midtone(d, mid)
        return np.power(d, 2.2)

    sample = baked_psf / baked_psf.max() * 100.0   # stands in for an unnormalized PSF texel
    peak = sample.max()
    fixed = {d: dehaze_curve(sample / peak, d) * peak for d in (0.0, 0.25, 0.5, 1.0)}
    old_center = dehaze_curve(sample, 0.5)
    old_plateau = np.mean(old_center >= 0.999 * old_center.max())
    assert np.allclose(fixed[0.0], sample, rtol=0.0, atol=1e-9)
    assert abs(dehaze_curve(1.0, 0.5) - 1.0) < 1e-12
    ratios = []
    for d in (0.0, 0.25, 0.5, 1.0):
        plateau = np.mean(fixed[d] >= 0.999 * fixed[d].max())
        assert plateau < 0.05, 'normalized Dehaze still clips the PSF core'
        ratios.append(fixed[d].max() / fixed[d].mean())
    assert all(ratios[i] <= ratios[i + 1] + 1e-12 for i in range(len(ratios) - 1)), ratios
    fixed_plateau = float(np.mean(fixed[0.5] >= 0.999 * fixed[0.5].max()))
    assert old_plateau > fixed_plateau
    print('PASS: Dehaze normalized core preserves gradient (old plateau %.3f, fixed %.3f; peak/mean %.2f -> %.2f)'
          % (old_plateau, fixed_plateau, ratios[0], ratios[-1]))

    print('\n--- advanced wave-optics mirror checks ---')
    phase_groove_checks()
    oil_spectral_checks()
    spectral_tier_checks()
    fp16_range_checks()
    tis_checks()
    hdr_visibility_checks()
    fresnel_and_glass_checks()
    protector_checks()
    print('PASS: advanced wave-optics mirror checks')



if __name__ == '__main__':
    main()
