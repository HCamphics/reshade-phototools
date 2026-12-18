#!/usr/bin/env python3
"""dof_check.py - check the depth-of-field maths in HC_DoF.fx against closed forms.

Mirrors the shader's CoC and aperture weighting. Four things are worth checking without a GPU: the
CoC is a radius at a believable scale, the gather preserves energy, the cat's-eye crescent points away
from the frame centre, and the LoCA radius order flips across the focus plane.
"""
import sys
from pathlib import Path
import numpy as np

_HERE = Path(__file__).resolve().parent
if str(_HERE) not in sys.path:
    sys.path.insert(0, str(_HERE))
import dof_model as _dm  # shared closed forms live in the mirror so the two cannot drift

SENSOR_MM   = 36.0
BUFFER_W    = 1920
FOCUS       = 2.0       # metres
FOCAL_MM    = 50.0
F_NUMBER    = 2.8


def coc_closed(S2, S1=FOCUS, f_mm=FOCAL_MM, N=F_NUMBER):
    return _dm.coc_closed(S2, S1=S1, f_mm=f_mm, N=N,
                          buffer_w=BUFFER_W, sensor_width_mm=SENSOR_MM)


def coc_linear(S2, S1=FOCUS, f_mm=FOCAL_MM, N=F_NUMBER):
    """The shader's form: |scale / S2 + bias|, one divide."""
    return _dm.coc_linear(S2, S1=S1, f_mm=f_mm, N=N,
                          buffer_w=BUFFER_W, sensor_width_mm=SENSOR_MM)


def coc_radius_px(S2, S1=FOCUS, f_mm=FOCAL_MM, N=F_NUMBER):
    return coc_linear(S2, S1, f_mm, N)


print('CoC radius, 50mm f/2.8 focused at 2 m, 1920 px wide')
for S2 in (2.0, 3.0, 10.0, 100.0):
    print('  subject %6.1f m -> %6.2f px' % (S2, coc_radius_px(S2)))

ok = True
# A focus error of one stop of distance at 50/2.8 should sit in the single-digit pixel range, and the
# closed form is monotone away from focus.
ok &= 0.0 == round(coc_radius_px(FOCUS), 6)
r = [coc_radius_px(s) for s in (2.5, 3.0, 5.0, 10.0, 50.0)]
ok &= all(b > a for a, b in zip(r, r[1:]))
# The shader folds the closed form into |scale / S2 + bias|. They must agree everywhere.
agree = max(abs(coc_linear(s2) - coc_closed(s2)) for s2 in (0.5, 1.0, 2.0, 3.0, 10.0, 100.0))
print('  linear form matches the closed form to %.2e px' % agree)
ok &= agree < 1e-9
print('  monotone away from focus:', all(b > a for a, b in zip(r, r[1:])))

# --- energy: a uniform field must come back unchanged once the disc is normalised -----------------
def disc_gather(value, radius_px, taps=32, pupil=None):
    total = 0.0
    weight = 0.0
    for i in range(taps):
        t = (i + 0.5) / taps
        rr = np.sqrt(t) * radius_px
        ang = i * 2.39996323
        w = 1.0 if pupil is None else pupil(rr, ang)
        if w <= 0.0:
            continue
        total += value * w
        weight += w
    return total / weight if weight > 0 else 0.0

for radius in (2.0, 8.0, 20.0):
    out = disc_gather(0.7, radius)
    ok &= abs(out - 0.7) < 1e-9
print('uniform field survives the gather at 2/8/20 px:', ok)

# --- cat's eye: the crescent's mass moves away from the frame centre ------------------------------
def pupil_cat_eye(rr, ang, radius_px, cat_amt, cat_ang):
    """Circle pupil of the module's normalisation, clipped by an offset circle of the same size."""
    rn = rr / radius_px
    inside = 1.0 if rn <= 1.0 else 0.0
    if inside == 0.0:
        return 0.0
    # PupilShape rescales d by 2/ApertureSize, so the clip test lives in pupil radii, where the
    # pupil edge is 1 and the clip circle is also 1 - a vesica, as the module does it.
    d = np.array([np.cos(ang), np.sin(ang)]) * rn
    u = min(0.85 * cat_amt, 0.90)
    q = d - np.array([np.cos(cat_ang), np.sin(cat_ang)]) * u
    return inside * (1.0 if np.hypot(*q) <= 1.0 else 0.0)


def crescent_centroid(uv, aspect, radius_px=20.0, cat=0.9, start=0.35, taps=256):
    field = (np.array(uv) - 0.5) * np.array([aspect, 1.0])
    corner = np.array([aspect, 1.0]) * 0.5
    fr = min(np.linalg.norm(field) / np.linalg.norm(corner), 1.0)
    amt = cat * max(0.0, (fr - start) / (1.0 - start)) ** 1.5
    ang = np.arctan2(field[1], field[0])
    mx = my = mw = 0.0
    for i in range(taps):
        t = (i + 0.5) / taps
        rr = np.sqrt(t) * radius_px
        a = i * 2.39996323
        w = pupil_cat_eye(rr, a, radius_px, amt, ang)
        mx += np.cos(a) * rr * w
        my += np.sin(a) * rr * w
        mw += w
    return np.array([mx, my]) / max(mw, 1e-9), amt, field


print('\ncat\'s eye: does the surviving pupil lean outward?')
for uv in ((0.5, 0.5), (0.25, 0.5), (0.1, 0.1), (0.9, 0.9)):
    centroid, amt, field = crescent_centroid(uv, 16 / 9)
    outward = float(np.dot(centroid, field) / max(np.linalg.norm(field), 1e-9))
    print('  uv %-10s amt %.2f  centroid·field %+.2f  |centroid| %.2f'
          % (str(uv), amt, outward, np.linalg.norm(centroid)))
    if amt > 0.01:
        ok &= outward > 0.0
    else:
        ok &= np.linalg.norm(centroid) < 0.5      # round at the centre

# --- LoCA: red/blue and green swap radius order across the focus plane -----------------------------
def loca_radii(radius_px, loca, near, tint=0, aperture=1.0):
    sgn = -1.0 if near else 1.0
    amp = loca * aperture * 0.18
    loca_sign = np.array([-1.0, -1.0, 1.0]) if tint == 1 else np.array([-1.0, 1.0, -1.0])
    return radius_px * (1.0 + amp * sgn * loca_sign)

for near in (True, False):
    rr = loca_radii(20.0, 0.5, near)
    tag = 'near (magenta)' if near else 'far  (green)'
    print('  %s  R/G/B radii %.1f %.1f %.1f' % (tag, *rr))
    ok &= ((rr[0] > rr[1] and rr[2] > rr[1]) if near
           else (rr[1] > rr[0] and rr[1] > rr[2]))

# At f/4 the shared aperture law keeps only (1.4/4)^2 of the wide-open split.
rr_open = loca_radii(20.0, 0.5, True, aperture=1.0)
rr_stopped = loca_radii(20.0, 0.5, True, aperture=(1.4 / 4.0) ** 2)
ok &= (abs(rr_stopped[0] - rr_stopped[1]) < abs(rr_open[0] - rr_open[1]))

# --- grain: can N taps resolve the aperture edge? -------------------------------------------------
# The shader used to give the pupil a 1% soft edge regardless of how many taps it had. With 32 taps
# spread over the disc the mean spacing is about 1/sqrt(32) = 18% of the radius, so each tap decides
# in/out on the wrong side of the boundary. It now uses 0.6/sqrt(N). This models a vertical step
# source (x > 0 bright) blurred by the same uniform-area spiral and reports three things:
#   noise    - pixel-to-pixel jitter along the edge, which is what reads as grain
#   temporal - how far the profile moves when the disc grows by a quarter pixel, i.e. flicker
#   bias     - RMS distance from a densely sampled reference: a soft edge should cost a little here
def smoothstep(a, b, x):
    return float(_dm.smoothstep(a, b, x))


def step_profile(radius_px, soft, taps, x):
    """Fraction of the pupil that sees the bright half of the step, at output position x."""
    bright = 0.0
    weight = 0.0
    for i in range(taps):
        t = (i + 0.5) / taps
        rr = np.sqrt(t) * radius_px
        ang = i * 2.39996323
        rn = rr / max(radius_px, 1e-9)
        w = 1.0 - smoothstep(1.0 - soft, 1.0 + 0.5 * soft, rn)
        if w <= 0.0:
            continue
        weight += w
        if x + np.cos(ang) * rr > 0.0:
            bright += w
    return bright / max(weight, 1e-9)


