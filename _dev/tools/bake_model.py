"""Model of the aperture bake, to size the dust-scatter wing.

BakePSFCS adds a veiling wing with the comment "1.3e-5 is an energy ratio against the unit-sum
kernel". Nothing checked that, and the number is added as an absolute value to a field whose
magnitude is set by the pupil area in texels, so the wing's real share moves with the aperture.
This mirrors the chain closely enough to measure it:

    BakeApertureCS   mask from rn, times dust            -> m
    BakeFFTX/Y       forward transform, 1/sqrt(N) an axis -> S
    BakePSFCS        |S|^2 per dispersion step, ^(1/gain) -> psf
    KernelCommitCS   energy = sum(psf) / N, the "unit-sum kernel" divisor

Run:  python3 _dev/tools/bake_model.py
"""

import numpy as np

FFT_SIZE = 256
BAKE = 2 * FFT_SIZE          # BAKE_OVERSAMPLE 2
WING_RATIO = 1.3e-5


def pupil_mask(n, size, soft):
    """PupilShape's disc term: rn = |d| * 2 / size, smooth edge of width soft."""
    c = (np.arange(n) + 0.5) / n - 0.5
    dx, dy = np.meshgrid(c, c)
    rn = np.hypot(dx, dy) * 2.0 / max(size, 1e-4)
    lo = 1.0 - soft
    hi = 1.0 + 0.5 * soft
    t = np.clip((rn - lo) / max(hi - lo, 1e-9), 0.0, 1.0)
    return 1.0 - t * t * (3.0 - 2.0 * t), rn


def dust_field(n, size, count=40, radius=2):
    """Opaque specks on a clear pupil: dust = 0 inside a speck, 1 elsewhere."""
    c = (np.arange(n) + 0.5) / n - 0.5
    dx, dy = np.meshgrid(c, c)
    inside = np.hypot(dx, dy) * 2.0 / max(size, 1e-4) <= 1.0
    rng = np.random.default_rng(7)
    dust = np.ones((n, n))
    pts = rng.uniform(-0.5, 0.5, size=(count * 4, 2))
    pts = pts[np.hypot(pts[:, 0], pts[:, 1]) * 2.0 / size <= 1.0][:count]
    tex = 1.0 / n * radius
    for px, py in pts:
        dust[np.hypot(dx - px, dy - py) <= tex] = 0.0
    return dust, inside


def wing_shape(n):
    """BakePSFCS: r2 = |dC|^2 * 4 with dC = (o - N/2) / N, wing = 1/(1+18 r2) + 0.15."""
    o = np.arange(n) - n // 2
    ox, oy = np.meshgrid(o, o)
    r2 = (ox * ox + oy * oy) / (n * n) * 4.0
    return 1.0 / (1.0 + 18.0 * r2) + 0.15


def bake(size, gain, disp=0.0):
    soft = clamp(3.0 / max(size * FFT_SIZE, 1.0), 0.002, 0.9)
    mask, _ = pupil_mask(BAKE, size, soft)
    dust, inside = dust_field(BAKE, size)
    m = mask * dust

    # BakeFFTX/Y: 1/sqrt(N) per axis, so a 2D transform is /N.
    s = np.fft.fft2(m) / BAKE

    # BakePSFCS. disp = 0 keeps one step, which is the shipped default; s = 1 so no /s^2.
    acc = np.abs(s) ** 2
    psf = acc ** (1.0 / max(gain, 1.0))

    # DustSumCS as rewritten: blocked and weight are the plain geometric mask.
    blocked = float(((1.0 - dust) * mask).sum() / max(mask.sum(), 1e-9))
    # DustSumCS as shipped: mask recovered as md/dust and zeroed below 1e-4, so a fully
    # opaque speck contributes to neither sum.
    md = mask * dust
    legacy_mask = np.where(dust > 1e-4, np.clip(md / np.maximum(dust, 1e-9), 0.0, 1.0), 0.0)
    blocked_legacy = float(((1.0 - dust) * legacy_mask).sum() / max(legacy_mask.sum(), 1e-9))

    wing = wing_shape(BAKE)
    mean_wing = float(wing.mean())

    energy = float(psf.sum())                  # what KernelCommit divides by, up to a factor N
    mean_psf = energy / psf.size

    # The two ways to add the wing.
    old = WING_RATIO * blocked * wing                     # absolute, as shipped
    new = WING_RATIO * blocked * mean_psf * wing          # as a share of the kernel's own energy

    return dict(coverage=float(mask.mean()), energy=energy, mean_psf=mean_psf,
                blocked=blocked, blocked_legacy=blocked_legacy, mean_wing=mean_wing,
                psf_peak=float(psf.max()),
                old_share=float(old.sum() / energy), new_share=float(new.sum() / energy))


def clamp(v, lo, hi):
    return max(lo, min(hi, v))


