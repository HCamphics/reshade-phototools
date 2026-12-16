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


if __name__ == '__main__':
    main()
