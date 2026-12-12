#!/usr/bin/env python3
"""lens_check.py - check HC_LensVignette.fx against closed forms and published lens tests.

Mirrors the effect's three pieces: the sensor fit, the cos^4 natural falloff, and the pupil integral behind
the mechanical stage. The reference numbers are the corner figures independent lens tests report (collected
in the brief, now `_dev/archive/notes/`) and the closed-form area of two intersecting circles.

No GPU needed. What this cannot check is whether the result looks right in a frame - the white-field and
stop-contour debug views in the effect are for that.
"""
import sys
import numpy as np

SENSOR_W, SENSOR_H = 36.0, 24.0        # full frame, millimetres
TAPS = 32                              # LENS_TAPS in the shader
GOLDEN = 2.39996323                    # golden angle, the spiral the integral uses

ok = True


# --- sensor: a frame is a crop of the sensor, not a stretch of it --------------------------------
def sensor_half(aspect):
    h = SENSOR_W * 0.5 / aspect if aspect >= SENSOR_W / SENSOR_H else SENSOR_H * 0.5
    return np.array([h * aspect, h])


def corner_mm(aspect):
    return float(np.linalg.norm(sensor_half(aspect)))


print('sensor fit: the render window inside 36x24 mm')
ok_sensor = True
for aspect, label in ((1.5, '3:2'), (16 / 9, '16:9'), (21 / 9, '21:9'), (4 / 3, '4:3')):
    w, h = sensor_half(aspect)
    c = corner_mm(aspect)
    print('  %-5s half %5.2f x %5.2f mm   corner %.3f mm' % (label, w, h, c))
    ok_sensor &= w <= SENSOR_W * 0.5 + 1e-9 and h <= SENSOR_H * 0.5 + 1e-9
    ok_sensor &= c <= np.hypot(SENSOR_W, SENSOR_H) * 0.5 + 1e-9
ok_sensor &= abs(corner_mm(1.5) - 21.6333) < 1e-3      # 3:2 fills the sensor exactly
ok &= ok_sensor


# --- natural falloff: cos^4 against the published corner numbers --------------------------------
def cos4(r_mm, f_mm, retro=1.0):
    t = r_mm * retro / f_mm
    c = 1.0 / (1.0 + t * t)
    return c * c


PUBLISHED_COS4 = ((20, 0.2124), (24, 0.3044), (28, 0.3921), (35, 0.5236), (50, 0.7095),
                  (58, 0.7707), (85, 0.8820), (135, 0.9506), (200, 0.9770))
r_corner = corner_mm(1.5)
print('\nnatural falloff at the 3:2 corner (%.3f mm)' % r_corner)
ok_cos = True
for f, expect in PUBLISHED_COS4:
    got = cos4(r_corner, f)
    print('  %4d mm   cos^4 %.4f   (published %.4f)   %+5.2f EV' % (f, got, expect, np.log2(got)))
    ok_cos &= abs(got - expect) < 6e-4
ok_cos &= cos4(0.0, 50.0) == 1.0                        # nothing on axis
ok_cos &= cos4(r_corner, 20.0, 0.75) > cos4(r_corner, 20.0)   # retrofocus flattens, never steepens
ok &= ok_cos


# --- mechanical: two intersecting circles, and the stop at which the clip is gone ----------------
def vesica(rap, rb, d):
    """Area common to two circles, as a fraction of the aperture circle's own area."""
    rap, rb, d = float(rap), float(rb), float(d)
    if rap <= 0.0:
        return 1.0
    if d >= rap + rb:
        return 0.0
    if d <= abs(rb - rap):
        return min(1.0, (min(rap, rb) / rap) ** 2)
    x1 = (d * d + rap * rap - rb * rb) / (2.0 * d * rap)
    x2 = (d * d + rb * rb - rap * rap) / (2.0 * d * rb)
    prod = (-d + rap + rb) * (d + rap - rb) * (d - rap + rb) * (d + rap + rb)
    area = (rap * rap * np.arccos(np.clip(x1, -1.0, 1.0))
            + rb * rb * np.arccos(np.clip(x2, -1.0, 1.0))
            - 0.5 * np.sqrt(max(prod, 0.0)))
    return min(1.0, max(0.0, float(area) / (np.pi * rap * rap)))


