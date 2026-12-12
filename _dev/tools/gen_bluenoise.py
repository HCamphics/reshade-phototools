#!/usr/bin/env python3
"""gen_bluenoise.py - build the blue-noise dither mask the pack ships.

    python3 _dev/tools/gen_bluenoise.py                  # void-and-cluster, 512^2, four channels
    python3 _dev/tools/gen_bluenoise.py --stats          # measure what is on disk
    python3 _dev/tools/gen_bluenoise.py --method spectral --out /tmp/fast.png   # the cheap approximation
    python3 _dev/tools/gen_bluenoise.py --size 256        # smaller tile, more visible repetition

Two properties make a mask usable as dither, and both are measurable:

  * a **uniform** histogram. Dither is `value + (mask - 0.5) * width`, so every excursion from -0.5 to +0.5 has to
    be equally likely or the error is biased. A mask with a bell-shaped histogram - the asset this replaced measured
    std 0.236 against the 0.289 a uniform field has - under-represents the tails, which is where a contour needs the
    noise most.
  * **energy at the top of the frequency range**. White noise has as much energy in a 4x4 block as in a pixel, so it
    clumps; a blue mask looks like fine grain. Measured as the standard deviation of 4x4 box means: white 0.072, and
    a good mask lands around a third of that.

The generator is **rank-ordered void-and-cluster** (Ulichney 1993), which is the reference algorithm and the only one
here that is blue *and* exactly uniform by construction: relax a minority-filled pattern by moving its tightest
cluster into its largest void until neither improves, then remove clusters (numbering down) and fill voids (numbering
up) from that pattern. Every pixel receives exactly one rank, so every level appears the same number of times.

Toroidal throughout - the Gaussian energy, the cluster/void search and the ranking all wrap - because the shader
tiles the mask and a seam is a visible line. Sigma 1.5 with a radius of 7 follows FFmpeg's `vf_latticepal`, which is
the same construction in production.
"""

import argparse
import sys
from pathlib import Path

import numpy as np

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[1]
OUT = REPO / 'reshade-shaders' / 'Textures' / 'BlueNoiseHC512.png'


def kernel(sigma, radius):
    """Toroidal Gaussian, truncated at `radius`, normalised to sum 1."""
    x = np.arange(-radius, radius + 1)
    k = np.exp(-(x[:, None] ** 2 + x[None, :] ** 2) / (2.0 * sigma * sigma))
    return k / k.sum()


def splat(field, k, y, x, sign):
    """Add (+1) or remove (-1) the kernel at (y, x), wrapping: the domain is a torus, so the tile is seamless."""
    n = field.shape[0]
    r = k.shape[0] // 2
    ys = np.arange(y - r, y + r + 1) % n
    xs = np.arange(x - r, x + r + 1) % n
    field[np.ix_(ys, xs)] += sign * k
class Extreme:
    """Global argmax/argmin over a masked field, rescanned only in the tile that changed.

    A void-and-cluster pass flips one pixel per step and touches a 15x15 neighbourhood, so scanning all 262144 cells
    every step is almost entirely wasted: 262144 steps times 262144 cells is not something pure Python does in a
    sitting. Tiling the field and keeping one extreme per tile turns a step into a 4096-cell scan inside one tile plus
    a 64-cell scan over the tile extremes. It stays exact, because the global extreme is the extreme of the tile
    extremes - no heap, no C extension.
    """

    def __init__(self, field, valid, tile=64):
        self.field = field
        self.valid = valid
        self.tile = tile
        self.n = field.shape[0]
        self.tiles = self.n // tile
        self.tmax = np.full((self.tiles, self.tiles), -np.inf)
        self.tmin = np.full((self.tiles, self.tiles), np.inf)
        for ty in range(self.tiles):
            for tx in range(self.tiles):
                self.scan(ty, tx)

    def _block(self, ty, tx):
        t = self.tile
        return (self.field[ty * t:(ty + 1) * t, tx * t:(tx + 1) * t],
                self.valid[ty * t:(ty + 1) * t, tx * t:(tx + 1) * t])

    def scan(self, ty, tx):
        f, v = self._block(ty, tx)
        self.tmax[ty, tx] = f[v].max() if v.any() else -np.inf
        self.tmin[ty, tx] = f[v].min() if v.any() else np.inf

    def _pick(self, grid, sign):
        ty, tx = np.unravel_index(int(np.argmax(grid)), grid.shape)
        f, v = self._block(ty, tx)
        flat = int(np.argmax(np.where(v, sign * f, -np.inf)))
        t = self.tile
        return ty * t + flat // t, tx * t + flat % t

    def argmax(self):
        return self._pick(self.tmax, 1.0)

    def argmin(self):
        return self._pick(-self.tmin, -1.0)


