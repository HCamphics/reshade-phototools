"""What the buffer-transfer consolidation changed, in numbers.

The pack carried nine copies of the buffer transfer under five names: two sRGB decodes (one open-coded with
magic numbers), two white points (100 cd/m2 everywhere except HC_Mastering's 80), and one scRGB branch that
clamped where the others did not. They are one implementation now. This checks the three things that matters
for:

  1. the SDR (sRGB-encoded) path is unchanged, or by how much it is not - the copies used mad() where the
     shared form divides by 1.055, which differs in the last bit or two;
  2. the PQ path is unchanged except in HC_Mastering, where the white point moved 80 -> 100, and by exactly
     how many stops;
  3. each decode/encode pair still round-trips, in all three buffer spaces.

Run:  python3 _dev/tools/colour_model.py
"""

import numpy as np

M1, M2 = 0.1593017578125, 78.84375
C1, C2, C3 = 0.8359375, 18.8515625, 18.6875
PQ_PEAK = 10000.0


def pq_encode(y):
    t = np.power(np.maximum(y, 0.0), M1)
    return np.power((C1 + C2 * t) / (1.0 + C3 * t), M2)


def pq_decode(n):
    t = np.power(np.maximum(n, 0.0), 1.0 / M2)
    return np.power(np.maximum(t - C1, 0.0) / np.maximum(C2 - C3 * t, 1e-6), 1.0 / M1)


# --- the old copies --------------------------------------------------------------------------------------

def old_fast_srgb_to_linear(c):
    """HC_DigitalSensor / HC_Halation / HC_DoF / HC_LensCoating / HC_LensFlare, open-coded."""
    c = np.maximum(c, 0.0)
    return np.where(c <= 0.04045, c * 0.07739938, np.power(c * 0.94786733 + 0.052132703, 2.4))


def old_fast_linear_to_srgb(c):
    c = np.maximum(c, 0.0)
    return np.where(c <= 0.0031308, c * 12.92, np.power(c, 0.41666666) * 1.055 - 0.055)


def shared_srgb_to_linear(c):
    """HCColor_SRGBToLinear, now clamped first like the copies were."""
    c = np.maximum(c, 0.0)
    lo = c / 12.92
    hi = np.power(np.maximum(c + 0.055, 0.0) / 1.055, 2.4)
    return np.where(c >= 0.04045, hi, lo)          # HLSL lerp(lo, hi, step(0.04045, c))


def shared_linear_to_srgb(c):
    c = np.maximum(c, 0.0)
    lo = c * 12.92
    hi = 1.055 * np.power(np.maximum(c, 0.0), 1.0 / 2.4) - 0.055
    return np.where(c >= 0.0031308, hi, lo)


print('1. SDR (sRGB-encoded) path, old copy against the shared one')
x = np.linspace(0.0, 1.0, 100001)
d_dec = np.abs(old_fast_srgb_to_linear(x) - shared_srgb_to_linear(x))
d_enc = np.abs(old_fast_linear_to_srgb(x) - shared_linear_to_srgb(x))
print(f'   decode: max |diff| {d_dec.max():.3e}, at c = {x[np.argmax(d_dec)]:.4f}')
print(f'   encode: max |diff| {d_enc.max():.3e}, at c = {x[np.argmax(d_enc)]:.4f}')
print(f'   in 8-bit codes: {d_dec.max() * 255:.3f} and {d_enc.max() * 255:.3f}')

# Negatives: the sensor used to pass them straight through on a float buffer.
print(f'   at c = -0.01: old {old_fast_srgb_to_linear(np.array([-0.01]))[0]:.3e}, '
      f'shared {shared_srgb_to_linear(np.array([-0.01]))[0]:.3e}')

print('\n2. PQ white point: HC_Mastering was the outlier, everything else is unchanged')
# Mastered's old encode was PQEncode(c * 1/125), i.e. 1.0 encoded as 10000/125 = 80 cd/m2. The other seven
# places did PQEncode(c / 100), i.e. 1.0 as 100 cd/m2. The shared form is the 100 everywhere.
for lin in (0.18, 0.5, 1.0, 4.0):
    old = pq_encode(lin / 125.0)
    new = pq_encode(lin / 100.0)
    print(f'   linear {lin:>5.2f}: code {old:.4f} -> {new:.4f} ({new - old:+.4f}), '
          f'light {lin * 80.0:>6.1f} -> {lin * 100.0:>6.1f} cd/m2')
print(f'   the same white now goes out at 100 instead of 80 cd/m2: '
      f'{np.log2(100.0 / 80.0):+.3f} stops, the 0.322 the audit named')
print('   the other seven effects already divided by 100, so on those this is a no-op')

print('\n3. Round trips per buffer space (shared implementation)')
lin = np.linspace(0.0, 1.0, 400001)
rt_srgb = shared_srgb_to_linear(shared_linear_to_srgb(lin))
rt_pq = pq_decode(pq_encode(lin / 100.0)) * 100.0
print(f'   encoded : max |round trip - in| {np.abs(rt_srgb - lin).max():.3e} over 0..1')
head = np.linspace(0.0, 4.0, 4001)
print(f'   PQ      : max |round trip - in| {np.abs(rt_pq - lin).max():.3e} over 0..1, '
      f'{np.abs(pq_decode(pq_encode(head / 100.0)) * 100.0 - head).max():.3e} over 0..4 (headroom kept)')
print('   scRGB   : pass-through, exact by construction')

print('\n4. Cross-encoding: the same light through each encoding')
for lin in (0.18, 1.0):
    enc = shared_linear_to_srgb(np.array([lin]))[0]
    back = shared_srgb_to_linear(np.array([enc]))[0]
    y = pq_encode(np.array([lin / 100.0]))[0]
    back_pq = pq_decode(np.array([y]))[0] * 100.0
    print(f'   linear {lin:>4.2f}: encoded {enc:.6f} -> {back:.6f}, PQ {y:.6f} -> {back_pq:.6f}')
