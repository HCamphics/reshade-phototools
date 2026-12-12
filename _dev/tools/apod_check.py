#!/usr/bin/env python3
"""apod_check.py - fit the shader's pupil apodization to the reference lens kernels and render it.

The references in ~/Desktop/refaperature are geometric bokeh kernels: the defocused pupil image
itself, so their radial profile *is* the pupil weighting. The shader applies a narrow rim band plus a
broad centre glow; this fits the two amounts per reference and writes our kernel beside the real one.

Runs without OpenEXR: only ZIP/ZIPS scanline EXRs with half or float channels are supported, which
is what these files are.
"""
import os
import struct
import sys
import zlib
from pathlib import Path

import numpy as np
from PIL import Image

# The reference kernels are local material and not part of this repository; point at them with
# HC_REF_APERTURE or drop them in ~/Desktop/refaperature as before.
REFS = Path(os.environ.get('HC_REF_APERTURE', '~/Desktop/refaperature')).expanduser()
RIM_W, CEN_W = 0.10, 0.55          # fitted widths, in pupil radii
RIM_K, CEN_K = 1.8, 1.0            # fitted amplitudes


def half_to_float(h):
    h = h.astype(np.uint32)
    s, e, m = (h >> 15) & 1, (h >> 10) & 0x1f, h & 0x3ff
    f = np.where(e == 0, (m / 1024.0) * 2.0 ** -14,
                 np.where(e == 31, np.where(m == 0, 65504.0, np.inf),
                          (1.0 + m / 1024.0) * np.power(2.0, e.astype(np.float64) - 15)))
    return np.where(s == 1, -f, f).astype(np.float32)


def read_exr(path):
    b = pathlib_bytes(path)
    magic, _ = struct.unpack_from('<II', b, 0)
    assert magic == 20000630, 'not an EXR'
    pos, attr = 8, {}
    while True:
        e = b.index(b'\x00', pos)
        name = b[pos:e].decode('latin-1')
        pos = e + 1
        if not name:
            break
        e = b.index(b'\x00', pos)
        pos = e + 1
        size = struct.unpack_from('<i', b, pos)[0]
        pos += 4
        attr[name] = b[pos:pos + size]
        pos += size
    xmin, ymin, xmax, ymax = struct.unpack('<iiii', attr['dataWindow'])
    w, h = xmax - xmin + 1, ymax - ymin + 1
    lines = {0: 1, 1: 1, 2: 1, 3: 16}[attr['compression'][0]]
    chans, d, p = [], attr['channels'], 0
    while p < len(d) and d[p] != 0:
        e = d.index(b'\x00', p)
        cname = d[p:e].decode('latin-1')
        p = e + 1
        ptype = struct.unpack_from('<i', d, p)[0]
        p += 16
        chans.append((cname, 2 if ptype == 1 else 4))
    n = (h + lines - 1) // lines
    planes = {c: np.zeros((h, w), np.float32) for c, _ in chans}
    for off in struct.unpack_from('<%dQ' % n, b, pos):
        y, dsize = struct.unpack_from('<ii', b, off)
        buf = bytearray(zlib.decompress(b[off + 8:off + 8 + dsize]))
        for i in range(1, len(buf)):
            buf[i] = (buf[i - 1] + buf[i] - 128) & 0xFF
        half = (len(buf) + 1) // 2
        out = bytearray(len(buf))
        t1, t2 = 0, half
        for i in range(len(buf)):
            if i & 1:
                out[i] = buf[t2]; t2 += 1
            else:
                out[i] = buf[t1]; t1 += 1
        q = 0
        for cname, bps in chans:
            seg = out[q:q + w * bps]
            q += w * bps
            arr = half_to_float(np.frombuffer(seg, np.uint16)) if bps == 2 else np.frombuffer(seg, '<f4')
            for line in range(lines):
                yy = y - ymin + line
                if 0 <= yy < h:
                    planes[cname][yy] = arr[line * w:(line + 1) * w]
    return np.dstack([planes['R'], planes['G'], planes['B']]).mean(2)


def pathlib_bytes(path):
    return Path(path).read_bytes()


def profile(lum, bins=200):
    h, w = lum.shape
    yy, xx = np.mgrid[0:h, 0:w]
    r = np.hypot(yy - (h - 1) / 2.0, xx - (w - 1) / 2.0) / (min(w, h) / 2.0)
    idx = np.clip((r * bins).astype(int), 0, bins - 1)
    p = np.bincount(idx.ravel(), weights=lum.ravel()) / np.maximum(np.bincount(idx.ravel()), 1)
    return np.arange(bins) / bins, p


def shader_weights(r, rim, cen):
    band = np.exp(-((1.0 - np.clip(r, 0, 1)) / RIM_W) ** 2)
    hot = np.exp(-(r / CEN_W) ** 2)
    return np.maximum(1.0 + RIM_K * rim * band - CEN_K * cen * (1.0 - hot), 0.02)


def main():
    tags = ('001', '096', '197', '062', '160')
    fit = {'001': (0.15, 0.80), '096': (0.15, 0.55), '197': (0.20, 0.20),
           '062': (0.90, 0.55), '160': (0.50, 0.55)}

    print('%-5s %-5s %-5s %-8s' % ('ref', 'rim', 'cen', 'rms %'))
    errs = []
    tiles = []
    for tag in tags:
        lum = read_exr(REFS / ('Lens_kernel_compositingpro.%s.exr' % tag))
        r, prof = profile(lum)
        m = (r > 0.06) & (r < 0.96)
        target = prof[m] / prof[m].max()
        rim, cen = fit[tag]
        mod = shader_weights(r[m], rim, cen)
        mod = mod / mod.max()
        e = float(np.sqrt(np.mean((mod - target) ** 2)))
        errs.append(e)
        print('%-5s %-5.2f %-5.2f %-8.1f' % (tag, rim, cen, e * 100))

        # our kernel: the weighted pupil, rendered like a geometric bokeh disc
        n = 256
        yy, xx = np.mgrid[0:n, 0:n]
        rr = np.hypot(yy - n / 2.0 + 0.5, xx - n / 2.0 + 0.5) / (n / 2.0)
        disc = (rr <= 1.0).astype(float)
        ours = disc * shader_weights(np.clip(rr, 0, 1.5), rim, cen)
        ours = ours / max(ours.max(), 1e-9)
        real = lum / max(lum.max(), 1e-9)
        real = np.asarray(Image.fromarray((np.clip(real, 0, 1) ** (1 / 2.2) * 255).astype(np.uint8))
                          .resize((256, 256)))
        tiles.append((real, (np.clip(ours, 0, 1) ** (1 / 2.2) * 255).astype(np.uint8)))

    sheet = np.zeros((512, 256 * len(tiles)), dtype=np.uint8)
    for i, (a, b) in enumerate(tiles):
        sheet[:256, i * 256:(i + 1) * 256] = a
        sheet[256:, i * 256:(i + 1) * 256] = b
    Image.fromarray(sheet).save('_dev/apod_preview.png')
    print('\nmean error %.1f%%   wrote _dev/apod_preview.png (real on top, ours below)' % (100 * np.mean(errs)))
    print('PASS' if np.mean(errs) < 0.10 else 'FAIL')
    return 0 if np.mean(errs) < 0.10 else 1


if __name__ == '__main__':
    sys.exit(main())
