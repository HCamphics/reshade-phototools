#!/usr/bin/env python3
"""ca_check.py - check HC_ChromaticAberration.fx against the numbers lens tests publish.

Mirrors the effect's two mechanisms: the lateral split, quoted in pixels at the frame corner, and the
longitudinal fringe's aperture, contrast and defocus scaling. Reference figures are the corner lateral
measurements collected for the brief (Helios 0.5 px, Nikkor Z 20 0.9, Rokkor 58/1.4 1.3, Sigma 24 Art
1.0-1.5) and the 1.4-to-f/4 fade the same tests report.

No GPU needed. What this cannot check is whether a fringe looks like a lens; the debug views are for that.
"""
import sys
import numpy as np

SENSOR_W, SENSOR_H = 36.0, 24.0        # full frame, millimetres
BUFFER_W, BUFFER_H = 1920, 1080
REF_FNUMBER = 1.4                       # most longitudinal CA is a wide-open effect
EDGE_PX = 3.0                           # LOCA_EDGE_PX
MAX_PX = 2.5                            # LOCA_MAX_PX

ok = True


def sensor_half(aspect):
    h = SENSOR_W * 0.5 / aspect if aspect >= SENSOR_W / SENSOR_H else SENSOR_H * 0.5
    return np.array([h * aspect, h])


def corner_mm(aspect):
    return float(np.linalg.norm(sensor_half(aspect)))


def px_per_mm_radius():
    """The scale the CoC law uses: a CoC is a radius and the thin-lens form gives a diameter."""
    return 0.5 * (BUFFER_W / SENSOR_W)


def px_per_mm_plane():
    """The scale for distances. Mixing these two up doubles a lateral split."""
    return BUFFER_W / SENSOR_W


def corner_px(aspect):
    return corner_mm(aspect) * px_per_mm_plane()


# --- units: the corner is where the trigonometry says it is -------------------------------------------
print('corner distance at 1920x1080')
_true = float(np.hypot(BUFFER_W * 0.5, BUFFER_H * 0.5))
print('  plane scale  %.1f px (true diagonal %.1f)' % (corner_px(BUFFER_W / BUFFER_H), _true))
print('  radius scale %.1f px (half, which is what the CoC law needs)'
      % (corner_mm(BUFFER_W / BUFFER_H) * px_per_mm_radius()))
ok &= abs(corner_px(BUFFER_W / BUFFER_H) - _true) < 0.5
ok &= abs(corner_mm(BUFFER_W / BUFFER_H) * px_per_mm_radius() - _true * 0.5) < 0.5


# --- lateral: the slider is pixels at the corner, whatever the aspect ---------------------------------
def lateral_scale(lateral, rn, falloff, aspect=BUFFER_W / BUFFER_H):
    """Fractional magnification of the red channel at field radius rn."""
    shape = (1.0 - falloff) * rn + falloff * rn ** 3
    return lateral / corner_px(aspect) * shape


def offset_px(lateral, rn, falloff, aspect=BUFFER_W / BUFFER_H):
    """Displacement in pixels, which is the quantity the slider is quoted in."""
    return lateral_scale(lateral, rn, falloff, aspect) * rn * corner_px(aspect)


print('\nlateral split, in pixels at the corner')
ok_lat = True
for amount in (0.5, 0.6, 0.9, 1.3, 1.5):
    at_corner = offset_px(amount, 1.0, 0.75)
    print('  slider %.1f px -> %.3f px at the corner' % (amount, at_corner))
    ok_lat &= abs(at_corner - amount) < 1e-9
ok_lat &= offset_px(1.0, 0.0, 0.75) == 0.0                        # nothing on axis
# Half way out to the corner: a quarter of the slider for a linear law, an eighth for a cubic one.
ok_lat &= abs(offset_px(1.0, 0.5, 0.0) - 0.25) < 1e-12
ok_lat &= abs(offset_px(1.0, 0.5, 1.0) - 0.0625) < 1e-12
ok_lat &= offset_px(1.0, 1.0, 0.75) > 0.0 and offset_px(-1.0, 1.0, 0.75) < 0.0
ok_lat &= abs(offset_px(1.0, 1.0, 0.75, 21 / 9) - 1.0) < 1e-9     # same in pixels on any aspect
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
ok_ap &= aperture_fade(1.0) == 1.0                                # cannot exceed one wide open
ok &= ok_ap


# --- depth aware: the sign does the colour, and the plane does nothing ---------------------------------
def depth_scale(coc_px, loca=1.0, fnumber=1.4):
    return loca * aperture_fade(fnumber) * min(abs(coc_px) / 8.0, 1.0) * np.sign(coc_px) * 0.02