PUBLISHED_MECH = ((1.4, 1.000, 0.585), (2.0, 0.700, 0.704), (2.8, 0.500, 0.828),
                  (4.0, 0.350, 0.963), (5.6, 0.250, 1.000))
print('\nmechanical transmission at the corner: wide open f/1.4, barrel 1.15 pupil radii, offset 0.85')
ok_mech = True
for n, expect_rap, expect_t in PUBLISHED_MECH:
    rap = 1.4 / n
    t = vesica(rap, 1.15, 0.85)
    print('  f/%-4.1f Rap %.3f   T %.3f   (published %.3f)   %+5.2f EV'
          % (n, rap, t, expect_t, np.log2(max(t, 1e-9))))
    ok_mech &= abs(rap - expect_rap) < 6e-4
    ok_mech &= abs(t - expect_t) < 5e-3
ok_mech &= vesica(0.2, 1.15, 0.85) == 1.0     # pupil inside the barrel: the plateau
ok_mech &= vesica(1.0, 1.0, 2.5) == 0.0       # no overlap at all
ok_mech &= vesica(1.0, 0.5, 0.0) == 0.25      # barrel smaller than the pupil, concentric
ok &= ok_mech

# --- the integral the shader actually runs, against the closed form ------------------------------
# The shader does not integrate a circle: it integrates the module's pupil mask twice and takes the ratio,
# so blades, curvature, apodisation and the cat's-eye clip all come along. For a round pupil that must land
# on the vesica area above, and this also measures what the 32-tap spiral costs - the reason LENS_TAPS is
# 32 rather than 8.
def integral_ratio(u, taps=TAPS, rot=0.0):
    """Mirror of MechanicalTransmission for a round pupil with a hard mask, offset in pupil radii."""
    d = np.array([np.cos(rot), np.sin(rot)])
    clipped = 0.0
    for i in range(taps):
        p = d * np.sqrt((i + 0.5) / taps)
        d = np.array([d[0] * np.cos(GOLDEN) - d[1] * np.sin(GOLDEN),
                      d[0] * np.sin(GOLDEN) + d[1] * np.cos(GOLDEN)])
        clipped += 1.0 if np.hypot(*(p - np.array([1.0, 0.0]) * u)) <= 1.0 else 0.0
    return clipped / taps


print('\nthe %d-tap integral against the closed form (64 rotations)' % TAPS)
ok_int = True
for u in (0.0, 0.2, 0.5, 0.85, 0.95):
    errs = [abs(integral_ratio(u, rot=2.0 * np.pi * k / 64) - vesica(1.0, 1.0, u)) for k in range(64)]
    mean, worst = float(np.mean(errs)), float(np.max(errs))
    print('  u %.2f   closed %.3f   mean error %.3f   worst %.3f'
          % (u, vesica(1.0, 1.0, u), mean, worst))
    ok_int &= mean < 0.03
    ok_int &= worst < 0.08
ok_int &= integral_ratio(0.0) == 1.0            # no offset, no loss, exactly
_e8 = float(np.mean([abs(integral_ratio(0.85, taps=8, rot=2.0 * np.pi * k / 64) - vesica(1.0, 1.0, 0.85))
                     for k in range(64)]))
print('  at 8 taps the mean error would be %.3f, which is why the define is 32' % _e8)
ok_int &= _e8 > 0.02                            # 8 taps is measurably worse, so the check has teeth
ok &= ok_int


# --- the module's cat's-eye offset, and what stopping down does to it -----------------------------
# PupilShape offsets the clip by u = min(0.85 * catEye * ap^2, 0.90) with ap = ApertureSize / 0.35, so the
# bite grows with the square of the pupil. That is the mechanism that makes stopping down remove it, and at
# the default size it reproduces the brief's 0.85 offset at the corner with catEye = 1.
def module_u(cat_eye, size=0.35):
    return min(0.85 * cat_eye * (size / 0.35) ** 2, 0.90)


print('\nmodule offset for the same geometry')
ok_mod = True
for cat, size, expect in ((1.0, 0.35, 0.85), (0.5, 0.35, 0.425), (1.0, 0.50, 0.90), (1.0, 0.20, 0.277)):
    got = module_u(cat, size)
    print('  catEye %.2f  size %.2f  ->  u %.3f  (expected %.3f)' % (cat, size, got, expect))
    ok_mod &= abs(got - expect) < 2e-3
