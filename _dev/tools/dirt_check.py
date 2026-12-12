"""Port of HC_LensDirt.fxh to measure what the bake actually produces."""
#!/usr/bin/env python3
"""dirt_check.py - bake the lens dirt in NumPy and check the two properties the shader depends on.

Mirrors HC_LensDirt.fxh (the same hash, the same layers, the same composition), because a numeric mirror is the only
way to see what a 1024x1024 GPU bake produces without a GPU.

Two things are checked, and both have been wrong before:

  * periodicity. HC_DirtField is sampled with WRAP and the pupil field tiles it up to 4x, so a generator that is not
    exactly periodic draws a seam at every tile edge. The test is T(u) == T(u + 1), not T(edge) == T(other edge) -
    those are different points a few micro-units apart and the second reads as a false failure.
  * calibration. The map is a transmission: 1.0 is clean glass. If the mean drifts far from where it was tuned, every
    preset that had dirt on changes look.

Usage
    python3 _dev/tools/dirt_check.py            # report + exit 1 if a property fails
    python3 _dev/tools/dirt_check.py --seed 42
"""
import argparse

import numpy as np

# The hash is uint32 arithmetic that is *meant* to wrap - that is what a GPU does - so numpy's overflow warnings are
# noise about the thing being modelled correctly.
np.seterr(over='ignore')

PUPIL = 1024



def H(v):
    v = (v * np.uint32(747796405) + np.uint32(2891336453)).astype(np.uint32)
    v = ((v >> ((v >> np.uint32(28)) + np.uint32(4))) ^ v) * np.uint32(277803737)
    return ((v >> np.uint32(22)) ^ v).astype(np.uint32)


def hash4(ix, iy, salt):
    ux = np.asarray(ix).astype(np.uint32)
    uy = np.asarray(iy).astype(np.uint32)
    h0 = H(ux * np.uint32(1597334673) ^ uy * np.uint32(3812015801) ^ np.uint32(salt))
    h1 = H(h0 ^ np.uint32(0x9E3779B9))
    h2 = H(h1 ^ np.uint32(0x85EBCA6B))
    h3 = H(h2 ^ np.uint32(0xC2B2AE35))
    inv = 1.0 / 4294967295.0
    return [h.astype(np.float64) * inv for h in (h0, h1, h2, h3)]


def wrap(c, n):
    return np.mod(np.asarray(c).astype(np.int64), n)


def value_noise(u, v, n, salt):
    p, q = u * n, v * n
    i0, j0 = wrap(np.floor(p), n), wrap(np.floor(q), n)
    i1, j1 = wrap(np.floor(p) + 1, n), wrap(np.floor(q) + 1, n)
    fx, fy = p - np.floor(p), q - np.floor(q)
    fx = fx * fx * (3 - 2 * fx)
    fy = fy * fy * (3 - 2 * fy)
    a, b = hash4(i0, j0, salt)[0], hash4(i1, j0, salt)[0]
    c, d = hash4(i0, j1, salt)[0], hash4(i1, j1, salt)[0]
    return (a + (b - a) * fx) * (1 - fy) + (c + (d - c) * fx) * fy


def specks(u, v, gridN, prob, rMin, rRatio, strMin, strMax, blur, dens, salt):
    p, q = u * gridN, v * gridN
    ci, cj = np.floor(p).astype(np.int64), np.floor(q).astype(np.int64)
    f = np.stack([p - ci, q - cj], -1)
    tpc = PUPIL / gridN
    cov = np.zeros_like(u)
    for dy in (-1, 0, 1):
        for dx in (-1, 0, 1):
            ni, nj = wrap(ci + dx, gridN), wrap(cj + dy, gridN)
            rA = hash4(ni, nj, salt)
            live = rA[0] < prob * dens
            if not live.any():
                continue
            rB = hash4(ni, nj, salt + 101)
            center = np.stack([dx + 0.15 + 0.70 * rA[1], dy + 0.15 + 0.70 * rA[2]], -1)
            rel = f - center
            dist = np.hypot(rel[..., 0] * tpc, rel[..., 1] * tpc)
            rad = rMin * np.power(rRatio, rA[3])
            st = strMin + (strMax - strMin) * rB[0]
            ang = np.arctan2(rel[..., 1], rel[..., 0])
            edge = rad * (1.0 + blur * np.cos(3.0 * ang + 6.2831853 * rB[2]))
            ramp = np.maximum(0.35 * rad, 0.6)
            blob = st * np.clip((edge - dist) / ramp + 0.5, 0, 1) * live
            cov = 1.0 - (1.0 - cov) * (1.0 - blob)
    return cov