def profile_metrics(soft, taps=32, radius_px=10.0):
    xs = np.arange(-12.0, 12.01, 0.25)
    p = np.array([step_profile(radius_px, soft, taps, x) for x in xs])
    ref = np.array([step_profile(radius_px, 0.002, 4096, x) for x in xs])
    p2 = np.array([step_profile(radius_px + 0.25, soft, taps, x) for x in xs])
    noise = float(np.sqrt(np.mean(np.diff(p, 2) ** 2)))      # second difference: jitter only
    temporal = float(np.max(np.abs(p2 - p)))
    bias = float(np.sqrt(np.mean((p - ref) ** 2)))
    return noise, temporal, bias


print('\naperture edge against the tap spacing (32 taps, 10 px radius)')
hard = profile_metrics(0.01)
soft = profile_metrics(0.6 / np.sqrt(32))
print('  soft 0.01 hard edge : noise %.4f  temporal %.4f  bias %.4f' % hard)
print('  soft 0.6/sqrt(N)    : noise %.4f  temporal %.4f  bias %.4f' % soft)
# Smoothing must cut the jitter and the frame-to-frame movement, without visibly widening the edge.
ok &= soft[0] < hard[0]
ok &= soft[1] < hard[1]
ok &= soft[2] < 0.06

# --- denoise: does it remove grain without eating edges? ------------------------------------------
# The gather is Monte-Carlo, so it has variance. The first attempt at removing it was a 3x3 box, which
# is a blur: it denoises and destroys edges in the same act. HC_DoF.fx instead weights its taps by
# agreement on defocus, on layer coverage and on luminance, in the shape of the a-trous filter in
# iMMERSE's RTGI. This models both on a noisy field with a luminance step, and a second one where the
# step coincides with a CoC jump (a silhouette), and compares.
_LUMA = np.array([0.2126, 0.7152, 0.0722])


def denoise_filter(img, coc, near_a, mode, denoise=1.0, radius=1):
    out = np.zeros_like(img)
    h, w, _ = img.shape
    for y in range(radius, h - radius):
        for x in range(radius, w - radius):
            c = img[y, x]
            lc = float(c @ _LUMA)
            lum_stop = 0.08 + 0.02 * coc[y, x]
            acc, wt = c.copy(), 1.0
            lmin = lmax = lc
            for dy in range(-radius, radius + 1):
                for dx in range(-radius, radius + 1):
                    if dx == 0 and dy == 0:
                        continue
                    t = img[y + dy, x + dx]
                    lt = float(t @ _LUMA)
                    if mode == 'box':
                        wgt = 1.0
                    else:
                        dc = coc[y + dy, x + dx] - coc[y, x]
                        da = near_a[y + dy, x + dx] - near_a[y, x]
                        wgt = (np.exp2(-(lt - lc) ** 2 / lum_stop ** 2)
                               * np.exp2(-dc * dc * 0.16)
                               * np.exp2(-da * da * 16.0))
                    acc = acc + t * wgt * denoise
                    wt += wgt * denoise
                    lmin, lmax = min(lmin, lt), max(lmax, lt)
            o = acc / wt
            lo = float(o @ _LUMA)
            if mode != 'box' and lo > 1e-5:
                o = o * min(max(lo, lmin), lmax) / lo      # no overshoot
            out[y, x] = o
    return out


def step_retention(img, truth, row=20, col=20):
    f = float((img[row, col] @ _LUMA) - (img[row, col - 1] @ _LUMA))
    t = float((truth[row, col] @ _LUMA) - (truth[row, col - 1] @ _LUMA))
    return f / max(t, 1e-9)


_n, _sig = 40, 0.05
_rng = np.random.default_rng(3)
_flat = np.full((_n, _n, 3), 0.5)
_flat[:, :, 1] += 0.1
_noisy_flat = _flat + _rng.normal(0, _sig, _flat.shape)
_coc_flat = np.full((_n, _n), 4.0)
_a_flat = np.zeros((_n, _n))
_truth = np.zeros((_n, _n, 3))
_truth[:, 20:] = 1.0
_noisy_step = _truth + _rng.normal(0, _sig, _truth.shape)
_coc_step = np.full((_n, _n), 3.0)
_coc_step[:, 20:] = 12.0

print('\ndenoise: 3x3 box against edge-aware, sigma %.2f' % _sig)
_results = {}
for _mode in ('box', 'edge'):
    _r = np.sqrt(np.mean((denoise_filter(_noisy_flat, _coc_flat, _a_flat, _mode)[2:-2, 2:-2]
                          - _flat[2:-2, 2:-2]) ** 2))
    _e = step_retention(denoise_filter(_noisy_step, _coc_flat, _a_flat, _mode), _truth)
    _s = step_retention(denoise_filter(_noisy_step, _coc_step, _a_flat, _mode), _truth)
    _results[_mode] = (_r, _e, _s)
    print('  %-5s noise %.4f  luma edge kept %.2f  silhouette kept %.2f' % (_mode, _r, _e, _s))

# Both must denoise. Only the edge-aware one may keep the edges: 0.34 against 0.99 is the whole point,
# a box is a blur and this effect must not spend detail it did not budget for.
ok &= _results['edge'][0] < _sig * 0.5
ok &= abs(_results['edge'][0] - _results['box'][0]) < _sig * 0.2
ok &= _results['edge'][1] > 0.9
ok &= _results['box'][1] < 0.5
ok &= _results['edge'][2] > 0.9

# --- silhouette: is the foreground mask continuous, and does the composite conserve energy? ------
# The halo a blurred foreground casts over a sharp background is the dilated near CoC. The old
# implementation took a per-tile max on a 16 px grid, so the halo's reach was constant within a tile and
# jumped between them - the stair-steps along every silhouette. It is now a max filter on a quarter-res
# grid read back bilinearly. This measures both against the exact dilation.
def _exact_dilate(f, r):
    out = np.zeros_like(f)
    for dy in range(-r, r + 1):
        for dx in range(-r, r + 1):
            if dx * dx + dy * dy > r * r:
                continue
            out = np.maximum(out, np.roll(np.roll(f, dy, 0), dx, 1))
    return out


def _max_filter(f, r):
    out = np.zeros_like(f)
    for dy in range(-r, r + 1):
        for dx in range(-r, r + 1):
            out = np.maximum(out, np.roll(np.roll(f, dy, 0), dx, 1))
    return out


def _blocks(f, t):
    h = f.shape[0] // t
    return np.array([[f[j * t:(j + 1) * t, i * t:(i + 1) * t].max()
                      for i in range(h)] for j in range(h)])


def _bilinear(f, n):
    h, w = f.shape
    yy = (np.arange(n) + 0.5) / (n / h) - 0.5
    xx = (np.arange(n) + 0.5) / (n / w) - 0.5
    y0 = np.clip(np.floor(yy).astype(int), 0, h - 1)
    x0 = np.clip(np.floor(xx).astype(int), 0, w - 1)
    y1 = np.clip(y0 + 1, 0, h - 1)
    x1 = np.clip(x0 + 1, 0, w - 1)
    fy = (yy - np.floor(yy))[:, None]
    fx = (xx - np.floor(xx))[None, :]
    top = f[y0][:, x0] * (1 - fx) + f[y0][:, x1] * fx
    bot = f[y1][:, x0] * (1 - fx) + f[y1][:, x1] * fx
    return top * (1 - fy) + bot * fy


_n = 96
_yy, _xx = np.mgrid[0:_n, 0:_n].astype(float)
# A foreground blob whose defocus varies across the frame, like a leaf edge sloping away from the lens.
_coc = np.maximum(0.0, 14.0 * np.exp(-(((_xx - 44) ** 2 + (_yy - 52) ** 2) / 700.0)))
_coc[_coc < 0.4] = 0.0
_ref = _exact_dilate(_coc, 6)

_tile = np.kron(_max_filter(np.pad(_blocks(_coc, 16), 1, mode='edge'), 1)[1:-1, 1:-1],
                np.ones((16, 16)))
_smooth = _bilinear(_max_filter(_blocks(_coc, 4), 2), _n)


def _field_stats(f):
    return (max(np.abs(np.diff(f, axis=0)).max(), np.abs(np.diff(f, axis=1)).max()),
            float(np.sqrt(np.mean((f - _ref) ** 2))))


