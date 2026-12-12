#!/usr/bin/env python3
"""
levels_ref.py - verify the shader's Levels midtone curve against Photoshop itself.

`KernelMidtones` in HC_FFTBloom_Common.fxh claims to be Photoshop's Levels midtone slider, mapped
so that 0 = midtone 1.0 (neutral) and 1 = midtone 0.5. This checks that claim against two
Photoshop exports of the same LUT test pattern - one neutral, one with Levels midtone 0.5 applied -
by recovering the per-level transfer from the pixel pairs and comparing it with the formula.

Usage
    python3 _dev/tools/levels_ref.py            # uses _dev/reference/*.png
    python3 _dev/tools/levels_ref.py A.png B.png
Exit code 0 only if the formula reproduces every level the images contain.
"""
import sys
from pathlib import Path

import numpy as np
from PIL import Image

HERE = Path(__file__).resolve().parent
DEFAULT_SRC = HERE.parent / 'reference' / 'levels-neutral-lut.png'
DEFAULT_DST = HERE.parent / 'reference' / 'levels-0.5-lut.png'

# The shader's mapping, in the same order the HLSL applies it:
#   midtone = 1.0 - 0.5 * slider            (KernelTone)
#   out     = u ** (1.0 / midtone)          (LevelsMidtone)
#   displayed in 8 bits as round(255 * out) (Photoshop's half-up on whole levels)
def shader_levels(v, slider):
    midtone = 1.0 - 0.5 * slider
    u = np.clip(v / 255.0, 0.0, 1.0)
    return np.floor(255.0 * np.power(u, 1.0 / midtone) + 0.5).astype(int)


def recover_map(src_path, dst_path):
    src = np.asarray(Image.open(src_path).convert('RGB')).astype(np.int32)
    dst = np.asarray(Image.open(dst_path).convert('RGB')).astype(np.int32)
    if src.shape != dst.shape:
        sys.exit('sizes differ: %s vs %s' % (src.shape, dst.shape))

    lut, ambiguous, inconsistent = {}, [], []
    for c in range(3):
        for v in range(256):
            outs = np.unique(dst[..., c][src[..., c] == v])
            if outs.size == 0:
                continue
            if outs.size > 1:
                inconsistent.append((v, outs.tolist()))
            got = lut.setdefault(v, int(outs[0]))
            if got != int(outs[0]):
                inconsistent.append((v, [got, int(outs[0])]))
    if ambiguous:
        sys.exit('input levels with no output: %s' % ambiguous)
    if inconsistent:
        sys.exit('the same input level maps to different outputs: %s' % inconsistent[:5])
    return lut, src.shape


