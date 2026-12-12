#!/usr/bin/env python3
"""
matrix_check.py - compare our derived colour matrices against Adobe's measured ones.

    python3 _dev/tools/matrix_check.py          # report
    python3 _dev/tools/matrix_check.py --check  # fail on drift, for the harness

Our `HC_CAM_MAT` is derived from published **primaries** (a gamut definition). Adobe's DNG `ColorMatrix`,
which rawspeed redistributes in `data/cameras.xml`, is fitted to a real sensor's **spectral response**. Those
are different objects: a gamut is three narrow primaries, a sensor has three broad overlapping bands, so the
matrices legitimately differ. This tool exists to measure *how much* and to catch a body whose primaries are a
placeholder rather than a source.

Three conversions stand between the two, and the middle one is the trap:

1. DNG matrices are **D50**-relative; ours are D65. Bradford, von Kries in cone space.
2. DNG matrices are scaled by the **as-shot neutral**, which cameras.xml does not carry. It is recoverable:
   `k = M · XYZ_white`, because M maps white to `1/k` and `inv(M) · k` maps it back to exactly white.
3. Ours map camera -> display Rec.709, which is `inv(REC709) · camera->XYZ`.

Whose figures we carry is decided per body, not by this tool: a body with a *published gamut* keeps it (that is
the manufacturer's colour signature - ARRI Wide Gamut, S-Gamut3.Cine, Hasselblad's own), and a body whose
primaries are a stand-in is the case worth looking at. See `_dev/references/NOTES.md` item 4 for the decision
recorded on 2026-12-11.
"""

import json
import re
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(REPO / '_dev' / 'tools'))

import gen_camera_profiles as G  # noqa: E402  (the matrix helpers and REC709 live there)

DB = REPO / '_dev' / 'camera-db.json'
XML = REPO / '_dev' / 'references' / 'rawspeed' / 'data' / 'cameras.xml'

# Bradford cone response, and the two white points DNG and Rec.709 use.
MA = [[0.8951, 0.2664, -0.1614], [-0.7502, 1.7135, 0.0367], [0.0389, -0.0685, 1.0296]]
D65 = (0.95047, 1.0, 1.08883)
D50 = (0.96422, 1.0, 0.82521)

# our body -> the model name Adobe/rawspeed files it under
BODIES = {
    'ARRI': 'ALEXA',
    'Canon C300': None,
    'Hasselblad': 'X2D 100C',
    'Panasonic': 'DC-S1H',
    'Fuji X-H2S': 'X-H2S',
    'Sigma Foveon': 'sd Quattro H',
    'Sony FX3': 'ILME-FX3',
}

# A body no longer has to match, but a change in the gap means either our primaries moved or Adobe's did.
MAX_GAP = 0.60


def adapt(src, dst):
    ma_i = G.mat_inv(MA)
    cs = [sum(MA[i][k] * src[k] for k in range(3)) for i in range(3)]
    cd = [sum(MA[i][k] * dst[k] for k in range(3)) for i in range(3)]
    scale = [[cd[i] / cs[i] if i == j else 0.0 for j in range(3)] for i in range(3)]
    return G.mat_mul(ma_i, G.mat_mul(scale, MA))


def adobe_matrix(model, xml):
    m = re.search(r'model="%s"[^>]*>(.*?)</Camera>' % re.escape(model), xml, re.S)
    if not m:
        return None
    cm = re.search(r'<ColorMatrix planes="3">(.*?)</ColorMatrix>', m.group(1), re.S)
    if not cm:
        return None
    rows = re.findall(r'<ColorMatrixRow plane="\d+">([^<]*)</ColorMatrixRow>', cm.group(1))
    return [[float(v) / 10000.0 for v in r.split()] for r in rows[:3]]


def calibrated(model, xml):
    """Adobe's matrix as camera -> display Rec.709, white-preserving, in our convention."""
    m = adobe_matrix(model, xml)
    if m is None:
        return None

    m65 = G.mat_mul(m, adapt(D65, D50))                  # XYZ D65 -> camera, still neutral-scaled
    k = [sum(m65[i][j] * D65[j] for j in range(3)) for i in range(3)]   # the as-shot neutral
    cam2xyz = G.mat_mul(G.mat_inv(m65), [[k[i] if i == j else 0.0 for j in range(3)] for i in range(3)])

    return G.mat_mul(G.REC709_INV, cam2xyz)


def main():
    xml = XML.read_text(encoding='utf-8')
    db = {b['name']: b for b in json.loads(DB.read_text(encoding='utf-8'))['bodies']}
    check = '--check' in sys.argv

    print('%-14s %-14s %-8s %-8s %s' % ('body', 'adobe model', 'max', 'rms', 'verdict'))
    worst = 0.0
    for name, model in BODIES.items():
        if model is None:
            print('%-14s %-14s %-8s %-8s no cinema body in rawspeed' % (name, '-', '-', '-'))
            continue

        theirs = calibrated(model, xml)
        if theirs is None:
            print('%-14s %-14s %-8s %-8s no ColorMatrix' % (name, model, '-', '-'))
            continue

        ours = G.camera_to_709(db[name]['primaries'])
        diffs = [abs(theirs[i][j] - ours[i][j]) for i in range(3) for j in range(3)]
        rms = (sum(d * d for d in diffs) / 9.0) ** 0.5
        worst = max(worst, rms)

        # A published gamut and a measured response are supposed to differ; what would be wrong is a gap so
        # large that one of them is measuring something else.
        verdict = 'gamut vs response' if rms <= MAX_GAP else 'TOO FAR - check the primaries'
        print('%-14s %-14s %-8.3f %-8.3f %s' % (name, model, max(diffs), rms, verdict))

    print('\nRed-white-green-blue for the closest body, as a spot check:')
    for name, model in (('Fuji X-H2S', 'X-H2S'),):
        ours = G.camera_to_709(db[name]['primaries'])
        theirs = calibrated(model, xml)
        for label, m in (('ours (F-Gamut)', ours), ('adobe (measured)', theirs)):
            print('  %-16s row1 %+7.3f %+7.3f %+7.3f' % (label, m[0][0], m[0][1], m[0][2]))

    if check and worst > MAX_GAP:
        print('\nFAIL: a body is %.3f rms from Adobe, past the %.2f limit' % (worst, MAX_GAP))
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