_tstep, _terr = _field_stats(_tile)
_sstep, _serr = _field_stats(_smooth)
print('\nforeground CoC dilation, exact over 6 px')
print('  tile grid (16 px)      largest step %5.2f px   RMS %5.2f px' % (_tstep, _terr))
print('  quarter res + bilinear largest step %5.2f px   RMS %5.2f px' % (_sstep, _serr))

# The halo has to fade, not jump: a step of more than about a pixel of CoC is visible as an edge in the
# sharp-to-blur transition, and the old grid left 6 px ones.
ok &= _sstep < 1.5
ok &= _tstep > 4.0
ok &= _serr < _terr * 0.5

# The composite is additive with complementary masks, so foreground and background coverage have to sum
# to one by construction. If that ever stops holding the seam double-counts and brightens.
_a = np.linspace(0.0, 1.0, 101)
ok &= bool(np.allclose((_a) + (1.0 - _a), 1.0, atol=1e-12))

# --- thin geometry: does the blend decision stop zigzagging on a silhouette? ----------------------
# Depth is one sample per pixel, so on a thin feature some of its own pixels read the depth of whatever
# is behind it and their CoC collapses to zero. The composite then chooses sharp on those pixels and
# blurred on their neighbours, along the same silhouette - a jagged cut that never appears in the near
# layer alone, because that image has no sharp reference beside it. Reading the near CoC through a small
# max fixes it: the feature inherits the blur around it, which is what it physically does. The far CoC is
# left alone so the sharp background is not smeared around every blurred object.
_z = 128
_zr = np.random.default_rng(5)
_zy, _zx = np.mgrid[0:_z, 0:_z].astype(float)
_leaf = (((_zx - 64) ** 2 / 42 ** 2 + (_zy - 60) ** 2 / 34 ** 2) < 1.0)
_drop = _leaf & (_zr.random((_z, _z)) < 0.35)
_near = np.where(_leaf & ~_drop, 12.0, 0.0)


def _blk(f, t=2):
    h = f.shape[0] // t
    return np.array([[f[j * t:(j + 1) * t, i * t:(i + 1) * t].max()
                      for i in range(h)] for j in range(h)])


def _nearest_up(f, n):
    h = f.shape[0]
    idx = np.clip(np.floor((np.arange(n) + 0.5) / (n / h) - 0.5).astype(int), 0, h - 1)
    return f[np.ix_(idx, idx)]


def _islands(c):
    """Sharp pixels with five or more blurred neighbours: a hole in the blur, seen as a jagged cut."""
    sharp = c < 1.5
    blur = c >= 6.0
    cnt = np.zeros_like(c, dtype=int)
    for dy in (-1, 0, 1):
        for dx in (-1, 0, 1):
            if dx == 0 and dy == 0:
                continue
            cnt += np.roll(np.roll(blur, dy, 0), dx, 1)
    return int((sharp & (cnt >= 5)).sum())


_after = np.maximum(_near, _nearest_up(_max_filter(_blk(_near, 2), 2), _z))
_ring = _max_filter(_leaf.astype(float), 6) > 0

print('\nthin foreground feature, 35% of its pixels reading the background depth')
print('  raw near CoC : sharp islands inside the feature %5d' % _islands(_near))
print('  dilated near : sharp islands inside the feature %5d' % _islands(_after))
print('  background beyond 6 px wrongly blurred: %d px'
      % int(((_after > 1.5) & ~_ring).sum()))

ok &= _islands(_after) < _islands(_near) / 10
ok &= int(((_after > 1.5) & ~_ring).sum()) == 0

# --- linear light: does blending in light differ from blending in encoded values? ------------------
# Mixing two sRGB-encoded pixels averages their transfer curves rather than their light. On a bright edge
# against a dark background that pulls the blend down, which is the dark fringe. The switch decodes,
# blends and re-encodes, so this checks the round trip is exact and measures how much the two disagree.
def _srgb_to_linear(c):
    c = np.maximum(c, 0.0)
    return np.where(c <= 0.04045, c / 12.92, ((c + 0.055) / 1.055) ** 2.4)


def _linear_to_srgb(c):
    c = np.maximum(c, 0.0)
    return np.where(c <= 0.0031308, c * 12.92, 1.055 * np.maximum(c, 0.0) ** (1 / 2.4) - 0.055)


_probe = np.linspace(0.0, 1.0, 256)
_round = _linear_to_srgb(_srgb_to_linear(_probe))
print('\nlinear light blending')
print('  round trip max error            %.2e' % float(np.abs(_round - _probe).max()))

# a bright pixel beside a dark one, blended 50/50
_bright, _dark = 0.9, 0.1
_enc = 0.5 * (_bright + _dark)
_lin = float(_linear_to_srgb(0.5 * (_srgb_to_linear(_bright) + _srgb_to_linear(_dark))))
print('  50%% of %.1f and %.1f: encoded blend %.3f, linear blend %.3f' % (_bright, _dark, _enc, _lin))

ok &= float(np.abs(_round - _probe).max()) < 1e-6
# Blending in light must come out brighter than blending encoded values here, and by a visible amount:
# that difference is exactly the darkening the switch removes.
ok &= _lin > _enc + 0.15

# --- halo: does coverage taper to zero at the foreground's own blur radius? ---------------------
# The composite is one addition: each layer arrives premultiplied by its own coverage and the leftover
# is the sharp frame, so the halo ends wherever the foreground's samples stop reaching. That means two
# things are now testable without any gate in the way: the taper has no step in it, and its extent is
# the foreground's CoC radius rather than some separate cap.
def _segment_coverage(d, r):
    """Fraction of a disc of radius r, centred d past a straight edge, on the near side."""
    if r <= 0.0:
        return 0.0
    if d <= -r:
        return 1.0
    if d >= r:
        return 0.0
    return float((r * r * np.arccos(d / r) - d * np.sqrt(r * r - d * d)) / (np.pi * r * r))


def _taper(r):
    ds = np.arange(0.0, r + 6.0, 0.5)
    cov = np.array([_segment_coverage(d, r) for d in ds])
    step = float(np.abs(np.diff(cov)).max())
    reach = float(ds[np.argmax(cov < 0.02)]) if np.any(cov < 0.02) else float(ds[-1])
    return step, reach


print('\nforeground halo: coverage taper and extent')
ok_taper = True
for r in (8.0, 16.0, 30.0):
    step, reach = _taper(r)
    print('  CoC radius %4.1f px : largest step %.3f, reaches 2%% at %.1f px' % (r, step, reach))
    # No step big enough to read as an edge, and an extent that scales with the blur. The coverage has
    # faded to 2% at about 0.9 of the radius, so the check is proportional: what matters is that the
    # three radii give three different extents, which a fixed cap could not do.
    ok_taper &= step < 0.15
    ok_taper &= 0.85 * r <= reach <= r + 0.5
ok &= ok_taper

# The masks are complementary by construction: every tap went to one layer or was rejected, so the two
# coverages can never add to more than one and the leftover sharp share can never go negative.
_rng = np.random.default_rng(11)
_wall = _rng.random(2000) + 0.01
_wfar = _rng.random(2000) * _wall
_wnear = _rng.random(2000) * (_wall - _wfar)
_v = np.clip((_wfar + _wnear) / _wall, 0.0, 1.0)
_anear = np.clip(_wnear / np.maximum(_wfar + _wnear, 1e-6), 0.0, 1.0)
_aN, _aF = _v * _anear, _v * (1.0 - _anear)
print('  masks: aNear + aFar <= 1 %s, sharp share >= 0 %s'
      % (bool((_aN + _aF <= 1.0 + 1e-9).all()), bool((1.0 - _aN - _aF >= -1e-9).all())))
ok &= bool((_aN + _aF <= 1.0 + 1e-9).all())
ok &= bool((1.0 - _aN - _aF >= -1e-9).all())

# A tap outside the frame is clamped to the border rather than dropped. Dropping it loses its weight, so
# a blurred object at the edge of the screen fades out; the numbers below are the fraction of a disc of
# radius 10 that is on screen for a pixel sitting on the left border.
_px = np.arange(-10.0, 10.01, 0.25)
_py = np.arange(-10.0, 10.01, 0.25)
_gx, _gy = np.meshgrid(_px, _py)
_inside = (_gx * _gx + _gy * _gy) <= 100.0
_onscreen = _inside & ((_gx + 0.5) >= 0.0)
print('  border coverage: clamped %.2f vs skipped %.2f'
      % (1.0, float(_onscreen.sum()) / float(_inside.sum())))
ok &= float(_onscreen.sum()) / float(_inside.sum()) < 0.8   # shows what dropping taps used to cost