def smudges(u, v, dens, salt):
    g = 4
    p, q = u * g, v * g
    ci, cj = np.floor(p).astype(np.int64), np.floor(q).astype(np.int64)
    f = np.stack([p - ci, q - cj], -1)
    tpc = PUPIL / g
    cov = np.zeros_like(u)
    for dy in (-1, 0, 1):
        for dx in (-1, 0, 1):
            ni, nj = wrap(ci + dx, g), wrap(cj + dy, g)
            rA = hash4(ni, nj, salt)
            live = rA[0] < 0.28 * dens
            if not live.any():
                continue
            rB = hash4(ni, nj, salt + 211)
            dpx = (f - np.stack([dx + 0.20 + 0.60 * rA[1], dy + 0.20 + 0.60 * rA[2]], -1)) * tpc
            ca, sa = np.cos(6.2831853 * rB[2]), np.sin(6.2831853 * rB[2])
            rdx = ca * dpx[..., 0] - sa * dpx[..., 1]
            rdy = (sa * dpx[..., 0] + ca * dpx[..., 1]) * 1.45
            dist = np.hypot(rdx, rdy)
            env = np.clip(1.0 - dist / (90.0 + 150.0 * rA[3]), 0, 1)
            env = env * env * (3 - 2 * env)
            ridge = np.where(rB[3] > 0.5,
                             0.65 + 0.35 * np.cos(0.55 * dist + 3.5 * np.sin(0.03 * dpx[..., 0] + 0.02 * dpx[..., 1])),
                             1.0)
            cov = 1.0 - (1.0 - cov) * (1.0 - env * (0.03 + 0.05 * rB[0]) * (0.6 + 0.4 * ridge) * live)
    return cov


def spots(u, v, salt):
    g = 6
    p, q = u * g, v * g
    ci, cj = np.floor(p).astype(np.int64), np.floor(q).astype(np.int64)
    f = np.stack([p - ci, q - cj], -1)
    tpc = PUPIL / g
    cov = np.zeros_like(u)
    for dy in (-1, 0, 1):
        for dx in (-1, 0, 1):
            ni, nj = wrap(ci + dx, g), wrap(cj + dy, g)
            rA = hash4(ni, nj, salt)
            live = rA[0] < 0.10
            if not live.any():
                continue
            rB = hash4(ni, nj, salt + 331)
            dpx = (f - np.stack([dx + 0.25 + 0.50 * rA[1], dy + 0.25 + 0.50 * rA[2]], -1)) * tpc
            dist = np.hypot(dpx[..., 0], dpx[..., 1])
            rad = 14.0 + 24.0 * rA[3]
            rim = np.exp(-0.5 * ((dist - rad) / 1.8) ** 2)
            fill = np.clip((rad - dist) / 2.0, 0, 1) * 0.02
            cov = 1.0 - (1.0 - cov) * (1.0 - (rim * (0.08 + 0.14 * rB[0]) + fill) * live)
    return cov


def seg_dist(u, v, p0, p1):
    mid = 0.5 * (p0 + p1)
    du = (u - mid[0]) - np.round(u - mid[0])
    dv = (v - mid[1]) - np.round(v - mid[1])
    a = p0 - mid
    ab = p1 - p0
    h = np.clip(((du - a[0]) * ab[0] + (dv - a[1]) * ab[1]) / max(float(ab @ ab), 1e-10), 0, 1)
    return np.hypot(du - (a[0] + ab[0] * h), dv - (a[1] + ab[1] * h)), h


def fibers(u, v, amount, salt):
    cov = np.zeros_like(u)
    for i in range(int(round(9.0 * min(max(amount, 0), 1)))):
        rA = hash4(i, 1, salt)
        rB = hash4(i, 2, salt)
        p0 = np.array([rA[0], rA[1]])
        ang = 6.2831853 * rA[2]
        ln = 0.08 + 0.20 * rA[3]
        d = np.array([np.cos(ang), np.sin(ang)])
        p2 = p0 + ln * d
        p1 = 0.5 * (p0 + p2) + (rB[0] - 0.5) * 0.8 * ln * np.array([-d[1], d[0]])
        best = np.full_like(u, 1e9)
        bestT = np.zeros_like(u)
        for k in range(4):
            t0, t1 = k * 0.25, k * 0.25 + 0.25
            q0 = (1 - t0) ** 2 * p0 + 2 * (1 - t0) * t0 * p1 + t0 ** 2 * p2
            q1 = (1 - t1) ** 2 * p0 + 2 * (1 - t1) * t1 * p1 + t1 ** 2 * p2
            dd, h = seg_dist(u, v, q0, q1)
            better = dd < best
            best = np.where(better, dd, best)
            bestT = np.where(better, t0 + (t1 - t0) * h, bestT)
        dpx = best * PUPIL
        wpx = 0.4 + 0.4 * rB[1]
        taper = (0.25 + 0.30 * rB[2]) * (0.35 + 0.65 * np.sin(3.14159265 * bestT))
        cov = 1.0 - (1.0 - cov) * (1.0 - taper * np.clip((wpx - dpx) / max(0.5 * wpx, 0.6) + 0.5, 0, 1))
    return cov