def void_and_cluster(rng, size, sigma, radius, initial_fill):
    """Rank-ordered void-and-cluster in Ulichney's three phases. Returns an (size, size) int rank map."""
    n = size
    k = kernel(sigma, radius)

    count = max(1, int(round(initial_fill * n * n)))
    picked = rng.choice(n * n, size=count, replace=False)

    filled = np.zeros((n, n), dtype=bool)
    filled.reshape(-1)[picked] = True

    energy = np.zeros((n, n), dtype=np.float64)
    for flat in picked:
        splat(energy, k, int(flat // n), int(flat % n), 1.0)

    # --- phase 1: move the tightest cluster into the largest void until neither improves. This is the pattern whose
    # density the two ranking sweeps start from.
    # `voids` is a real array, not `~filled`: the two searches have to see the same mask object that the moves update,
    # or a cell that has just been filled can be picked again as a void.
    voids = ~filled.copy()
    ones = Extreme(energy, filled)
    zeros = Extreme(energy, voids)
    for _ in range(8 * count):
        cy, cx = ones.argmax()          # the 1 whose neighbourhood is the most crowded: the tightest cluster
        vy, vx = zeros.argmin()         # the 0 whose neighbourhood is the emptiest: the largest void
        if energy[vy, vx] >= energy[cy, cx]:
            break
        filled[cy, cx] = False
        voids[cy, cx] = True
        splat(energy, k, cy, cx, -1.0)
        filled[vy, vx] = True
        voids[vy, vx] = False
        splat(energy, k, vy, vx, 1.0)
        for y, x in ((cy, cx), (vy, vx)):
            ty, tx = y // ones.tile, x // ones.tile
            ones.scan(ty, tx)
            zeros.scan(ty, tx)

    rank = np.full((n, n), -1, dtype=np.int64)

    # --- phase 2: from that pattern, remove the tightest cluster each time and number downwards (the darkest ranks).
    work = filled.copy()
    field = energy.copy()
    ex = Extreme(field, work)
    low = count - 1
    for _ in range(count):
        cy, cx = ex.argmax()            # tightest cluster: the filled cell whose neighbourhood is the most crowded
        rank[cy, cx] = low
        low -= 1
        work[cy, cx] = False
        splat(field, k, cy, cx, -1.0)
        ex.scan(cy // ex.tile, cx // ex.tile)

    # --- phase 3: from the same pattern, fill the largest void each time and number upwards (the bright ranks).
    work = filled.copy()
    field = energy.copy()
    voids = ~work.copy()                # a real array again: filling the void has to update the mask the search reads
    ex = Extreme(field, voids)
    high = count
    for _ in range(n * n - count):
        vy, vx = ex.argmin()            # emptiest cell = smallest energy among the unfilled ones
        rank[vy, vx] = high
        high += 1
        work[vy, vx] = True
        voids[vy, vx] = False
        splat(field, k, vy, vx, 1.0)
        ex.scan(vy // ex.tile, vx // ex.tile)

    assert low == -1 and high == n * n
    assert rank.min() == 0 and rank.max() == n * n - 1
    return rank



def spectral(rng, size, power):
    """The cheap approximation, kept for comparison: high-pass white noise, then rank equalisation.

    Its marginal is exact for the same reason the ranking above is - sorted values are replaced by their rank - but it
    only shapes the spectrum, it does not enforce a minimum spacing between alike values, so its low-frequency energy
    stays higher and it is measurably less isotropic than void-and-cluster.
    """
    white = rng.random((size, size))

    fy = np.fft.fftfreq(size)[:, None]
    fx = np.fft.fftfreq(size)[None, :]
    radius = np.sqrt(fx * fx + fy * fy)
    radius[0, 0] = 1.0

    spectrum = np.fft.fft2(white) * (radius ** power)
    spectrum[0, 0] = 0.0

    field = np.real(np.fft.ifft2(spectrum))
    order = np.argsort(field, axis=None)
    ranks = np.empty_like(order, dtype=np.float64)
    ranks[order] = (np.arange(size * size) + 0.5) / (size * size)
    return ranks.reshape(size, size)


def build(size, method, sigma, radius, fill, power, seeds):
    """Four independent fields in RGBA, quantised to 8 bits.

    262144 ranks into 256 codes is 1024 ranks per code, so the *texture's* histogram is uniform too - which is the
    histogram the shader actually samples. Two channels are all TPDF dither needs (r - g); four are shipped because a
    mask is useful for other things and the file is the same size.
    """
    image = np.empty((size, size, 4), dtype=np.uint8)

    for channel, seed in enumerate(seeds):
        rng = np.random.default_rng(seed)
        if method == 'vac':
            # (rank + 0.5) / N^2, not rank / (N^2 - 1): the latter puts the first and last ranks exactly on codes 0 and
            # 255, which halves how often those two codes appear. Uniformity has to hold at the ends too - the extremes
            # are where a contour needs the noise most - so every rank is mapped to a bin centre instead.
            ranks = (void_and_cluster(rng, size, sigma, radius, fill) + 0.5) / float(size * size)
        else:
            ranks = spectral(rng, size, power)

        # Quantise to 256 *bins* rather than scaling to 0..255 and rounding. Rounding gives the two endpoint codes half
        # the samples of the rest (code 0 only accepts values under 0.5, code 255 only above 254.5), and those are the
        # extreme excursions a contour leans on. Flooring a bin index gives every code exactly N^2 / 256 samples.
        image[:, :, channel] = np.minimum(255, np.floor(np.clip(ranks, 0.0, 1.0) * 256.0)).astype(np.uint8)
        print('  channel %d done' % channel, flush=True)

    return image


def stats(path):
    """Uniformity, high-frequency energy and anisotropy - the numbers that say whether a mask is usable."""
    from PIL import Image

    raw = np.asarray(Image.open(path).convert('RGBA'))
    a = raw.astype(np.float64) / 255.0
    print('%s  %dx%d' % (path.name, a.shape[1], a.shape[0]))

    for channel, name in enumerate('RGBA'):
        ch = a[:, :, channel]
        d = ch - ch.mean()
        box = ch.reshape(ch.shape[0] // 4, 4, ch.shape[1] // 4, 4).mean(axis=(1, 3)).std()

        # Radially averaged power spectrum: the share of the energy below three radii. Blue noise keeps the first two
        # near zero and puts everything above them; white noise spreads it evenly, which is ~10% per tenth of the band.
        power = np.abs(np.fft.fftshift(np.fft.fft2(d))) ** 2
        fy = np.fft.fftshift(np.fft.fftfreq(ch.shape[0]))[:, None]
        fx = np.fft.fftshift(np.fft.fftfreq(ch.shape[1]))[None, :]
        radius = np.sqrt(fx * fx + fy * fy)
        total = power.sum()
        bands = [100.0 * power[radius < cut].sum() / total for cut in (0.1, 0.2, 0.3)]

        print('  %s std %.3f (uniform 0.289)  lag1 %+.3f  box4 %.4f (white 0.072)  low freq %.2f/%.2f/%.2f%%'
              % (name, ch.std(), (d[:, :-1] * d[:, 1:]).mean() / d.var(), box, bands[0], bands[1], bands[2]))

    codes = np.bincount(raw[:, :, 0].ravel(), minlength=256)
    print('  histogram of R: %d..%d per code (uniform = %d)' % (codes.min(), codes.max(), raw.shape[0] * raw.shape[1] // 256))
    print('  R-G correlation %+.3f (independent channels are ~0)'
          % np.corrcoef(a[:, :, 0].ravel(), a[:, :, 1].ravel())[0, 1])


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument('--size', type=int, default=512)
    parser.add_argument('--method', choices=('vac', 'spectral'), default='vac')
    parser.add_argument('--sigma', type=float, default=1.5)
    parser.add_argument('--radius', type=int, default=7)
    parser.add_argument('--fill', type=float, default=0.1, help='initial fill for phase 1 (Ulichney used ~10%%)')
    parser.add_argument('--power', type=float, default=1.5, help='spectral method only')
    parser.add_argument('--seeds', type=int, nargs=4, default=[101, 211, 307, 401])
    parser.add_argument('--out', type=Path, default=OUT)
    parser.add_argument('--stats', action='store_true', help='only measure what is on disk')
    parser.add_argument('--force', action='store_true')
    args = parser.parse_args()

    if args.stats:
        stats(args.out)
        return 0

    if args.out.exists() and not args.force:
        print('%s exists; pass --force to replace it' % args.out, file=sys.stderr)
        return 1

    from PIL import Image

    image = build(args.size, args.method, args.sigma, args.radius, args.fill, args.power, args.seeds[:4])
    Image.fromarray(image, 'RGBA').save(args.out, optimize=True)
    print('wrote %s (%d bytes)' % (args.out, args.out.stat().st_size))
    stats(args.out)
    return 0


if __name__ == '__main__':
    sys.exit(main())