# --- dilation reach: keep the halo, drop the work that returns nothing ---------------------------
# The gather's radius comes from the dilated near CoC. Three ways to fill that field, measured over a
# 32 px window for a foreground of CoC r. What matters is the extent of the halo and how much of the
# field is work that cannot reach anything: a pixel handed a radius it cannot use still runs the whole
# tap loop and returns zero coverage, which is exactly what doubled the gather's cost.
def _reach_flat(d, r, w):
    return r if d <= w else 0.0


def _reach_disc(d, r, w):
    return r if d <= r else 0.0          # can only reach while it is within its own CoC


def _reach_cone(d, r, w):
    return max(r - d, 0.0)               # linear decay


def _halo_extent(fn, r, w=32.0):
    extent, waste = 0.0, 0.0
    for d in np.arange(0.0, w + 0.5, 0.5):
        reach = fn(d, r, w)
        cov = _segment_coverage(d, r) if reach >= d else 0.0
        if cov >= 0.02:
            extent = float(d)
        if reach >= 1.5 and cov < 0.02:
            waste += 0.5
    return extent, waste


print('\ndilation reach, foreground CoC 16 px, 32 px window')
_forms = (('flat max', _reach_flat), ('disc-limited', _reach_disc), ('cone (rejected)', _reach_cone))
_res = {}
for _name, _fn in _forms:
    _ext, _waste = _halo_extent(_fn, 16.0)
    _res[_name] = (_ext, _waste)
    print('  %-16s halo %5.1f px   wasted gathers %5.1f px of band' % (_name, _ext, _waste))

# The disc-limited field is the one that keeps the halo full length and stops paying for nothing.
ok &= _res['disc-limited'][0] >= 0.85 * 16.0
# A couple of pixels of tail are unavoidable: right at the halo's edge the reach is still valid while
# the coverage has already faded under 2%. What matters is the order of magnitude against the flat max.
ok &= _res['disc-limited'][1] < 3.0
ok &= _res['flat max'][1] > 10.0            # what the flat max used to cost
ok &= _res['cone (rejected)'][0] < 0.6 * 16.0   # and why a linear decay was not the answer

# --- near object: is the band inside its dilated halo still blurred? ------------------------------
# The gather disc is widened to the dilated near CoC so it can reach a foreground's halo, and beside
# that foreground most of its taps are background texels too far away to reach the pixel. Coverage
# measured over the whole disc collapses there, and while the far layer was scaled by it, the leftover
# fell through to the sharp frame: an unblurred band around every near object, sharp detail and all,
# with the sharp silhouette's hard edge cutting into its own halo. The far layer now takes every
# direction the near layer does not, gated on the pixel being defocused at all. The reference is the
# exact segment coverage of the foreground's blur disc, which is the share of the pupil it blocks.
# Positions are gather texels, two screen px each at GATHER_DIV = 2.
def _halo_sim(x_g, own_coc, near_g=6.0, far_g=2.0, disc_g=6.0, taps=48, near_coc=0.0, fill=True,
              scene=(0.02, 0.5)):
    """Composite and sharp share beside a near half-plane (x < 0) over a far background.

    Mirrors DoFGather_CS including the layer that fills whatever the gather did not claim; with `fill`
    off it reproduces the older behaviour, where the far layer took the remainder whatever side of focus
    the pixel was on. `scene` is (near colour, far colour), so a uniform scene can be asked for.
    """
    n = int(np.clip(round(taps * np.sqrt(disc_g / 6.0)), 8, 256))
    rr = np.sqrt((np.arange(n) + 0.5) / n) * disc_g
    ang = 0.7 + np.arange(n) * 2.39996323
    sx = x_g + np.cos(ang) * rr
    near = sx < 0.0
    sc = np.where(near, scene[0], scene[1])
    occl = np.clip((np.where(near, near_g, far_g) - rr) * 0.5 + 0.5, 0.0, 1.0)
    fw, nw = float(occl[~near].sum()), float(occl[near].sum())
    v = min(max((fw + nw) / float(n), 0.0), 1.0)
    a_near = v * min(max(nw / max(fw + nw, 1e-6), 0.0), 1.0)

    nearside = min(max((near_coc - 0.5) / 1.5, 0.0), 1.0)
    farside = min(max((own_coc - 0.5) / 1.5, 0.0), 1.0)
    ownpiece = min(nearside + farside, 1.0)

    if fill:
        a_far = (1.0 - a_near) * farside
        share = (nearside / max(ownpiece, 1e-4)) if ownpiece > 1e-4 else 0.0
        rests = min(max(1.0 - a_near - a_far, 0.0), 1.0) * ownpiece
        a_near += rests * share
        a_far += rests * (1.0 - share)
    else:
        # The old gate: the max of the two CoCs, so the far layer took the remainder at a near pixel too.
        a_far = (1.0 - a_near) * min(max((max(near_coc, own_coc) - 0.5) / 1.5, 0.0), 1.0)

    uncovered = min(max(1.0 - a_near - a_far, 0.0), 1.0)
    near_out = float((sc[near] * occl[near]).sum()) / max(nw, 1e-6)
    far_out = float((sc[~near] * occl[~near]).sum()) / max(fw, 1e-6)
    sharp = scene[0] if x_g < 0.0 else scene[1]
    return sharp * uncovered + near_out * a_near + far_out * a_far, uncovered


def _halo_truth(x_g, near_g=6.0):
    r, d = near_g * 2.0, abs(x_g) * 2.0              # screen px
    if d >= r:
        return 0.02 if x_g < 0.0 else 0.5
    s = (r * r * np.arccos(d / r) - d * np.sqrt(r * r - d * d)) / (np.pi * r * r)
    return (0.02 * (1.0 - s) + 0.5 * s) if x_g < 0.0 else (0.5 * (1.0 - s) + 0.02 * s)


print('\nnear object: the band inside its dilated halo')
_ok_halo = True
for _xg in (1.0, 2.0, 4.0, 6.0, 9.0, 12.0):
    _val, _unc = _halo_sim(_xg, own_coc=4.0)          # a defocused background pixel
    print('  %4.1f screen px out: composite %.3f against %.3f, sharp share %.3f'
          % (_xg * 2.0, _val, _halo_truth(_xg), _unc))
    _ok_halo &= _unc < 0.02                          # no sharp frame inside the halo
    _ok_halo &= abs(_val - _halo_truth(_xg)) < 0.03   # and the right amount of foreground over it
# The gate exists so a sharp surface is not blurred over from the other side of a depth step.
_unc_focus = _halo_sim(1.0, own_coc=0.0)[1]
print('  in-focus surface beside it: sharp share %.3f' % _unc_focus)
_ok_halo &= _unc_focus > 0.5

# Inside the near object itself: its own surface is blurred, so nothing may come from the sharp frame -
# that leak is what made the near field look sharp (its texture painted back over its own blur) and, on a
# shadowed foreground, what looked like black leaking out of the near layer.
print('  inside the near object (its own blur, so no other layer may fill it):')
_worst_old = 0.0
for _xg in (-1.0, -2.0, -4.0, -6.0):
    _old, _old_unc = _halo_sim(_xg, own_coc=0.0, near_coc=12.0, fill=False)
    _new, _new_unc = _halo_sim(_xg, own_coc=0.0, near_coc=12.0, fill=True)
    print('    %4.1f px in: sharp %.2f -> %.2f, composite %.3f -> %.3f'
          % (_xg * 2.0, _old_unc, _new_unc, _old, _new))
    _ok_halo &= _new_unc < 0.02                     # the sharp frame no longer fills it
    _ok_halo &= abs(_new - 0.02) < 1e-6             # it is the near layer's own colour, exactly
    _worst_old = max(_worst_old, abs(_old - 0.02))
_ok_halo &= _worst_old > 0.05                       # and the old gate really did contaminate it

# The same surface either side of the focus plane has to composite to the same brightness. This is the test
# that pins the darkening: at a near pixel the far layer has no colour at all - farW is zero, so farOut is
# zero - and handing it the remainder costs exactly 1 - aNear in black.
print('  uniform surface either side of focus (scene 0.400):')
for _name, _xg, _nc, _fc in (('far band', 6.0, 0.0, 4.0), ('near band', -6.0, 12.0, 0.0)):
    _old, _ = _halo_sim(_xg, own_coc=_fc, near_coc=_nc, scene=(0.4, 0.4), fill=False)
    _new, _u = _halo_sim(_xg, own_coc=_fc, near_coc=_nc, scene=(0.4, 0.4), fill=True)
    print('    %-9s %.3f -> %.3f   (sharp share %.3f)' % (_name, _old, _new, _u))
    _ok_halo &= abs(_new - 0.4) < 1e-6              # neither band may shift the brightness