def scratches(u, v, amount, salt):
    cov = np.zeros_like(u)
    for i in range(int(round(14.0 * min(max(amount, 0), 1)))):
        rA = hash4(i, 10, salt)
        rB = hash4(i, 11, salt)
        p0 = np.array([rA[0], rA[1]])
        ang = (1.1 if rB[3] < 0.6 else 6.2831853 * rA[2]) + (rA[2] - 0.5) * 0.55
        p1 = p0 + (0.04 + 0.18 * rA[3] ** 1.5) * np.array([np.cos(ang), np.sin(ang)])
        dd, h = seg_dist(u, v, p0, p1)
        dpx = dd * PUPIL
        wpx = 0.35 + 0.55 * rB[0]
        tap = np.sqrt(np.maximum(np.sin(3.14159265 * h), 0))
        cov = 1.0 - (1.0 - cov) * (1.0 - (0.10 + 0.15 * rB[1]) * tap * np.clip((wpx - dpx) / 0.7 + 0.5, 0, 1))
    return cov


def wipe(u, v, salt):
    field = np.zeros_like(u)
    for i in range(10):
        rA = hash4(i, 1, salt)
        rB = hash4(i, 2, salt)
        f = 1 << min(int(rA[0] * 4.0), 3)
        fx = int(np.floor(rA[1] * (2 * f + 1))) - f
        fy = int(np.floor(rA[2] * (2 * f + 1))) - f
        if fx == 0 and fy == 0:
            fx = 1
        field += (0.3 + 0.7 * rA[3]) * np.cos(6.2831853 * (fx * u + fy * v + rB[1]))
    return np.clip(field / 10.0 + 0.5, 0, 1)


def transmission(u, v, seed, dens=1.0, scr=1.0, smu=1.0, fib=1.0, spo=0.35, wip=1.0):
    field = value_noise(u, v, 8, seed + 464)
    cov = np.zeros_like(u)
    cov = 1.0 - (1.0 - cov) * (1.0 - specks(u, v, 64, 0.20 * dens, 0.5, 9.0, 0.30, 0.90, 0.10, 1.0, seed + 7))
    cov = 1.0 - (1.0 - cov) * (1.0 - specks(u, v, 96, 0.34 * dens, 0.5, 7.0, 0.45, 1.00, 0.10, field, seed + 313))
    cov = 1.0 - (1.0 - cov) * (1.0 - smudges(u, v, field, seed + 999) * min(max(smu, 0), 1))
    cov = 1.0 - (1.0 - cov) * (1.0 - spots(u, v, seed + 409) * min(max(spo, 0), 1))
    cov = 1.0 - (1.0 - cov) * (1.0 - fibers(u, v, fib, seed + 55))
    cov = 1.0 - (1.0 - cov) * (1.0 - scratches(u, v, scr, seed + 900))
    cov = np.clip(cov, 0, 1)
    w = 1.0 - (1.0 - (0.89 + 0.11 * wipe(u, v, seed + 42))) * min(max(wip, 0), 1)
    g = 1.0 - (0.03 * min(max(wip, 0), 1)) * value_noise(u, v, PUPIL // 2, seed + 88)
    return np.clip((1.0 - cov) * w * g, 0, 1)


def main():
    ap = argparse.ArgumentParser(description='Bake the lens dirt in NumPy and check periodicity and calibration.')
    ap.add_argument('--seed', type=int, default=7, help='LensDirtSeed the shader would use (default 7)')
    ap.add_argument('--n', type=int, default=384, help='sampling resolution per axis (default 384)')
    args = ap.parse_args()

    seed = max(args.seed, 1) * 193
    n = args.n
    ax = (np.arange(n) + 0.5) / n
    uu, vv = np.meshgrid(ax, ax)
    u, v = uu.ravel(), vv.ravel()

    T = transmission(u, v, seed)
    print('seed %d, %dx%d samples' % (args.seed, n, n))
    print('  mean transmission   %.4f   (tuned at 0.91)' % T.mean())
    print('  median              %.4f' % np.median(T))
    print('  1st percentile      %.3f' % np.percentile(T, 1))
    print('  fully dark texels   %.2f%%' % (100.0 * (T < 0.02).mean()))

    # The map is sampled with WRAP and tiled, so T(u) has to equal T(u + 1) exactly - that is the whole periodicity
    # requirement, and comparing two points near the seam instead measures the epsilon between them.
    per_u = np.abs(T - transmission(u + 1.0, v, seed)).max()
    per_v = np.abs(T - transmission(u, v + 1.0, seed)).max()
    print('  periodicity          u %.2e  v %.2e' % (per_u, per_v))

    clean = transmission(u, v, seed, dens=0.0, scr=0.0, smu=0.0, fib=0.0, spo=0.0, wip=0.0)
    print('  all layers off      min %.4f max %.4f' % (clean.min(), clean.max()))

    bad = []
    if max(per_u, per_v) > 1e-6:
        bad.append('the map is not periodic (%.2e) - every tile edge will show a seam' % max(per_u, per_v))
    if not 0.85 <= T.mean() <= 0.96:
        bad.append('mean transmission %.4f has drifted from the 0.91 it was tuned at' % T.mean())
    if clean.min() < 0.999 or clean.max() > 1.001:
        bad.append('the map is not clear glass with every layer off')

    for msg in bad:
        print('FAIL %s' % msg)
    return 1 if bad else 0


if __name__ == '__main__':
    raise SystemExit(main())