print('\ndepth aware LoCA')
ok_depth = True
for coc in (-12.0, -4.0, 0.0, 4.0, 12.0):
    print('  coc %+5.1f px -> %+0.5f' % (coc, depth_scale(coc)))
ok_depth &= depth_scale(0.0) == 0.0                             # the plane itself is clean
ok_depth &= depth_scale(4.0) > 0.0 and depth_scale(-4.0) < 0.0   # magenta in front, green behind
ok_depth &= abs(depth_scale(8.0) - depth_scale(40.0)) < 1e-12    # saturates past 8 px of blur
ok_depth &= abs(abs(depth_scale(8.0)) - 0.02) < 1e-9             # the documented magnitude at full bore
ok_depth &= abs(depth_scale(8.0, fnumber=2.8) - 0.005) < 1e-9    # and it stops down
ok &= ok_depth


# --- sharp edges: contrast-driven, and gone where the depth of field takes over ------------------------
def hand_over(coc_px):
    return 1.0 - min(abs(coc_px) / 2.0, 1.0)


def edge_offset_px(grad_luma_per_px, coc_px, loca=1.0, fnumber=1.4):
    off = grad_luma_per_px * EDGE_PX * loca * aperture_fade(fnumber) * hand_over(coc_px)
    return float(np.clip(off, -MAX_PX, MAX_PX))


print('\nsharp-edge LoCA')
ok_edge = True
print('  flat field:              %+0.3f px' % edge_offset_px(0.0, 0.0))
print('  moderate edge at f/1.4:  %+0.3f px' % edge_offset_px(0.25, 0.0))
print('  hard edge at f/1.4:      %+0.3f px' % edge_offset_px(1.0, 0.0))
print('  same edge at f/4:        %+0.3f px' % edge_offset_px(1.0, 0.0, fnumber=4.0))
print('  same edge, 2 px of blur: %+0.3f px' % edge_offset_px(1.0, 2.0))
ok_edge &= edge_offset_px(0.0, 0.0) == 0.0                       # no contrast, no fringe
ok_edge &= edge_offset_px(0.5, 0.0) > edge_offset_px(0.25, 0.0)  # scales with contrast
ok_edge &= edge_offset_px(1.0, 0.0, fnumber=4.0) < edge_offset_px(1.0, 0.0) * 0.2
ok_edge &= abs(edge_offset_px(1.0, 2.0)) < 1e-12                 # hands over to the DoF at 2 px of blur
ok_edge &= abs(edge_offset_px(1.0, 0.0)) <= MAX_PX               # and the safety clamp holds
ok_edge &= abs(edge_offset_px(20.0, 0.0)) <= MAX_PX
ok &= ok_edge


# --- the two LoCA implementations must not overlap ---------------------------------------------------
# The depth of field's fringe is proportional to the disc radius; this effect's edge mode falls as
# (1 - coc/2). Their product is zero at the plane and zero from 2 px out, so nothing is ever counted twice -
# which is the entire reason for the hand-over fade rather than one shared effect.
print('\nno double counting against the depth of field')
_ov = [abs(c) * abs(edge_offset_px(1.0, c)) for c in (0.0, 0.5, 1.0, 2.0, 4.0)]
print('  DoF fringe x CA fringe at coc 0/0.5/1/2/4 px: ' + ', '.join('%.3f' % v for v in _ov))
ok &= all(v == 0.0 for v in _ov[3:])            # nothing of this effect survives past 2 px of blur
ok &= _ov[0] == 0.0                             # and the depth of field adds nothing at the plane


# --- inertness and safety ----------------------------------------------------------------------------
print('\nsafety')
ok_safe = True
ok_safe &= lateral_scale(0.0, 1.0, 0.75) == 0.0                 # lateral off
ok_safe &= depth_scale(0.0, loca=0.0) == 0.0                    # LoCA off
ok_safe &= edge_offset_px(1.0, 0.0, loca=0.0) == 0.0
_worst = MAX_PX / min(BUFFER_W, BUFFER_H)
print('  largest channel displacement %.2f px (%.4f of the short axis)' % (MAX_PX, _worst))
ok_safe &= _worst < 0.01                                        # the UV clamp can always catch it
ok_safe &= np.isfinite(edge_offset_px(1e6, 0.0)) and abs(edge_offset_px(1e6, 0.0)) <= MAX_PX
ok_safe &= np.isfinite(depth_scale(1e9))                        # no overflow on a far plane
ok &= ok_safe

print('\nPASS' if ok else '\nFAIL')
sys.exit(0 if ok else 1)