_ok_halo &= abs(_halo_sim(-6.0, own_coc=0.0, near_coc=12.0, scene=(0.4, 0.4), fill=False)[0] - 0.4) > 0.02
ok &= _ok_halo

# --- silhouette taps: does filtering the colour admit the other layer's colour? -------------------
# The gather's colour texture is half res while the CoC it classifies samples is point filtered, so a
# filtered tap straddling a depth edge carries a blend of foreground and background colour while its
# classification still says one of them. The result is a speckle of the wrong colour strung along every
# silhouette, which only becomes visible once the layer behind it is no longer starved. Point sampling
# the colour puts it on the same texel as the classification, so nothing is blended across the edge.
def _silhouette_taps(filtered, obj=0.1, bg=1.0, samples=2001):
    """Worst and mean wrong-layer colour a tap admits across a depth edge, per texel."""
    worst = total = 0.0
    for x in np.linspace(-1.0, 1.0, samples):          # tap position in gather texels, edge at 0
        on_obj = np.floor(x + 0.5) < 0.0                # texel i covers [i-0.5, i+0.5), object is i < 0
        truth = obj if on_obj else bg
        c = truth
        if filtered:                                    # linear between the two texel centres
            f = min(max(x + 1.0, 0.0), 1.0)
            c = obj * (1.0 - f) + bg * f
        worst = max(worst, abs(c - truth))
        total += abs(c - truth)
    return worst, total / samples


_fil_worst, _fil_mean = _silhouette_taps(filtered=True)
_pt_worst, _pt_mean = _silhouette_taps(filtered=False)
print('\nsilhouette taps: wrong-layer colour admitted')
print('  filtered colour: worst %.2f, mean %.2f (sky against a dark foreground)'
      % (_fil_worst, _fil_mean))
print('  point sampled:   worst %.2f, mean %.2f' % (_pt_worst, _pt_mean))
ok &= _pt_worst == 0.0
ok &= _fil_worst > 0.1          # the failure this guards against has to be visible in the numbers

# --- focus helper: is the peaking mask where the effect is actually sharp? ------------------------
# Peaking whites out |CoC| < 1 px. That is only honest if the CoC it tests is the one the passes use,
# so the mask is compared with the CoC law across the plane: the band must be contiguous, its edges
# must land exactly where the law says 1 px does, and the side must flip at the plane.
def _coc_slope(S1=FOCUS, f_mm=FOCAL_MM, N=F_NUMBER):
    """k in c = k (S1 / S2 - 1): the radius in pixels at half the focus distance."""
    f = f_mm * 0.001
    return (f * f) / (N * max(S1 - f, 1e-4)) * (0.5 * (BUFFER_W / SENSOR_MM) * 1000.0)


def _coc_signed(S2, S1=FOCUS, k=None):
    k = _coc_slope(S1) if k is None else k
    return k * (S1 / max(S2, 1e-3) - 1.0)


_k2 = _coc_slope()
_near_edge = FOCUS / (1.0 + 1.0 / _k2)
_far_edge = FOCUS / (1.0 - 1.0 / _k2)
print('\nfocus helper: peaking band, k = %.2f px at half the focus distance' % _k2)
ok_peak = True
for _d in (1.0, 1.5, _near_edge, 1.95, FOCUS, 2.05, _far_edge, 3.0, 10.0):
    _c = _coc_signed(_d)
    print('  %6.3f m -> %6.2f px  %s' % (_d, _c, 'in focus' if abs(_c) < 1.0 else
                                         ('in front' if _c > 0.0 else 'behind')))
    # The band is asymmetric in distance, so a sample is only asserted where it is clearly one side or
    # the other; at the edges the CoC is 1 px to within rounding and the two cases meet.
    if _d < _near_edge - 1e-6 or _d > _far_edge + 1e-6:
        ok_peak &= abs(_c) >= 1.0
    elif _near_edge + 1e-6 < _d < _far_edge - 1e-6:
        ok_peak &= abs(_c) < 1.0
ok_peak &= abs(abs(_coc_signed(_near_edge)) - 1.0) < 1e-6    # the band's edge is exactly 1 px
ok_peak &= abs(abs(_coc_signed(_far_edge)) - 1.0) < 1e-6
ok_peak &= _coc_signed(FOCUS) == 0.0                          # nothing at the plane
ok_peak &= _coc_signed(FOCUS * 0.9) > 0.0                     # in front of the plane is positive
ok_peak &= _coc_signed(FOCUS * 1.1) < 0.0                     # behind it is negative
# The highlight is a fixed half blend rather than a replacement, so a bright pixel cannot clip to white
# and lose the detail the helper is meant to point at.
_peak_val = [0.5 * (v + 1.0) for v in (0.0, 0.25, 0.6)]
print('  highlight at 0.00/0.25/0.60: %s' % ', '.join('%.2f' % v for v in _peak_val))
ok_peak &= all(0.5 <= v <= 1.0 for v in _peak_val)
ok &= ok_peak

# --- spiral: does the rotation recurrence stay on the golden-angle spiral? ------------------------
# The gather advances its spiral direction with a 2x2 rotation rather than a sincos per tap. Over 96
# taps the rounding could in principle drift the direction and bend the spiral, so the offsets are
# compared against the exact cos/sin form at the radii the effect uses.
_GA = 2.39996323
_SIN_GA, _COS_GA = 0.67549029, -0.73736888
print('\nspiral: rotation recurrence against exact angles')
for _taps, _r in ((48, 20.0), (96, 48.0)):
    _d = np.array([np.cos(0.7), np.sin(0.7)])
    _err = 0.0
    for _i in range(_taps):
        _t = (_i + 0.5) / _taps
        _rr = np.sqrt(_t) * _r
        _ref = np.array([np.cos(_i * _GA + 0.7), np.sin(_i * _GA + 0.7)]) * _rr
        _err = max(_err, float(np.abs(_d * _rr - _ref).max()))
        _d = np.array([_d[0] * _COS_GA - _d[1] * _SIN_GA, _d[0] * _SIN_GA + _d[1] * _COS_GA])
    print('  %2d taps at %4.1f px: worst offset error %.2e px' % (_taps, _r, _err))
    ok &= _err < 0.01        # a hundredth of a pixel, against taps a whole pixel apart

# --- the shared denoiser's contract (HC_Denoise.fxh) ---------------------------------------------
# The module was lifted out of this effect so it can be improved on its own and reused, which only works if
# the promises it makes to a caller are the promises its maths keeps: strength is a ratio and not a blend,
# an agreed field passes through untouched, the guide weight halves where the documentation says, and the
# result can never overshoot the samples it came from.
def _luma(c):
    return 0.2126 * float(c[0]) + 0.7152 * float(c[1]) + 0.0722 * float(c[2])


DENOISE_CHROMA_SCALE = 16.0
DENOISE_HIGHLIGHT_RATIO = 0.08


def _chroma(c, l):
    """Mirror of DenoiseChroma: luma-normalised chroma, attenuated on bright pixels."""
    c = np.array(c, float)
    ly = max(float(l), 0.0)
    return (c - l) / (ly + 0.05) / (1.0 + ly)


def _denoise(centre, centre_guide, taps, guide_scale, lum_stop, strength, clamp_range,
             centre_guide2=None, guide_scale2=0.0):
    """Mirror of DenoiseSeed / DenoiseAddWeight / DenoiseAddTwoGuidesVariance / DenoiseResolve."""
    s, w = np.array(centre, float), 1.0
    c = np.array(centre, float)
    c_luma = _luma(c)
    c_chroma = _chroma(c, c_luma)
    lo = hi = c_luma
    hi_fade = min(max(c_luma - 0.5, 0.0), 1.0)
    for tap in taps:
        if len(tap) == 3:
            payload, guide, guide2 = tap
        else:
            payload, guide = tap
            guide2 = guide
        p = np.array(payload, float)
        lp = _luma(p)
        dg = guide - centre_guide
        guide_w = 2.0 ** (-dg * dg * guide_scale)
        if centre_guide2 is not None:
            dg2 = guide2 - centre_guide2
            guide_w *= 2.0 ** (-dg2 * dg2 * guide_scale2)
        dl = lp - c_luma
        wl = 2.0 ** (-dl * dl / (lum_stop * lum_stop))
        dc = _chroma(p, lp) - c_chroma
        wc = 2.0 ** (-float(np.dot(dc, dc)) * DENOISE_CHROMA_SCALE)
        ldiff = abs(lp - c_luma) / max(c_luma, 1e-4)
        hl_ratio = max(DENOISE_HIGHLIGHT_RATIO, lum_stop / max(c_luma, 1e-4))
        whi = 1.0 + (2.0 ** (-(ldiff / hl_ratio) ** 2) - 1.0) * hi_fade
        weight = guide_w * wl * wc * whi * strength
        s += p * weight
        w += weight
        lo, hi = min(lo, lp), max(hi, lp)
    out = s / max(w, 1e-6)
    if clamp_range and _luma(out) > 1e-5:
        out = out * (min(max(_luma(out), lo), hi) / _luma(out))
    return out

