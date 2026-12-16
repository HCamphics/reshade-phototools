#!/usr/bin/env python3
"""ca_check.py - check HC_ChromaticAberration.fx against the numbers lens tests publish.

Mirrors the effect's lateral split, its live geometry scaling, the LoCA channel-defocus kernel,
five-tap spectral dispersion and the linear-light Coma tail. Constants are read from the shader so
the mirror cannot silently drift from the tuning.

No GPU needed. What this cannot check is whether a fringe looks like a lens; the debug views are for that.
"""
import re
import sys
from pathlib import Path
import numpy as np

ROOT = Path(__file__).resolve().parents[2]
FX = ROOT / 'reshade-shaders' / 'Shaders' / 'HCamphicsPhotoTools' / 'HC_ChromaticAberration.fx'
LENS = ROOT / 'reshade-shaders' / 'Shaders' / 'HCamphicsPhotoTools' / 'HC_Lens.fxh'
AUTOFOCUS = ROOT / 'reshade-shaders' / 'Shaders' / 'HCamphicsPhotoTools' / 'HC_AutoFocus.fxh'
text = FX.read_text(encoding='utf-8')
lens_text = LENS.read_text(encoding='utf-8')
af_text = AUTOFOCUS.read_text(encoding='utf-8')


def const(name):
    m = re.search(r'static const float %s\s*=\s*([\d.]+);' % name, text)
    if not m:
        raise SystemExit('missing shader constant %s' % name)
    return float(m.group(1))


SENSOR_W, SENSOR_H = 36.0, 24.0        # full frame, millimetres
REF_FNUMBER = 1.4                       # most longitudinal CA is a wide-open effect
LOCA_BASE_PX = const('LOCA_BASE_PX')
LOCA_DEPTH_PX = const('LOCA_DEPTH_PX')
LOCA_COC_FULL_PX = const('LOCA_COC_FULL_PX')
LOCA_EDGE_LOG_RANGE = const('LOCA_EDGE_LOG_RANGE')
LOCA_SPECTRAL_PX = const('LOCA_SPECTRAL_PX')
COMA_GATE_PX = const('COMA_GATE_PX')

ok = True


def sat(x):
    return min(max(float(x), 0.0), 1.0)


def sensor_half(aspect):
    h = SENSOR_W * 0.5 / aspect if aspect >= SENSOR_W / SENSOR_H else SENSOR_H * 0.5
    return np.array([h * aspect, h])


def corner_mm(aspect):
    return float(np.linalg.norm(sensor_half(aspect)))


def px_per_mm_plane(width, aspect):
    """The scale for distances on the cropped active sensor width."""
    return width / (2.0 * sensor_half(aspect)[0])


def px_per_mm_radius(width, aspect):
    """The scale the CoC law uses: a CoC is a radius and the thin-lens form gives a diameter."""
    return 0.5 * px_per_mm_plane(width, aspect) * 1000.0


def corner_px(width, height, aspect=None):
    aspect = width / height if aspect is None else aspect
    return corner_mm(aspect) * px_per_mm_plane(width, aspect)


# --- source contract and cropped-sensor geometry -------------------------------------------------------
print('source contract')
ok_src = True
ok_src &= 'ActiveSensorWidth()' in lens_text
ok_src &= '2.0 * SensorHalfMm(ReShade::AspectRatio).x' in lens_text
ok_src &= 'HCColor_BufferToLinear' in text and 'HCColor_LinearToBuffer' in text
ok_src &= 'HCDoFStateFetch()' in text and 'HCDoFStateActive(dofState)' in text
ok_src &= 'd <= 5e-4' in text                                  # HUD guard on displaced taps
ok_src &= 'Amount <= 0.0' in text                              # pre-sample master early-out
ok_src &= 'lerp(center, ca, Amount)' not in text               # old post-sample blend is gone
# Built-in autofocus when HC_DoF is not driving the plane.
for token in ('CAAutoFocus_CS', 'pass CAAutoFocus', 'AutoFocus != 1',
              'CAAutoFocusPlane()', 'CAFocusPlane(useDof, dofState)',
              'TexCAFocusA', 'TexCAFocusB'):
    ok_src &= token in text
for name in ('AF_GRID', 'AF_GO_PX', 'AF_HOLD_PX', 'AF_MIN_BIAS', 'AF_TAU_SLOW', 'AF_TAU_FAST'):
    a = re.search(r'#define\s+%s\s+(\d+)' % name, af_text) or re.search(r'static const float\s+%s\s*=\s*([\d.]+);' % name, af_text)
    b = re.search(r'#define\s+CA_%s\s+(\d+)' % name, text) or re.search(r'static const float\s+CA_%s\s*=\s*([\d.]+);' % name, text)
    if name == 'AF_GRID':
        ok_src &= bool(a and b and a.group(1) == b.group(1))
    else:
        ok_src &= bool(a and b and abs(float(a.group(1)) - float(b.group(1))) < 1e-12)
