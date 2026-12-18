#!/usr/bin/env python3
"""
camera_db.py - inspect and check _dev/camera-db.json.

    python3 _dev/tools/camera_db.py                  # summary: bodies, lenses, what is measured vs guessed
    python3 _dev/tools/camera_db.py list             # one line per body
    python3 _dev/tools/camera_db.py show "Sony FX3"  # every field of one body
    python3 _dev/tools/camera_db.py gaps             # what is class-typical or inferred, and why
    python3 _dev/tools/camera_db.py --check-lenses   # HC_CameraLink.fx's A-E tables against the database
    python3 _dev/tools/camera_db.py --sync-lens-tables  # no-op check: surface/protector are live sliders

The database is the source of truth for the sensor header (gen_camera_profiles.py renders it) and the reference for
the optical lens tables A-E, which HC_CameraLink.fx keeps by hand. --check-lenses is what stops those tables and the
bundle mapping drifting from the database. Shared front-surface/protector values come from Camera Link's live UI
sliders, not per-lens rows, so tables F-I/J are no longer generated or checked.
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


STATUSES = ('sourced', 'derived', 'presence', 'class', 'estimate', 'unmodelled')

# Fields that are not measurements of anything and so carry no provenance of their own.
SKIP = ('name', 'provenance')


def flat_fields(body, prefix=''):
    """Every leaf field of a body as 'group.field' -> value, so provenance can be resolved per field."""
    out = {}
    for k, v in body.items():
        if k in SKIP:
            continue
        key = prefix + k
        if isinstance(v, dict):
            out.update(flat_fields(v, key + '.'))
        elif isinstance(v, list):
            out[key] = v
        else:
            out[key] = v
    return out


def resolve(db, body, field):
    """(status, note, scope) for one field: the body's own override first, then the field's default.

    Both are matched by *prefix*, longest first, so a body can override `fpn` (the architecture decides both strips)
    or `fpn.row` alone, and a default on `pipe.olpf` covers `pipe.olpfKnown` without a second entry.
    """
    best = None
    for key, entry in body.get('provenance', {}).items():
        if field.startswith(key) and (best is None or len(key) > len(best[0])):
            best = (key, entry)
    if best:
        return best[1]['status'], best[1]['note'], 'override'

    best = None
    for key, entry in db['parameters'].items():
        if field.startswith(key) and (best is None or len(key) > len(best[0])):
            best = (key, entry)
    if best is None:
        return None, None, None
    return best[1]['status'], best[1]['note'], best[0]


def check_provenance(db):
    """Every field has a status, every override points at a field that exists, and no field is guessed when the
    architecture or another field already decides it."""
    fails = []

    for b in db['bodies']:
        name = b['name']
        fields = flat_fields(b)
        for f in fields:
            status, note, scope = resolve(db, b, f)
            if status is None:
                fails.append('%s: %s has no provenance' % (name, f))
            elif status not in STATUSES:
                fails.append('%s: %s has status %r' % (name, f, status))
            elif status in ('class', 'estimate') and not (note or '').strip():
                fails.append('%s: %s is a prior with no note' % (name, f))
        for f in b.get('provenance', {}):
            if not any(g.startswith(f) for g in fields):
                fails.append('%s: provenance names %r, which is not a field or a prefix of one' % (name, f))

        # The architectural rules. Each of these was a real error once, so each is a failure rather than a warning.
        if b['readout'] == 'CCD' and resolve(db, b, 'fpn.column')[0] != 'derived':
            fails.append('%s: a CCD cannot carry column fixed pattern, but fpn is %r' % (name, resolve(db, b, 'fpn.column')[0]))
        if b['readout'] == 'CMOS' and resolve(db, b, 'fpn.column')[0] == 'derived':
            fails.append("%s: a CMOS body's fixed pattern is a class prior, not a derivation" % name)
        if b['cfa']['type'] in ('FOVEON', '3CCD') and resolve(db, b, 'cfa.quantum')[0] != 'derived':
            fails.append('%s: no colour filter array means no demosaic quantum to guess' % name)
        if b['pipe']['bitsKnown'] and resolve(db, b, 'deliver.chromaSub')[0] not in ('derived', 'sourced'):
            fails.append('%s: the delivery follows its bit depth, so chromaSub cannot be a prior' % name)

    for f in fails:
        print('  ' + f)
    print('provenance: %s' % ('every field accounted for' if not fails else '%d problems' % len(fails)))
    return 0 if not fails else 1


def prefix_for(db, field):
    """The `parameters` key a field falls under: the longest matching prefix."""
    best = None
    for key in db['parameters']:
        if field.startswith(key) and (best is None or len(key) > len(best)):
            best = key
    return best


def gaps(db):
    """Field by field: what is measured, what is a prior, and which bodies differ from their field's default."""
    print('Field-level provenance. "class" is a body of that class rather than a sample of that body;')
    print('"estimate" means no source exists at all and the table says so.')
    print()

    print('%-22s %-11s %s' % ('field', 'default', 'bodies that differ'))
    for key, entry in db['parameters'].items():
        odd = set()
        for b in db['bodies']:
            for f in flat_fields(b):
                if prefix_for(db, f) != key:
                    continue
                status, _, scope = resolve(db, b, f)
                if scope == 'override' and status != entry['status']:
                    odd.add('%s.%s:%s' % (b['name'], f, status))
        shown = ', '.join(sorted(odd))
        print('%-22s %-11s %s' % (key, entry['status'], shown if len(shown) <= 70 else shown[:67] + '...'))

    print()
    print('Exceptions, with the reason each body differs from its field default:')
    for b in db['bodies']:
        for f, ov in sorted(b.get('provenance', {}).items()):
            print('  %-15s %-22s %-10s %s' % (b['name'], f, ov['status'], ov['note'][:70]))

    print()
    print('Unresearched, falls back to a slider: %s' % ', '.join(
        '%s %s' % (b['name'], f) for b in db['bodies']
        for f, known in (('olpf', b['pipe']['olpfKnown']), ('bits', b['pipe']['bitsKnown'])) if not known))
    print('A CCD cannot carry column pattern, a sensor with no CFA cannot have a demosaic quantum, and a')
    print('subsampled delivery follows its bit depth - check_provenance() refuses all three.')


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



def sync_lens_tables(db):
    """Shared surface/protector controls are live Camera Link sliders; no F-J tables remain."""
    text = LINK.read_text(encoding='utf-8')
    removed = [k for k in 'FGHIJ' if ('HC_PROFILE_' + k) in text]
    if removed:
        raise SystemExit('HC_PROFILE_%s table(s) still present in HC_CameraLink.fx' % '/'.join(removed))
    print('HC_PROFILE_F/G/H/I/J are gone; surface/protector values come from live sliders')
    return 0


def main(argv):
    db = load()
    if '--check-lenses' in argv:
        return check_lenses(db)
    if '--sync-lens-tables' in argv:
        sync_lens_tables(db)
        return check_lenses(db)
    if '--check-provenance' in argv:
        return check_provenance(db)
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