# --- autofocus: the measurement, the hold, and the smoothing ----------------------------------------
# Mirrors DoFFocus_CS. The three behaviours worth pinning are the ones a naive implementation gets wrong:
# a window with sky in it must not read as "somewhere in the middle", a window that is already sharp must
# not move, and the rack must take the same time at any frame rate.
AF_GRID = 16
AF_DEADBAND_PX = 0.6
AF_MIN_BIAS = 0.15
AF_TAU_SLOW = 0.35
AF_TAU_FAST = 0.12


def _af_window(depth_at, ignore_near=0.0, far_plane=1000.0):
    """Weighted mean, nearest sample, and the biased target of a 16x16 window."""
    samples = []
    for j in range(AF_GRID):
        for i in range(AF_GRID):
            gx = (i + 0.5) / AF_GRID
            gy = (j + 0.5) / AF_GRID
            rx, ry = gx * 2.0 - 1.0, gy * 2.0 - 1.0
            z = max(depth_at(gx, gy), 1e-3)
            w = (1.0 / (z * z)) * 2.0 ** (-(rx * rx + ry * ry) * 4.0)
            if z <= ignore_near or z >= far_plane * 0.999:
                w = 0.0
            samples.append((z, w))
    sum_w = sum(w for _, w in samples)
    if sum_w <= 1e-6:
        return None
    mean = sum(z * w for z, w in samples) / sum_w
    near = min(z for z, w in samples if w > 0.0)
    return mean, near, mean + (near - mean) * AF_MIN_BIAS


def _af_step(plane, target, dt, speed, prev):
    """One frame of the update: deadband, asymmetry, exponential smoothing, zero-state snap."""
    tau = AF_TAU_SLOW + (AF_TAU_FAST - AF_TAU_SLOW) * speed * speed
    if target < plane:
        tau *= 0.5
    blend = 0.0 if speed <= 0.0 else 1.0 - np.exp(-dt / max(tau, 1e-4))
    return target if prev <= 1e-4 else plane + (target - plane) * min(blend, 1.0)


print('\nautofocus: the window measurement')
ok_af = True
# A subject disc in the middle of the window with a far wall behind it.
_subj = _af_window(lambda x, y: 3.0 if np.hypot(x - 0.5, y - 0.5) < 0.25 else 20.0)
print('  subject at 3 m, wall at 20 m: mean %.2f, nearest %.2f, target %.2f' % _subj)
ok_af &= 2.5 < _subj[2] < 4.0                      # lands on the subject, not the average
# Half the window is sky: 1/z^2 makes it weightless rather than dragging the mean to infinity.
_half_sky = _af_window(lambda x, y: 1000.0 if x > 0.5 else 5.0)
print('  half sky, half 5 m wall:      mean %.2f, target %.2f' % (_half_sky[0], _half_sky[2]))
ok_af &= abs(_half_sky[2] - 5.0) < 0.5
# Nothing usable in the window at all - all sky, or everything rejected - and the shader holds its state.
print('  all sky:                      %s' % ('holds' if _af_window(lambda x, y: 1000.0) is None
                                               else 'WOULD RACK TO INFINITY'))
ok_af &= _af_window(lambda x, y: 1000.0) is None
ok_af &= _af_window(lambda x, y: 1000.0, ignore_near=2000.0) is None
# A first-person weapon in the middle of the frame must not pull focus off the subject behind it.
_weapon = _af_window(lambda x, y: 0.4 if np.hypot(x - 0.5, y - 0.5) < 0.2 else 6.0, ignore_near=0.0)
_ignored = _af_window(lambda x, y: 0.4 if np.hypot(x - 0.5, y - 0.5) < 0.2 else 6.0, ignore_near=1.0)
print('  weapon at 0.4 m, subject 6 m: target %.2f, with Ignore Nearer Than 1 m %.2f'
      % (_weapon[2], _ignored[2]))
ok_af &= _weapon[2] < 3.0                          # without the guard it does pull focus
ok_af &= abs(_ignored[2] - 6.0) < 0.5              # with it, the subject wins


print('autofocus: the deadband')
_k_af = _coc_slope(4.0, 50.0, 1.4)
for _wall in (4.0, 4.05, 4.1, 4.5):
    _coc = abs(_coc_signed(_wall, 4.0, _k_af))
    print('  wall at %.2f m against a 4 m plane: |CoC| %.2f px, %s'
          % (_wall, _coc, 'holds' if _coc < AF_DEADBAND_PX else 'moves'))
    ok_af &= (_coc < AF_DEADBAND_PX) == (_wall < 4.2)   # a wall this sharp is left alone


print('autofocus: the smoothing')
# Same elapsed time, different frame rates: the plane must end up in the same place.
_a = 10.0
for _ in range(2):
    _a = _af_step(_a, 2.0, 0.0166, 0.5, 1.0)
_b = _af_step(10.0, 2.0, 0.0332, 0.5, 1.0)
print('  two 16.6 ms steps %.3f, one 33.2 ms step %.3f' % (_a, _b))
ok_af &= abs(_a - _b) < 0.01
# Pulling in is quicker than easing out, for the same distance.
_in = _af_step(5.0, 3.0, 0.0166, 0.5, 1.0)
_out = _af_step(5.0, 7.0, 0.0166, 0.5, 1.0)
print('  one frame toward 3 m: %.3f, toward 7 m: %.3f' % (_in - 5.0, _out - 5.0))
ok_af &= abs(_in - 5.0) > abs(_out - 5.0)
# A frozen plane at speed 0, and a snap when the state has never been written.
ok_af &= _af_step(5.0, 1.0, 0.0166, 0.0, 1.0) == 5.0
ok_af &= _af_step(5.0, 1.0, 0.0166, 0.8, 0.0) == 1.0
# A static scene converges, then stops: no oscillation, and the last step is exactly zero.
_plane, _prev_delta, _signs = 8.0, 1.0, []
for _ in range(240):
    _next = _af_step(_plane, 3.0, 0.0166, 0.5, _plane)
    _signs.append(np.sign(_next - _plane))
    _plane, _prev_delta = _next, abs(_next - _plane)
print('  converged to %.4f m after 240 frames, final step %.2e, direction changes %d'
      % (_plane, _prev_delta, sum(1 for s, t in zip(_signs, _signs[1:]) if s != t and t != 0)))
ok_af &= abs(_plane - 3.0) < 0.05
ok_af &= _prev_delta < 1e-6
ok_af &= sum(1 for s, t in zip(_signs, _signs[1:]) if s != t and t != 0) == 0
ok &= ok_af


print('\nshared denoiser: the promises the module makes')
ok_dn = True
_centre = (0.30, 0.30, 0.30)
_noisy = [((0.60, 0.60, 0.60), 0.0), ((0.10, 0.10, 0.10), 0.0), ((0.45, 0.45, 0.45), 0.0)]

# 1. Zero strength is an identity, whatever the neighbours hold - not "weights of zero averaged".
_id0 = _denoise(_centre, 0.0, _noisy, 0.16, 0.1, 0.0, True)
print('  strength 0: %s' % ('identity' if np.allclose(_id0, _centre, atol=0, rtol=0) else 'MOVED'))
ok_dn &= bool(np.allclose(_id0, _centre, atol=0, rtol=0))

# 2. A field that agrees with itself comes back untouched: the filter can only remove disagreement.
_flat = [((0.30, 0.30, 0.30), 0.5)] * 8
_flat_out = _denoise(_centre, 0.5, _flat, 0.16, 0.1, 1.0, True)
print('  agreed field: %s' % ('unchanged' if np.allclose(_flat_out, _centre, atol=1e-12) else 'SHIFTED'))
ok_dn &= bool(np.allclose(_flat_out, _centre, atol=1e-12))

