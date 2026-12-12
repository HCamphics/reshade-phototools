#!/usr/bin/env python3
"""
camera_db.py - inspect and check _dev/camera-db.json.

    python3 _dev/tools/camera_db.py                  # summary: bodies, lenses, what is measured vs guessed
    python3 _dev/tools/camera_db.py list             # one line per body
    python3 _dev/tools/camera_db.py show "Sony FX3"  # every field of one body
    python3 _dev/tools/camera_db.py gaps             # what is class-typical or inferred, and why
    python3 _dev/tools/camera_db.py --check-lenses   # HC_CameraLink.fx's tables against the database

The database is the source of truth for the sensor header (gen_camera_profiles.py renders it) and the reference for
the lens tables, which HC_CameraLink.fx still keeps by hand. --check-lenses is what stops those two drifting: it
parses the five lens tables and the bundle mapping out of the shader and compares them with the database.
"""

import json
import re
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
DB = REPO / '_dev' / 'camera-db.json'
LINK = REPO / 'reshade-shaders' / 'Shaders' / 'HCamphicsPhotoTools' / 'HC_CameraLink.fx'


def load():
    db = json.loads(DB.read_text(encoding='utf-8'))
    assert db['schema'] == 1, 'unknown schema %r' % db['schema']
    return db


def summary(db):
    print('%d bodies, %d lenses, %d bundle rows' % (len(db['bodies']), len(db['lenses']), len(db['bundle'])))
    print()
    print('%-16s %-24s' % ('parameter', 'status'))
    for k, v in db['parameters'].items():
        print('%-16s %-24s %s' % (k, v['status'], v['note'][:80]))


def list_bodies(db):
    print('%-15s %5s %4s %5s %5s %5s %7s  %s' % ('body', 'bits', 'olpf', 'black', 'knee', 'prnu', 'MP', 'gate mm'))
    for b in db['bodies']:
        p, d, g = b['pipe'], b['dark'], b['gate']
        bits = '%d' % p['bits'] if p['bitsKnown'] else '-'
        olpf = '%+.2f' % p['olpf'] if p['olpfKnown'] else '-'
        print('%-15s %5s %4s %5.2f %5.2f %5.2f %7.2f  %.2f x %.2f' %
              (b['name'], bits, olpf, d['blackLevel'], d['clipKnee'], d['prnu'], g['mp'], g['w'], g['h']))
    print()
    print('"-" means nobody has researched it: the shader falls back to the slider for that body and field.')


def show(db, name):
    for b in db['bodies']:
        if b['name'].lower() == name.lower():
            print(json.dumps(b, indent=2))
            return 0
    print('no body called %r. Try: %s' % (name, ', '.join(x['name'] for x in db['bodies'])))
    return 1


def gaps(db):
    print('What is not measured, by parameter. "class" means a body of that class rather than a sample of that body;')
    print('"estimate" means no source exists at all and the value says so in the header.\n')
    for k, v in sorted(db['parameters'].items(), key=lambda kv: kv[1]['status']):
        print('%-16s %-18s %s' % (k, v['status'], v['note']))
    print()
    unknown = [(b['name'], f) for b in db['bodies']
               for f, known in (('olpf', b['pipe']['olpfKnown']), ('bits', b['pipe']['bitsKnown'])) if not known]
    if unknown:
        print('Falls back to the slider:')
        for n, f in unknown:
            print('  %-15s %s' % (n, f))


def check_lenses(db):
    text = LINK.read_text(encoding='utf-8')
    fails = []

    def rows(name):
        m = re.search(r'%s\[[^\]]*\]\s*=\s*\{(.*?)\};' % name, text, re.S)
        return [[float(v) for v in g.split(',')] for g in re.findall(r'float4\(([^)]*)\)', m.group(1))]

    A, B, C, D, E = (rows('HC_PROFILE_' + k) for k in 'ABCDE')
    lens = db['lenses']
    if not (len(A) == len(B) == len(C) == len(D) == len(E) == len(lens)):
        fails.append('row counts: %d/%d/%d/%d/%d in the shader, %d in the database'
                     % (len(A), len(B), len(C), len(D), len(E), len(lens)))
    else:
        for i, l in enumerate(lens):
            got = [(A[i][0], A[i][1], A[i][2], A[i][3]), (B[i][0], B[i][1], B[i][2], B[i][3]),
                   (C[i][0], C[i][1], C[i][2], C[i][3]), (D[i][0], D[i][1]), (E[i][0], E[i][1], E[i][2], E[i][3])]
            want = [(l['focalMm'], l['fNumber'], l['maxAperture'], l['catEye']),
                    (l['catEyeStart'], l['sides'], l['curvature'], l['size']),
                    (l['exitPupil'], l['rim'], l['centre'], l['ring']),
                    (l['k1'], l['k2']),
                    (l['coatingEra'], l['lateralCA'], l['loca'], l['anamorphic'])]
            for gi, (g, w) in enumerate(zip(got, want)):
                if any(abs(a - b) > 5e-6 for a, b in zip(g, w)):
                    fails.append('%s: table %s row %d is %s, database says %s' % (l['name'], 'ABCDE'[gi], i, g, w))

    m = re.search(r'HC_BODY_LENS\[[^\]]*\]\s*=\s*\{(.*?)\};', text, re.S)
    shader_bundle = [int(v) for v in re.findall(r'^\s*(\d+)', m.group(1), re.M)]
    if shader_bundle != db['bundle']:
        fails.append('the bundle mapping is %s in the shader and %s in the database' % (shader_bundle, db['bundle']))

    for f in fails:
        print('  ' + f)
    print('lens tables: %s' % ('match the database' if not fails else '%d differences' % len(fails)))
    return 0 if not fails else 1


def main(argv):
    db = load()
    if '--check-lenses' in argv:
        return check_lenses(db)
    cmd = [a for a in argv if not a.startswith('-')]
    if not cmd:
        summary(db)
        return 0
    if cmd[0] == 'list':
        list_bodies(db)
        return 0
    if cmd[0] == 'show' and len(cmd) > 1:
        return show(db, cmd[1])
    if cmd[0] == 'show':
        return show(db, 'Sony FX3')
    if cmd[0] == 'gaps':
        gaps(db)
        return 0
    print(__doc__)
    return 1


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