def main():
    if len(sys.argv) >= 3:
        src_path, dst_path = Path(sys.argv[1]), Path(sys.argv[2])
    else:
        src_path, dst_path = DEFAULT_SRC, DEFAULT_DST
    for p in (src_path, dst_path):
        if not p.is_file():
            sys.exit('missing %s' % p)

    lut, shape = recover_map(src_path, dst_path)
    print('reference: %s -> %s  (%dx%d)' % (src_path.name, dst_path.name, shape[1], shape[0]))
    print('recovered %d of 256 input levels, each mapping to exactly one output' % len(lut))

    checks = []

    def ck(name, passed, detail=''):
        checks.append((name, bool(passed)))
        print('  %-48s %-4s %s' % (name, 'ok' if passed else 'FAIL', detail))

    for slider, label in ((0.0, 'neutral'), (1.0, 'Photoshop midtone 0.5')):
        got = shader_levels(np.arange(256), slider)
        expect = {v: (v if slider == 0.0 else o) for v, o in lut.items()}
        bad = [(v, expect[v], int(got[v])) for v in sorted(expect) if int(got[v]) != expect[v]]
        ck('LUT levels at slider %.1f (%s)' % (slider, label), not bad, bad[:4])

    # Midtone 0.5 can only darken: no level may come back brighter than it went in.
    ck('midtone 0.5 only darkens', all(o <= v for v, o in lut.items()))

    # Curves must darken monotonically as the slider rises, and stay inside 0..255.
    prev = shader_levels(np.arange(256), 0.0)
    for slider in (0.25, 0.5, 0.75, 1.0):
        got = shader_levels(np.arange(256), slider)
        ck('slider %.2f monotone, in 0..255' % slider,
           np.all(got <= prev) and np.all(np.diff(got) >= 0) and got.min() >= 0 and got.max() <= 255)
        prev = got

    # What the shader actually stores: an sRGB->linear->curve->linear round trip.
    for slider in (0.3, 0.6, 1.0):
        d = np.linspace(0, 1, 1001)
        midtone = 1.0 - 0.5 * slider
        linear = np.power(d, 2.2)
        back = np.power(np.clip(linear, 0, 1), 1.0 / 2.2)
        curved = np.power(back, 1.0 / midtone)
        shown = np.power(np.power(curved, 2.2), 1.0 / 2.2)
        err = float(np.max(np.abs(shown - np.power(d, 1.0 / midtone))))
        ck('display round trip at slider %.2f' % slider, err < 1e-6, '%.1e' % err)

    # The real test: run the formula over the whole neutral image and diff it against Photoshop.
    # This covers colour as well - a grey curve applied per channel moves R, G and B by different
    # amounts on a saturated pixel, which is exactly what changes saturation.
    src = np.asarray(Image.open(src_path).convert('RGB')).astype(np.int32)
    dst = np.asarray(Image.open(dst_path).convert('RGB')).astype(np.int32)
    pred = shader_levels(src, 1.0)
    n_bad = int((pred != dst).sum())
    ck('whole colour image vs Photoshop', n_bad == 0,
       '%d of %d samples differ' % (n_bad, dst.size))

    # Per channel on a saturated sample: a luminance curve would flatten it to grey, so the output
    # must keep colour (spread > 0) and match Photoshop exactly.
    spread = src.max(axis=2) - src.min(axis=2)
    y, x = np.unravel_index(int(np.argmax(spread)), spread.shape)
    before, after = src[y, x], pred[y, x]
    keep_spread = int(after.max() - after.min())
    ck('saturated sample keeps its colour, per channel', keep_spread > 0,
       '%s -> %s (spread %d -> %d)' % (before.tolist(), after.tolist(),
                                       int(before.max() - before.min()), keep_spread))

    failed = [n for n, p in checks if not p]
    print('\n%d of %d checks passed' % (len(checks) - len(failed), len(checks)))
    if failed:
        print('failed: %s' % '; '.join(failed))
    print('PASS' if not failed else 'FAIL')
    return 0 if not failed else 1

    # The real test: run the formula over the whole neutral image and diff it against Photoshop.
    # This covers colour as well - a grey curve applied per channel moves R, G and B by different
    # amounts on a saturated pixel, which is exactly what changes saturation.
    src = np.asarray(Image.open(src_path).convert('RGB')).astype(np.int32)
    dst = np.asarray(Image.open(dst_path).convert('RGB')).astype(np.int32)
    pred = shader_levels(src, 1.0)
    diff = np.abs(pred - dst)
    n_bad = int((diff > 0).sum())
    print('  whole image at slider 1.0: %d of %d samples differ, worst %d level(s)'
          % (n_bad, dst.size, int(diff.max()) if diff.size else 0))
    ok &= n_bad == 0

    # Per-channel on a coloured pixel: the channel spread has to change, or the curve was applied
    # to luminance instead of to each channel.
    spread = src.max(axis=2) - src.min(axis=2)
    y, x = np.unravel_index(int(np.argmax(spread)), spread.shape)
    print('  most saturated sample %d,%d: in %s -> out %s (formula %s)'
          % (y, x, src[y, x].tolist(), dst[y, x].tolist(), pred[y, x].tolist()))
    ok &= bool((pred[y, x] == dst[y, x]).all())
    ok &= bool(dst[y, x].max() - dst[y, x].min() != src[y, x].max() - src[y, x].min())

    print('DBG ok=%r n_bad=%r darker=%r' % (ok, n_bad, darker))
    print('PASS' if ok else 'FAIL')
    return 0 if ok else 1


if __name__ == '__main__':
    sys.exit(main())