print(f"BAKE {BAKE}, gain 2 (shipped default), 40 opaque specks\n")
print(f"{'size':>6} {'coverage':>9} {'blocked':>8} {'legacy':>8} {'energy':>12} {'peak':>12} "
      f"{'mean psf':>10} {'shipped share':>14}")
rows = []
for size in (0.10, 0.20, 0.35, 0.60):
    r = bake(size, 2.0)
    rows.append((size, r))
    print(f"{size:>6.2f} {r['coverage']:>9.4f} {r['blocked']:>8.4f} {r['blocked_legacy']:>8.4f} "
          f"{r['energy']:>12.1f} {r['psf_peak']:>12.1f} {r['mean_psf']:>10.4f} "
          f"{r['old_share']:>14.3e}")

# The level coefficient: keep the shipped 1.3e-5 exactly where it was tuned (size 0.35,
# gain 2, BAKE 512) and scale it by how far this bake's mean psf moved from that reference.
mid = dict((s, r) for s, r in rows)[0.35]
ref_mean = mid["mean_psf"]
mean_wing = mid["mean_wing"]
coeff = WING_RATIO * mean_wing / ref_mean
print(f"\nreference: mean(psf) {ref_mean:.4f} at size 0.35, gain 2")
print(f"mean of the wing shape over the grid: {mean_wing:.4f}, so one unit of the shape")
print(f"carries {mean_wing:.4f} of its own level:\n")
print(f"    level = 1.3e-5 * blocked * mean(psf) / {ref_mean:.4f} * shape\n")
print(f"identical to the shipped wing at the reference aperture, "
      f"i.e. coefficient {coeff:.3e} on a shape of mean 1")

print(f"\n{'size':>6} {'blocked':>8} {'mean psf':>9} "
      f"{'shipped share':>14} {'new share':>12} {'ratio':>7}")
for s, r in rows:
    new = coeff * r["blocked"]
    ratio = r["old_share"] / new if new > 0 else float("nan")
    print(f"{s:>6.2f} {r['blocked']:>8.4f} {r['mean_psf']:>9.4f} "
          f"{r['old_share']:>14.3e} {new:>12.3e} {ratio:>7.2f}")

live = [r for _, r in rows if r["old_share"] > 0]
print(f"\nshipped share per unit blocked drifts "
      f"{max(r['old_share'] / r['blocked'] for r in live) / min(r['old_share'] / r['blocked'] for r in live):.2f}x "
      f"over the aperture range; the corrected one is constant by construction.")
print(f"At size 0.10 the shipped wing is exactly zero: DustSumCS recovers the mask as "
      f"md/dust and returns 0 when dust <= 1e-4, so opaque specks")
print(f"  - which are most of the blocked area at a small pupil - contribute nothing to "
      f"the figure that sizes their own scatter.")

print("\ngain sensitivity: mean(psf) moves with Beam Emphasis, so the reduction measures it:")
print(f"{'gain':>5} {'mean psf':>10} {'peak':>10} {'new share':>12}")
for gain in (1.0, 2.0, 3.0, 4.0, 8.0):
    r = bake(0.35, gain)
    print(f"{gain:>5.1f} {r['mean_psf']:>10.4f} {r['psf_peak']:>10.1f} "
          f"{coeff * r['blocked']:>12.3e}")


# --- the dust wing -----------------------------------------------------------------------------------
# Mirrors BakeWingCS: the injected halo should carry half the blocked light (Q_ext = 2) whatever the pupil, and
# its scale should be the Fraunhofer lobe's first zero in frame units.
print("\ndust wing: share of the kernel's energy, and the scale that sets it")
print(f"{'dust':>6} {'blocked':>8} {'sigma/frame':>12} {'peak/core':>10} {'measured share':>15} {'target':>8}")
for dust_um in (5.0, 20.0, 30.0, 50.0):
    for blocked in (0.005, 0.05):
        # the shader's PSF grid, at the reference 50 mm / 36 mm gate
        o = np.arange(BAKE) - BAKE // 2
        ox, oy = np.meshgrid(o, o)
        dc2 = (ox * ox + oy * oy) / (BAKE * BAKE)

        theta1 = 1.22 * 0.00055 / (dust_um * 0.001)
        r1 = max(50.0 * theta1 / 36.0, 2.0 / BAKE)
        sigma = max(0.53 * r1, 1.5 / BAKE)

        psf = bake(0.35, 2.0)                     # the reference bake: mean psf 0.0295
        mean_psf = psf["mean_psf"]
        energy = psf["energy"]

        amp = 0.5 * blocked * mean_psf / (2.0 * np.pi * sigma * sigma)
        wing = amp * np.exp(-dc2 / (2.0 * sigma * sigma))
        print(f"{dust_um:>5.0f}u {blocked:>8.3f} {sigma:>12.4f} {amp / psf['psf_peak']:>10.2e} "
              f"{wing.sum() / energy:>15.3e} {0.5 * blocked:>8.3e}")