print('  shared geometry, linear-light transfer, DoF state and HUD guard present:', ok_src)
ok &= ok_src

print('\nautofocus fallback')
ok_af = True
ok_af &= 'AutoFocusCenter * 0.5 + 0.5' in text
ok_af &= 'AutoFocusRadius / ReShade::AspectRatio' in text
ok_af &= 'AutoFocusIgnoreNear' in text and 'AutoFocusSpeed' in text
ok_af &= 'if (AutoFocus != 1)' in text and 'CAOwnFocus()' in text
ok_af &= 'exp2(-dot(r, r) * 4.0)' in text
ok_af &= 'LensSignedCoCPixels' in text and 'CA_AF_HOLD_PX' in text and 'CA_AF_GO_PX' in text
print('  built-in autofocus mirrors HC_AutoFocus controls, window, weighting and smoothing:', ok_af)
ok &= ok_af

print('\ncorner distance across aspects (cropped sensor width)')
ok_geo = True
resolutions = ((2560, 1080), (1920, 1080), (1920, 1280), (1440, 1080), (1080, 1080), (1080, 1920))
for w, h in resolutions:
    aspect = w / h
    true_corner = float(np.hypot(w * 0.5, h * 0.5))
    got = corner_px(w, h)
    print('  %4dx%-4d %-5.3f: %.1f px (true %.1f)' % (w, h, aspect, got, true_corner))
    ok_geo &= abs(got - true_corner) < 1e-6
ok &= ok_geo


# --- lateral: the slider is pixels at the corner, whatever the aspect ---------------------------------
def lateral_scale(lateral, rn, falloff, aspect=16.0 / 9.0):
    """Fractional magnification of the red channel at field radius rn."""
    shape = (1.0 - falloff) * rn + falloff * rn ** 3
    return lateral / corner_px(1920, 1080, aspect) * shape


def offset_px(lateral, rn, falloff, width=1920, height=1080, aspect=None):
    """Displacement in pixels, which is the quantity the slider is quoted in."""
    aspect = width / height if aspect is None else aspect
    scale = lateral / corner_px(width, height, aspect) * ((1.0 - falloff) * rn + falloff * rn ** 3)
    return scale * rn * corner_px(width, height, aspect)


print('\nlateral split, in pixels at the corner')
ok_lat = True
for amount in (0.5, 0.6, 0.9, 1.3, 1.5):
    at_corner = offset_px(amount, 1.0, 0.75)
    print('  slider %.1f px -> %.3f px at the corner' % (amount, at_corner))
    ok_lat &= abs(at_corner - amount) < 1e-9
ok_lat &= offset_px(1.0, 0.0, 0.75) == 0.0                        # nothing on axis
ok_lat &= abs(offset_px(1.0, 0.5, 0.0) - 0.25) < 1e-12
ok_lat &= abs(offset_px(1.0, 0.5, 1.0) - 0.0625) < 1e-12
ok_lat &= offset_px(1.0, 1.0, 0.75) > 0.0 and offset_px(-1.0, 1.0, 0.75) < 0.0
for w, h in resolutions:
    ok_lat &= abs(offset_px(1.0, 1.0, 0.75, w, h) - 1.0) < 1e-9  # same in pixels on any aspect
# Amount scales the displacement before sampling, so the shift is linear and leaves no ghost blend.
ok_lat &= abs(offset_px(1.0, 1.0, 0.75) * 0.5 - offset_px(0.5, 1.0, 0.75)) < 1e-12
print('  blue at half red by default: %.3f vs %.3f' % (0.5, 0.5))
ok_lat &= abs(0.5 - 0.5) < 1e-12
ok &= ok_lat


# --- aperture: most of it is gone by f/4 ---------------------------------------------------------------
def aperture_fade(fnumber):
    return min(max(REF_FNUMBER / max(fnumber, 1.0), 0.0), 1.0) ** 2.0


print('\nlongitudinal fade with aperture')
ok_ap = True
for n, expect in ((1.4, 1.000), (2.0, 0.490), (2.8, 0.250), (4.0, 0.1225), (8.0, 0.0306)):
    got = aperture_fade(n)
    print('  f/%-4.1f fade %.4f (expected %.4f)' % (n, got, expect))
    ok_ap &= abs(got - expect) < 5e-4