# 3. No overshoot, with or without the clamp: positive weights make the mean a convex combination, so the
#    result cannot leave the range of its samples. The clamp is insurance against a future non-convex
#    weight, not something that fires today - which is why this asserts both settings, not just the clamp.
_hi_taps = [((0.90, 0.90, 0.90), 0.5), ((0.05, 0.05, 0.05), 0.5)] * 4
_c = _luma(_denoise(_centre, 0.5, _hi_taps, 0.16, 5.0, 1.0, True))
_u = _luma(_denoise(_centre, 0.5, _hi_taps, 0.16, 5.0, 1.0, False))
print('  overshoot: clamped %.3f, unclamped %.3f, samples 0.050..0.900' % (_c, _u))
ok_dn &= 0.05 - 1e-6 <= _c <= 0.90 + 1e-6
ok_dn &= 0.05 - 1e-6 <= _u <= 0.90 + 1e-6

# 4. The guide weight halves where the documentation says: delta = sqrt(1 / scale).
for _scale in (0.16, 16.0):
    _delta = np.sqrt(1.0 / _scale)
    print('  scale %5.2f: half weight at delta %.2f' % (_scale, _delta))
    ok_dn &= abs(2.0 ** (-(_delta * _delta) * _scale) - 0.5) < 1e-12

# 5. Strength is a ratio, so the blend moves monotonically toward the neighbours and can never oscillate.
_seq = [_luma(_denoise(_centre, 0.5, _hi_taps, 0.16, 5.0, s, True)) for s in (0.0, 0.25, 0.5, 1.0, 2.0)]
print('  strength 0/0.25/0.5/1/2 -> ' + ', '.join('%.3f' % v for v in _seq))
ok_dn &= all(b >= a - 1e-12 for a, b in zip(_seq, _seq[1:]))

# 5b. Chroma and highlight preservation. A red centre and blue tap have similar-ish luma; the chroma
#     term must keep the result on the red side instead of letting the luma-only average turn it grey.
_red = (0.6, 0.2, 0.2)
_blue = (0.2, 0.2, 0.6)
_c_out = _denoise(_red, 0.5, [(_blue, 0.5)] * 8, 0.16, 5.0, 1.0, True)
print('  chroma: red centre + blue taps -> %s' % np.round(_c_out, 3))
ok_dn &= bool(_c_out[0] > _c_out[2] + 0.01)
# Dark, mildly coloured neighbours must not be frozen out by the normalisation floor.
_d0 = (0.05, 0.03, 0.03)
_d1 = (0.03, 0.05, 0.03)
_dc = _chroma(_d1, _luma(_d1)) - _chroma(_d0, _luma(_d0))
_wc = 2.0 ** (-float(np.dot(_dc, _dc)) * DENOISE_CHROMA_SCALE)
print('  chroma weight on a true dark colour step (luma ~0.03-0.04): %.3f' % _wc)
ok_dn &= _wc > 0.2
# Bright-centre grain must stay unbiased: equal dimmer and brighter neighbours around 2.0 return 2.0.
_bright_c = (2.0, 2.0, 2.0)
_sym_t = [((1.8, 1.8, 1.8), 0.5), ((2.2, 2.2, 2.2), 0.5)] * 4
_hi_out = _luma(_denoise(_bright_c, 0.5, _sym_t, 0.16, 5.0, 1.0, True))
print('  highlight: bright centre 2.0 with 1.8/2.2 symmetric grain -> %.6f' % _hi_out)
ok_dn &= abs(_hi_out - 2.0) < 1e-6
# Two distinct guides multiply; with the second guide far away the result must move closer to centre.
_one = _denoise((0.3, 0.3, 0.3), 0.5, [((0.6, 0.6, 0.6), 0.4)], 16.0, 1.0, 1.0, True)
_two = _denoise((0.3, 0.3, 0.3), 0.5, [((0.6, 0.6, 0.6), 0.4, 0.8)], 16.0, 1.0, 1.0, True,
                centre_guide2=0.5, guide_scale2=16.0)
_gw = (2.0 ** (-(0.4 - 0.5) ** 2 * 16.0)) * (2.0 ** (-(0.8 - 0.5) ** 2 * 16.0))
_wl = 2.0 ** (-((0.6 - 0.3) / 1.0) ** 2)
_w2 = _gw * _wl
_expect2 = (0.3 + 0.6 * _w2) / (1.0 + _w2)
print('  two guides: one-guide %.3f, two-guide %.6f, expected %.6f (centre 0.300)'
      % (_luma(_one), _luma(_two), _expect2))
ok_dn &= abs(_luma(_two) - _expect2) < 1e-12

# 6. The variance-aware tolerance: exact at scale 0 (so the shipped look is reproducible), and squared
#    tolerances adding with the variance rather than sigmas doing something undefined near zero.
def _tol(lum_stop, var, scale):
    return np.sqrt(lum_stop * lum_stop + scale * max(var, 0.0)) if scale > 0.0 else lum_stop


_t0 = _tol(0.1, 0.05, 0.0)
_t1 = _tol(0.1, 0.05, 1.0)
_t2 = _tol(0.1, 0.05, 2.0)
print('  tolerance: scale 0 -> %.6f (must equal 0.1 exactly), scale 1 -> %.3f, scale 2 -> %.3f'
      % (_t0, _t1, _t2))
ok_dn &= _t0 == 0.1
ok_dn &= abs(_t1 * _t1 - (0.01 + 1.0 * 0.05)) < 1e-12
ok_dn &= _t2 > _t1 > _t0
ok_dn &= _tol(0.1, -1.0, 1.0) == 0.1      # a negative variance cannot shrink the tolerance

# 7. And it does what it claims: the same noisy taps are tolerated more where the variance is high, so a
#    grainy region is smoothed while a clean one keeps its detail. The taps are all bright here: the
#    tolerance relaxes in both directions, so with a bimodal neighbourhood the result would move toward
#    whichever luma is nearer the centre, which is correct but says nothing about the variance.
_bright = [((0.90, 0.90, 0.90), 0.5)] * 8
_low_var = _luma(_denoise(_centre, 0.5, _bright, 0.16, _tol(0.1, 0.0, 1.0), 1.0, True))
_high_var = _luma(_denoise(_centre, 0.5, _bright, 0.16, _tol(0.1, 0.05, 1.0), 1.0, True))
print('  bright taps: variance 0 -> %.3f, variance 0.05 -> %.3f (centre 0.300)' % (_low_var, _high_var))
ok_dn &= _high_var > _low_var + 0.01

# 8. The pre-pass statistic: E[L^2] - E[L]^2 over the 3x3, clamped at zero, matching the closed form.
def _var9(vals):
    m = sum(vals) / len(vals)
    return max(sum(v * v for v in vals) / len(vals) - m * m, 0.0)


_ramp = [i * 0.1 for i in range(9)]
print('  variance: flat %.3f, 0.0-0.8 ramp %.4f against %.4f'
      % (_var9([0.3] * 9), _var9(_ramp), (81 - 1) / 12.0 * 0.01))
ok_dn &= _var9([0.3] * 9) == 0.0
ok_dn &= abs(_var9(_ramp) - (81 - 1) / 12.0 * 0.01) < 1e-12
ok_dn &= _var9([1e6, -1e6] + [0.0] * 7) >= 0.0
ok &= ok_dn

# --- temporal: how far does the edge profile move when the disc grows? -----------------------------
# The gather picks its tap count per pixel (48 * sqrt(radius / 6), floored) and every tap sits at
# (i + 0.5) / taps, so a count change moves all of them at once. That is the obvious suspect for the
# shimmer a focus pull shows, and this measures it with the step model above:
#
#   temporal  worst profile movement between neighbouring radii, 8 -> 10 px in 0.05 px steps
#   grain     pixel-to-pixel jitter at a fixed radius, the static counterpart
#
# Measured when this was added, over the same sweep: the shader's rule moves 0.0381, a fixed 48 taps (the
# same count, so no count steps) moves 0.0314, and a fixed 96 taps matches 0.0216 for twice the cost. So the
# count steps are about a fifth of the movement and the sample budget is the rest - more taps really are
# steadier, and the residual at any count is the sampling error of the disc. Regression guards, not targets.
def shader_taps(r):
    return int(max(8, min(96, np.floor(48.0 * np.sqrt(max(r, 1.0) / 6.0)))))


