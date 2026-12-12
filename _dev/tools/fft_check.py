#!/usr/bin/env python3
"""fft_check.py - check the Hermitian packing in the bloom's row pass.

`ImageFFTXCS` sends red and green through one complex transform, real part red and imaginary green,
and unpacks them with

    X[k] = (Z[k] + conj(Z[N-k])) / 2
    Y[k] = (Z[k] - conj(Z[N-k])) / 2i

which only works because the spectrum of a real signal is conjugate-symmetric. This mirrors the
shader's own transform - bit-reversed load, butterflies with the same stride and sign - and compares
the unpacked spectra against numpy's DFT, so a mistake in the mirror index or the sign shows up here
rather than as wrong colours in a game.

    python3 _dev/tools/fft_check.py
"""
import sys

import numpy as np


def bitrev(i, log2n):
    r = 0
    for b in range(log2n):
        r = (r << 1) | ((i >> b) & 1)
    return r


def stages1(x):
    """Mirror of FFTStages1N: bit-reversed load, then butterflies with stride halfSize, forward."""
    n = len(x)
    log2n = int(np.log2(n))
    y = np.zeros(n, dtype=complex)
    for k in range(n):
        y[bitrev(k, log2n)] = x[k]

    half = 1
    for _ in range(log2n):
        yn = y.copy()
        for idx in range(n // 2):
            j = idx & (half - 1)
            i0 = (idx << 1) - j
            i1 = i0 + half
            u, v = y[i0], y[i1]
            t = np.exp(1j * (-2.0 * np.pi * j / (half << 1))) * v
            yn[i0] = u + t
            yn[i1] = u - t
        y = yn
        half <<= 1
    return y


def run(n, seed):
    rng = np.random.default_rng(seed)
    r = rng.normal(size=n)
    g = rng.normal(size=n)

    z = stages1(r + 1j * g)
    mirror = np.array([(n - k) % n for k in range(n)])
    x = (z + np.conj(z[mirror])) * 0.5
    y = (z - np.conj(z[mirror])) * (-0.5j)

    err_r = float(np.abs(x - np.fft.fft(r)).max())
    err_g = float(np.abs(y - np.fft.fft(g)).max())
    # the same transform applied to one real signal, i.e. what the code did before packing
    ref = float(np.abs(stages1(r + 0j) - np.fft.fft(r)).max())
    return err_r, err_g, ref


ok = True
print('hermitian packing: one complex transform for two real channels')
for n in (8, 16, 256):
    err_r, err_g, ref = run(n, 3)
    print('  n=%-4d red %.2e  green %.2e  (separate FFT reference %.2e)' % (n, err_r, err_g, ref))
    ok &= err_r < 1e-12 and err_g < 1e-12
    # Packing must not lose accuracy against doing the transforms separately.
    ok &= max(err_r, err_g) < ref * 100.0 + 1e-12

# The two fixed points have to come out real: DC and Nyquist are their own mirrors.
n = 16
rng = np.random.default_rng(5)
r, g = rng.normal(size=n), rng.normal(size=n)
z = stages1(r + 1j * g)
mirror = np.array([(n - k) % n for k in range(n)])
x = (z + np.conj(z[mirror])) * 0.5
print('  DC and Nyquist real: %s' % (x[0].imag == 0.0 and x[n // 2].imag == 0.0))
ok &= x[0].imag == 0.0 and x[n // 2].imag == 0.0

# --- fused stages: two radix-2 stages per barrier -------------------------------------------------
# FFTStages1FusedN folds each pair of consecutive radix-2 stages into one barrier interval. The four
# elements such a pair touches - i0, i0+m, i0+2m, i0+3m - are closed under both stages, which is what
# makes it legal, and is why the bit-reversed input permutation is unchanged. A wrong twiddle here would
# still produce a plausible spectrum, so it is checked against numpy at the sizes the shader uses,
# including 512, where log2 is odd and a single radix-2 stage is left over.
def fused(x, forward=True):
    n = len(x)
    log2n = int(np.log2(n))
    sign = -1.0 if forward else 1.0
    v = np.zeros(n, dtype=complex)
    for k in range(n):
        v[bitrev(k, log2n)] = x[k]

    s = 0
    while s + 1 < log2n:
        m = 1 << s
        out = v.copy()
        for idx in range(n // 4):
            j = idx & (m - 1)
            i0 = (idx - j) * 4 + j
            i1, i2, i3 = i0 + m, i0 + 2 * m, i0 + 3 * m
            w = np.exp(sign * 2j * np.pi * j / (4 * m))
            ws = w * w
            wn = (-1j * w) if forward else (1j * w)
            a, b, c, d = v[i0], v[i1], v[i2], v[i3]
            A, B = a + ws * b, a - ws * b
            C, D = c + ws * d, c - ws * d
            out[i0] = A + w * C
            out[i2] = A - w * C
            out[i1] = B + wn * D
            out[i3] = B - wn * D
        v = out
        s += 2

    if s < log2n:
        m = 1 << s
        out = v.copy()
        for idx in range(n // 2):
            j = idx & (m - 1)
            i0 = 2 * idx - j
            i1 = i0 + m
            t = np.exp(sign * 2j * np.pi * j / (2 * m)) * v[i1]
            out[i0] = v[i0] + t
            out[i1] = v[i0] - t
        v = out
    return v


print('\nfused stages: two radix-2 stages per barrier')
for n in (16, 64, 256, 512, 1024):
    rng = np.random.default_rng(n)
    x = rng.normal(size=n)
    f = float(np.abs(fused(x) - np.fft.fft(x)).max())
    # the inverse must undo it, including the mixed-radix case
    back = float(np.abs(fused(fused(x), forward=False) - n * x).max())
    print('  n=%-5d forward %.2e  round trip %.2e' % (n, f, back))
    ok &= f < 1e-10 and back < 1e-10

print('\nPASS' if ok else '\nFAIL')
sys.exit(0 if ok else 1)