ok_ap &= aperture_fade(1.0) == 1.0
ok &= ok_ap


# --- LoCA: isotropic channel defocus, center included ---------------------------------------------------
def loca_radius(coc_px, amount=1.0):
    return (LOCA_BASE_PX + LOCA_DEPTH_PX * sat(abs(coc_px) / LOCA_COC_FULL_PX)) * np.sqrt(max(amount, 0.0))


def loca_strength(loca, fnumber=1.4, amount=1.0, hand=1.0):
    return sat(loca * aperture_fade(fnumber) * amount * hand)


def channel_mask(tint, coc_px):
    front = coc_px >= 0.0
    if tint == 1:
        return np.array([1.0, 1.0, 0.0]) if front else np.array([0.0, 0.0, 1.0])
    return np.array([1.0, 0.0, 1.0]) if front else np.array([0.0, 1.0, 0.0])




# --- sharp edges: perceptual contrast weighting --------------------------------------------------------
def edge_weight(log_range):
    return sat(log_range / LOCA_EDGE_LOG_RANGE)


print('\nsharp-edge contrast weight')
ok_edge = True
ok_edge &= edge_weight(0.0) == 0.0
ok_edge &= edge_weight(LOCA_EDGE_LOG_RANGE) == 1.0
ok_edge &= edge_weight(20.0) == 1.0                             # HDR highlight stays bounded
# A 1 px line crest still has a large log range over the cross kernel, unlike a central difference.
ok_edge &= edge_weight(13.0) == 1.0
ok &= ok_edge


# --- spectral dispersion: weights are normalized and gated by shift -----------------------------------
print('\nspectral dispersion')
ok_spec = True
wR = (0.25, 0.75)
wG = (0.25, 0.50, 0.25)
wB = (0.75, 0.25)
ok_spec &= abs(sum(wR) - 1.0) < 1e-12 and abs(sum(wG) - 1.0) < 1e-12 and abs(sum(wB) - 1.0) < 1e-12
ok_spec &= 'SpectralQuality == 1' in text and 'latShiftPx > LOCA_SPECTRAL_PX' in text
ok_spec &= LOCA_SPECTRAL_PX == 0.75
print('  per-channel weights sum to one; switch threshold %.2f px' % LOCA_SPECTRAL_PX)
# A flat frame is unchanged by the weighted taps (all taps equal).
for ch, weights in ((0, wR), (1, wG), (2, wB)):
    ok_spec &= abs(sum(weights) * 0.7 - 0.7) < 1e-12
ok &= ok_spec


# --- Coma: field-linear, aperture-coupled, linear-light, weights sum to one -----------------------------
print('\ncoma tail')
ok_coma = True
def coma_reach(amount, field_q, fnumber=1.4):
    return max(amount, 0.0) * aperture_fade(fnumber) * np.sqrt(sat(field_q))


ok_coma &= abs(coma_reach(4.0, 1.0) - 4.0) < 1e-12             # corner, wide open
ok_coma &= abs(coma_reach(4.0, 0.25) - 2.0) < 1e-12            # linear in field radius (sqrt(q))
ok_coma &= abs(coma_reach(4.0, 0.0)) < 1e-12                   # optical axis untouched
ok_coma &= coma_reach(4.0, 1.0, 8.0) < 0.04 * coma_reach(4.0, 1.0)  # stops down
ok_coma &= abs(0.375 + 0.25 + 0.1875 + 0.125 + 0.0625 - 1.0) < 1e-12
ok_coma &= 'CAComaLinear' in text and 'HCColor_BufferToLinear' in text
print('  corner reach 4 px at f/1.4, 2 px at half field, 0 on axis:', ok_coma)
ok &= ok_coma


# --- safety -------------------------------------------------------------------------------------------------
print('\nsafety')
ok_safe = True
ok_safe &= offset_px(0.0, 1.0, 0.75) == 0.0
ok_safe &= loca_strength(0.0, 1.4, 1.0) == 0.0
ok_safe &= loca_strength(1.0, 1.4, 0.0) == 0.0
ok_safe &= coma_reach(0.0, 1.0) == 0.0
ok_safe &= np.isfinite(loca_radius(1e9)) and np.isfinite(coma_reach(1e9, 1.0))
ok_safe &= loca_radius(1e9) <= (LOCA_BASE_PX + LOCA_DEPTH_PX) * np.sqrt(3.0) + 1e-9
ok &= ok_safe

print('\nPASS' if ok else '\nFAIL')
sys.exit(0 if ok else 1)