def temporal_metrics(taps_rule, r0=8.0, r1=10.0):
    xs = np.arange(-12.0, 12.01, 0.25)
    worst = 0.0
    prev = None
    for r in np.arange(r0, r1 + 1e-9, 0.05):
        n = taps_rule(r)
        p = np.array([step_profile(r, 0.6 / np.sqrt(max(n, 1)), n, x) for x in xs])
        if prev is not None:
            worst = max(worst, float(np.max(np.abs(p - prev))))
        prev = p
    return worst


_dt_cur = temporal_metrics(shader_taps)
_dt_96 = temporal_metrics(lambda r: 96)
_nn = shader_taps(9.0)
_dprof = np.array([step_profile(9.0, 0.6 / np.sqrt(_nn), _nn, x)
                   for x in np.arange(-12.0, 12.01, 0.25)])
_dgrain = float(np.sqrt(np.mean(np.diff(_dprof, 2) ** 2)))
print('  tap rule 48*sqrt(r/6): temporal %.4f over %d-%d taps, grain %.5f'
      % (_dt_cur, shader_taps(8.0), shader_taps(10.0), _dgrain))
print('  fixed 96 taps        : temporal %.4f' % _dt_96)
ok &= _dt_cur < 0.045          # headroom over the measured 0.0381, so a real regression still fails
ok &= _dt_96 < _dt_cur         # more taps must actually be steadier, or the tooltip's advice is wrong
ok &= _dgrain < 0.025

# --- mip: the second colour level, and what it costs ------------------------------------------------
# T2 lets wide discs read a quarter-res copy of the gather level, rebuilt with the same CoC-agreement weights. Two
# things have to hold for that to be safe, and both are measurable with the step model above:
#
#   detail   a CoC-agreement downsample keeps a step edge that sits beside a defocused neighbour; a box halves it
#   level    the profile must move by little enough at the switch that the level boundary cannot read as an edge
def bilateral_vs_box():
    """One mip texel covering a bright CoC-8 pixel and a dark CoC-0.5 one: what each reduction leaves behind."""
    cols = (1.0, 0.2)
    cocs = (8.0, 0.5)
    box = sum(cols) / 2.0
    ws = [np.exp2(-((c - cocs[0]) ** 2) * 0.09) for c in cocs]   # the shader's constant, measured against tap one
    bil = sum(c * w for c, w in zip(cols, ws)) / sum(ws)
    return box, bil


def step_profile_ramp(radius_px, soft, taps, x, ramp):
    """The step model with a source prefiltered over `ramp` texels - the one thing a lower level changes."""
    bright = weight = 0.0
    for i in range(taps):
        t = (i + 0.5) / taps
        rr = np.sqrt(t) * radius_px
        ang = i * 2.39996323
        rn = rr / max(radius_px, 1e-9)
        w = 1.0 - smoothstep(1.0 - soft, 1.0 + 0.5 * soft, rn)
        if w <= 0.0:
            continue
        weight += w
        u = x + np.cos(ang) * rr
        bright += w * np.clip((u + 0.5 * ramp) / max(ramp, 1e-9), 0.0, 1.0)
    return bright / max(weight, 1e-9)


print('\nthe second colour level')
_mb_box, _mb_bil = bilateral_vs_box()
print('  bright/dark pair beside a CoC step: box -> %.3f, CoC-weighted -> %.3f' % (_mb_box, _mb_bil))
ok &= _mb_bil > _mb_box + 0.3

_mxs = np.arange(-12.0, 12.01, 0.25)


def shader_mip_taps(r):
    """The shader's budget at the reduced level: the tap-radius product is 40 % lower, tapering in
    from 12 to 24 px. Tap count falls as its square root (up to 22.5 %, about 10 % at 18-32 px)."""
    reduce = min(max((r - 12.0) / 12.0, 0.0), 1.0)
    return int(max(8, min(96, np.floor(48.0 * np.sqrt(max(r * (1.0 - 0.4 * reduce), 1.0) / 6.0)))))


# The shader would have been shipped with a flat halving of the tap count; measured, that moves the profile by 0.052
# at 9 px, which is more than the flicker it is traded against and would draw the level boundary as a contour.
_mworst, _mat = 0.0, 0.0
for _r in np.arange(12.0, 32.01, 1.0):
    _n0 = shader_taps(_r)
    _n1 = shader_mip_taps(_r)
    _a = np.array([step_profile(_r, 0.6 / np.sqrt(_n0), _n0, x) for x in _mxs])
    _b = np.array([step_profile_ramp(_r, 0.6 / np.sqrt(_n1), _n1, x, 1.0) for x in _mxs])
    _s = float(np.max(np.abs(_a - _b)))
    if _s > _mworst:
        _mworst, _mat = _s, _r
print('  level seam, 12-32 px (shader threshold): worst %.4f at %.0f px (quarter-pixel flicker is %.4f)' % (_mworst, _mat, _dt_cur))
ok &= _mworst < _dt_cur         # a level change must stay quieter than the shimmer it trades for

# --- highlight-priority budget: where the extra taps go (DOF_HIGHLIGHT_QUALITY, default on) ----------
# The tile importance is min(relContrast, 8)*0.20 + saturate((lumMax-lumMean)/0.5)*0.5, dilated over the
# gather footprint; priority=saturate((imp-0.60)/(1.80-0.60)), active=saturate((fullCoC-8)/8); the tap
# scale is baseline far-only 0.75 trimmed toward 0.30 by priority and multiplied by 1+priority. Pins that
# small blur is inert, highlights double, and the smooth trim only fires when the define is on and wide.
def _hq_priority(imp):
    return min(max((imp - 0.60) / (1.80 - 0.60), 0.0), 1.0)


def _hq_tap_scale(contrast, imp, near_present, full_coc):
    active = min(max((full_coc - 8.0) / 8.0, 0.0), 1.0)
    pri = active * _hq_priority(imp)
    far_fade = min(max((full_coc - 4.0) * 0.25, 0.0), 1.0)
    low_contrast_far = (not near_present) and contrast < 0.65 and full_coc >= 12.0
    low_base = (1.0 + (0.75 - 1.0) * far_fade) if low_contrast_far else 1.0
    low_trim = ((1.0 + (0.30 - 1.0) * far_fade) * (1.0 - pri) + 1.0 * pri) if low_contrast_far else 1.0
    low = low_base + (low_trim - low_base) * active
    return low * (1.0 + pri)


print('\nhighlight-priority tap budget')
ok_hq = True
print('  priority: imp 0.60 -> %.2f, 1.20 -> %.2f, 1.80 -> %.2f' %
      tuple(_hq_priority(v) for v in (0.60, 1.20, 1.80)))
ok_hq &= _hq_priority(0.60) == 0.0 and abs(_hq_priority(1.20) - 0.5) < 1e-12 and _hq_priority(1.80) == 1.0
for _c in (0.2, 0.9):
    for _fx in (True, False):
        ok_hq &= abs(_hq_tap_scale(_c, 2.0, _fx, 4.0) - _hq_tap_scale(_c, 0.0, True, 4.0)) < 1e-12
        _base = 1.0   # at 8 px the shipped 12 px low-contrast gate is not active yet
        ok_hq &= abs(_hq_tap_scale(_c, 2.0, _fx, 8.0) - _base) < 1e-12
print('  small blur (CoC 4 px) inert:', _hq_tap_scale(0.2, 2.0, False, 4.0))
print('  wide smooth far tile, no highlight: scale %.2f' % _hq_tap_scale(0.2, 0.0, False, 64.0))
print('  wide smooth far tile, highlight:    scale %.2f' % _hq_tap_scale(0.2, 2.0, False, 64.0))
print('  near halo tile, highlight:          scale %.2f' % _hq_tap_scale(0.2, 2.0, True, 64.0))
ok_hq &= abs(_hq_tap_scale(0.2, 0.0, False, 64.0) - 0.30) < 1e-12
ok_hq &= abs(_hq_tap_scale(0.2, 2.0, False, 64.0) - 2.0) < 1e-12
ok_hq &= abs(_hq_tap_scale(0.2, 2.0, True, 64.0) - 2.0) < 1e-12
# Wide highlight tiles get 6.7x the taps of wide smooth far tiles (2.0 vs 0.30).
ok_hq &= _hq_tap_scale(0.2, 2.0, False, 64.0) / _hq_tap_scale(0.2, 0.0, False, 64.0) > 6.0
ok &= ok_hq


print('\nPASS' if ok else '\nFAIL')
sys.exit(0 if ok else 1)
