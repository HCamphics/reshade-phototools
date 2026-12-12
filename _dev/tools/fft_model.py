import numpy as np

def fft1d_model(x, inverse=False):
    N = len(x)
    bits = int(np.log2(N))
    rev = np.array([int(f"{i:0{bits}b}"[::-1], 2) for i in range(N)])
    a = np.array(x, dtype=complex)[rev].copy()
    length = 2
    while length <= N:
        half = length // 2
        for start in range(0, N, length):
            for j in range(half):
                ang = 2 * np.pi * j / length * (1 if inverse else -1)
                w = complex(np.cos(ang), np.sin(ang))
                u = a[start + j]
                v = a[start + j + half]
                t = v * w
                a[start + j] = u + t
                a[start + j + half] = u - t
        length *= 2
    if inverse:
        a /= N
    return a

def fft2d_model(x, inverse=False):
    rows = np.array([fft1d_model(r, inverse) for r in x])
    cols = np.array([fft1d_model(c, inverse) for c in rows.T]).T
    return cols

rng = np.random.default_rng(1234)
ok = True
for N in (256, 512, 1024):
    x = rng.normal(size=N) + 1j * rng.normal(size=N)
    e_f = np.max(np.abs(fft1d_model(x) - np.fft.fft(x)))
    e_i = np.max(np.abs(fft1d_model(np.fft.fft(x), True) - x))
    img = rng.normal(size=(N, N)) + 1j * rng.normal(size=(N, N))
    e_2f = np.max(np.abs(fft2d_model(img) - np.fft.fft2(img)))
    e_2i = np.max(np.abs(fft2d_model(np.fft.fft2(img), True) - img))
    print(f"N={N}: fwd={e_f:.3e} inv={e_i:.3e} 2Dfwd={e_2f:.3e} 2Dinv={e_2i:.3e}")
    ok &= max(e_f, e_i, e_2f, e_2i) < 1e-8
print("ALL OK" if ok else "FAILED")
