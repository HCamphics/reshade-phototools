#!/usr/bin/env python3
"""probe_stats.py - average the per-frame timings bloom_probe writes.

A single reading of ReShade's statistics tab is one frame, and on this hardware consecutive frames of an
identical build differ by up to 0.02 ms - more than the changes worth making. bloom_probe logs every
frame instead, so this averages thousands of them and reports the spread, which is what decides whether a
difference is real.

    python3 _dev/tools/probe_stats.py <file.csv | folder> [...] [--warmup N]

Reports, per technique: count, mean, median, standard deviation, the 10th and 90th percentiles, min and
max, and the standard error of the mean - the resolution the sample actually has. A difference smaller
than a couple of standard errors is not a result.
"""
import glob
import os
import statistics
import sys

import numpy as np


def read_csv(path, warmup):
    rows = {}
    frames = set()
    with open(path, 'r', encoding='utf-8', errors='replace') as f:
        header = f.readline()
        if 'gpu_ms' not in header:
            return None
        for line in f:
            parts = line.rstrip('\n').split(',')
            if len(parts) != 4:
                continue
            try:
                frame = int(parts[0])
                ms = float(parts[3])
            except ValueError:
                continue
            if frame <= warmup:
                continue
            frames.add(frame)
            rows.setdefault(parts[2], []).append(ms)
    return rows, len(frames)


def report(path, warmup):
    got = read_csv(path, warmup)
    if got is None:
        print('  %s: not a probe csv' % os.path.basename(path))
        return None

    rows, frames = got
    print('\n%s  (%d frames, first %d dropped)' % (os.path.basename(path), frames, warmup))
    print('  %-26s %6s %8s %8s %8s %8s %8s %10s' %
          ('technique', 'n', 'mean', 'median', 'stdev', 'p10', 'p90', 'stderr'))
    means = {}
    for name in sorted(rows, key=lambda n: (n != 'total', n)):
        v = np.array(rows[name])
        if v.size < 10:
            continue
        err = float(v.std(ddof=1) / np.sqrt(v.size))
        means[name] = (float(v.mean()), err)
        print('  %-26s %6d %8.4f %8.4f %8.4f %8.4f %8.4f %10.5f' %
              (name, v.size, v.mean(), statistics.median(v), v.std(ddof=1),
               np.percentile(v, 10), np.percentile(v, 90), err))
    return means


def main():
    args = [a for a in sys.argv[1:] if not a.startswith('--')]
    warmup = 60
    if '--warmup' in sys.argv:
        warmup = int(sys.argv[sys.argv.index('--warmup') + 1])

    paths = []
    for a in args:
        if os.path.isdir(a):
            paths += sorted(g for g in glob.glob(os.path.join(a, '*probe*.csv'))
                            if 'uniforms' not in os.path.basename(g))
        elif os.path.isfile(a) and 'uniforms' not in os.path.basename(a):
            paths.append(a)

    if not paths:
        sys.exit(__doc__)

    for p in paths:
        report(p, warmup)


if __name__ == '__main__':
    main()