ok_mod &= module_u(1.0, 0.6) == 0.90            # clamped short of a sliver
ok &= ok_mod


# --- the cat's-eye angle's unit: degrees in, degrees out ----------------------------------------
# PupilShape converts its angle with radians(), so CatEyeAtField has to hand it degrees. Passing radians
# applies the conversion twice, which squeezes a 360 degree sweep into about six: the clip stops following
# the corner and looks pinned to one direction. This is the bug the shared helper fixes, so it is pinned.
print("\ncat's-eye angle: the unit contract")
D = np.array([-180.0, -90.0, 0.0, 90.0, 180.0])
correct = np.radians(D)                     # degrees in, converted once by PupilShape
broken = np.radians(np.radians(D))          # radians passed where degrees are expected
print('  correct sweep %.0f deg, double-converted sweep %.0f deg'
      % (np.degrees(np.ptp(correct)), np.degrees(np.ptp(broken))))
ok_ang = np.degrees(np.ptp(correct)) > 300.0
ok_ang &= np.degrees(np.ptp(broken)) < 7.0
ok_ang &= abs(np.degrees(np.arctan2(0.0, -1.0)) - 180.0) < 1e-9     # the helper's own range


def crescent(uv, aspect=16 / 9, taps=256, cat=1.0):
    """Centroid of the surviving pupil at a screen point, using the correct unit end to end."""
    field = (np.array(uv) - 0.5) * np.array([aspect, 1.0])
    corner = np.array([aspect, 1.0]) * 0.5
    fr = min(np.linalg.norm(field) / np.linalg.norm(corner), 1.0)
    start = 0.35
    amt = cat * max(0.0, (fr - start) / (1.0 - start)) ** 1.5
    ang = np.radians(np.degrees(np.arctan2(field[1], field[0])))     # the contract, round tripped
    u = module_u(amt)
    mx = my = mw = 0.0
    for i in range(taps):
        p = np.array([np.cos(i * GOLDEN), np.sin(i * GOLDEN)]) * np.sqrt((i + 0.5) / taps)
        w = 1.0 if np.hypot(*(p - np.array([np.cos(ang), np.sin(ang)]) * u)) <= 1.0 else 0.0
        mx += p[0] * w
        my += p[1] * w
        mw += w
    return np.array([mx, my]) / max(mw, 1e-9), field, amt


print('  crescent faces outward at every corner')
for uv in ((0.5, 0.5), (0.25, 0.5), (0.1, 0.1), (0.9, 0.9), (0.85, 0.2)):
    c, field, amt = crescent(uv)
    outward = float(np.dot(c, field) / max(np.linalg.norm(field), 1e-9))
    print('    uv %-10s amt %.2f   outward %+.2f   |centroid| %.2f'
          % (str(uv), amt, outward, np.linalg.norm(c)))
    if amt > 0.01:
        ok_ang &= outward > 0.0            # clipped: the surviving area leans away from the centre
    else:
        ok_ang &= np.linalg.norm(c) < 0.05  # no clip: round, centroid at the middle
ok &= ok_ang


# --- the whole thing: no NaN, inert when told to be ---------------------------------------------
print('\nwhole chain')
ok_end = True
for n in (0.95, 1.4, 2.0, 2.8, 5.6, 11.0, 32.0):
    for size in (0.005, 0.35, 0.6):
        u = module_u(1.0, size)
        t = vesica(min(1.0, 1.4 / n), 1.15, u)
        t *= cos4(r_corner, 20.0)
        ok_end &= np.isfinite(t) and 0.0 <= t <= 1.0
        if n == 2.8 and size == 0.35:
            print('  f/2.8, size 0.35, 20 mm corner: T %.3f (%.2f EV)'
                  % (t, np.log2(t) if t > 0 else -99))
ok_end &= vesica(1.0, 1.15, 0.0) * cos4(0.0, 20.0) == 1.0        # centre, wide open, on axis
ok_end &= cos4(r_corner, 50.0) < 1.0 and vesica(0.25, 1.15, 0.85) == 1.0
ok &= ok_end

print('\nPASS' if ok else '\nFAIL')
sys.exit(0 if ok else 1)

