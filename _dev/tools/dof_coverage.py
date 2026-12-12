"""Port of DoFGather_CS's coverage maths, to see where a foreground halo ends.

Builds a half-plane foreground edge over a sharp background, draws the same spiral, and prints the near layer's
coverage against distance from the edge for the two formulas: the shipped blend (v * aNearC * nearValid) and the
geometric one (nearWCov / wAllNear). A halo should reach approximately its own blur radius past the silhouette.

Run:  python3 _dev/tools/dof_coverage.py
"""

import math

GOLDEN = 2.399963229728653


def coverage(dist, near_coc, taps=48, near_rmax=None):
    """One pixel `dist` px from a vertical edge; foreground on the left, background sharp on the right."""
    r_max = float(near_coc)
    if near_rmax is None:
        near_rmax = r_max

    w_all = w_all_near = w_near = w_near_cov = w_used = 0.0

    for i in range(taps):
        t = (i + 0.5) / taps
        rr = math.sqrt(t) * r_max
        ang = i * GOLDEN
        # where this tap lands relative to the edge
        px = dist + rr * math.cos(ang)
        srad = r_max if px < 0.0 else 0.0

        occl = min(max((srad - rr) * 0.5 + 0.5, 0.0), 1.0)
        area_w = 1.0 / max(srad * srad, 1.0)
        ap = 1.0                                    # uniform pupil, no highlight or LoCA weighting

        in_near = rr <= near_rmax
        if in_near:
            w_all_near += ap
        w_all += ap * area_w
        w_base = ap * area_w
        wc = w_base * occl
        w_used += wc
        if srad < 0.0 or srad == 0.0:               # background tap: no near contribution
            continue
        w_near += wc
        if in_near:
            w_near_cov += ap * occl

    v = min(w_used / max(w_all, 1e-6), 1.0)
    a_near_c = w_near / max(w_used, 1e-6)
    near_valid = min(w_near * 4.0, 1.0)
    return v * a_near_c * near_valid, min(w_near_cov / max(w_all_near, 1e-6), 1.0)


print('near CoC 12 px, 48 taps: coverage of a foreground halo against distance from the edge')
print('(negative is inside the foreground, positive is over the background)')
print()
print(f"{'dist':>6} {'shipped':>9} {'geometric':>10}")
for d in (-6, -3, -1, 0, 1, 2, 3, 4, 6, 8, 10, 12, 16):
    old, new = coverage(d, 12.0)
    print(f'{d:>6} {old:>9.3f} {new:>10.3f}')


# --- the 0.5-4 px handover -------------------------------------------------------------------------
# The bridge owns a pixel until the gather can blur at least as much as the CoC asks for. If the handover happens
# before the gather's radius covers a half-resolution texel, the pixel is owned by a layer that cannot blur it - a
# dead band. Reach here is what the pixel actually gets, in full-resolution px: the bridge's tap spacing while it
# owns the pixel, the CoC itself once the gather does.
def reach(coc, offset, divisor, bridge_div):
    near_side = min(max((coc - offset) / divisor, 0.0), 1.0)
    uncovered = 1.0 - near_side * 1.0          # aNear = 1 at full coverage
    small = min(max((coc - 0.5) / bridge_div, 0.0), 1.0)
    # The bridge's reach is its tap spacing, 0.5 + coc * 0.5, not that spacing times its blend weight:
    # `small` says how much of the box is mixed in, not how far the box spreads.
    bridge = max(coc, 0.5)
    del small
    return uncovered * bridge + (1.0 - uncovered) * coc, uncovered


print()
print('blur reach in px against CoC, before and after the handover change')
print(f"{'coc':>5} {'old reach':>10} {'new reach':>10}")
for coc in (0.25, 0.5, 1.0, 1.5, 2.0, 2.5, 3.0, 3.5, 4.0, 5.0, 6.0, 8.0):
    old, _ = reach(coc, 0.5, 1.5, 1.5)      # saturate((coc - 0.5) / 1.5)
    new, _ = reach(coc, 1.5, 2.5, 3.0)      # saturate((coc - 1.5) / 2.5)
    print(f'{coc:>5.2f} {old:>10.2f} {new:>10.2f}')


# --- the upsample's normalisation trap -------------------------------------------------------------
# UpSampleLayers divides by the summed weights, so a weight that is merely *small* still normalises to a full
# layer. A pixel with a tenth of a pixel of defocus, ringed by gather texels eighteen pixels out of focus, is the
# case that matters: the far layer has to be scaled down after the normalise, not by the weight.
print()
print('far layer alpha on a nearly sharp pixel, four blurred neighbours (tc = 18 px)')
print(f"{'own coc':>8} {'weight':>8} {'normalised':>11} {'with scale':>11}")
import math as _m
for coc in (0.0, 0.01, 0.1, 0.5, 1.0, 2.0):
    w = min(1.0, _m.sqrt(coc / 18.0))
    ws = 4.0 * w
    normalised = 0.0 if ws < 1e-30 else 1.0          # fs / wsF, all four equal
    scaled = normalised * min(1.0, coc * 2.0)
    print(f'{coc:>8.2f} {w:>8.4f} {normalised:>11.3f} {scaled:>11.3f}')
