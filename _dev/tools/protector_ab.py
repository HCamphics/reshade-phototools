"""Python A/B simulation for the Phase 4 uncoated protector slab and flat ghost.

Mirrors HC_LensCoating's slab transmission and HC_LensFlare's tilt/thickness ghost
geometry on a synthetic HDR point-source scene. No GPU/ReShade loop is required.

Run: python3 _dev/tools/protector_ab.py
"""
import math
import sys
from pathlib import Path

import numpy as np
from PIL import Image

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import fft_bloom_model as fm  # noqa: E402

OUT_DIR = HERE.parents[0] / 'research' / 'protector-ab'


def save_gray(path, arr, log_gain=None):
    a = np.asarray(arr, dtype=np.float64)
    if log_gain is not None:
        a = np.log1p(np.maximum(a, 0.0) * log_gain) / math.log1p(log_gain)
    a = np.clip(a, 0.0, 1.0)
    if a.ndim == 2:
        a = np.repeat(a[..., None], 3, axis=2)
    Image.fromarray((a * 255.0 + 0.5).astype(np.uint8), mode='RGB').save(path)


def shifted_sample(img, dx_px, dy_px):
    """Sample img(uv - shift) with nearest/bilinear at an integer-ish pixel shift."""
    yy, xx = np.mgrid[0:img.shape[0], 0:img.shape[1]]
    sx = xx - dx_px
    sy = yy - dy_px
    x0 = np.floor(sx).astype(int)
    y0 = np.floor(sy).astype(int)
    fx = (sx - x0)[..., None]
    fy = (sy - y0)[..., None]
    x0m, x1m = np.clip(x0, 0, img.shape[1] - 1), np.clip(x0 + 1, 0, img.shape[1] - 1)
    y0m, y1m = np.clip(y0, 0, img.shape[0] - 1), np.clip(y0 + 1, 0, img.shape[0] - 1)
    return (img[y0m, x0m] * (1 - fx) * (1 - fy)
            + img[y0m, x1m] * fx * (1 - fy)
            + img[y1m, x0m] * (1 - fx) * fy
            + img[y1m, x1m] * fx * fy)


def main():
    OUT_DIR.mkdir(parents=True, exist_ok=True)
    R1, T, Rslab, two = fm.protector_slab(1.52)
    n = 512
    scene = np.full((n, n, 3), 0.001)
    cy, cx = n // 2, n // 2
    scene[cy, cx] = 1000.0
    scene[cy - 100, cx + 120] = 400.0

    amount = 1.0
    tilt = 1.0
    angle = 0.0
    thickness = 0.5
    t_eff = 1.0 + (T - 1.0) * amount
    direct = scene * t_eff
    shift_uv = fm.protector_tilt_uv(tilt, angle)
    off_uv = fm.protector_thickness_uv(((cx + 0.5) / n, (cy + 0.5) / n), thickness)
    total_shift = (shift_uv[0] + off_uv[0], shift_uv[1] + off_uv[1])
    ghost = shifted_sample(scene, total_shift[0] * n, total_shift[1] * n) * (two * amount)
    protected = direct + ghost
    diff = protected - scene

    # Flat-field check: the direct transmission is exactly T at Protector=1.
    flat = np.full((4, 4, 3), 0.5)
    assert np.allclose((flat * t_eff) * 1.0, flat * T)
    # Center point ghost lands at center + shift, not at the 1 - uv mirror.
    ghost_luma = ghost.mean(-1)
    gy, gx = np.unravel_index(np.argmax(ghost_luma), ghost_luma.shape)
    expect_x = cx + shift_uv[0] * n
    expect_y = cy + shift_uv[1] * n
    assert abs(gx - expect_x) < 2.0 and abs(gy - expect_y) < 2.0, (gx, gy, expect_x, expect_y)
    assert 0.0 < R1 < 0.05 and 0.9 < T < 0.95 and 0.001 < two < 0.003
    print('Protector A/B: n=1.52 R1=%.5f T=%.5f slabR=%.5f two-bounce=%.6f'
          % (R1, T, Rslab, two))
    print('  Protector=1 direct loss %.2f%%; ghost peak at (%d,%d) for expected (%.1f,%.1f)'
          % (100.0 * (1.0 - T), gx, gy, expect_x, expect_y))
    print('  tilt 1 deg uniform shift (%+.4f, %+.4f) uv; thickness 0.5 mm adds (%+.5f, %+.5f) uv'
          % (shift_uv[0], shift_uv[1], off_uv[0], off_uv[1]))
    print('  scene sum clean %.4f -> protector %.4f (ghost adds %.6f)'
          % (float(scene.sum()), float(protected.sum()), float(ghost.sum())))

    save_gray(OUT_DIR / 'protector_clean.png', scene, log_gain=1000.0)
    save_gray(OUT_DIR / 'protector_on.png', protected, log_gain=1000.0)
    save_gray(OUT_DIR / 'protector_ghost.png', ghost, log_gain=1000.0)
    save_gray(OUT_DIR / 'protector_diff.png', np.abs(diff), log_gain=1000.0)
    lines = [
        '# Protector A/B mirror results',
        '',
        'Command: `python3 _dev/tools/protector_ab.py`',
        '',
        '- n=1.52: R1 `%.5f`, slab T `%.5f`, slab R `%.5f`, two-bounce `%.6f`'
        % (R1, T, Rslab, two),
        '- Protector=1 direct 0.5 flat field -> `%.5f` (%.2f%% loss)' % (0.5 * T, 100 * (1 - T)),
        '- Tilt 1 deg uniform UV shift `(%+.4f, %+.4f)`; ghost peak at `(%d, %d)` vs expected'
        ' `(%.1f, %.1f)`' % (shift_uv[0], shift_uv[1], gx, gy, expect_x, expect_y),
        '- Thickness 0.5 mm adds a small lateral shift `(%+.5f, %+.5f)` UV; tilt creates the main offset'
        % (off_uv[0], off_uv[1]),
        '',
        'PNGs: protector_clean.png, protector_on.png, protector_ghost.png, protector_diff.png',
    ]
    (OUT_DIR / 'results.md').write_text('\n'.join(lines) + '\n', encoding='utf-8')
    print('PASS: protector A/B complete; artifacts in %s' % OUT_DIR)


if __name__ == '__main__':
    main()
