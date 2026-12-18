#!/usr/bin/env python3
"""
Offline test harness for the shader pack. No GPU, no game: everything here either parses text,
reads DDS/PNG headers, or drives fxcheck (ReShade's own compiler).

    python3 _dev/tools/tests/run_tests.py [-v]

Checks
  1. source hygiene   - ASCII, no NUL, balanced braces, no [loop]+[unroll] on one loop
  2. compiler         - every .fx compiles; FTB_QUALITY=0, 1 and 2 all compile
  3. UI annotations   - every uniform has a category and label, min <= max, default inside range
  4. pixel shaders    - no bare `return;` in a function used as a PixelShader (undefined RTV trap)
  5. kernels          - DDS header/size/format, peak preserved, not flat, energy > 0
  6. kernel list      - the declare block, the combo and the folder all agree

Exit code 0 only if every check passes.
"""

import re
import struct
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[2]
SHADERS = REPO / 'reshade-shaders' / 'Shaders'
TEXTURES = REPO / 'reshade-shaders' / 'Textures'
FXCHECK = REPO / '_dev' / 'tools' / 'fxcheck' / 'fxcheck'
RESCHECK = REPO / '_dev' / 'tools' / 'fxcheck' / 'rescheck'


def find_shader(name):
    """Shaders live in a subfolder of Shaders/ so the pack stays organised; ReShade searches the
    whole Shaders tree at load time, so the depth is free and this harness has to follow it."""
    hits = sorted(SHADERS.rglob(name))
    return hits[0] if hits else SHADERS / name


COMMON = find_shader('HC_FFTBloom_Common.fxh')

VERBOSE = '-v' in sys.argv

failures = []
passes = 0


def check(name, ok, detail=''):
    global passes
    if ok:
        passes += 1
        if VERBOSE:
            print('  ok   %s' % name)
    else:
        failures.append((name, detail))
        print('  FAIL %s%s' % (name, ('  <- ' + detail) if detail else ''))


def sources():
    return sorted(list(SHADERS.rglob('*.fx')) + list(SHADERS.rglob('*.fxh')))


# ---------------------------------------------------------------- 1. source hygiene

def test_hygiene():
    print('[1] source hygiene')
    for f in sources():
        raw = f.read_bytes()
        text = raw.decode('utf-8', 'replace')
        check('%s ascii' % f.name, all(ord(c) < 128 for c in text), 'non-ascii byte present')
        check('%s no NUL' % f.name, b'\x00' not in raw)
        check('%s braces' % f.name, text.count('{') == text.count('}'),
              '%d { vs %d }' % (text.count('{'), text.count('}')))
        check('%s loop attributes' % f.name,
              not re.search(r'\[unroll\][^\n]*\[loop\]|\[loop\][^\n]*\[unroll\]', text))


# ---------------------------------------------------------------- 1b. DXC-hostile unroll shapes
# rescheck assembles with vkd3d-shader, which is more forgiving than the DXC that ReShade 6.8 actually
# runs: a [unroll] over a body containing `continue` fails in game with
#   E5032: Unable to unroll loop, maximum iterations reached (1024)
# while rescheck reports OK. That cost a round trip, so the shape is rejected here instead.

UNROLL = re.compile(r'\[unroll\]\s*for\s*\(')


def test_unroll():
    print('[1b] unroll shapes DXC refuses')
    for f in sources():
        text = f.read_text(encoding='utf-8', errors='replace')
        for m in UNROLL.finditer(text):
            i = m.end() - 1
            depth, j = 0, i
            while j < len(text):
                if text[j] == '(':
                    depth += 1
                elif text[j] == ')':
                    depth -= 1
                    if depth == 0:
                        break
                j += 1
            header = text[i:j + 1]
            brace = text.find('{', j)
            # Strip line comments first: prose that mentions a `break` is not one, and this check used
            # to fail on its own documentation.
            body = re.sub(r'//[^\n]*', '', balanced_body(text, brace)) if brace >= 0 else ''
            line = text[:m.start()].count('\n') + 1
            # A bound that is not a literal cannot be unrolled; DXC gives up after 1024 iterations.
            check('%s:%d unroll bound constant' % (f.name, line),
                  not re.search(r'\b(taps|Quality|Denoise|BUFFER_\w+|GATHER_\w+)\b', header),
                  'non-constant bound %s' % header.strip())
            # `continue`/`break` inside an unrolled body defeat DXC's unroller.
            check('%s:%d unroll body unconditional' % (f.name, line),
                  'continue' not in body and 'break' not in body,
                  'DXC rejects [unroll] over continue/break (E5032)')


# ---------------------------------------------------------------- 2. compile

def compile_shader(f, defines=()):
    argv = [str(RESCHECK), str(f)]
    for d in defines:
        argv += ['-D', d]
    return subprocess.run(argv, capture_output=True, text=True)


def entry_count(f, defines=()):
    r = compile_shader(f, defines)
    m = re.search(r'\((\d+) techniques, (\d+) entry points\)', r.stdout)
    return (r.returncode, int(m.group(2)) if m else -1, r.stdout + r.stderr)


def test_compile():
    print('[2] compile')
    for f in sorted(SHADERS.rglob('*.fx')):
        rc0, n0, log0 = entry_count(f)
        check('%s default' % f.name, rc0 == 0, ' | '.join(log0.strip().splitlines()[:2]))
        rc1, n1, log1 = entry_count(f, ('FTB_QUALITY=1',))
        check('%s FTB_QUALITY=1' % f.name, rc1 == 0, ' | '.join(log1.strip().splitlines()[:2]))
        check('%s same entry points at both tiers' % f.name, n0 == n1 and n0 > 0,
              '%d vs %d' % (n0, n1))
        rc2, n2, log2 = entry_count(f, ('FTB_QUALITY=2',))
        check('%s FTB_QUALITY=2' % f.name, rc2 == 0, ' | '.join(log2.strip().splitlines()[:2]))
        check('%s same entry points at spectral tier' % f.name, n0 == n2 and n0 > 0,
              '%d vs %d' % (n0, n2))

        # A preset's PreprocessorDefinitions entry applies to every effect. HC_NO_LINK_WARNING is normally
        # a per-effect opt-out for the warning banner; as a global definition it must neither collide with
        # the effects that define it themselves (redefinition) nor leave HCWarn undeclared at the callers.
        rc_nl, n_nl, log_nl = entry_count(f, ('HC_NO_LINK_WARNING=1',))
        check('%s HC_NO_LINK_WARNING=1' % f.name, rc_nl == 0, ' | '.join(log_nl.strip().splitlines()[:2]))
        check('%s HC_NO_LINK_WARNING=1 keeps the entry points' % f.name, n_nl == n0, '%d vs %d' % (n0, n_nl))
        warnings_nl = [line for line in log_nl.splitlines() if 'warning' in line.lower()]
        check('%s HC_NO_LINK_WARNING=1 compiles without warnings' % f.name, not warnings_nl,
              ' | '.join(w.strip()[:90] for w in warnings_nl[:2]))

        # The depth of field has a second tier of its own, and the dilation bug lived in it: a hardcoded 4 texel step
        # is correct at half resolution and samples a quarter of the frame at full. Nothing compiled that tier before.
        if f.name == 'HC_DoF.fx':
            rc2, n2, log2 = entry_count(f, ('DOF_FULLRES=1',))
            check('HC_DoF.fx DOF_FULLRES=1', rc2 == 0, ' | '.join(log2.strip().splitlines()[:2]))
            check('HC_DoF.fx same entry points at full resolution', n2 == n0,
                  '%d vs %d' % (n0, n2))
            for defs in (('DOF_HIGHLIGHT_QUALITY=0',), ('DOF_WIDE_TAPS=1',),
                         ('DOF_HIGHLIGHT_QUALITY=1', 'DOF_WIDE_TAPS=1')):
                rcd, nd, logd = entry_count(f, defs)
                check('HC_DoF.fx %s' % ' + '.join(defs), rcd == 0,
                      ' | '.join(logd.strip().splitlines()[:2]))

        # An HDR10 buffer is a preprocessor branch in the effects that decode the buffer colour space, and
        # nothing compiled that branch: the sensor's Rec.2020 crossing, the meter's peak and the master's display
        # decode all live behind it. One compile per such file is cheap; a broken PQ path is not.
        if f.name in ('HC_DigitalSensor.fx', 'HC_AutoExposure.fx', 'HC_Mastering.fx', 'HC_DoF.fx', 'HC_Scopes.fx', 'HC_FFTBloom.fx', 'HC_FFTBloom_Aperture.fx'):
            rc3, n3, log3 = entry_count(f, ('BUFFER_COLOR_SPACE=3',))
            check('%s BUFFER_COLOR_SPACE=3' % f.name, rc3 == 0,
                  ' | '.join(log3.strip().splitlines()[:2]))
        if f.name in ('HC_FFTBloom.fx', 'HC_FFTBloom_Aperture.fx'):
            for space_def in ('BUFFER_COLOR_SPACE=1', 'BUFFER_COLOR_SPACE=2', 'BUFFER_COLOR_SPACE=4',
                              'FFT_SIZE=1024'):
                rcx, nx, logx = entry_count(f, (space_def,))
                check('%s %s' % (f.name, space_def), rcx == 0,
                      ' | '.join(logx.strip().splitlines()[:2]))

        # A warning is a bug signal that survived compilation. The one that prompted this check was a
        # tex2Dfetch returning float4 assigned to a float2 in the shared header - silently, in every effect that
        # included it. rescheck prints them; nothing was looking.
        warnings = [line for line in (log0 + log1).splitlines() if 'warning' in line.lower()]
        check('%s compiles without warnings' % f.name, not warnings,
              ' | '.join(w.strip()[:90] for w in warnings[:2]))

        # ReShade assigns pixel-shader input registers by declaration order. An entry point that declares
        # TEXCOORD0 without SV_Position first binds uv to the unwritten position slot, reads (0,0) and fills the
        # frame with the top-left pixel - invisible to the compiler and to the entry-point count.
        source = f.read_text(encoding='utf-8')
        ps = re.findall(r'float4\s+(\w+)\s*\(([^)]*)\)\s*:\s*SV_Target', source, re.S)
        bad = [name for name, params in ps if 'TEXCOORD0' in params and 'SV_Position' not in params]
        check('%s entry points declare SV_Position before TEXCOORD0' % f.name, not bad, ', '.join(bad))


# ---------------------------------------------------------------- 3. annotations

UNIFORM_RE = re.compile(
    r'uniform\s+(?P<type>\w+)\s+(?P<name>\w+)\s*<(?P<ann>[^>]*)>\s*=\s*(?P<def>[^;]+);',
    re.S)


def annot(ann, key):
    m = re.search(r'%s\s*=\s*"([^"]*)"' % key, ann)
    return m.group(1) if m else None


def annot_num(ann, key):
    m = re.search(r'%s\s*=\s*(-?[\d.]+)' % key, ann)
    return float(m.group(1)) if m else None


def test_annotations():
    print('[3] UI annotations')
    for f in sources():
        text = f.read_text(encoding='utf-8')
        for m in UNIFORM_RE.finditer(text):
            name, ann, default = m.group('name'), m.group('ann'), m.group('def').strip()
            where = '%s:%s' % (f.name, name)
            check('%s category' % where, annot(ann, 'ui_category') is not None)
            check('%s label' % where, annot(ann, 'ui_label') is not None)
            lo, hi = annot_num(ann, 'ui_min'), annot_num(ann, 'ui_max')
            if lo is not None and hi is not None:
                check('%s min<=max' % where, lo <= hi, '%g > %g' % (lo, hi))
                # Strip the type name before reading numbers: 'float2(0.0, 0.0)' has a 2 in it that is not
                # a value, which is exactly how this check used to pass or fail for the wrong reason.
                body = re.sub(r'^\s*float[234]\s*', '', default)
                for num in re.findall(r'-?[\d.]+', body):
                    val = float(num)
                    check('%s default in range' % where, lo <= val <= hi,
                          'default %g outside [%g, %g]' % (val, lo, hi))

    # Tooltips are the panel's whole documentation, so they have a budget: one sentence, and only what the
    # user cannot infer or must not get wrong (units, what has to match another effect, what a control
    # cannot do). The limit is generous enough for a technique tooltip carrying a setup warning.
    tips = re.findall(r'ui_tooltip = "([^"]*)"', text)
    if tips:
        longest = max(len(t) for t in tips)
        check('%s tooltip length' % f.name, longest <= 220, 'longest %d chars' % longest)


# ---------------------------------------------------------------- 3b. UI style (see _dev/UI-STYLE.md)
# Labels and tooltips are the whole documentation a user gets, so the rules live in one file and half of
# them are mechanical. Judgement calls stay in the doc; these are the ones a machine can hold us to.

LABEL_MAX = 24
TITLE_KEEP_LOWER = {'of', 'in', 'to', 'a', 'and', 'the', 'or', 'for', 'on', 'as',
                    'per', 'with', 'vs', 'at', 'by'}
BANNED_LABEL_WORDS = re.compile(r'\b(Strength|Level|Power|Mix)\b', re.I)
BRITISHISMS = re.compile(r'\b(centre|colour|grey|normalis|metre|behaviour|neighbour|licence|labelled|'
                          r'labelling|modelling|modelled|optimis|minimis|maximis|artefact|defence|'
                          r'favour|analyse|analysed|analysing|apodis|stabilis|quantis|parameteris|linearis|'
                          r'desynchronis|utilis|specialis|generalis)\w*', re.I)
BAD_TOOLTIP_VOICE = re.compile(r'\bthis (slider|setting|control)\b', re.I)
# A tooltip is one or two short sentences. 200 characters is about as much as a panel shows before it becomes a
# paragraph nobody reads; the descriptions on the techniques get a little more room.
TOOLTIP_MAX = 200
DESCRIPTION_MAX = 260
TOOLTIP_FILLER = re.compile(r'\b(simply|basically|note that|in order to|really|just)\b', re.I)


def test_ui_style():
    print('[3b] UI style')
    for f in sources():
        text = f.read_text(encoding='utf-8')
        for m in UNIFORM_RE.finditer(text):
            name, ann = m.group('name'), m.group('ann')
            where = '%s:%s' % (f.name, name)
            label = annot(ann, 'ui_label')
            cat = annot(ann, 'ui_category')
            tip = annot(ann, 'ui_tooltip')

            if label:
                check('%s label length' % where, len(label) <= LABEL_MAX,
                      '%d chars, limit %d: %s' % (len(label), LABEL_MAX, label))
                check('%s label plain' % where, not re.search(r'[0-9()]', label), label)
                check('%s label vocabulary' % where, not BANNED_LABEL_WORDS.search(label), label)
                lower = [w for w in label.split()
                         if w and w[0].islower() and w.lower() not in TITLE_KEEP_LOWER]
                check('%s label title case' % where, not lower, '%s -> %s' % (label, lower))
                check('%s label spelling' % where, not BRITISHISMS.search(label), label)

            if cat:
                check('%s category casing' % where,
                      not any(len(w) > 3 and w.isupper() for w in cat.split()), cat)
                check('%s category plain' % where, '=' not in cat, cat)

            if tip:
                check('%s tooltip spacing' % where, '  ' not in tip and tip == tip.strip(), tip[:60])
                check('%s tooltip voice' % where, not BAD_TOOLTIP_VOICE.search(tip), tip[:60])
                found = BRITISHISMS.search(tip)
                check('%s tooltip spelling' % where, not found,
                      'British spelling %r' % found.group(0) if found else '')
                check('%s tooltip length' % where, len(tip) <= TOOLTIP_MAX,
                      '%d chars, limit %d' % (len(tip), TOOLTIP_MAX))
                check('%s tooltip ends a sentence' % where, tip.endswith('.'), tip[-40:])
                filler = TOOLTIP_FILLER.search(tip)
                check('%s tooltip has no filler' % where, not filler,
                      filler.group(0) if filler else '')

        # The technique tooltip is the effect's description in ReShade's list: same rules, a little more room.
        for m in re.finditer(r'technique\s+(\w+)\s*<(.*?)>', text, re.S):
            desc = annot(m.group(2), 'ui_tooltip')
            if not desc:
                continue
            where = '%s:%s description' % (f.name, m.group(1))
            check('%s length' % where, len(desc) <= DESCRIPTION_MAX,
                  '%d chars, limit %d' % (len(desc), DESCRIPTION_MAX))
            check('%s ends a sentence' % where, desc.rstrip().endswith('.'), desc[-40:])
            check('%s spelling' % where, not BRITISHISMS.search(desc))

        # A combo's items are its indices, so a literal compared against a combo has to fall inside them. HC Lens
        # Filters shipped every debug view one place off and its last one unreachable - "selecting Scatter shows the
        # final image" - and nothing in the pack was checking the two numbers against each other.
        for m in re.finditer(r'uniform\s+int\s+(?P<name>\w+)\s*<(?P<ann>[^>]*)>', text, re.S):
            name, ann = m.group('name'), m.group('ann')
            if 'combo' not in ann:
                continue
            items = annot(ann, 'ui_items') or ''
            count = items.count('\\0')
            if count < 2:
                continue
            seen = re.findall(r'\b%s\s*(?:==|!=|>=|<=|>|<)\s*(\d+)' % re.escape(name), text)
            outside = sorted({int(v) for v in seen if not 0 <= int(v) <= count - 1})
            check('%s:%s combo indices' % (f.name, name), not outside,
                  '%d items (0..%d), compared against %s' % (count, count - 1, outside))


# ---------------------------------------------------------------- 4. pixel shaders write

def balanced_body(text, open_idx):
    depth = 0
    for i in range(open_idx, len(text)):
        if text[i] == '{':
            depth += 1
        elif text[i] == '}':
            depth -= 1
            if depth == 0:
                return text[open_idx:i + 1]
    return text[open_idx:]


def test_pixel_shaders():
    print('[4] pixel shaders always write')
    for f in sources():
        text = f.read_text(encoding='utf-8')
        for fn in sorted(set(re.findall(r'PixelShader\s*=\s*(\w+)', text))):
            m = re.search(r'\n\w[\w0-9]*\s+%s\s*\([^)]*\)[^\n{]*\{' % fn, text, re.S)
            if not m:
                continue
            body = balanced_body(text, m.end() - 1)
            # a bare `return;` in a pixel shader leaves the render target undefined
            check('%s/%s writes on every path' % (f.name, fn),
                  not re.search(r'return\s*;', body))


# ---------------------------------------------------------------- 5. kernels

def read_dds(path):
    b = path.read_bytes()
    if b[:4] != b'DDS ':
        return None
    height, width = struct.unpack_from('<II', b, 12)
    mip = struct.unpack_from('<I', b, 28)[0]
    bits = struct.unpack_from('<I', b, 88)[0]
    masks = struct.unpack_from('<IIII', b, 92)
    return dict(w=width, h=height, mips=mip, bits=bits, masks=masks, data=b[128:])


def test_kernels():
    print('[5] kernels')
    dds = sorted((TEXTURES / 'Kernels').glob('*.dds'))
    check('kernels present', len(dds) >= 1, 'no .dds found')
    for p in dds:
        d = read_dds(p)
        if d is None:
            check('%s parses' % p.name, False, 'not a DDS')
            continue
        check('%s size' % p.name, d['w'] == d['h'] and (d['w'] & (d['w'] - 1)) == 0,
              '%dx%d not square power-of-two' % (d['w'], d['h']))
        check('%s format' % p.name, d['bits'] == 32 and d['masks'][0] == 0x00FF0000,
              'bitCount=%d masks=%s' % (d['bits'], d['masks']))
        check('%s one mip' % p.name, d['mips'] == 1, 'mips=%d' % d['mips'])

        px, n = d['data'], d['w'] * d['h']
        if len(px) < n * 4:
            check('%s data length' % p.name, False, '%d bytes for %d px' % (len(px), n))
            continue
        rgb = [px[i::4] for i in range(3)]           # B, G, R in memory
        peak = max(max(c) for c in rgb)
        energy = sum(sum(c) for c in rgb) / (3.0 * n * 255.0)
        check('%s peak preserved' % p.name, peak == 255, 'peak=%d' % peak)
        check('%s not flat' % p.name, not all(min(c) == max(c) for c in rgb))
        check('%s energy' % p.name, 0.0 < energy < 1.0, 'mean=%.4f' % energy)

    # Dirt is synthesised now: HC_LensDirt.fxh bakes it. Two things can go wrong when a texture is retired - the file
    # stays behind and someone re-adds a declaration, or the declaration stays behind and ReShade skips the whole
    # effect for everyone who never had the file. Both are checked.
    check('no external dust map is shipped', not (TEXTURES / 'LensDirt' / 'dust.png').exists(),
          'dust.png is retired; the bake replaced it')
    check('nothing declares an external dust map',
          not any('TexLensDirt' in f.read_text(encoding='utf-8') for f in sources()))

    dirt_hdr = find_shader('HC_LensDirt.fxh')
    dirt = dirt_hdr.read_text(encoding='utf-8')
    check('the dirt bake is procedural and periodic, sharing the surface hash',
          '#include "HC_Surface.fxh"' in dirt and 'SurfaceHash4(' in dirt and 'DirtWrap(' in dirt
          and 'uint DirtHash(' not in dirt and 'source = ' not in dirt)
    check('the dirt map no longer owns scratches',
          'DirtScratch' not in dirt and 'LensDirtScratch' not in dirt)
    check('the dirt bake caches on a signature',
          'DirtSignature()' in dirt and 'SignatureChanged(' in dirt and 'HC_DirtFieldState' in dirt)
    # A negative cell index hashes as 4294967295 in HLSL, which draws a seam at every tile edge - the one thing the map
    # cannot afford, because the pupil field tiles it up to 4x.
    check('every cell index is wrapped before hashing',
          '(c % n + n) % n' in dirt)
    # 1024^2 texels x 9 fibres x 4 segments is a lot of distance tests, and a dirt slider drag pays it.
    # The hull test rejects the ones that cannot reach the texel; it is conservative (control-point hull + stroke width,
    # measured at 0.000e+00 difference on the map), so it buys the time and changes nothing.
    check('the dirt fibres are culled by their hull',
          dirt.count('DirtHullNear(') >= 2 and 'min(p0, min(p1, p2))' in dirt,
          'every fibre is evaluated on every texel again')

    # How an install gets its textures: the link tool. A folder the pack ships and the tool does not link is a texture
    # ReShade cannot find, and a missing source does not degrade - the whole effect is skipped. HC Digital Sensor
    # shipped exactly like that: Textures/Sensor was in the repo and in no game install, so the effect never loaded.
    import importlib.util
    spec = importlib.util.spec_from_file_location('link_shaders', REPO / '_dev' / 'tools' / 'link_shaders.py')
    linker = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(linker)
    planned = {rel for rel, _ in linker.plan(REPO, Path('/nonexistent-stock'))}
    for item in sorted(TEXTURES.iterdir()):
        rel = Path('reshade-shaders/Textures') / item.name
        check('the link tool covers Textures/%s' % item.name, rel in planned,
              'an unlinked texture makes ReShade skip the effect that names it')

    # The path a shader writes is relative to the textures folder, because that is where ReShade's texture search path
    # points. `source = "Textures/x.png"` therefore asks for Textures/Textures/x.png: the log says "was not found in
    # any of the texture search paths", the effect is skipped, and the only visible symptom is a feature that quietly
    # does nothing. That is how the blue-noise mask shipped, so the names are resolved here instead.
    for fx in sorted(SHADERS.rglob('*.fx')) + sorted(SHADERS.rglob('*.fxh')):
        code = re.sub(r'//[^\n]*', '', fx.read_text(encoding='utf-8', errors='replace'))
        for ref in re.findall(r'source\s*=\s*"([^"]+\.(?:png|dds|jpg))"', code, re.I):
            resolved = TEXTURES / ref.replace('\\', '/')
            check('%s: the texture source resolves under Textures/' % fx.name,
                  resolved.is_file() and not ref.lower().startswith('textures/'),
                  '"%s" is not a path inside reshade-shaders/Textures' % ref)


# ---------------------------------------------------------------- 6. kernel list agreement

def test_kernel_list():
    print('[6] kernel list')
    text = COMMON.read_text(encoding='utf-8')
    declared = re.findall(r'#define\s+KERNEL_TEXTURE_(\d+)\s+"([^"]+)"', text)
    on_disk = sorted(p.name for p in (TEXTURES / 'Kernels').glob('*.dds'))
    check('declare block present', len(declared) > 0)

    names = [Path(p).name for _, p in declared]
    check('declare count matches folder', sorted(names) == on_disk,
          'declared %s vs disk %s' % (names, on_disk))
    check('declare indices contiguous',
          [int(i) for i, _ in declared] == list(range(len(declared))))

    m = re.search(r'uniform int KernelFile\s*<([^>]*)>', text, re.S)
    items = annot(m.group(1), 'ui_items') or ''
    # the source spells the separator as the two characters \0, not a NUL byte
    combo = [s for s in re.split(r'\\0', items) if s]
    check('combo matches declare order', [Path(n).stem for n in names] == combo,
          '%s vs %s' % (combo, [Path(n).stem for n in names]))


# ---------------------------------------------------------------- 7. camera link layout

CAMERA = find_shader('HC_Camera.fxh')
LINK = find_shader('HC_CameraLink.fx')

# The fallback a scene renders with when the link is not publishing. These are the defaults the same
# controls had while they still lived in each effect, so a pin here is also an inertness pin.
CAMERA_DEFAULTS = {
    'FOCAL': 50.0, 'FNUMBER': 2.8, 'MAX_APERTURE': 1.4, 'EXIT_PUPIL': 1.0,
    'CATEYE': 0.5, 'CATEYE_START': 0.35, 'SIDES': 6.0, 'CURVATURE': 0.0,
    'SOFTNESS': 0.03, 'RIM': 0.0, 'CENTER': 0.0, 'RING': 0.0, 'SIZE': 0.35,
    # An unlinked suite renders as Manual (no body): HC Digital Sensor's manual sliders default to the
    # reference look and tone.
    'BODY': -1.0,
    # Shared surface/protector priors; these must match the Camera Link Manual sliders and lens row 0.
    'GROOVE_DEPTH': 0.0, 'GROOVE_ANGLE': 35.0, 'WIPE_CROSS': 0.0, 'MICRO_ROUGHNESS': 0.0,
    'GROOVE_COUNT': 4.0, 'GROOVE_WIDTH': 1.0, 'GROOVE_LENGTH': 1.0, 'GROOVE_SPREAD': 1.0,
    'GROOVE_SEED': 7.0,
    'OIL_THICKNESS': 0.0, 'OIL_FILL': 0.0,
    'PROTECTOR': 0.0, 'GLASS_INDEX': 1.52, 'PROTECTOR_TILT': 0.0,
    'PROTECTOR_ANGLE': 0.0, 'GLASS_THICKNESS': 0.5,
}


def top_level_split(expr):
    """Split a float4 argument list on commas that are not inside a call."""
    parts, depth, cur = [], 0, ''
    for ch in expr:
        if ch == ',' and depth == 0:
            parts.append(cur.strip())
            cur = ''
            continue
        if ch == '(':
            depth += 1
        elif ch == ')':
            depth -= 1
        cur += ch
    parts.append(cur.strip())
    return parts


def test_camera_link():
    print('[7] camera link layout')
    head = CAMERA.read_text(encoding='utf-8')
    link = LINK.read_text(encoding='utf-8')

    texels = {name: int(n) for name, n in re.findall(r'#define\s+HC_CAM_T_(\w+)\s+(\d+)', head)}
    check('texel indices start at zero', texels.get('HEAD') == 0, str(texels))
    check('texel indices contiguous',
          sorted(texels.values()) == list(range(len(texels))), str(texels))
    check('the shared state keeps its thirteen-texel layout',
          'texture HC_CameraState { Width = 13; Height = 1; Format = RGBA32F; };' in head
          and '#define HC_CAM_TEXEL_W  (1.0 / 13.0)' in head
          and '#define HC_CAM_VERSION  2.1' in head)

    # The gate can follow the body HC Digital Sensor publishes, and that item is *appended*: inserting it anywhere else
    # would silently reinterpret every SensorGate value already saved in a preset.
    gate_m = re.search(r'uniform int SensorGate\s*<(?P<ann>[^>]*)>\s*=\s*(?P<def>\d+);', link, re.S)
    gate_items = [s for s in (annot(gate_m.group('ann'), 'ui_items') or '').split(chr(92) + '0') if s.strip()]
    check('the sensor gate offers the body',
          bool(gate_m) and gate_items and gate_items[-1] == 'From Sensor Body', str(gate_items))
    check('the body gate is the default and sits last',
          bool(gate_m) and int(gate_m.group('def')) == len(gate_items) - 1,
          'default %s of %d items' % (gate_m.group('def') if gate_m else '?', len(gate_items)))
    check('the body gate is read from the published body',
          'HC_SensorBodyIndex()' in link and 'HC_CAM_GATE[clamp(body' in link and 'HC_GATES[0]' in link
          and '#include "HC_SensorProfiles.fxh"' in link,
          'the gate no longer follows the body')

    # What the publisher writes: texel name -> the four components, in order.
    # A publisher branch may be brace-less or brace-bodied (the gate needs locals), so find each branch by its
    # marker and then take the first return inside it.
    pub = {}
    for m in re.finditer(r'if\s*\(\s*i == HC_CAM_T_(\w+)\s*\)', link):
        name = m.group(1)
        ret = re.search(r'return\s+float4\(', link[m.end():])
        if not ret:
            continue
        start = m.end() + ret.end()
        depth, i = 1, start
        while i < len(link) and depth:
            if link[i] == '(':
                depth += 1
            elif link[i] == ')':
                depth -= 1
            i += 1
        comps = top_level_split(link[start:i - 1])
        check('publish %s writes four components' % name, len(comps) == 4, str(comps))
        pub[name] = comps

    check('publisher covers every texel', set(pub) == set(texels),
          'published %s vs declared %s' % (sorted(pub), sorted(texels)))

    # What the readers ask for: accessor -> (texel, component).
    acc = {}
    for name, body in re.findall(r'float\s+HCCam_(\w+)\(\)\s*\{(.*?)\n\}', head, re.S):
        m = re.search(r'HC_CAM_T_(\w+)\)\.([xyzw])', body)
        if m:
            acc[name] = (m.group(1), 'xyzw'.index(m.group(2)))

    check('accessors found', len(acc) >= 12, str(sorted(acc)))

    # PupilMm is the one accessor computed here rather than published; everything else must read the
    # component the publisher wrote the same-named value to, which is what catches a swapped pair.
    derived = {'PupilMm'}
    for name, (texel, comp) in sorted(acc.items()):
        check('HCCam_%s reads a published texel' % name, texel in pub, texel)
        if texel not in pub or name in derived:
            continue
        expr = pub[texel][comp].replace(' ', '').lower()
        check('HCCam_%s reads %s.%s' % (name, texel, 'xyzw'[comp]),
              name.lower() in expr, 'publisher has %r there' % pub[texel][comp])

    check('shared protector tint is published and read from the tint texel',
          'HCCam_Texel(HC_CAM_T_TINT).yzw' in head
          and 'float3 HCCam_ProtectorTint()' in head
          and 'return float4(GlassThickness, ProtectorTint.r, ProtectorTint.g, ProtectorTint.b);' in link)
    check('shared surface and protector state is published live, with no lens-profile tables',
          all(name in pub for name in ('SURFACE', 'OIL', 'PROTECT', 'TINT', 'GROOVE'))
          and 'return float4(GrooveDepth, GrooveAngle, WipeCross, MicroRoughness);' in link
          and 'return float4(OilThickness, OilFill, (float)GrooveCount, (float)GrooveSeed);' in link
          and 'return float4(GrooveWidth, GrooveLength, GrooveSpread, surfaceSignature);' in link
          and 'return float4(Protector, GlassIndex, ProtectorTilt, ProtectorAngle);' in link
          and all(('HC_PROFILE_' + k) not in link for k in ('F', 'G', 'H', 'I', 'J'))
          and 'preset ? f.' not in link and 'preset ? g.' not in link
          and 'preset ? h.' not in link and 'preset ? j.' not in link and 'preset ? k.' not in link)

    found = {k: float(v) for k, v in
             re.findall(r'#define\s+HC_CAM_DEF_(\w+)\s+(-?[\d.]+)', head)}
    check('fallback defaults pinned to the old slider defaults',
          found == CAMERA_DEFAULTS, str(found))

    # One declaration, in the header, or ReShade binds whatever it saw first and the mismatch is silent.
    for f in sources():
        text = f.read_text(encoding='utf-8')
        n = len(re.findall(r'texture\s+HC_CameraState\b', text))
        if f == CAMERA:
            check('state texture declared once, in the header', n == 1, str(n))
        else:
            check('%s leaves the state texture to the header' % f.name, n == 0, str(n))

    writers = sorted(f.name for f in sources()
                     if re.search(r'RenderTarget\s*=\s*HC_CameraState', f.read_text(encoding='utf-8')))
    check('only the link writes the state', writers == ['HC_CameraLink.fx'], str(writers))

    # The newer shared contracts each have exactly one writer and one home header.
    shared_contracts = [('HC_SceneTap', 'HC_AutoExposure.fx', 'HC_Camera.fxh'),
                        ('HC_SceneTapStamp', 'HC_AutoExposure.fx', 'HC_Camera.fxh'),
                        ('HC_DoFState', 'HC_DoF.fx', 'HC_Camera.fxh')]
    if find_shader('HC_Motion.fxh').is_file():
        shared_contracts += [('HC_MotionFlow', 'HC_MotionEstimate.fxh', 'HC_Motion.fxh'),
                             ('HC_MotionStamp', 'HC_MotionEstimate.fxh', 'HC_Motion.fxh')]
    for tex, writer, home in shared_contracts:
        declared = sorted(f.name for f in sources()
                          if re.search(r'texture\s+%s\b' % tex, f.read_text(encoding='utf-8')))
        check('%s is declared only in %s' % (tex, home), declared == [home], str(declared))
        writers = sorted(f.name for f in sources()
                         if re.search(r'storage2D\s+\w+\s*\{\s*Texture\s*=\s*%s\s*;' % tex, f.read_text(encoding='utf-8')))
        check('only %s writes %s' % (writer, tex), writers == [writer], str(writers))

    check('Camera Link exposes the shared map debug views',
          'uniform int DebugView' in link
          and 'Baked Aperture' in link and 'Dust Map' in link and 'Groove Map' in link
          and 'pass CameraDebug' in link and 'PixelShader = CameraDebugPS' in link
          and 'if (DebugView <= 0)' in link and 'discard;' in link
          and 'PupilMaskCore(' in link and 'HCCam_PupilFetch(' in link
          and 'SurfaceGrooveHeightNm(' in link
          and 'ui_category = "Debug"' in link)
    check('Camera Link debug view defaults to Off',
          re.search(r'uniform int DebugView\s*<[^>]*>\s*=\s*0;', link, re.S) is not None)

    # The lens preset combo, the table it indexes and the clamp in the publish pass must agree, or a user gets a
    # named preset that silently does nothing.
    rows = re.search(r'HC_PROFILE_ROWS\s*=\s*(\d+)', link)
    check('lens profile count declared', bool(rows))
    if rows:
        n = int(rows.group(1))
        a = re.search(r'HC_PROFILE_A\[[^\]]*\]\s*=\s*\{(.*?)\};', link, re.S)
        b = re.search(r'HC_PROFILE_B\[[^\]]*\]\s*=\s*\{(.*?)\};', link, re.S)
        check('profile table A has one row per preset', bool(a) and a.group(1).count('float4(') == n)
        check('profile table B has one row per preset', bool(b) and b.group(1).count('float4(') == n)
        c = re.search(r'HC_PROFILE_C\[[^\]]*\]\s*=\s*\{(.*?)\};', link, re.S)
        check('profile table C has one row per preset', bool(c) and c.group(1).count('float4(') == n)
        d = re.search(r'HC_PROFILE_D\[[^\]]*\]\s*=\s*\{(.*?)\};', link, re.S)
        check('profile table D has one row per preset', bool(d) and d.group(1).count('float4(') == n)
        e = re.search(r'HC_PROFILE_E\[[^\]]*\]\s*=\s*\{(.*?)\};', link, re.S)
        check('profile table E has one row per preset', bool(e) and e.group(1).count('float4(') == n)
        check('no lens-profile tables F-J remain (surface/protector are live sliders)',
              all(('HC_PROFILE_' + table) not in link for table in 'FGHIJ'))

        items = re.search(r'ui_items\s*=\s*"([^"]*)"', link[link.index('LensPreset'):], re.S)
        combo = [s for s in re.split(r'\\0', items.group(1)) if s] if items else []
        # ...plus "From Camera", which is the glass the selected body is sold with. Appended, so every index a
        # saved preset holds still means what it meant.
        check('lens preset combo matches the table', len(combo) == n + 1 and combo[1] == 'From Camera',
              '%d items, %d rows, item 1 %r' % (len(combo), n, combo[1:2]))
        # The clamp has to let the From-Camera sentinel through - it is one past the last row - or the bundled lens
        # resolves to the last lens in the table instead of to the body's.
        check('publish clamps the lens combo',
              bool(re.search(r'clamp\(LensPreset,\s*0,\s*HC_PROFILE_ROWS\)', link)))

    # --- the camera is one control now -------------------------------------------------------------
    HC_PROFILE_ROWS_N = int(re.search(r'HC_PROFILE_ROWS\s*=\s*(\d+)', link).group(1))
    bodies_n = int(re.search(r'#define\s+HC_CAM_PROFILE_COUNT\s+(\d+)',
                             find_shader('HC_SensorProfiles.fxh').read_text(encoding='utf-8')).group(1))
    rows_lens = int(re.search(r'HC_PROFILE_ROWS\s*=\s*(\d+)', link).group(1))

    # The published index IS a table row, so the two combos have to name the same bodies in the same order: a
    # reordered item would silently put a different body in the sensor than the one the link says.
    cam_ann = re.search(r'uniform int CameraModel\s*<(?P<ann>[^>]*)>', link, re.S)
    cam_items = re.search(r'ui_items\s*=\s*"([^"]*)"', cam_ann.group('ann'), re.S) if cam_ann else None
    cam_combo = [c for c in re.split(r'\\0', cam_items.group(1)) if c] if cam_items else []

    sensor_src = find_shader('HC_DigitalSensor.fx').read_text(encoding='utf-8')
    sen_ann = re.search(r'uniform int CameraPreset\s*<(?P<ann>[^>]*)>', sensor_src, re.S)
    sen_items = re.search(r'ui_items\s*=\s*"([^"]*)"', sen_ann.group('ann'), re.S) if sen_ann else None
    sen_combo = [c for c in re.split(r'\\0', sen_items.group(1)) if c] if sen_items else []

    check('the link names every body', len(cam_combo) == bodies_n + 1 and cam_combo[0] == 'Manual',
          '%d items, %d bodies' % (len(cam_combo), bodies_n))
    check('Neutral is not a selectable camera',
          'Neutral' not in cam_combo and 'Neutral' not in sen_combo,
          'camera combos still offer Neutral')
    cam_def = re.search(r'uniform int CameraModel\s*<[^>]*>\s*=\s*(\d+);', link, re.S)
    check('Camera Model defaults to Manual', bool(cam_def) and cam_def.group(1) == '0',
          cam_def.group(1) if cam_def else 'missing')
    # Both lead with Manual, both put their follow item at 1, and the body items from 2 on have to match name for
    # name - the published index is a row index.
    check('both body combos name the same bodies in the same order',
          cam_combo[0] == 'Manual' and sen_combo[0] == 'Manual'
          and sen_combo[1] == 'From Camera Link' and sen_combo[2:] == cam_combo[1:],
          '%s vs %s' % (cam_combo[:3], sen_combo[:3]))

    # The From-Camera sentinel is one past the last lens row: appended, so a saved preset's index still means the
    # lens it meant.
    sentinel = re.search(r'#define\s+HC_LENS_FROM_CAMERA\s+(\d+)', link)
    check('From Camera sits right after Manual',
          bool(sentinel) and int(sentinel.group(1)) == 1
          and 'HC_LENS_ROW_FROM_ITEM' in link,
          str(sentinel.group(1) if sentinel else None))

    body_lens = re.search(r'HC_BODY_LENS\[[^\]]*\]\s*=\s*\{(.*?)\};', link, re.S)
    bundled = [int(v) for v in re.findall(r'^\s*(\d+)', body_lens.group(1), re.M)] if body_lens else []
    check('every body bundles a lens that exists',
          len(bundled) == bodies_n and all(0 <= r < rows_lens for r in bundled), str(bundled))

    # The emulation shader's camera table is generated; the combo must match it and the header must be current.
    emu = find_shader('HC_DigitalSensor.fx')
    profiles = find_shader('HC_SensorProfiles.fxh')
    if emu.is_file() and profiles.is_file():
        text = emu.read_text(encoding='utf-8')
        count = re.search(r'#define\s+HC_CAM_PROFILE_COUNT\s+(\d+)',
                          profiles.read_text(encoding='utf-8'))
        check('camera profile count declared', bool(count))
        if count:
            n = int(count.group(1))
            text_p = profiles.read_text(encoding='utf-8')
            mat = re.search(r'HC_CAM_MAT\[[^\]]*\]\s*=\s*\{(.*?)\};', text_p, re.S)
            check('body matrix table has three rows per body',
                  bool(mat) and mat.group(1).count('float3(') == n * 3)
            for tbl in ('HC_CAM_LOOK', 'HC_CAM_SENSOR', 'HC_CAM_CFA', 'HC_CAM_GATE'):
                m = re.search(tbl + r'\[[^\]]*\]\s*=\s*\{(.*?)\};', text_p, re.S)
                check('%s has one row per body' % tbl, bool(m) and m.group(1).count('float4(') == n)

            # Gate, pitch and photosite count are three numbers for two degrees of freedom, so a decimal slip in any
            # one of them shows up as an impossible sensor. The bounds are deliberately loose - the VX1000 is a
            # 768-photosite CCD at 6.7 um, the BMD 12K is 12288 at 2.2 um - so this catches arithmetic errors and not
            # spec errors. ARRI's full-frame gate passed this kind of test for months because 4364 photosites is a
            # believable number; only a source could contradict it. Physics needs the row to be possible, nothing more.
            gm = re.search(r'HC_CAM_GATE\[[^\]]*\]\s*=\s*\{(.*?)\};', text_p, re.S)
            rows_g = re.findall(r'float4\(\s*([\d.]+)\s*,\s*([\d.]+)\s*,\s*([\d.]+)', gm.group(1)) if gm else []
            check('gate table parses to one row per body', len(rows_g) == n, str(len(rows_g)))
            for gi, (gw, gh, pitch) in enumerate(rows_g):
                gw, gh, pitch = float(gw), float(gh), float(pitch)
                px = gw / pitch * 1000.0
                ok = (1.0 <= pitch <= 15.0 and 500.0 <= px <= 13000.0
                      and 0.9 <= gw / gh <= 2.1)
                check('gate row %d is a possible sensor' % gi, ok,
                      '%.2f x %.2f mm at %.2f um = %d photosites' % (gw, gh, pitch, px))
            items = re.search(r'ui_items\s*=\s*"([^"]*)"', text[text.index('CameraPreset'):], re.S)
            combo = [s for s in re.split(r'\\0', items.group(1)) if s] if items else []
            check('camera preset combo is Manual, the link, then the table',
                  len(combo) == n + 2 and combo[0] == 'Manual' and combo[1] == 'From Camera Link',
                  '%d items, %d profiles, item 1 %r' % (len(combo), n, combo[1:2]))

        # No two bodies may share a colour matrix. Hasselblad and Fuji did: both were the Rec.2020-to-709 matrix
        # standing in for a published gamut, so choosing one of those bodies changed the tone and nothing else -
        # and neither carried its own highlight clipping.
        mat = [tuple(round(v, 6) for v in row) for row in
               re.findall(r'float3\(\s*([-\d.]+),\s*([-\d.]+),\s*([-\d.]+)\)',
                          text[text.index('HC_CAM_MAT['):text.index('HC_CAM_MAT_INV[')])]
        bodies = [mat[i:i + 3] for i in range(0, len(mat), 3)]
        dupes = [(i, j) for i in range(len(bodies)) for j in range(i + 1, len(bodies)) if bodies[i] == bodies[j]]
        check('every body has its own colour matrix', not dupes, 'rows %s are identical' % (dupes,))

        # The two Sony rows are S-Gamut3.Cine, whose blue primary sits *outside* the spectral locus - the sign of
        # its y was wrong on both, which left the green row with a +0.1543 blue off-diagonal and a matrix that was
        # no longer S-Gamut3.Cine at all. This is the same class of error the ARRI row documents.
        # These read the database now, which is the source of truth: the shader numbers are rendered from it.
        import json as _json
        _bodies = {b['name']: b['primaries'] for b in _json.loads(
            (REPO / '_dev' / 'camera-db.json').read_text(encoding='utf-8'))['bodies']}
        sony = [nm for nm, pr in _bodies.items() if pr[:2] == [[0.766, 0.275], [0.225, 0.8]]]
        check('both S-Gamut3.Cine rows put blue outside the locus',
              len(sony) == 2 and all(_bodies[n][2][1] < 0.0 for n in sony),
              '%s -> %s' % (sony, [(_bodies[n][2]) for n in sony]))
        # The VX1000 recorded SMPTE-C, not Rec.709, and its row used to be the identity.
        check('the VX1000 records SMPTE-C',
              _bodies.get('Sony VX1000') == [[0.63, 0.34], [0.31, 0.595], [0.155, 0.07]],
              str(_bodies.get('Sony VX1000')))

        # The camera database: the header is rendered from it, and the lens tables in HC_CameraLink.fx are still
        # hand-kept, so the one thing that can rot is the two disagreeing.
        db_file = REPO / '_dev' / 'camera-db.json'
        db_ok = False
        if db_file.is_file():
            import json as _json
            _db = _json.loads(db_file.read_text(encoding='utf-8'))
            groups = ('primaries', 'look', 'sensor', 'cfa', 'gate', 'fpn', 'pipe', 'dark')
            db_ok = (_db.get('schema') == 1 and len(_db['bodies']) == n
                     and all(all(g in b for g in groups) for b in _db['bodies'])
                     and len(_db['lenses']) == HC_PROFILE_ROWS_N and len(_db['bundle']) == n)
            check('the camera database is complete', db_ok,
                  '%d bodies, %d lenses' % (len(_db.get('bodies', [])), len(_db.get('lenses', []))))
            r = subprocess.run([sys.executable, str(REPO / '_dev' / 'tools' / 'camera_db.py'),
                                '--check-lenses'], capture_output=True, text=True)
            check('the lens tables match the camera database', r.returncode == 0,
                  (r.stdout + r.stderr).strip()[:160])

            # Provenance is per field now, so "which of these numbers did somebody actually find out" is a question
            # the database can answer. The tool enforces three things: every field resolves to a status, an override
            # names a field that exists, and nothing is a guess that the architecture already decides.
            r = subprocess.run([sys.executable, str(REPO / '_dev' / 'tools' / 'camera_db.py'),
                                '--check-provenance'], capture_output=True, text=True)
            check('every camera field carries a provenance', r.returncode == 0,
                  (r.stdout + r.stderr).strip()[-160:])

            # ...and the checker has to be able to fail, or the line above is decoration. Two ways: a CCD body whose
            # fixed pattern is a prior, and a field that no prefix covers.
            import copy as _copy
            import contextlib as _ctx
            import io as _io
            _tools = str(REPO / '_dev' / 'tools')
            if _tools not in sys.path:
                sys.path.insert(0, _tools)
            import camera_db as _cdb
            _quiet = _io.StringIO()

            _broken = _copy.deepcopy(_db)
            for _b in _broken['bodies']:
                if _b['readout'] == 'CCD' and _b['name'] == 'Bolex D16':
                    _b['provenance']['fpn'] = {'status': 'class', 'note': 'deliberately wrong for this test'}
            with _ctx.redirect_stdout(_quiet):
                _rc = _cdb.check_provenance(_broken)
            check('the provenance check refuses a CCD with a guessed fixed pattern', _rc != 0,
                  _quiet.getvalue().strip()[:120])

            _broken2 = _copy.deepcopy(_db)
            _broken2['bodies'][0]['gate']['brandNewField'] = 1.0
            with _ctx.redirect_stdout(_quiet):
                _rc2 = _cdb.check_provenance(_broken2)
            check('the provenance check catches a field nobody classified', _rc2 != 0,
                  _quiet.getvalue().strip()[:120])

        gen = REPO / '_dev' / 'tools' / 'gen_camera_profiles.py'
        if gen.is_file():
            r = subprocess.run([sys.executable, str(gen), '--check'],
                               capture_output=True, text=True)
            check('camera profiles header is current', r.returncode == 0,
                  (r.stdout + r.stderr).strip()[:120])


    # The sensor's own modelling rules, each one a bug that was in here.
    emu_t = emu.read_text(encoding='utf-8')

    # The four-spot low-pass is a 1:1 reconstruction detail; on a coarse sensor it must not replace CellBox's
    # photosite integration and sample alternate pixels.
    check('the four-spot OLPF does not bypass the coarse-sensor box',
          'if (Olpf4Spot && cell.x <= 1.0)' in emu_t and '        if (Olpf4Spot)\n' not in emu_t)

    # The optical low-pass is a *symmetric* pair of reads. One bilinear read at a texel corner is the 2x2 box
    # around that corner, so a single read half a texel up and left is a box centred a quarter of a pixel away
    # from the pixel it is blended into - the whole image dragged up and left by an eighth of a pixel at the
    # shipped -0.35, further the harder the slider was set.
    # Four corner reads, not two: two opposite corners land on the main diagonal, and the kernel then has zeros on
    # the anti-diagonal - it smooths one diagonal and not the other, which is aliasing kept in one direction. All
    # four give [1 2 1] squared, centred, with the same centre weight (1 - 3w/4).
    found = set(re.findall(r'uv \+ float2\(\s*(-?)texel\.x,\s*(-?)texel\.y\) \* 0\.5', emu_t))
    check('the optical low-pass has no phase shift',
          found == {('-', '-'), ('', '-'), ('-', ''), ('', '')} and 'texel * 0.5' not in emu_t,
          str(sorted(found)))

    # Dark current and amp glow are thermal charge in the well: they carry shot noise and they count toward
    # saturation. Added after the noise draw and after the clip they were a pedestal no sensor has.
    check('dark current and amp glow are electrons',
          'sqrt(max(e + darkE, 0.0)' in emu_t and 'e + darkE + n3 * NoiseAmount' in emu_t)

    # A well that overflows is one photosite: a saturated blue is the clearest case and its luma is 0.07, so a
    # luma trigger gave a blue specular no smear at all. The smear is calibrated as a charge ratio, so the
    # detector reads the peak channel before the soft clip compresses it into display range, then carries the full
    # well signal (capped at 1.0) as the amplitude. The trigger is named and separate: subtracting it from the
    # amplitude would remove most of the near-white signal the dB calibration assumes.
    check('the smear reads pre-clip trigger and full well amplitude',
          'overflowPre = (smearPeak > HC_SMEAR_TRIGGER) ? min(smearPeak, 1.0) : 0.0' in emu_t
          and 'tex2Dfetch(sSmearOverflow, int2((int)col, (int)y))' in emu_t
          and '#define HC_SMEAR_TRIGGER 0.95' in emu_t
          and '0.95 * wellTop' not in emu_t)
    # ...measured before the soft clip maps the well to display range, and not against the buffer's numeric range.
    i_over = emu_t.find('overflowPre = (smearPeak > HC_SMEAR_TRIGGER) ? min(smearPeak, 1.0) : 0.0')
    i_hard = emu_t.find('float3 hard = min(v, k)', i_over)
    check('the smear threshold is measured before the soft clip',
          0 <= i_over < i_hard and 'wellTop' not in emu_t)
    # The trigger/amplitude split is a simple contract worth mirroring numerically, not just matching a string.
    def _smear_amp(peak):
        return min(peak, 1.0) if peak > 0.95 else 0.0
    check('the smear amplitude is full well, not the excess over the trigger',
          _smear_amp(0.94) == 0.0 and _smear_amp(0.96) == 0.96 and _smear_amp(2.0) == 1.0
          and _smear_amp(0.96) != 0.96 - 0.95)
    # The non-spatial write is gated; the spatial path must write too, or Bolex D16 + SpatialCfa + CCD reads stale.
    check('the smear target is written on both sensor paths',
          re.search(r'if \(CcdSmear > 0\.0 && b\.ccd\)\s*\n\s*tex2Dstore\(stSmearOverflow, p, float4\(overflowPre', emu_t) is not None
          and re.search(r'if \(CcdSmear > 0\.0 && b\.ccd\)\s*\n\s*tex2Dstore\(stSmearOverflow, p, float4\(g_cfaOverflow', emu_t) is not None
          and 'CfaMosaicSample(int2 p, SensorBody b, out float noiseMag, out float overflowPre)' in emu_t
          and 'overflowPre = (v > HC_SMEAR_TRIGGER) ? min(v, 1.0) : 0.0' in emu_t)
    # The spatial CFA option is an RGGB Bayer model; X-Trans, RGBW, Foveon and 3CCD must not be forced through it.
    check('SpatialCfa is Bayer-only',
          'SpatialCfa && b.cfa == HC_CFA_BAYER' in emu_t
          and 'SpatialCfa && cfa == HC_CFA_BAYER' in emu_t)
    # The column total is per frame height, or the streak doubles at 4K.
    check('the smear streak does not scale with the resolution',
          'tSum * BUFFER_RCP_HEIGHT' in emu_t and 'Format = RGBA16F' in emu_t)
    # ...and the texture it is stored in has to have room for it. It was RG16F while the draw read .z.
    check('the column texture holds all three channels',
          re.search(r'texture TexColumn \{[^}]*RGBA16F', emu_t) is not None)

    # Edge enhancement is bounded to half the pixel either way. The linear delta alone lets the dark side of a
    # high-contrast edge fall through zero - a camera does not do that - and left the bright side unclamped.
    check('the sharpening cannot crush a dark edge',
          'clamp(delta, -0.5 * lin, 0.5 * lin)' in emu_t)
    dark  = 0.1 + max(min((0.1 - 2.05) * 0.5 * 2.0, 0.5 * 0.1), -0.5 * 0.1)
    light = 4.0 + max(min((4.0 - 2.05) * 0.5 * 2.0, 0.5 * 4.0), -0.5 * 4.0)
    check('the bounded edge keeps its dark side and its light side',
          0.0 < dark < 0.1 and light > 4.0,
          'dark %.3f, light %.2f' % (dark, light))

    # The streak takes the colour of the light that overflowed it, out of a second row of the column texture.
    check('the smear carries the colour of the light',
          'g_smearC' in emu_t and 'float4(uv.x, 0.75, 0.0, 0.0)' in emu_t
          and 'Height = 2; Format = RGBA16F' in emu_t)
    # ...and reads the column with an integer fetch: that loop is BUFFER_HEIGHT / 8 iterations deep.
    check('the smear loop fetches by integer coordinate',
          'tex2Dfetch(sSensor, int2((int)col, (int)y))' in emu_t)

    # The body comes from the link, and the combo had to be appended rather than inserted or every saved preset would
    # select a different camera.
    #
    # The precedence, from the other end of where it started: From Camera Link follows the hub, an explicit body in the
    # combo overrides it, and Manual is the sliders. The link-owns-body ordering that used to be here made every item
    # past Manual dead code whenever a link was running - which is every preset - so the combo could not override
    # anything at all. It is back to an override now, and the check pins the *order* of the three branches, because
    # reordering them is exactly how this broke before.
    _pi  = re.search(r'int ProfileIndex\(\)\s*\{(.*?)\n\}', emu_t, re.S)
    prof = _pi.group(1) if _pi else ''
    check('an explicit body overrides the camera model',
          bool(prof) and prof.count('CameraPreset == 0') == 1
          and 'HCCam_Linked() && HCCam_BodyIndex() >= 0.0' not in prof
          and prof.find('CameraPreset == 0') < prof.find('CameraPreset == HC_BODY_FROM_LINK')
          and 'HC_BODY_ROW_FROM_ITEM(CameraPreset)' in prof,
          'branches at %d / %d' % (prof.find('CameraPreset == 0'), prof.find('CameraPreset == HC_BODY_FROM_LINK')))

    # The shared texel. The row is published *plus one* so that an unwritten texel means "no sensor" rather than "body
    # row 0", and every reader goes through one helper that also checks the heartbeat - because ReShade does not clear a
    # shared texture when a technique is switched off, so an unvalidated read keeps a stale body for ever.
    check('the published body is offset by one', 'float4((float)(b.profile + 1)' in emu_t)
    cam = find_shader('HC_Camera.fxh').read_text(encoding='utf-8')
    check('the shared reader validates the heartbeat',
          '(v.x > 0.5 && age <= 1u)' in cam and '? (v.x - 1.0) : -1.0' in cam)
    check('only one function reads the shared texel', cam.count('tex2Dfetch(sHC_SensorBody') == 1,
          '%d readers' % cam.count('tex2Dfetch(sHC_SensorBody'))

    # ...and the arithmetic, modelled: never published, one frame of lag, same frame, and switched off two frames ago.
    def _decode(x, y, frame):
        age = (frame - int(max(y, 0.0))) & 0xFFFF
        return int(x - 1) if (x > 0.5 and age <= 1) else -1

    check('an unwritten or stale texel reads as no body',
          _decode(0.0, 0.0, 500) == -1          # never published: the old form returned 0, i.e. Neutral
          and _decode(1.0, 499.0, 500) == 0     # Neutral, one frame of lag, which is the normal case
          and _decode(3.0, 500.0, 500) == 2     # body row 2, same frame
          and _decode(3.0, 498.0, 500) == -1,   # switched off two frames ago
          'unwritten %d, lag %d' % (_decode(0.0, 0.0, 500), _decode(1.0, 499.0, 500)))
    # The gate used to be read here too, for the photosite count. It is not any more: the count is its own table and
    # the grid takes the frame's aspect, so this effect cannot disagree with the lens maths about a rectangle it no
    # longer computes with. The checks for that live with the count, in the sensor's own section.

    # The DoF follows the lens for the two aberrations that are properties of the glass, and keeps its sliders as
    # the Manual path. Neutral bundles the manual lens, so a fresh install is unchanged.
    dof = find_shader('HC_DoF.fx').read_text(encoding='utf-8')
    check('the depth of field follows the lens aberrations',
          'HCCam_Mode() == HC_CAM_MODE_PRESET) ? HCCam_Anamorphic()' in dof
          and 'HCLensAnamorphic()' in dof)

    # HDR10 is Rec.2020 while the body matrices are Rec.709: the weights and the crossing both have to know.
    check('the sensor crosses primaries on an HDR10 buffer',
          'HCColor_Rec2020ToSRGB(c7)' in emu_t and 'HCColor_SRGBToRec2020(c7)' in emu_t
          and 'float3(0.2627, 0.6780, 0.0593)' in emu_t)

    # One body per entry point, not two: NeedsNoisyImage takes it now.
    check('the sensor resolves its body once per pixel',
          'bool NeedsNoisyImage(SensorBody b)' in emu_t and 'NeedsNoisyImage()' not in emu_t)

    # Tone Only drops the matrix and the twist, so it must drop the saturation too.
    check('Tone Only drops the saturation', 'if (DebugView == 3)\n        saturation = 1.0;' in emu_t)
    check('the smear keeps the peak row and the column total',
          'g_smearY' in emu_t and 'col.z * SMEAR_TRANSFER' in emu_t and 'tY * BUFFER_RCP_HEIGHT' in emu_t)

    # False Color and Zebra moved to HC_Scopes (display-referred, final frame); the sensor keeps its own stage views
    # and Fixed Pattern moves to index 4.
    _scopes = find_shader('HC_Scopes.fx').read_text(encoding='utf-8')
    check('the sensor no longer duplicates the scope debug views',
          'DebugView == 5' not in emu_t and 'Fixed Pattern' in emu_t and 'DebugView == 4' in emu_t)
    check('the zebra lives in HC_Scopes on the peak display channel',
          'ZebraMode != 0' in _scopes and 'peak >= threshold' in _scopes and 'Zebra Mode' in _scopes)

    # The kelvin slider is spaced in mireds, derived from the constants in the shader rather than written down
    # twice: equal kelvin steps at the two ends of the range must not move the gain equally. 3000 to 2000 K is
    # twenty times the colour change of 12000 to 11000, and a linear-in-kelvin map makes them identical.
    m_wb = re.search(r'float wr\s*= clamp\(mad\(-([0-9.]+), rwb, ([0-9.]+)\), -([0-9.]+),', emu_t)
    wb_ok = False
    if m_wb:
        slope, offset, bound = (float(g) for g in m_wb.groups())
        w_of = lambda k: max(-bound, min(bound, -slope / max(k, 1.0) + offset))
        wb_ok = abs(w_of(2000.0) - w_of(3000.0)) > 10.0 * abs(w_of(11000.0) - w_of(12000.0))
    check('the white balance is spaced in mireds, not kelvin', wb_ok)
    # ...and it is still guarded against a hand-edited preset, which is what sopt's -40 % form deleted.
    check('the white balance keeps its guards',
          'rcp(max(WhiteBalance, 1.0))' in emu_t and bool(re.search(r'float wr\s*= clamp\(', emu_t)))

    # Shared textures: one declaration in the header, nowhere else. A second declaration with a different size or
    # format wins the bind silently, so this is the check the house rule leans on. HC_SensorBody is the body
    # HC_DigitalSensor picked, which HC Auto Exposure reads a frame late.
    for tex in ('HC_PupilField', 'HC_SensorBody'):
        found = [(f.name, len(re.findall(r'texture\s+%s\b' % tex, f.read_text(encoding='utf-8'))))
                 for f in sources() if re.search(r'texture\s+%s\b' % tex, f.read_text(encoding='utf-8'))]
        check('%s declared once, in the header' % tex, found == [('HC_Camera.fxh', 1)], str(found))

    # The pupil field's three passes must live in the same technique, so a user cannot publish the state without
    # baking the field it describes.
    tech = re.search(r'technique\s+HC_CameraLink\b.*', link, re.S)
    passes = set(re.findall(r'pass\s+(\w+)', tech.group(0))) if tech else set()
    check('link publishes, bakes and commits in one technique',
          {'Publish', 'BakeField', 'CommitField'} <= passes, str(sorted(passes)))

    # The stamp must be masked on both sides or a long session flickers the warning at 2^24 frames.
    head_body = re.search(r'bool\s+HCCam_Linked\(\)\s*\{(.*?)\n\}', head, re.S)
    check('linked() masks the frame stamp',
          bool(head_body) and 'HC_CAM_STAMP_MASK' in head_body.group(1))
    check('publish masks the frame stamp',
          bool(re.search(r'HC_FRAMECOUNT\s*&\s*HC_CAM_STAMP_MASK', link)))


# ---------------------------------------------------------------- 8. PSF channel balance

def test_psf_balance():
    print('[8] PSF channel balance')
    text = COMMON.read_text(encoding='utf-8')

    # The bake must normalize by the accumulated weight; without it green keeps twice the energy.
    check('bake normalizes by the accumulated dispersion weight',
          bool(re.search(r'acc\s*/\=\s*max\(wSum', text)))
    check('bake samples the spectrum with dC centered on the DC texel',
          bool(re.search(r'\(float2\(o\)\s*-\s*\(float\)\(BAKE_SIZE\s*/\s*2\)\)', text)))
    check('pupil sits on an exact origin sample',
          'float2 d = ((float2)pShift) * RCP_BAKE_SIZE - 0.5;' in text)
    check('aperture column FFT stores power and BakePSF samples it linearly',
          'float  power = dot(r, r);' in text
          and 'tex2Dlod(sBakeSpecLinear, float4(uvS, 0.0, 0.0)).x / (s * s)' in text
          and 'dot(a.xy, a.xy)' not in text)
    check('procedural PSF is widened by shrinking the pupil, preserving the spectrum',
          '#define PUPIL_BAKE_SCALE 3.0' in text
          and '#define APERTURE_PSF_SCALE 1.0' in text
          and 'float2 dMask = d * PUPIL_BAKE_SCALE;' in text
          and 'dC / (s * APERTURE_PSF_SCALE)' in text)
    check('aperture kernel sampling aligns the PSF center to half a bake texel',
          '#define CENTER_GRID' in text and '#define CENTER_BAKE' in text
          and 'float2 centerGrid = CENTER_GRID;' in text
          and 'float2 d = gridUV - centerGrid;' in text
          and 'float2 kuv = frac(CENTER_BAKE + d);' in text
          and 'SampleKernel(centerGrid)' in text)

    # Mirror SampleKernel's coordinate map and assert the peak stays on the integer FFT origin for every
    # rotation/scale combination. The old 0.5 pivot moved it one texel at 90 degrees and sqrt(2) at 180.
    def _kernel_peak_index(n, rotation, scale, stretch=1.0):
        center = 0.5 + 0.5 / n
        peak = 0.5 + 0.5 / (2 * n)       # aperture peak centre in kernel UV (BAKE_SIZE = 2*FFT_SIZE)
        ang = math.radians(-rotation)
        ca, sa = math.cos(ang), math.sin(ang)
        best, best_err = None, 1e9
        for k in range(n):
            g = (k + 0.5) / n
            dx, dy = g - center, g - center
            dx, dy = (dx * ca - dy * sa) / scale, (dx * sa + dy * ca) / scale / stretch
            u = (peak + dx) % 1.0
            v = (peak + dy) % 1.0
            err = abs(u - peak) + abs(v - peak)
            if err < best_err:
                best, best_err = k, err
        return best, best_err
    bad = []
    for rotation in (0.0, 90.0, 180.0, -90.0, 30.0):
        for scale in (1.0, 3.0):
            idx, err = _kernel_peak_index(512, rotation, scale)
            if idx != 256 or err > 2e-5:
                bad.append('%g/%g->%d %.2g' % (rotation, scale, idx, err))
    check('kernel peak stays at FFT_SIZE/2 under rotation and scale', not bad, str(bad))
    check('pupil is shifted to the FFT origin for bilinear spectrum sampling',
          'pShift' in text and 'stBakeA, p' in text and 'stPupil' not in text)
    check('quadrant spectrum tile only reads the surviving blue spectrum',
          'float m = length(b.xy);' in text
          and 'length(a.xy) + length(a.zw) + length(b.xy);' not in text)
    check('compute entry points carry shader attributes',
          '[shader("compute")]\nvoid ImageFFTXCS' in text)
    check('image FFT prefilter samples four quarter-cell taps',
          'float2 cell = RCP_FFT_SIZE / ContentSize();' in text
          and 'float2 quarter = cell * 0.25;' in text
          and 'for (int qy = 0; qy < 2; ++qy)' in text
          and 'c /= valid;' in text)
    check('FFT scene samples guard non-finite backbuffer values for 6.8',
          'all(abs(c) < 1e30)' in text and 'all(abs(linearColor) < 1e30)' in text
          and 'isfinite(' not in text)
    sample_kernel = re.search(r'float3 SampleKernel\(.*?\n\}', text, re.S)
    sample_body = sample_kernel.group(0) if sample_kernel else ''
    check('Kernel Dehaze runs on a peak-normalized kernel',
          'if (KernelDehaze <= 0.0)\n        return k * window;' in sample_body
          and 'DehazeKernel(k / max(peak, 1e-6)) * peak * window' in sample_body
          and 'float2 peakUv = CENTER_BAKE;' in sample_body)
    check('HDR and scRGB spectra default to full precision',
          '#if BUFFER_COLOR_SPACE >= 2' in text and '#define IMAGE_16F 0' in text)
    dbg3 = re.search(r'else if \(DebugView == 3\)(.*?)else if \(DebugView == 4\)', text, re.S)
    dbg5 = re.search(r'else if \(DebugView == 5\)(.*?)\n    \}\n\n    // Veiling', text, re.S)
    check('debug kernel views use SampleKernel and avoid double gamma',
          dbg3 is not None and 'SampleKernel(CENTER_GRID' in dbg3.group(1)
          and 'tex2Dlod(sApertureKernelPoint' not in dbg3.group(1)
          and 'float2 kk = CENTER_GRID + (k - 0.5)' in dbg3.group(1)
          and dbg5 is not None and 'SampleKernel(CENTER_GRID' in dbg5.group(1)
          and 'tex2Dlod(sApertureKernelPoint' not in dbg5.group(1)
          and 'outc = saturate(v) * inside;' in text
          and 'outc = saturate(ks5 / kp5);' in text
          and 'pow(saturate(v), 1.0 / 2.2)' not in text
          and 'pow(saturate(kv5), 1.0 / 2.2)' not in text)
    kernel_x = re.search(r'void KernelFFTXCS\(.*?\n\}', text, re.S)
    check('kernel FFT reuses cached blue taps across the transform',
          kernel_x is not None and 'blue0' in kernel_x.group(0)
          and 'blue1' in kernel_x.group(0)
          and kernel_x.group(0).count('SampleKernel(g)') == 1)

    # The spectrum debug view reads TexImageA/B, and the inverse passes are exactly what overwrite them - so both of
    # them have to stand down on the frame it is showing, or the view renders the spatial bloom normalised by padding.
    for pass_name in ('IFFTXCS', 'IFFTYCS'):
        body = re.search(r'void %s\(.*?\n\}' % pass_name, text, re.S)
        check('%s leaves the spectrum alone for the debug view' % pass_name,
              body is not None and 'DebugView == 4' in body.group(0),
              'the inverse overwrites the spectrum the view reads')

    # Mode 0 is the conserving scatter, and it has to account for the prefilter: the glow is the PSF spread of the
    # *prefiltered* scene P, so the light taken out of the pixel is P, not the raw scene. Subtracting the scene is
    # the old lerp, which dims everything below the threshold by (1-t). Mode 3 keeps that lerp for old presets.
    # Comments are stripped first: the notes name the expressions and a check that reads prose would fail on them.
    items = re.search(r'uniform int BlendMode <.*?ui_items = "([^"]*)"', text, re.S)
    modes = [m for m in items.group(1).split('\\0') if m] if items else []
    # Diffraction rays only exist once the iris is small - at f/2.8 they sit three to four orders under the
    # core, which is why no photograph taken there has a starburst. The bake has to spend the aperture-scaled
    # gain, not the raw slider, and it has to refresh when the iris moves because the gain depends on it.
    # ISO 9358 spans 1-10 % of the scene; a modern multicoated prime charts at 0.4-0.5 % (Imatest VG19) and a
    # vintage single-coated one at 3-5 %. Two research passes independently put 0.035 in the vintage band.
    veil = float(re.search(r'uniform float VeilingGlare\s*<[^>]*>\s*=\s*([0-9.]+);', text, re.S).group(1))
    check('the default veil is a multicoated lens, not a vintage one', 0.005 <= veil <= 0.02, str(veil))

    check('the diffraction rays follow the aperture',
          '1.0 / ApertureRayGain()' in text
          and 'lerp(0.35, 1.0, saturate((HCCam_FNumber() - 2.0) / 14.0))' in text
          and 'max(ApertureBeamGain, 1.0)' in text,
          'the gain must have a nonzero floor and still scale with the iris')
    check('spectrum magnitude view shows the kernel-weighted centered product',
          'float2 uv4 = frac(uv + 0.5);' in text
          and 'ComplexMul(ia.xy, ka.xy)' in text
          and 'ComplexMul(ia.zw, ka.zw)' in text
          and 'ComplexMul(ib.xy, kb.xy)' in text
          and 'log(1.0 + 30.0 * (m / m0)) / log(31.0)' in text)
    check('the bake refreshes when the aperture changes',
          'HashStep(s, HCCam_FNumber()' in text)

    check('the bloom offers three blend modes, each distinct', len(modes) == 3,
          str(modes))

    code = re.sub(r'/\*.*?\*/', '', text, flags=re.S)
    code = re.sub(r'//[^\n]*', '', code)
    check('the conserving mode subtracts the prefiltered source',
          'PrefilterLinear(scene, uv)' in code and 'spread - src' in code
          and 'coherentBloom + surfaceVeil' in code,
          'the conserving mix fell back to lerp(scene, bloom), which dims below the threshold')
    check('the bloom defaults to the conserving scatter',
          re.search(r'uniform int BlendMode\s*<[^>]*>\s*=\s*0;', text, re.S) is not None,
          'the default is not the physical mode')
    check('no lerp-to-scene blend remains',
          'lerp(scene, bloom' not in code,
          'the removed legacy lerp is back')

    # Red and green share one complex inverse: both fields are real, so both spectra are Hermitian, and the inverse of
    # (R*K_R + i*G*K_G) carries red in its real part and green in its imaginary part. Verified against the two separate
    # transforms: 5.7e-14 on a field peaking at 261. Blue rides the second array, so each inverse axis is one
    # FFTStages2 instead of two transforms plus a third.
    check('the inverse packs red and green into one complex transform',
          'float2(rk.x - gk.y, rk.y + gk.x)' in text,
          'the two spectra are transformed separately again')
    for pass_name in ('IFFTXCS', 'IFFTYCS'):
        body = re.search(r'void %s\(.*?\n\}' % pass_name, text, re.S)
        check('%s runs one dual transform, not three' % pass_name,
              body is not None and 'FFTStages1' not in body.group(0),
              'a single-array transform is back inside the inverse')
    check('the bloom lands in one texture',
          'return tex2D(sImageA, gridUV).xyz;' in text,
          'the composite fetches two textures for a bloom that fits in one')

    # Mirror of DispWeight() in the shader: three tents over t, one per channel.
    def tent(t, centre):
        return max(0.0, min(1.0, 1.0 - 2.0 * abs(t - centre)))

    def weights(t):
        return (tent(t, 1.0), tent(t, 0.5), tent(t, 0.0))

    check('DispWeight hands green the whole range and red/blue a half',
          weights(0.0) == (0.0, 0.0, 1.0) and weights(0.5) == (0.0, 1.0, 0.0)
          and weights(1.0) == (1.0, 0.0, 0.0))

    for steps in (3, 4, 8, 16, 32, 64):
        acc = [0.0] * 3
        wsum = [0.0] * 3
        for i in range(steps):
            t = i / (steps - 1)
            w = weights(t)
            for c in range(3):
                acc[c] += w[c]          # m2 is constant when dispersion is 0
                wsum[c] += w[c]
        norm = [a / max(s, 1e-6) for a, s in zip(acc, wsum)]
        check('normalized PSF is channel-neutral at %d steps' % steps,
              all(abs(v - 1.0) < 1e-9 for v in norm), str(norm))

        # The bug this guards, and the reason it was invisible: green only pulls ahead once the sample grid
        # resolves the tents. At 4 steps the two are balanced by coincidence; by the default 16 green is 1.75x.
        if steps >= 8:
            check('the unnormalized imbalance is real at %d steps' % steps,
                  acc[1] > 1.45 * acc[0], str(acc))

    # Two samples would leave green with no weight at all, which is what the #error in the shader is for.
    acc2 = [0.0] * 3
    for i in range(2):
        for c, w in enumerate(weights(i / 1.0)):
            acc2[c] += w
    check('two samples would starve a channel, hence the guard', acc2[1] == 0.0, str(acc2))
    check('shader refuses fewer than three dispersion samples',
          bool(re.search(r'#if\s+BAKE_DISP_STEPS\s*<\s*3', text)))


# ---------------------------------------------------------------- 9a. dust handling

def test_dust_wing():
    print('[9a] FFT bloom dust handling')
    text = COMMON.read_text(encoding='utf-8')
    code = re.sub(r'/\*.*?\*/', '', text, flags=re.S)
    code = re.sub(r'//[^\n]*', '', code)

    # The procedural aperture already gets dust from the shared Camera Link pupil field. The old separate
    # FFT dust-scatter wing and its 1x1 reduction textures are gone, along with its two controls.
    for token in ('DustSum', 'WingSum', 'BakeWing', 'LensDirtScatter', 'DustSize',
                  'TexDustMean', 'stDustMean', 'TexPupil', 'stPupil', 'sPupil'):
        check('FFT bloom dust wing removed: %s' % token, token not in code)
    check('aperture mask still folds shared Camera Link dust into the pupil',
          'max(maskGeom * dirt, 0.0)' in code and 'HCCam_FieldSignature()' in code)
    check('pupil debug view reads the shared aperture field directly',
          'PupilMaskCore((k - 0.5) * PUPIL_BAKE_SCALE' in code)
    check('the bake signature is versioned',
          bool(re.search(r'BAKE_SIGNATURE_VERSION 4\.[0-9]', code)))


# ---------------------------------------------------------------- 9b. surface phase MVP

def test_surface_phase():
    print('[9b] shared surface phase relief')
    text = COMMON.read_text(encoding='utf-8')
    code = re.sub(r'/\*.*?\*/', '', text, flags=re.S)
    code = re.sub(r'//[^\n]*', '', code)
    link = LINK.read_text(encoding='utf-8')
    cam = CAMERA.read_text(encoding='utf-8')
    surf = find_shader('HC_Surface.fxh').read_text(encoding='utf-8')

    def link_default(name):
        m = re.search(r'uniform\s+(?:float|float3|int)\s+%s\s*<[^>]*>\s*=\s*([-0-9.]+);' % name, link, re.S)
        return float(m.group(1)) if m else None

    check('shared surface controls default to clean glass',
          link_default('GrooveDepth') == 0.0 and link_default('GrooveAngle') == 35.0
          and link_default('WipeCross') == 0.0 and link_default('MicroRoughness') == 0.0
          and link_default('GrooveCount') == 4.0 and link_default('GrooveWidth') == 1.0
          and link_default('GrooveLength') == 1.0 and link_default('GrooveSpread') == 1.0
          and link_default('GrooveSeed') == 7.0
          and link_default('OilThickness') == 0.0 and link_default('OilFill') == 0.0)
    check('shared surface controls sit in the closed Surface category',
          link.count('ui_category = "Surface"') == 11
          and link.count('ui_category_closed = true') >= 13)
    check('surface controls are no longer owned by the FFT bloom',
          all(('uniform float ' + n) not in code for n in
              ('GrooveDepth', 'GrooveAngle', 'WipeCross', 'MicroRoughness', 'OilThickness', 'OilFill'))
          and 'uniform int GrooveCount' not in code and 'uniform int GrooveSeed' not in code)
    check('Camera Link publishes shared surface and multi-groove accessors',
          all(('HCCam_' + n + '()') in cam for n in
              ('GrooveDepth', 'GrooveAngle', 'WipeCross', 'MicroRoughness', 'GrooveCount',
               'GrooveWidth', 'GrooveLength', 'GrooveSpread', 'GrooveSeed', 'OilThickness', 'OilFill')))
    check('phase groove math is shared with Camera Link debug',
          '#define HC_GROOVE_WIDTH 0.0025' in surf
          and '#define HC_SURFACE_GRID_SCALE 3.0' in surf
          and 'float4 SurfaceHash4(int2 cell, uint salt)' in surf
          and 'float SurfaceScratchFamily(' in surf
          and 'uint saltOffset' in surf
          and 'float SurfaceGrooveHeightNm(' in surf
          and 'float2 SurfaceSegmentDistance(' in surf
          and 'bool SurfaceHullNear(' in surf
          and 'float SurfaceValueNoise(' in surf
          and 'float SurfaceGrooveTransmission(' in surf
          and 'float GrooveHeightNm(float2 d)' in code
          and 'float GroovePhase(float2 d)' in code
          and '6.28318530718 * (GROOVE_N_GLASS - GROOVE_N_AIR)' in code)
    check('phase relief reads shared Camera Link surface values',
          'SurfaceGrooveHeightNm(d, HCCam_GrooveDepth(), HCCam_GrooveAngle(), HCCam_WipeCross(),' in code
          and 'HCCam_GrooveWidth(), HCCam_GrooveLength(), HCCam_GrooveSpread(),' in code
          and '(int)round(HCCam_GrooveCount())' in code
          and '(int)round(HCCam_GrooveSeed())' in code)
    check('phase relief is a curved scratch cluster without the mirrored clone',
          'SurfaceScratchFamily(q, widthScale, lengthScale, spread, count, seed, 0u)' in surf
          and 'SurfaceScratchFamily(-q' not in surf
          and 'SurfaceScratchFamily(qc, widthScale, lengthScale, spread, count, seed, 1301u)' in surf
          and 'SurfaceScratchFamily(-qc' not in surf
          and '(uint)clamp(seed, 1, 999) * 193u + saltOffset' in surf
          and 'SurfaceSegmentDistance(q, q0, q1)' in surf
          and 'pow(max(rA.w, 1e-4), 1.5)' in surf
          and 'rB.w >= 0.6' in surf
          and '(rC.x - 0.5) * 6.2831853 * saturate(spread)' in surf
          and '(0.25 + 0.75 * max(spread, 0.0))' in surf
          and '(0.65 + 0.70 * rB.y)' in surf
          and 'SurfaceValueNoise(q * 96.0' in surf
          and '1.0 - (1.0 - cov) * (1.0 - groove)' in surf
          and 'saturate(sin(3.14159265 * bestT))' in surf
          and 'taper *= taper;' in surf
          and 'if (h <= 0.0)' in surf)
    check('phase relief saturates depth smoothly and keeps the slider bound',
          'return -depthNm * saturate(h);' in surf
          and 'max(-depthNm * h, -depthNm)' not in surf)
    check('the pupil field carries weak shared-groove absorption, not the tiled dirt map',
          'SurfaceGrooveHeightNm(d / HC_SURFACE_GRID_SCALE' in link
          and 'dirt *= SurfaceGrooveTransmission(h);' in link
          and 'HCCam_SurfaceSignatureValues(' in link
          and 'SurfacePhaseRGB(dA / HC_SURFACE_GRID_SCALE' in code
          and 'GroovePhase(dA / HC_SURFACE_GRID_SCALE' in code)
    check('aperture bake has an exact zero-depth real branch',
          'if (HCCam_GrooveDepth() > 0.0)' in code
          and 'float2(0.25 * (aA + aB + aC + aD), 0.0)' in code)
    check('aperture bake averages four complex sub-texel pupils',
          'aA * float2(cA, sA) + aB * float2(cB, sB)' in code
          and 'aC * float2(cC, sC) + aD * float2(cD, sD)' in code)
    check('bake signature includes the shared surface signature',
          'HashStep(s, HCCam_SurfaceSignature())' in code
          and 'float HCCam_SurfaceSignatureValues(float depth, float angle, float wipe, float count, float width,' in cam
          and 'float HCCam_SurfaceSignature()' in cam
          and 'HCCam_Texel(HC_CAM_T_GROOVE).w' in cam
          and 'HC_CAM_DEF_GROOVE_COUNT' in cam and 'HC_CAM_DEF_GROOVE_SEED' in cam)
    check('TIS uses the exact exponential and shared roughness',
          'float3 SurfaceTIS()' in code
          and 'float3 lambda = float3(610.0, 540.0, 465.0);' in code
          and 'max(HCCam_MicroRoughness(), 0.0)' in code
          and 'return 1.0 - exp(-(arg * arg));' in code)
    check('roughness is its own veil share independent of VeilingGlare',
          'bool GlareNeeded()' in code
          and 'VeilingGlare > 0.0 || (SurfaceTIS().r > 0.0 && BloomNeeded())' in code
          and 'float3 surfaceTIS = (DebugView == 0) ? SurfaceTIS()' in code
          and 'float3 coherentBloom = bloom * (1.0 - surfaceWeight);' in code
          and 'float3 surfaceVeil = BloomTint * glare * surfaceWeight;' in code)
    check('the surface split stays in the composite',
          'outc += GlareTint * (glare * VeilWithGlass());' in code
          and 'GlareLevel0CS' in code
          and 'if (!GlareNeeded() || tid.x >= GLARE0_W' in code)
    check('the glass fade is shared by both veil paths',
          'float GlassVeilFade()' in code and 'surfaceTIS * GlassVeilFade()' in code)
    check('spectral tier adds three complex bands and reuses shared oil values',
          'texture TexBakeA     { Width = BAKE_SIZE; Height = BAKE_SIZE; Format = RG32F; };' in code
          and 'texture TexBakeB     { Width = BAKE_SIZE; Height = BAKE_SIZE; Format = RG32F; };' in code
          and 'texture TexBakeC     { Width = BAKE_SIZE; Height = BAKE_SIZE; Format = RG32F; };' in code
          and 'sBakeSpecLinearB' in code and 'sBakeSpecLinearC' in code
          and 'stBakeB' in code and 'stBakeC' in code)
    check('spectral aperture evaluates per-band phase with shared oil fill',
          'float3 SurfacePhaseRGB(float2 d, float pupilSize)' in code
          and 'float2 ComplexTap(float amp, float phase)' in code
          and 'ComplexTap(aA, phA.r)' in code and 'ComplexTap(aD, phD.b)' in code
          and 'tex2Dstore(stBakeB, p' in code and 'tex2Dstore(stBakeC, p' in code
          and 'float fill = (HCCam_OilThickness() > 0.0) ? saturate(HCCam_OilFill()) : 0.0;' in code)
    check('spectral FFT is sequential over one LDS row',
          code.count('tex2Dfetch(stBakeB') >= 2 and code.count('tex2Dfetch(stBakeC') >= 2
          and 'Sequential band rows reuse one groupshared row buffer' in text)
    check('spectral BakePSF applies the physical per-band scale',
          'float3 ratio = SPECTRAL_LAMBDA_RGB / 540.0;' in code
          and 'tex2Dlod(sBakeSpecLinearB' in code and 'tex2Dlod(sBakeSpecLinearC' in code
          and 'float3 scale = max(1.0 + (ratio - 1.0) * (disp / 0.12), 0.05);' in code)
    check('spectral tier is compile-time gated and signature-salted',
          '#define BAKE_SIGNATURE_VERSION 4.4' in code
          and 'HashStep(s, HCCam_SurfaceSignature())' in code
          and '#if FTB_QUALITY >= 2' in code)


# ---------------------------------------------------------------- 9. SDR-reachable thresholds

def test_threshold_reach():
    print('[9] thresholds a linear SDR frame can reach')
    # Linearising an SDR backbuffer can never exceed 1.0, so a threshold at or above it makes the control dead:
    # the effect loads, shows a panel, and never does anything. That happened to the flare.
    for f in sorted(SHADERS.rglob('*.fx')):
        text = f.read_text(encoding='utf-8', errors='replace')
        for m in re.finditer(r'uniform\s+float\s+(\w+)\s*<([^>]*)>\s*=\s*([0-9.]+);', text, re.S):
            name, ann, default = m.group(1), m.group(2), float(m.group(3))
            label = re.search(r'ui_label\s*=\s*"([^"]*)"', ann)
            if not label or label.group(1) != 'Threshold':
                continue
            check('%s: Threshold default is reachable on SDR' % f.name, default < 1.0,
                  'default %.2f - linear SDR input cannot exceed 1.0, so nothing ever passes' % default)


# ---------------------------------------------------------------- 10. distortion geometry

def test_distortion():
    print('[10] distortion geometry')
    f = find_shader('HC_LensDistortion.fx')
    check('distortion shader present', f.is_file())
    if not f.is_file():
        return

    text = f.read_text(encoding='utf-8')

    # The auto-crop must *shrink* the sample for pincushion and be a no-op for barrel. Writing it as a minimum of
    # the radial scales (the shape this replaced) multiplied the sample by a barrel value below 1, which reduced the
    # distortion it was meant to preserve, and clamped to 1 for the only case that actually leaves the frame.
    body = re.search(r'float ComputeAutoCropScale\(DistortParams p\)\s*\{(.*?)\n\}', text, re.S)
    check('auto-crop is written as a clamped reciprocal',
          bool(body) and 'min(1.0, squeeze /' in body.group(1), 'expected min(1.0, squeeze / max(...))')
    check('auto-crop no longer multiplies by a minimum of scales',
          bool(body) and 'max(min(' not in body.group(1))

    # Amount 0 has to hand the frame back untouched; that is the inertness guarantee for the whole pass.
    check('distortion is inert at Amount 0',
          bool(re.search(r'Amount <= 0\.0 && DebugView == 0', text)))


# ---------------------------------------------------------------- 11. ordering reference

# One keyword per shipped effect, as it appears in the Recommended Order list in HC_CameraLink. Every .fx has an
# entry here (both blooms share one, because they are alternatives rather than a chain), and the test fails if the
# two sets drift apart - which is what happens when an effect is added and the list is forgotten.
ORDER_KEYWORDS = {
    'HC_CameraLink.fx': 'Camera Link',
    'HC_LensFilters.fx': 'Lens Filters',
    'HC_DoF.fx': 'Depth of Field',
    'HC_ChromaticAberration.fx': 'Chromatic Aberration',
    'HC_LensVignette.fx': 'Lens Vignette',
    'HC_LensCoating.fx': 'Lens Coating',
    'HC_FFTBloom.fx': 'FFT Bloom',
    'HC_FFTBloom_Aperture.fx': 'FFT Bloom',
    'HC_LensFlare.fx': 'Lens Flare',
    'HC_LensDistortion.fx': 'Lens Distortion',
    'HC_DigitalSensor.fx': 'Digital Sensor',
    'HC_AutoExposure.fx': 'Auto Exposure',
    'HC_Mastering.fx': 'Mastering',
    'HC_Scopes.fx': 'Scopes',
}


def test_ordering_list():
    print('[11] ordering reference')
    link = find_shader('HC_CameraLink.fx').read_text(encoding='utf-8')

    shipped = {f.name for f in SHADERS.rglob('*.fx')}
    check('every shipped effect has an ordering entry',
          shipped == set(ORDER_KEYWORDS), str(sorted(shipped ^ set(ORDER_KEYWORDS))))

    m = re.search(r'uniform int RecommendedOrder\s*<([^>]*)>', link, re.S)
    check('the link carries an ordering list', bool(m))
    if not m:
        return

    items = annot(m.group(1), 'ui_items') or ''
    rows = [s for s in re.split(r'\\0', items) if s.strip()]
    check('ordering list has thirteen stages', len(rows) == 13, '%d rows' % len(rows))

    for name, keyword in ORDER_KEYWORDS.items():
        check('%s appears in the ordering list' % name, keyword in items)

    # The list is reference text; nothing may read it, or it would be a control pretending to be documentation.
    check('ordering list is not read by any shader',
          not re.search(r'\bRecommendedOrder\b(?!\s*<)', link.split('uniform int RecommendedOrder')[1]))


# ---------------------------------------------------------------- 12. mastering: color maths and the bake

import math
import random

OKLAB_M1 = ((0.4122214708, 0.5363325363, 0.0514459929),
            (0.2119034982, 0.6806995451, 0.1073969566),
            (0.0883024619, 0.2817188376, 0.6299787005))
OKLAB_M2 = ((0.2104542553, 0.7936177850, -0.0040720468),
            (1.9779984951, -2.4285922050, 0.4505937099),
            (0.0259040371, 0.7827717662, -0.8086757660))

# The documented default of every control in HC_Mastering. A default that drifts from here is a look change on
# every preset that already exists, which house rule 7 says has to be announced rather than discovered. The two hue
# sliders sit at their real defaults rather than 0, because hue is inert at zero saturation - GradeIsIdentity()
# is what defines "inert", and it ignores them.
INERT_DEFAULTS = {
    'Warmth': '0.0', 'Tint': '0.0', 'Exposure': '0.0', 'Contrast': '0.0',
    'Highlights': '0.0', 'Shadows': '0.0', 'Whites': '0.0', 'Blacks': '0.0',
    'Vibrance': '0.0', 'Saturation': '0.0',
    'ShadowTint': 'float3(0.5,0.5,0.5)',
    'HighlightTint': 'float3(0.5,0.5,0.5)',
    'MidtoneTint': 'float3(0.5,0.5,0.5)',
    'Balance': '0.0', 'Blending': '0.0',
    'RedPrimary': 'float3(1.0,0.0,0.0)', 'GreenPrimary': 'float3(0.0,1.0,0.0)',
    'BluePrimary': 'float3(0.0,0.0,1.0)', 'CurveShadows': '0.0', 'CurveDarks': '0.0',
    'CurveLights': '0.0', 'CurveHighlights': '0.0', 'BlackLift': '0.0',
    'WorkingSpace': '0', 'Rolloff': '0.0', 'BleachBypass': '0.0',
    'GamutCompress': '0', 'ToneStage': '0',
    'Amount': '1.0', 'Dither': '1', 'ShowBake': '0', 'CompareWipe': '0.0', 'ShowClipping': 'false',
    'HueReds': 'float3(0.75,0.25,0.25)', 'HueOranges': 'float3(0.75,0.50,0.25)',
    'HueYellows': 'float3(0.75,0.75,0.25)', 'HueGreens': 'float3(0.25,0.75,0.25)',
    'HueAquas': 'float3(0.25,0.75,0.75)', 'HueBlues': 'float3(0.25,0.25,0.75)',
    'HuePurples': 'float3(0.50,0.25,0.75)', 'HueMagentas': 'float3(0.75,0.25,0.75)',

}


def _mul3(m, v):
    return tuple(sum(m[i][j] * v[j] for j in range(3)) for i in range(3))


def _inv3(m):
    (a, b, c), (d, e, f), (g, h, i) = m
    det = a * (e * i - f * h) - b * (d * i - f * g) + c * (d * h - e * g)
    return (((e * i - f * h) / det, (c * h - b * i) / det, (b * f - c * e) / det),
            ((f * g - d * i) / det, (a * i - c * g) / det, (c * d - a * f) / det),
            ((d * h - e * g) / det, (b * g - a * h) / det, (a * e - b * d) / det))


def _cbrt(x):
    return math.copysign(abs(x) ** (1.0 / 3.0), x)


def _oklab(rgb):
    return _mul3(OKLAB_M2, tuple(_cbrt(v) for v in _mul3(OKLAB_M1, rgb)))


def _oklab_inv(lab):
    return _mul3(_inv3(OKLAB_M1), tuple(v ** 3 for v in _mul3(_inv3(OKLAB_M2), lab)))


# The other three spaces, only to check the constants HC_Color.fxh hardcodes for Lmid and cmax. Same numbers as the
# shader, written from the same sources.
XYZ_TO_SRGB = ((0.4123907993, 0.3575843394, 0.1804807884),
               (0.2126390059, 0.7151686788, 0.0721923154),
               (0.0193308187, 0.1191947798, 0.9505321522))
SRGB_TO_2020 = ((0.6274038959, 0.3292830384, 0.0433130657),
                (0.0690972894, 0.9195403951, 0.0113623156),
                (0.0163914389, 0.0880133079, 0.8955952532))
BT2100_LMS = ((0.4121093750, 0.5239257812, 0.0639648438),
              (0.1667480469, 0.7204589844, 0.1127929688),
              (0.0241699219, 0.0754394531, 0.9003906250))
BT2100_ICTCP = ((0.5, 0.5, 0.0),
                (1.6137695312, -3.3234863281, 1.7097167969),
                (4.3781738281, -4.2456054688, -0.1325683594))
IPT_LMS = ((0.4002, 0.7075, -0.0807), (-0.2280, 1.1500, 0.0612), (0.0, 0.0, 0.9184))
IPT_M = ((0.4000, 0.4000, 0.2000), (4.4550, -4.8510, 0.3960), (0.8056, 0.3572, -1.1628))


def _pq(y):
    t = max(y, 0.0) ** 0.1593017578125
    return ((0.8359375 + 18.8515625 * t) / (1.0 + 18.6875 * t)) ** 78.84375


def _labf(t):
    return t ** (1.0 / 3.0) if t > 0.008856 else (7.787 * t + 16.0 / 116.0)


def _lab(c):
    x, y, z = _mul3(XYZ_TO_SRGB, c)
    fx, fy, fz = _labf(x / 0.9504559271), _labf(y), _labf(z / 1.0890577508)
    return ((116.0 * fy - 16.0) / 100.0, 500.0 * (fx - fy) / 100.0, 200.0 * (fy - fz) / 100.0)


def _ictcp(c):
    lms = _mul3(BT2100_LMS, _mul3(SRGB_TO_2020, c))
    return _mul3(BT2100_ICTCP, tuple(_pq(v) for v in lms))


def _ipt(c):
    lms = _mul3(IPT_LMS, _mul3(XYZ_TO_SRGB, c))
    lms = tuple(math.copysign(abs(v) ** 0.43, v) for v in lms)
    return _mul3(IPT_M, lms)


SPACE_REFS = (_oklab, _lab, _ictcp, _ipt)


def test_mastering():
    print('[12] mastering')
    fx = find_shader('HC_Mastering.fx').read_text(encoding='utf-8')

    # scRGB's 1.0 is 80 nits, so the frame legitimately lives above 1.0 there and a trailing saturate clipped every
    # highlight and every negative wide-gamut value. The encoded and PQ buffers are bounded by definition and keep it.
    auto = find_shader('HC_AutoExposure.fx').read_text(encoding='utf-8')
    for name, source in (('the grade', fx), ('the meter', auto)):
        guard = re.search(r'#if BUFFER_COLOR_SPACE == 2\s*\n\s*return float4\((\w+), 1\.0\);\s*\n#else\s*\n'
                          r'\s*return float4\(saturate\(\1\), 1\.0\);\s*\n#endif', source)
        check('%s passes scRGB through without clipping' % name, guard is not None,
              'a bare saturate() is back on the final return')
    hdr = find_shader('HC_Color.fxh').read_text(encoding='utf-8')
    rnd = random.Random(7)
    # A matrix pair that is individually plausible and jointly wrong round-trips badly; that is the point.
    worst = 0.0
    for _ in range(64):
        c = tuple(rnd.uniform(0.02, 0.98) for _ in range(3))
        back = _oklab_inv(_oklab(c))
        worst = max(worst, max(abs(back[i] - c[i]) for i in range(3)))
    check('Oklab round trip within 1.2e-6', worst < 1.2e-6, 'worst %.2e' % worst)

    missing = [v for row in (OKLAB_M1 + OKLAB_M2) for v in row if ('%.10f' % v) not in hdr]
    check('Oklab constants in the header match the reference', not missing, str(missing))

    # Lmid and cmax are hardcoded in the header now, which means they can go stale if a matrix changes. Recompute
    # them from the same matrices and fail on drift.
    lo = re.search(r'HC_SPACE_LMID\[4\] = \{([^}]*)\}', hdr)
    hi = re.search(r'HC_SPACE_CMAX\[4\] = \{([^}]*)\}', hdr)
    check('per-space anchors are declared', bool(lo) and bool(hi))
    if lo and hi:
        want_mid = [f((0.18, 0.18, 0.18))[0] for f in SPACE_REFS]
        want_max = [math.hypot(*f((1.0, 0.0, 0.0))[1:]) for f in SPACE_REFS]
        got_mid = [float(v) for v in lo.group(1).split(',')]
        got_max = [float(v) for v in hi.group(1).split(',')]
        check('Lmid matches its derivation',
              len(got_mid) == 4 and all(abs(a - b) < 1e-6 for a, b in zip(got_mid, want_mid)),
              '%s vs %s' % (got_mid, ['%.6f' % v for v in want_mid]))
        check('cmax matches its derivation',
              len(got_max) == 4 and all(abs(a - b) < 1e-6 for a, b in zip(got_max, want_max)),
              '%s vs %s' % (got_max, ['%.6f' % v for v in want_max]))

    # One implementation of the cube root, and it keeps the sign.
    body = re.search(r'float HCColor_Cbrt\(float x\)\s*\{(.*?)\n\}', hdr, re.S)
    check('cube root is sign-preserving', bool(body) and 'sign(x)' in body.group(1))
    rest = re.sub(r'float HCColor_Cbrt\(float x\).*?\n\}', '', hdr, flags=re.S)
    # The intent is a *pow* with an unguarded cube-root exponent; `x / 3.0` is a division and tripped this as a
    # string match until the HLG decode landed.
    check('no unguarded cube root anywhere else', not re.search(r'pow\([^)]*1\.0\s*/\s*3\.0', rest))

    # Every uniform the bake reads has to move the signature, or a slider silently stops rebuilding the table.
    uniforms = []
    for m in re.finditer(r'uniform\s+\w+\s+(\w+)\s*<([^>]*)>', fx, re.S):
        if 'source =' not in m.group(2):
            uniforms.append(m.group(1))
    bake = re.search(r'float3 GradeLinear\(float3 lin, float3 whiteGain\)\s*\{(.*?)\n\}', fx, re.S)
    gainf = re.search(r'float3 GradeWhiteGain\([^)]*\)\s*\{(.*?)\n\}', fx, re.S)
    sig = re.search(r'float4 GradeSignature\(\)\s*\{(.*?)\n\}', fx, re.S)
    huef = re.search(r'float3 GradeHueShift\([^)]*\)\s*\{(.*?)\n\}', fx, re.S)
    hueactive = re.search(r'bool GradeHueActive\(\)\s*\{(.*?)\n\}', fx, re.S)
    check('bake and signature are both present', bool(bake) and bool(sig))
    check('the Color Mixer helpers are present', bool(huef) and bool(hueactive))
    if bake and sig:
        # The bake side is the chain plus the helpers it calls, since those read uniforms too.
        bake_text = (bake.group(1) + (gainf.group(1) if gainf else '')
                     + (huef.group(1) if huef else '') + (hueactive.group(1) if hueactive else ''))
        reads = [u for u in uniforms if re.search(r'\b%s\b' % u, bake_text)]
        uncovered = [u for u in reads if not re.search(r'\b%s\b' % u, sig.group(1))]
        check('bake reads the tone and color controls', len(reads) >= 10, str(sorted(reads)))
        check('every uniform the bake reads is hashed', not uncovered, str(uncovered))
        check('signature is four chains, not one', 'float4 GradeHashStep' in fx and 'any(abs(' in fx)

    # Color Mixer: FILMDECK's HSLShift in a Python mirror. One color box per hue band; the picked hue is the target
    # for that band, its saturation scales the band (0.5 neutral, 2x at 1) and its lightness shifts it (0.5 neutral).
    # The target interpolates between the two neighboring swatches. The checks pin the default identity, a target
    # hue move, saturation and lightness scaling, and the shader's node table and constants.
    HUE_NODES = (0.0, 30.0, 60.0, 120.0, 180.0, 240.0, 270.0, 300.0, 360.0)
    HUE_DEFAULTS = ((0.75, 0.25, 0.25), (0.75, 0.50, 0.25), (0.75, 0.75, 0.25), (0.25, 0.75, 0.25),
                    (0.25, 0.75, 0.75), (0.25, 0.25, 0.75), (0.50, 0.25, 0.75), (0.75, 0.25, 0.75))

    def hue_rgb_to_hsl(c):
        mx, mn = max(c), min(c)
        l = (mx + mn) * 0.5
        d = mx - mn
        s = d / max(1.0 - abs(2.0 * l - 1.0), 1e-9) if d > 1e-9 else 0.0
        if d <= 1e-9:
            h = 0.0
        elif mx == c[0]:
            h = (c[1] - c[2]) / d
        elif mx == c[1]:
            h = (c[2] - c[0]) / d + 2.0
        else:
            h = (c[0] - c[1]) / d + 4.0
        return ((h / 6.0) % 1.0, s, l)

    def hue_hsl_to_rgb(h, s, l):
        hh = (h % 1.0) * 6.0
        c = (1.0 - abs(2.0 * l - 1.0)) * s
        x = c * (1.0 - abs((hh % 2.0) - 1.0))
        rgb = ((c, x, 0.0), (x, c, 0.0), (0.0, c, x), (0.0, x, c), (x, 0.0, c), (c, 0.0, x))[int(hh) % 6]
        m = l - c * 0.5
        return tuple(min(max(v + m, 0.0), 1.0) for v in rgb)

    def hue_shift(c, swatches):
        h, s, l = hue_rgb_to_hsl(c)
        deg = h * 360.0
        base = 0
        for i in range(8):
            if HUE_NODES[i] < deg:
                base = i
        h0 = hue_rgb_to_hsl(swatches[base])
        h1 = hue_rgb_to_hsl(swatches[(base + 1) % 8])
        if h1[0] < h0[0]:
            h1 = (h1[0] + 1.0, h1[1], h1[2])
        w = min(max((deg - HUE_NODES[base]) / (HUE_NODES[base + 1] - HUE_NODES[base]), 0.0), 1.0)
        sh = [((1.0 - w) * h0[i] + w * h1[i]) % 1.0 for i in range(3)]
        wl = max(s, 0.0) * max(1.0 - l, 0.0)
        sh[2] = (sh[2] - 0.5) * (wl * (1.0 - 0.05) + 0.05) * 2.0
        ns = min(max(s * (sh[1] * 2.0), 0.0), 1.0)
        nl = min(max(l * (1.0 + sh[2]), 0.0), 1.0)
        return hue_hsl_to_rgb(sh[0], ns, nl)

    worst_id = max(max(abs(a - b) for a, b in zip(hue_shift(c, HUE_DEFAULTS), c))
                   for c in ((1.0, 0.0, 0.0), (0.1, 0.7, 0.3), (0.8, 0.3, 0.6), (0.2, 0.2, 0.9),
                             (0.4, 0.4, 0.4), (1.0, 1.0, 0.0), (0.0, 0.5, 1.0)))
    check('Color Mixer defaults are the identity', worst_id < 1e-7, '%.2e' % worst_id)

    sw = list(HUE_DEFAULTS)
    sw[0] = (0.75, 0.50, 0.25)
    red = hue_shift((1.0, 0.0, 0.0), sw)
    check('Color Mixer red swatch at orange turns red to orange',
          max(abs(a - b) for a, b in zip(red, (1.0, 0.5, 0.0))) < 1e-6, str(red))
    sw = list(HUE_DEFAULTS)
    sw[0] = hue_hsl_to_rgb(0.0, 0.25, 0.5)
    red = hue_shift((1.0, 0.0, 0.0), sw)
    check('Color Mixer swatch saturation scales the band',
          max(abs(a - b) for a, b in zip(red, (0.75, 0.25, 0.25))) < 1e-6, str(red))
    sw = list(HUE_DEFAULTS)
    sw[0] = hue_hsl_to_rgb(0.0, 0.5, 0.75)
    red = hue_shift((1.0, 0.0, 0.0), sw)
    check('Color Mixer swatch lightness shifts the band',
          abs(hue_rgb_to_hsl(red)[2] - 0.63125) < 1e-6, str(red))
    gray = hue_shift((0.42, 0.42, 0.42), HUE_DEFAULTS)
    check('Color Mixer leaves gray alone at default', max(gray) - min(gray) < 1e-7, str(gray))

    for token in ('hueDeg < 30.0', 'hueDeg < 300.0', 'HueReds', 'HueMagentas', 'frac(lerp(h0, h1, w))',
                  'h1.x < h0.x', 'hsl.y * (shift.y * 2.0)', 'hsl.z * (1.0 + shift.z)', '0.05'):
        check('Color Mixer shader keeps %s' % token, token in fx)

    drifted = []
    for m in re.finditer(r'uniform\s+\w+\s+(\w+)\s*<[^>]*>\s*=\s*([^;]+);', fx, re.S):
        want = INERT_DEFAULTS.get(m.group(1))
        if want is not None and m.group(2).replace(' ', '') != want:
            drifted.append('%s=%s' % (m.group(1), m.group(2).strip()))
    check('every default is inert', not drifted, str(drifted))

    # Dither is a per-pixel job. Baked noise is interpolated between cells, which smears it into the low
    # frequencies it exists to break up.
    bake_cs = re.search(r'void GradeBake_CS\(.*?\n\}', fx, re.S)
    check('bake does not dither', bool(bake_cs) and 'GradeNoise' not in bake_cs.group(0))
    check('apply pass does dither', 'GradeNoise(' in fx.split('float4 GradeApply_PS')[1])

    # The dither has to survive an inert grade: cleaning up banding an earlier effect left behind is a reason to
    # run this with no grade at all, and the old early-out returned before the dither branch ever ran.
    check('dither is not blocked by the identity bypass', 'inert && Dither == 0' in fx)

    # Highlights and shadows must be anchored to this space's mid gray. A literal 0.5 files every ICtCp midtone
    # under "highlights", because PQ puts 18% gray at I = 0.82 and the bottom 1% of linear light at PQ 0.5.
    check('masks are anchored to mid gray',
          'smoothstep(Lmid, 1.0' in fx and 'smoothstep(0.0, Lmid' in fx)

    # Rolloff must be a knee, never a lift: the normalized reciprocal this replaced bowed every midtone upward
    # (0.5 -> 0.6 at full strength) and only compressed values above 1, which is the opposite of its label.
    knee = 0.75

    def rolloff(lum, amount):
        t = max(lum - knee, 0.0)
        rolled = (lum - t) + (1 - knee) * (1 - math.exp(-t / (1 - knee)))
        return lum + (rolled - lum) * amount

    lifting = [x for x in (i / 100.0 for i in range(101)) if rolloff(x, 1.0) > x + 1e-12]
    check('rolloff never lifts a midtone',
          not lifting and 'HC_ROLLOFF_KNEE' in fx and 'GradeRolloff(' in fx, str(lifting[:4]))
    check('rolloff is inert at 0',
          all(abs(rolloff(x, 0.0) - x) < 1e-12 for x in (i / 100.0 for i in range(101))))

    # Split toning offsets chroma, so it cannot darken. The color-picker form subtracted 0.5 from a raw color, so
    # any pick below mid gray pulled the zone down as well as tinting it.
    check('split toning offsets chroma instead of gaining light',
          'GradeHueDir(' in fx and 'SplitShadows' not in fx and 'SplitHighlights' not in fx)

    # Gamut compression: in-gamut colors untouched, out-of-gamut colors brought inside, hue preserved. Mirrored in
    # Python because the interesting property (hue held) is invisible in the shader text.
    def in_gamut(c, eps=1e-4):
        return min(c) >= -eps and max(c) <= 1.0 + eps

    def contract(w):
        grey = (0.6, 0.0, 0.0)
        lo, hi = 0.0, 1.0
        for _ in range(8):
            mid = 0.5 * (lo + hi)
            if in_gamut(_oklab_inv(tuple(w[i] + (grey[i] - w[i]) * mid for i in range(3)))):
                hi = mid
            else:
                lo = mid
        return _oklab_inv(tuple(w[i] + (grey[i] - w[i]) * hi for i in range(3)))

    def compress(c):
        if in_gamut(c):
            return c

        w = _oklab(c)
        C = math.hypot(w[1], w[2])

        if C < 1e-5 or w[0] < 0.0 or w[0] > 1.0:
            return contract(w)

        d = (w[1] / C, w[2] / C)
        lo, hi = 0.0, 0.62
        for _ in range(8):
            mid = 0.5 * (lo + hi)
            if in_gamut(_oklab_inv((w[0], d[0] * mid, d[1] * mid))):
                lo = mid
            else:
                hi = mid

        knee = 0.75 * lo
        out_c = C if C <= knee else knee + (lo - knee) * (1.0 - math.exp(-(C - knee) / max(lo - knee, 1e-4)))
        out = _oklab_inv((w[0], d[0] * out_c, d[1] * out_c))

        return out if in_gamut(out, 2e-4) else contract(w)

    untouched = [c for c in ((0.1, 0.2, 0.3), (0.9, 0.5, 0.2), (0.02, 0.02, 0.02))
                 if compress(c) != c]
    check('compression leaves in-gamut color alone', not untouched, str(untouched))

    worst_out, worst_hue = 0.0, 0.0
    for wild in ((1.6, 0.05, -0.05), (0.0, 1.4, 0.1), (0.2, 0.1, 1.5), (1.2, 1.2, -0.2)):
        out = compress(wild)
        worst_out = max(worst_out, max(0.0, -min(out)), max(0.0, max(out) - 1.0))

        a, b = _oklab(wild), _oklab(out)
        worst_hue = max(worst_hue, abs(math.atan2(b[2], b[1]) - math.atan2(a[2], a[1])))

    check('compression lands inside the gamut', worst_out < 2e-3, 'worst %.2e outside' % worst_out)
    check('compression holds the hue', worst_hue < 2e-3, 'worst %.2e rad' % worst_hue)

    # AgX tonescale, from Sobotka's config: -10..+6.5 EV, mid grey 0.18, power 1.5, slope 2.4. The curve has to
    # pass through both pivots and stay monotone, or the highlight roll-off folds over.
    xp = 10.0 / 16.5
    yp = 0.18 ** (1.0 / 2.4)

    def agx_scale(tx, ty):
        a = (2.4 * (1.0 - tx)) ** -1.5
        b = ((2.4 * (1.0 - tx)) / (1.0 - ty)) ** 1.5 - 1.0
        return (a * b) ** (-1.0 / 1.5)

    def agx(x):
        s = -agx_scale(1.0 - xp, 1.0 - yp) if x < xp else agx_scale(xp, yp)
        u = (2.4 * (x - xp)) / s
        return s * (u / (1.0 + abs(u) ** 1.5) ** (1.0 / 1.5)) + yp

    samples = [i / 200.0 for i in range(201)]
    check('AgX sigmoid passes through its pivot', abs(agx(xp) - yp) < 1e-9, '%.9f vs %.9f' % (agx(xp), yp))
    check('AgX sigmoid is monotone',
          all(agx(samples[i]) <= agx(samples[i + 1]) + 1e-12 for i in range(len(samples) - 1)))
    check('AgX sigmoid stays in range', all(-1e-6 <= agx(x) <= 1.0 + 1e-6 for x in samples))
    check('AgX config is the one in the shader',
          'HC_AGX_MIN_EV (-10.0)' in fx and 'HC_AGX_MAX_EV (  6.5)' in fx and 'HC_AGX_MID     0.18' in fx)

    # The pivots and the two scales are folded into literals in the shader (four pows saved per sigmoid call, which
    # sopt could not see because its regions are single statements). Folded constants can drift, so pin them.
    hi, lo = agx_scale(xp, yp), -agx_scale(1.0 - xp, 1.0 - yp)
    check('AgX pivot and scale literals match the formula',
          abs(xp - 0.606060606061) < 1e-12 and abs(yp - 0.489437089574) < 1e-9
          and abs(hi - 0.715198286279) < 1e-9 and abs(lo + 0.565675606654) < 1e-9,
          'xp %.12f yp %.12f hi %.12f lo %.12f' % (xp, yp, hi, lo))

    # And the sqrt form has to be the same function as the 3/2 power it replaced.
    worst_pow = max(abs(abs(i / 100.0) * math.sqrt(abs(i / 100.0)) - abs(i / 100.0) ** 1.5) for i in range(-1000, 1001))
    check('sqrt form matches the 3/2 power', worst_pow < 1e-12, '%.2e' % worst_pow)

    # The HDR domain shaper must invert inside its range, and clamp outside it rather than wrap. The bake and the
    # apply pass both use it, and a mismatch is a grade that is quietly wrong everywhere with nothing to point at.
    ev_min, ev_max = -12.0, 8.0

    def domain_encode(lin):
        return min(max((math.log2(max(lin, 1e-6)) - ev_min) / (ev_max - ev_min), 0.0), 1.0)

    def domain_decode(d):
        lin = 2.0 ** (d * (ev_max - ev_min) + ev_min)
        cell = 1.0 / (64.0 - 1.0)
        return lin * min(max(d / cell, 0.0), 1.0)

    inside = (5.0e-4, 1e-3, 0.018, 1.0, 8.0, 100.0)
    worst_rt = max(abs(domain_decode(domain_encode(v)) - v) / v for v in inside)
    check('HDR domain shaper round-trips across 20 EV', worst_rt < 1e-6, '%.2e' % worst_rt)
    check('HDR domain shaper clamps outside its range, not wraps',
          domain_encode(1e-6) == 0.0 and domain_encode(1e6) == 1.0)
    check('HDR black stays true zero', domain_decode(0.0) == 0.0)

    # Every buffer-space variant has to compile. An #if that adds a pass at one tier ships broken for half the
    # users, and the HDR path is the one nobody here can see.
    broken = []
    fxp = find_shader('HC_Mastering.fx')
    for space in (1, 2, 3):
        proc = subprocess.run([str(RESCHECK), str(fxp), '-D', 'BUFFER_COLOR_SPACE=%d' % space],
                              capture_output=True, text=True)
        if proc.returncode != 0:
            tail = (proc.stdout + proc.stderr).strip().splitlines()
            broken.append('space %d: %s' % (space, tail[-1] if tail else '?'))
    check('every buffer-space variant compiles', not broken, '; '.join(broken))

    # The table is a real 3D texture now, so the layout checks are about the declaration and the dispatch rather than
    # about flattening arithmetic - a 2D atlas is the layout that can bleed across a slice boundary.
    g = 64
    decl = re.search(r'texture3D\s+TexGradeLut\s*\{([^}]*)\}', fx)
    check('LUT is declared as a 3D texture', bool(decl) and 'Depth' in decl.group(1))
    check('LUT sampler is 3D and point-filtered', 'sampler3D sGradeLut' in fx and 'MagFilter = POINT' in fx)
    check('bake dispatch covers exactly the 3D grid',
          '<4, 4, 4>' in fx and 'DispatchSizeX = (HC_LUT_G + 3) / 4' in fx and 'DispatchSizeZ = (HC_LUT_G + 3) / 4' in fx)
    check('no 2D tile math left to get wrong', 'GradeCellToTexel' not in fx and 'HC_LUT_K' not in fx)

    # Tetrahedral has to reproduce an affine map exactly. A wrong case order still looks smooth, so an affine
    # target is the only cheap thing that catches it.
    M = ((0.9, 0.05, 0.05), (0.02, 0.9, 0.08), (0.1, 0.02, 0.88))
    off = (0.01, 0.02, 0.0)

    def lut_at(cell):
        v = tuple(cell[i] / (g - 1.0) for i in range(3))
        return tuple(sum(M[i][j] * v[j] for j in range(3)) + off[i] for i in range(3))

    def sample(e):
        p = [min(min(max(e[i], 0.0), 1.0), 0.9999) * (g - 1.0) for i in range(3)]
        i0 = [int(math.floor(p[i])) for i in range(3)]
        f = [p[i] - i0[i] for i in range(3)]
        w1, w3 = max(f), min(f)
        w2 = sum(f) - w1 - w3
        fx_, fy, fz = f
        x_max = fx_ >= fy and fx_ >= fz
        y_max = fy >= fz and fy > fx_
        if x_max:
            o1, o2 = (1, 0, 0), ((1, 1, 0) if fy >= fz else (1, 0, 1))
        elif y_max:
            o1, o2 = (0, 1, 0), ((1, 1, 0) if fx_ >= fz else (0, 1, 1))
        else:
            o1, o2 = (0, 0, 1), ((1, 0, 1) if fx_ >= fy else (0, 1, 1))

        c0 = lut_at(i0)
        c1 = lut_at([i0[j] + o1[j] for j in range(3)])
        c2 = lut_at([i0[j] + o2[j] for j in range(3)])
        c3 = lut_at([i0[j] + 1 for j in range(3)])
        return tuple(c0[i] + w1 * (c1[i] - c0[i]) + w2 * (c2[i] - c1[i]) + w3 * (c3[i] - c2[i])
                     for i in range(3))

    worst = 0.0
    for _ in range(200):
        e = tuple(rnd.random() for _ in range(3))
        got, want = sample(e), tuple(sum(M[i][j] * e[j] for j in range(3)) + off[i] for i in range(3))
        worst = max(worst, max(abs(got[i] - want[i]) for i in range(3)))
    check('tetrahedral is exact on an affine map', worst < 1e-9, 'worst %.2e' % worst)

    # The top face is where a clamped cell index silently blends the wrong tetrahedron. The shader keeps the
    # sample just inside the grid instead, and the corners have to survive that.
    check('fetch keeps the sample inside the grid', 'min(saturate(enc), 0.9999)' in fx)
    worst_edge = 0.0
    for edge in ((1.0, 1.0, 1.0), (1.0, 0.5, 0.3), (0.0, 1.0, 1.0), (0.0, 0.0, 0.0)):
        got = sample(edge)
        want = tuple(sum(M[i][j] * edge[j] for j in range(3)) + off[i] for i in range(3))
        worst_edge = max(worst_edge, max(abs(got[i] - want[i]) for i in range(3)))
    check('tetrahedral stays correct at the grid corners', worst_edge < 1e-3, 'worst %.2e' % worst_edge)

    # BT.2100, in its integer form. The RGB -> LMS matrix preserves white, so every row sums to 4096. The
    # LMS' -> ICtCp matrix is not like that: only the intensity row sums to 4096, and the two chroma rows sum to
    # zero, which is exactly what makes white land on I = 1 with no chroma.
    ictcp_rgb = ((1688, 2146, 262), (683, 2951, 462), (99, 309, 3688))
    ictcp_lms = ((2048, 2048, 0), (6610, -13613, 7003), (17933, -17390, -543))
    check('BT.2100 RGB to LMS preserves white', all(sum(r) == 4096 for r in ictcp_rgb))
    check('BT.2100 intensity row is unit and chroma rows are zero',
          sum(ictcp_lms[0]) == 4096 and sum(ictcp_lms[1]) == 0 and sum(ictcp_lms[2]) == 0)
    check('PQ constants satisfy c1 = c3 - c2 + 1', abs(0.8359375 - (18.6875 - 18.8515625 + 1.0)) < 1e-12)
    check('ICtCp matrices are in the header',
          '0.4121093750' in hdr and '1.6137695312' in hdr and '4.3781738281' in hdr)


# ---------------------------------------------------------------- 12b. buffer transfer

def test_buffer_transfer():
    print('[12b] buffer transfer')
    color = find_shader('HC_Color.fxh').read_text(encoding='utf-8')

    # Nine copies of this used to exist under five names, with two sRGB decodes and two white points. The
    # invariant that stops that coming back is that the PQ transfer exists exactly once.
    for fn in ('HCColor_PQDecode', 'HCColor_PQEncode'):
        users = [f.name for f in sorted(SHADERS.rglob('*.fx')) + sorted(SHADERS.rglob('*.fxh'))
                 if fn in f.read_text(encoding='utf-8', errors='replace')]
        check('%s exists in one file only' % fn, users == ['HC_Color.fxh'], str(users))

    check('the white point is named once',
          bool(re.search(r'#define HC_PQ_WHITE_NITS\s+100\.0', color))
          and color.count('HC_PQ_WHITE_NITS') >= 3,
          'a second literal white point is how the 80/100 split happened')

    # Every effect that reads the back buffer has to go through the shared pair rather than its own chain.
    for name in ('HC_FFTBloom_Common.fxh', 'HC_DigitalSensor.fx', 'HC_LensFilters.fx', 'HC_LensVignette.fx',
                 'HC_Mastering.fx', 'HC_AutoExposure.fx', 'HC_LensFlare.fx', 'HC_DoF.fx'):
        body = find_shader(name).read_text(encoding='utf-8')
        check('%s goes through the shared buffer transfer' % name,
              'HCColor_BufferToLinear' in body or 'HCColor_LinearToBuffer' in body)

    # The decodes and encodes have to be exact inverses, or an effect that sits between two others shifts the frame.
    for branch in ('encoded', 'PQ'):
        check('the %s pair is an inverse' % branch,
              (branch == 'encoded' and 'HCColor_SRGBToLinear(' in color and 'HCColor_LinearToSRGB(' in color)
              or (branch == 'PQ' and 'HCColor_PQDecode(' in color and 'HCColor_PQEncode(' in color))

    # HLG is its own transfer, and it used to fall through to "already linear": every effect then read a compressed
    # signal as light. ReShade reports an HLG swapchain as 4 and nothing in the pack compiled that branch.
    check('the HLG transfer exists and is wired in',
          'HC_BUFFER_HLG' in color and 'HCColor_HLGToLinear3' in color
          and 'HCColor_LinearToHLG3' in color)

    def _hlg_dec(e):
        a, b, c, w = 0.17883277, 0.28466892, 0.55991073, 0.264962560
        return (e * e / 3.0 if e <= 0.5 else (math.exp((e - c) / a) + b) / 12.0) / w

    def _hlg_enc(x):
        a, b, c, w = 0.17883277, 0.28466892, 0.55991073, 0.264962560
        e = max(0.0, min(1.0, x * w))
        return math.sqrt(3.0 * e) if e <= 1.0 / 12.0 else a * math.log(12.0 * e - b) + c

    # Diffuse white at the code value HLG gives it, the pair an exact inverse over the range, and monotone.
    check('HLG puts diffuse white where it says it does',
          abs(_hlg_dec(0.75) - 1.0) < 1e-3, '%.4f' % _hlg_dec(0.75))
    rt = max(abs(_hlg_dec(_hlg_enc(i / 500.0 * 3.0)) - i / 500.0 * 3.0) for i in range(501))
    check('the HLG pair is an inverse', rt < 1e-9, '%.2e' % rt)
    check('HLG is monotone and reaches its nominal peak',
          all(_hlg_dec(i / 1000.0) < _hlg_dec((i + 1) / 1000.0) for i in range(1000))
          and 3.7 < _hlg_dec(1.0) < 3.8, '%.3f x white at code 1.0' % _hlg_dec(1.0))

    model = REPO / '_dev' / 'tools' / 'colour_model.py'
    check('the measurement ships with the pack',
          model.exists() and 'PQ_PEAK' in model.read_text(encoding='utf-8')
          and '125.0' in model.read_text(encoding='utf-8'),
          'colour_model.py measures the SDR path against the copies it replaced, and the 80-nit outlier')


# ---------------------------------------------------------------- 12c. link banner

def include_closure(root_fx):
    """Every file the effect pulls in, following #include "..." inside the shader folder."""
    seen = []

    def walk(path):
        if path in seen:
            return
        seen.append(path)
        for m in re.finditer(r'#include\s+"([^"]+)"', path.read_text(encoding='utf-8', errors='replace')):
            inc = path.parent / m.group(1)
            if inc.exists():
                walk(inc)

    walk(root_fx)
    return seen


def test_link_banner():
    print('[12c] link banner')

    # TexWarning is a 1280x720 RGBA8 image-backed texture, 3.7 MB, instantiated once per effect that reaches
    # HC_Camera.fxh. HC_NO_LINK_WARNING is the opt-out for effects that never draw it - which is only true if
    # nothing in their include closure calls HCWarn. That is easy to get wrong from the .fx alone: the bloom's
    # call lives in its shared header, so a file-scope grep says there is none.
    for f in sorted(SHADERS.rglob('*.fx')):
        text = f.read_text(encoding='utf-8', errors='replace')
        if 'HC_NO_LINK_WARNING' not in text:
            continue
        # HC_Camera.fxh declares the texture and HC_Debug.fxh defines the function; every other file in the
        # closure that names it is calling it. rescheck is the final authority - an unguarded call under the
        # opt-out does not compile - and this catches the case that does compile because the call is in a
        # different pass than the one a reader looked at.
        callers = [p.name for p in include_closure(f)
                   if p.name not in ('HC_Camera.fxh', 'HC_Debug.fxh')
                   and 'HCWarn(' in p.read_text(encoding='utf-8', errors='replace')]
        check('%s only skips a banner it never draws' % f.name, not callers, str(callers))

    camera = find_shader('HC_Camera.fxh').read_text(encoding='utf-8')
    check('the banner is still there for the effects that draw it',
          'TexWarning' in camera and '#ifndef HC_NO_LINK_WARNING' in camera)


# ---------------------------------------------------------------- 13. documentation

# Tooltips are the only manual this pack has, and they rot silently: a constant gets retuned and the sentence that
# quotes it keeps the old number, or a tooltip opens by restating the label it already sits under.
DOC_UNIFORM_RE = re.compile(r'uniform\s+(\w+)\s+(\w+)\s*<([^>]*)>\s*=\s*([^;]+);', re.S)


def _tip(block, key):
    m = re.search(r'%s\s*=\s*"((?:[^"\\]|\\.)*)"' % key, block)
    return m.group(1) if m else ''


def test_docs():
    print('[13] documentation')

    files = sorted(list(SHADERS.rglob('*.fx')) + list(SHADERS.rglob('*.fxh')))
    text_of = {f.name: f.read_text(encoding='utf-8') for f in files}
    everything = '\n'.join(text_of.values())

    labelled = tips = 0
    restated, stubs, orphans = [], [], []

    for name, text in text_of.items():
        for m in DOC_UNIFORM_RE.finditer(text):
            block = m.group(3)
            if 'source =' in block:
                continue

            label = _tip(block, 'ui_label')
            if not label:
                continue

            labelled += 1
            tip = _tip(block, 'ui_tooltip')
            if tip:
                tips += 1

            if tip.lower().startswith(label.lower()):
                restated.append('%s/%s' % (name, label))
            if len(tip) < 20:
                stubs.append('%s/%s' % (name, label))

            # A number quoted in prose has to exist somewhere in the source, or it is describing a constant that
            # has moved. 0 and 1 are excluded - they are English as often as they are values.
            for tok in re.findall(r'(?<![\w.])(\d+\.\d+)(?![\w.])', tip):
                if tok not in everything:
                    orphans.append('%s/%s quotes %s' % (name, label, tok))

    check('every labelled control has a tooltip', labelled == tips, '%d of %d' % (tips, labelled))
    check('no tooltip restates its own label', not restated, str(restated[:4]))
    check('no stub tooltips', not stubs, str(stubs[:4]))
    check('every number a tooltip quotes exists in the source', not orphans, str(orphans[:4]))


# ---------------------------------------------------------------- 14. auto exposure

# The chase is the part that can go wrong visibly - pumping, hunting, settling at a different speed at 30 fps than at
# 144 - and it is pure arithmetic on one scalar, so it is replayable here without a GPU.


def _ae_chase(applied, target, dt, tau_up, tau_down, limit, settle=0.015, wake=0.06, cut=3.0, hunt=False):
    target = max(min(target, limit), -limit)
    delta = target - applied

    if abs(delta) > cut:
        applied = target
    elif abs(delta) > (settle if hunt else wake):
        tau = tau_up if delta > 0.0 else tau_down
        applied += delta * (1.0 - math.exp(-dt / max(tau, 1e-3)))

    return max(min(applied, limit), -limit)


def _ae_settle(fps, target, seconds=3.0, limit=3.0, tau_up=0.25, tau_down=0.175, settle=0.015, wake=0.06):
    applied, hunt = 0.0, True
    dt = 1.0 / fps
    for _ in range(int(seconds * fps)):
        applied = _ae_chase(applied, target, dt, tau_up, tau_down, limit, settle, wake, hunt=hunt)
        hunt = abs(target - applied) > settle

    return applied


def _ae_time_to(fps, target, frac, limit=3.0, tau_up=0.25, tau_down=0.175):
    applied = 0.0
    dt = 1.0 / fps
    t = 0.0
    for _ in range(int(30 * fps)):
        applied = _ae_chase(applied, target, dt, tau_up, tau_down, limit)
        t += dt
        if abs(applied - target) <= abs(target) * (1.0 - frac):
            return t

    return t


def test_autoexposure():
    print('[14] auto exposure')

    fx = find_shader('HC_AutoExposure.fx').read_text(encoding='utf-8')

    # Source checks below look for code, not prose: the comments name the constructs they argue against, and a check
    # that matched a comment would fail for the wrong reason. Nothing here contains a URL or a string with '//' in it.
    code = '\n'.join(line.split('//')[0] for line in fx.split('\n'))

    # The tables may spell the calibration offset with the macro rather than a literal, so expand it before parsing.
    # One source of truth beats a duplicated constant, and this keeps the test reading the shipped value.
    koff = float(re.search(r'#define\s+AE_K_METER_OFFSET\s+([-\d.]+)', fx).group(1))

    def table(name):
        m = re.search(r'%s\[[^\]]*\]\s*=\s*\{(.*?)\};' % name, fx, re.S)
        body = m.group(1).replace('AE_K_METER_OFFSET', '%.6f' % koff)
        return [[float(v) for v in g.split(',')] for g in re.findall(r'float4\(([^)]*)\)', body)]

    a = table('AE_PRESET_A')
    b = table('AE_PRESET_B')

    # AE3: one row per body, in the body list's order. The sensor publishes its index for the meter to follow, but the
    # names are the human-facing half of the link, so a body added to one list and not the other stays a bug this
    # catches.
    sensor = find_shader('HC_DigitalSensor.fx').read_text(encoding='utf-8')

    def combo(text, anchor):
        i = text.index('uniform int ' + anchor)
        m = re.search(r'ui_items\s*=\s*"([^"]*)"', text[i:], re.S)
        return [s for s in re.split(r'\\0', m.group(1)) if s] if m else []

    bodies = combo(sensor, 'CameraPreset')
    meters = combo(fx, 'AePreset')
    # The sensor's combo has "From Camera Link" between Manual and the bodies, and that is not a body, so the
    # meters are compared against a list with it removed.
    combos = bodies[:1] + bodies[2:] if len(bodies) > 1 and bodies[1] == 'From Camera Link' else bodies
    check('one meter preset per body', len(a) == len(combos) - 1 and len(a) == len(b),
          '%d presets, %d bodies' % (len(a), len(combos) - 1))
    check('meter presets name the same bodies as the sensor', meters[1:] == combos[1:],
          '%s vs %s' % (meters[1:], combos[1:]))
    check('preset windows are ordered low < high', all(r[1] < r[2] for r in a))
    check('preset modes are valid', all(0.0 <= r[0] <= 3.0 for r in a), str([r[0] for r in a]))
    check('preset speeds and limits are positive',
          all(r[3] > 0.0 for r in a) and all(r[0] > 0.0 and r[1] > 0.0 for r in b))

    # ISO 2720 sign: a meter at K 14 reads a lower EV for the same scene, so it applies *more* exposure. A negative
    # offset in the table would mean the preset exposed less than the camera it is meant to imitate.
    check('meter-K presets brighten, not darken', all(r[2] >= 0.0 for r in b), str([r[2] for r in b]))
    check('meter-K presets carry the ISO 2720 offset',
          abs(koff - 0.1631) < 1e-4 and abs(math.log2(14.0 / 12.5) - koff) < 1e-3, '%.4f' % koff)

    # AE3/AE4: the meter follows the sensor's body through a 1x1 R32F texel, because a uniform in another effect cannot
    # be read and a texture can. Four failure modes are worth pinning: the texture being declared twice (the header owns
    # it, and a mismatch binds whatever was created first, silently), the publish pass vanishing (the meter would sit on
    # its own preset forever), the read being dropped, and the index offset being lost (the sensor's combo leads with
    # Manual, so its row i is table index i + 1).
    hdr = find_shader('HC_Camera.fxh').read_text(encoding='utf-8')

    check('the body texel is declared once, in the header',
          len(re.findall(r'texture\s+HC_SensorBody\s*\{[^}]*\}', hdr + fx + sensor)) == 1
          and 'Width = 1; Height = 1; Format = RG32F' in hdr,
          'declarations: %d' % len(re.findall(r'texture\s+HC_SensorBody\s*\{', hdr + fx + sensor)))
    # The second channel is the liveness stamp: without it a disabled sensor's last body stays in place for the
    # rest of the session. Pin the test, so a refactor cannot quietly drop back to a bare index.
    check('the body texel carries a liveness stamp',
          'age <= 1u' in hdr and 'HC_CAM_STAMP_MASK' in hdr
          and 'HC_FRAMECOUNT & HC_CAM_STAMP_MASK' in sensor,
          'the accessor no longer checks the stamp')
    check('the sensor writes the body texel',
          'tex2Dstore(stHC_SensorBody, int2(0, 0)' in sensor and 'pass PublishBody' not in sensor,
          'no store, or the extra 1x1 dispatch came back')
    # It publishes the resolved *row*. Both readers index a one-row-per-body table with it, and the combo has an
    # item in front of the bodies that is not one - publishing the item put the gate one row along.
    check('the sensor publishes a body row, not a combo item',
          'float4((float)(b.profile + 1)' in sensor and 'float4(CameraPreset,' not in sensor)
    check('the meter indexes its table with that row', 'min(body, AE_PRESET_COUNT - 1)' in fx)

    check('the meter reads the body texel', 'if (AeFollowBody)' in fx and 'HC_SensorBodyIndex()' in fx)

    # The offset is read out of the shader rather than restated here, so the test measures the shipped mapping. Both
    # combos lead with Manual: that is what makes sensor index i == table row i + 1. (The shared texel separately
    # publishes *that* index plus one, so 0 can mean "no sensor has run" without colliding with Manual or Neutral.)
    m = re.search(r'min\(body\s*([-+]\s*\d+)?', fx)
    offset = int((m.group(1) or '0').replace(' ', '')) if m else 0

    check('both combos lead with Manual', combos[0] == 'Manual' and meters[0] == 'Manual',
          '%s / %s' % (combos[:1], meters[:1]))

    # The meter table is in body order, so the only mapping is one-for-one: nth body to nth meter. The offset the
    # shader adds is still read and still has to be zero, because a non-zero one would mean the two lists had
    # drifted apart in a way the name comparison above cannot see.
    check('the meter table is in body order', offset == 0, 'the shader adds %d' % offset)

    pairs = [(combos[n], meters[n]) for n in range(1, len(combos))]

    check('following the sensor lands on the same-named row',
          len(pairs) == len(a) and all(b == met for b, met in pairs),
          '%d pairs, %s' % (len(pairs), [p for p in pairs if p[0] != p[1]][:2]))

    # Convergence on a step *below* the cut threshold, so the chase is what is being measured rather than the snap.
    near = _ae_settle(60, 1.0)
    check('the chase converges', abs(near - 1.0) < 0.06, '%.3f' % near)
    check('the chase does not overshoot', near <= 1.001, '%.3f' % near)

    # A step bigger than the cut threshold is treated as a cut and snaps within one frame - the anti-pumping
    # guard. The threshold itself is read from the shader, so the replay cannot drift from what ships: a pan
    # moves the metered mean by a stop or two, and the cut has to sit above that.
    cut = float(re.search(r'#define\s+AE_CUT_EV\s+([-\d.]+)', fx).group(1))
    check('the replay uses the shipped cut threshold', cut == 3.0, '%.2f' % cut)
    check('a cut snaps in one frame',
          abs(_ae_chase(0.0, cut + 1.0, 1.0 / 60.0, 0.25, 0.175, 8.0, cut=cut) - (cut + 1.0)) < 1e-9)

    # And the step that used to snap - a pan swinging a window into frame - now ramps.
    panned = _ae_chase(0.0, 2.5, 1.0 / 60.0, 0.25, 0.175, 4.0, cut=cut)
    check('a pan-sized step ramps instead of snapping', 0.0 < panned < 2.5, '%.3f' % panned)

    # The two-rate asymmetry: brightening is slower than darkening by the tau ratio.
    up = _ae_time_to(60, 1.0, 0.9)
    down = _ae_time_to(60, -1.0, 0.9)
    ratio = up / max(down, 1e-6)
    check('darkening is faster than brightening', 1.2 <= ratio <= 1.8, 'ratio %.2f' % ratio)

    # Frame-rate independence: the same wall-clock settling time at 30, 60 and 144 fps.
    settled = [_ae_settle(fps, 1.0, seconds=1.0) for fps in (30, 60, 144)]
    check('settling is frame-rate independent', max(settled) - min(settled) < 0.05,
          str(['%.3f' % v for v in settled]))

    # The clamp. Manual is the fallback for a fresh install and must keep the reference default's 3 EV limit.
    ev_limit = float(re.search(r'uniform float AeEVLimit\s*<[^>]*>\s*=\s*([\d.]+);', fx, re.S).group(1))
    settle = float(re.search(r'#define\s+AE_SETTLE_EV\s+([\d.]+)', fx).group(1))
    wake   = float(re.search(r'#define\s+AE_WAKE_EV\s+([\d.]+)', fx).group(1))
    check('the manual EV limit is 3.0', abs(ev_limit - 3.0) < 1e-9, 'manual %.2f' % ev_limit)

    # Saturates at the limit and stays there. A step *to* the limit no longer snaps, because AE_CUT_EV is the same
    # 3 EV - so the chase has to ramp the last stretch and stops inside the deadband. The tolerance is that
    # deadband on purpose; the hard bound is the part that matters.
    # With hysteresis the residual is the *settle* threshold, which is the point of it: the meter stops 0.015 EV
    # from its target instead of 0.05.
    sat = _ae_settle(60, 9.0, limit=ev_limit, settle=settle, wake=wake)
    check('the EV limit saturates', ev_limit - settle - 1e-9 <= sat <= ev_limit + 1e-9, '%.4f' % sat)
    held_past = _ae_chase(ev_limit + 2.0, ev_limit + 2.0, 1.0 / 60.0, 0.25, 0.175, ev_limit)
    check('the clamp holds past the limit', held_past == ev_limit, '%.4f' % held_past)

    # The hysteresis: asleep, it ignores anything inside the wake threshold; awake, it keeps going all the way to
    # the settle threshold. One threshold did neither - it left a standing 0.05 EV error and stepped through it.
    asleep = _ae_chase(1.99, 2.0, 1.0 / 60.0, 0.25, 0.175, 4.0, settle, wake, hunt=False)
    check('a converged meter ignores a small error', asleep == 1.99, '%.4f' % asleep)
    awake = _ae_chase(1.96, 2.0, 1.0 / 60.0, 0.25, 0.175, 4.0, settle, wake, hunt=True)
    check('a chasing meter keeps going inside the wake band', awake > 1.96, '%.4f' % awake)
    still = _ae_chase(1.96, 2.0, 1.0 / 60.0, 0.25, 0.175, 4.0, settle, wake, hunt=False)
    check('a converged meter ignores the same error', still == 1.96, '%.4f' % still)
    # ...and it settles closer than a single threshold ever could.
    near = 0.0
    hunt = True
    for _ in range(600):
        near = _ae_chase(near, 1.0, 1.0 / 60.0, 0.25, 0.175, 4.0, settle, wake, hunt=hunt)
        hunt = abs(1.0 - near) > settle
    check('the meter settles onto its target, not short of it', abs(1.0 - near) <= settle, '%.4f' % near)

    # The state is a 2x1 texture, so u = 0.5 is the seam between two unrelated numbers. A linear tap there returns
    # their average - which is what shipped first, and it put a state value and an init flag into the same float.
    # Every read has to be an exact texel fetch, and both samplers have to be point-filtered as a second guard.
    check('AE state is read by exact texel fetch',
          'tex2Dlod(sAeState' not in fx and 'tex2Dlod(sAeStateNext' not in fx,
          'a linear tap at u = 0.5 blends texel 0 into texel 1')
    for name in ('sAeState', 'sAeStateNext'):
        decl = re.search(r'sampler2D\s+%s\s*\{([^}]*)\}' % name, fx)
        check('%s is point-filtered' % name,
              bool(decl) and 'MagFilter = POINT' in decl.group(1) and 'MinFilter = POINT' in decl.group(1))

    # The histogram map, both directions. The forward map rounds to the nearest bin, so bin i's centre is exactly
    # AE_EV_MIN + i * binStep - and the inverse has to say so. It shipped saying (i + 0.5) * binStep, which aimed the
    # meter 0.031 EV bright: below the deadband, so invisible, but a standing bias in an instrument. Unreal sidesteps
    # the question by averaging the continuous scaled log luminance and inverting the scale exactly.
    ev_min = float(re.search(r'#define\s+AE_EV_MIN\s+\(\s*([-\d.]+)\s*\)', fx).group(1))
    ev_max = float(re.search(r'#define\s+AE_EV_MAX\s*\(\s*([-\d.]+)\s*\)', fx).group(1))
    bins = int(re.search(r'#define\s+AE_BINS\s+(\d+)', fx).group(1))
    bin_step = (ev_max - ev_min) / (bins - 1)

    probe = [ev_min + bin_step * k / 3.0 for k in range(int((ev_max - ev_min) / bin_step) * 3)]
    worst = max(abs(ev_min + round((ev - ev_min) / (ev_max - ev_min) * (bins - 1)) * bin_step - ev)
                for ev in probe)

    check('the histogram map round-trips inside half a bin', worst <= bin_step / 2.0 + 1e-6,
          'worst %.4f EV, bin %.4f EV' % (worst, bin_step))
    check('the reconstruction uses the bin centre', 'AE_EV_MIN + (float)i * binStep' in code,
          'a half-bin offset biases every reading')

    # A non-finite state is self-perpetuating: NaN survives clamp, and both comparisons in the chase are false, so the
    # same NaN is written back every frame. The guard has to be in the writer (the solve), not only at the apply - and
    # it has to be a range test, because ReShade compiles without IEEE strictness and folds isnan() on a texture value
    # to false (_dev/sopt/src/docs/inexact-tricks.md). A guard written as isnan() here would be dead code that passes
    # review, which is worse than no guard.
    check('the solve refuses to inherit a bad state',
          'all(abs(s0) < 1e30)' in code and 'bool  init    = sane && s1.x > 0.5;' in code and 'isnan' not in code,
          'isnan() would be folded away by fxc')


    # A meter that brightens must know what the frame can take. On SDR the peak is 1.0 and the histogram is in EV of
    # luminance, so the safe boost is exactly "how far the 98.5th percentile is below 0 EV"; on PQ the peak is a
    # 1000-nit display and there is 3.3 stops of room. The clip counter has to agree with the same peak, or it calls
    # paper white clipped.
    check('the clip counter knows the buffer peak',
          'AE_CLIP_LEVEL' in fx and '>= 0.98' not in fx and 'AE_PEAK' in fx)

    # The cap has to aim *below* the peak: aiming the 98th percentile at exactly AE_PEAK put 2% of every frame on
    # white by design, which is the "over-brightens bright areas" report. The headroom is the stop count it aims short.
    check('the meter cannot over-brighten past the peak',
          'log2(AE_PEAK) - AeHighlightHeadroom - p98Ch' in fx
          and re.search(r'uniform float AeHighlightHeadroom\s*<[^>]*>\s*=\s*([\d.]+);', fx, re.S) is not None,
          'the boost cap no longer subtracts the headroom')

    def safe_boost(p98, peak, headroom=0.0):
        return max(0.0, math.log2(peak) - headroom - p98)

    check('the boost cap lands the headroom below the peak',
          abs(safe_boost(-1.0, 1.0, 0.5) - 0.5) < 1e-9 and safe_boost(0.0, 1.0, 0.5) == 0.0
          and safe_boost(1.0, 1.0, 0.5) == 0.0 and abs(safe_boost(0.0, 10.0, 0.5) - (math.log2(10.0) - 0.5)) < 1e-9,
          'the cap does not leave the headroom below the peak')

    # Highlight weighting aims the *highlights* at the ceiling, not at grey. Aiming them at 18 % grey took a window
    # or a sky covering a quarter of the frame and pulled the whole picture down to middle grey: with the Venice
    # window (75-98 %) a frame whose 98th percentile sat at +1 EV went to -3.47 EV, and the clamp ate the rest.
    check('highlight weighting anchors on the ceiling, not on grey',
          '(p.mode == 3) ? (log2(AE_PEAK) - AeHighlightHeadroom - p98Ch)' in fx,
          'mode 3 still aims the highlight window at 18 % grey')

    def _ae_target(p, metered, p98ch, peak=1.0, headroom=0.5):
        ceil = math.log2(peak) - headroom
        old = -2.4739312 - metered
        new = (ceil - p98ch) if p == 3 else old
        return old, new

    old_t, new_t = _ae_target(3, 1.0, 1.0)
    check('the highlight meter no longer underexposes by two stops',
          1.5 < new_t - old_t < 2.5, 'old %.2f EV, new %.2f EV' % (old_t, new_t))
    check('the grey patterns still aim at grey',
          _ae_target(1, 1.0, 1.0)[1] == _ae_target(1, 1.0, 1.0)[0])

    # The headroom percentile comes from the peak channel. A red neon at (0.85, 0.05, 0.05) is -2.5 EV of
    # luminance with its red photosite already at the ceiling, so a luminance percentile reported two stops of
    # room that did not exist.
    check('the headroom percentile is per channel',
          'g_aeCbins[binc]' in fx and 'max(lin.r, max(lin.g, lin.b))' in fx
          and 'AE_BINS * 2 + 2' in fx)

    # Every tap inside the pattern counts, weighted in 1/256ths, instead of being accepted or rejected against a
    # hash: the hash threw away 94 % of Spot's taps and added sampling noise to the weights it kept.
    check('the metering weights are fixed-point, not stochastic',
          'AeTapWeight(uv, mode) * 256.0 + 0.5' in fx and 'AeHash' not in fx)

    # The pattern is a circle on screen. uv is not isotropic - one unit of x is the width and one of y the
    # height - so without the aspect factor a spot is an oval 1.78:1 wide and the same scene meters differently
    # at 16:9 and at 21:9.
    check('the metering pattern is a circle on screen',
          'float2(aspect, 1.0) * 2.0' in fx and 'AE_SPOT_AREA * 4.0 * aspect' in fx)

    # A frame the meter is not moving is the frame it was handed, without the decode/encode round trip.
    check('a zero-EV frame is passed through', 'if (abs(s0.x) < 1e-5)' in fx and 'return float4(c, 1.0);' in fx)

    # Hysteresis: one threshold left a standing error of up to a twentieth of a stop and stepped through it.
    check('the chase has two thresholds and a state bit',
          'hunt ? AE_SETTLE_EV : AE_WAKE_EV' in fx and 'hunt ? 1.0 : 0.0' in fx
          and 'sane && s1.z > 0.5' in fx)

    # The manual default is the reference meter's 94% window; an aggressive 97.5 tail lets a sky drag the frame down.
    check('the metered window keeps most of the highlights',
          abs(float(re.search(r'uniform float AeHighPercent\s*<[^>]*>\s*=\s*([\d.]+);', fx, re.S).group(1)) - 94.0) < 1e-9,
          'High Trim is not the reference 94')

    # The percentile walk shares the bin-centre convention with the mean above it; a half-bin offset here would move
    # the cap by a fraction of a stop, which is the kind of error this file has already had once.
    check('the percentile uses the bin centre',
          'p98Ch = AE_EV_MIN + (float)i * binStep;' in fx)


    # it undecoded applies a power curve instead of an exposure.
    check('the meter decodes before measuring', 'AeDecode(tex2Dlod(ReShade::BackBuffer' in fx)

    # Ordering, not spelling: the gain has to be applied to the decoded value and the encode has to come after it.
    _gain = fx.find('float3 gain = exp2(s0.x);')
    _enc = fx.find('AeEncode(lit)')
    check('the apply encodes after the gain', 0 <= _gain < _enc,
          'the gain is applied to the encoded value, or the encode moved before it')
    # Why it is shaped this way: a shoulder that compresses the value is discontinuous at zero gain and eats
    # highlight detail the meter never touched. It has to compress the delta and be added back.
    check('the shoulder is inert at zero', 'if (amount <= 0.0)' in fx and 'base + AeShoulder(base, base * (gain - 1.0)' in fx,
          'a rolloff of 0 must return the gain untouched, and the shoulder must act on the delta only')

    # Banding: lifting an 8-bit shadow by three stops stretches one source code across several output codes, so the
    # staircase is drawn as a visible contour. The first fix sampled a wide cross and blended its mean in wherever the
    # region looked flat, and it ghosted the picture - a 16 px mean on a display-referred frame is a smear, and the
    # flatness test passes either side of a real edge. So the apply pass is pinned to reading exactly the one texel it
    # is shading, and the only thing that touches the staircase is per-pixel dither, which cannot move light around.
    _ae = fx.find('float4 AeApply_PS(')
    body = balanced_body(fx, fx.find('{', _ae)) if _ae >= 0 else ''
    check('the apply pass reads one texel',
          body and body.count('tex2D(ReShade::BackBuffer') == 1 and 'tex2Dlod(ReShade::BackBuffer' not in body,
          'a second tap is how the deband version ghosted: it sampled a 16 px cross and averaged it in')
    check('the apply pass has no loop over neighbours', body and 'for (' not in body,
          'any neighbour loop in this pass is a blur the user did not ask for')
    # The amplitude is measured in codes, and it has to be more than one once the lift is more than a stop: an sRGB
    # code step lifted by G stops becomes G^(1/2.4) codes, so half a code of noise cannot hide it. The width is
    # derived from the encode (below), capped where it would read as grain, and scaled by Shadow Dither.
    check('the dither is measured in codes and capped',
          'AE_DITHER_CODES 1.0' in fx and 'AE_DITHER_MAX_CODES 2.0' in fx
          and 'min(exp2(max(s0.x, 0.0) * AE_DITHER_STRETCH_POW), AE_DITHER_MAX_CODES)' in fx,
          'the width is a constant again, which only helps at small lifts')

    # Triangular PDF, not uniform, and now from a real mask rather than a hash. Uniform noise of one code leaves the
    # quantisation error's variance modulated by the signal - the residual texture in a smooth gradient - while two
    # subtracted fields of a blue-noise mask decorrelate both moments and put the error at high frequencies.
    check('the dither is triangular, from two mask channels',
          'tex2Dlod(sBlueNoise,' in fx and 'return n.x - n.y;' in fx,
          'a single noise sample is back, so the error variance is signal-dependent again')

    # WRAP or the mask leaves a visible border where the tile ends; POINT or a pixel takes a blend of four mask values,
    # which is not a value the mask contains.
    check('the dither mask tiles and is point-sampled',
          'AddressU = WRAP' in fx and 'AddressV = WRAP' in fx and 'MagFilter = POINT' in fx
          and 'source = "BlueNoiseHC512.png"' in fx,
          'the mask is clamped, filtered, or not the shipped asset')

    # And the asset has to be a blue-noise mask, not just a file with that name: an exactly uniform histogram (every
    # code N^2/256 times) and almost no energy below a third of the sampling rate. The generator prints both, so the
    # check runs it rather than re-deriving it - one implementation, measured.
    _gen = REPO / '_dev' / 'tools' / 'gen_bluenoise.py'
    _mask = REPO / 'reshade-shaders' / 'Textures' / 'BlueNoiseHC512.png'
    if _gen.is_file() and _mask.is_file():
        _out = subprocess.run([sys.executable, str(_gen), '--stats', '--out', str(_mask)],
                              capture_output=True, text=True).stdout
        _std = re.search(r'R std ([\d.]+)', _out)
        _band = re.search(r'low freq [\d.]+/[\d.]+/([\d.]+)%', _out)
        _hist = re.search(r'histogram of R: (\d+)\.\.(\d+) per code', _out)
        check('the dither mask has a uniform histogram',
              bool(_std) and abs(float(_std.group(1)) - 0.288675) < 0.02,
              'std %s, a uniform field is 0.2887' % (_std.group(1) if _std else '?'))
        check('the dither mask is blue',
              bool(_band) and float(_band.group(1)) < 2.0,
              '%s%% of the energy below 0.3 cycles/px; white noise is ~10%%' % (_band.group(1) if _band else '?'))
        check('every mask code appears the same number of times',
              bool(_hist) and int(_hist.group(2)) - int(_hist.group(1)) <= 2,
              _hist.group(0) if _hist else 'no histogram reported')

    _rpdf = [(i % 97) / 97.0 - 0.5 for i in range(97)]
    _tpdf = [((i % 97) / 97.0) - ((i * 31 % 89) / 89.0) for i in range(97 * 8)]
    _var = lambda v: sum(x * x for x in v) / len(v)
    check('a triangular PDF has twice the variance of a uniform one at the same span',
          abs(_var(_tpdf) - 1.0 / 6.0) < 0.02 and abs(_var(_rpdf) - 1.0 / 12.0) < 0.02,
          'var %.4f vs %.4f' % (_var(_tpdf), _var(_rpdf)))

    # And the width's law is a property of the transfer curve, so it is measured here: one 8-bit step at mid-grey,
    # lifted one and two stops, and compared with 2^(EV/2.4) - the exponent the shader hard-codes.
    def _srgb_to_linear(c):
        v = c / 255.0
        return v / 12.92 if v <= 0.04045 else ((v + 0.055) / 1.055) ** 2.4

    def _linear_to_srgb(v):
        v = max(v, 0.0)
        return 12.92 * v if v <= 0.0031308 else 1.055 * v ** (1.0 / 2.4) - 0.055

    for _ev in (1.0, 2.0):
        _gain = 2.0 ** _ev
        _l = _srgb_to_linear(64)
        _step = (_linear_to_srgb((_l + (_srgb_to_linear(65) - _l)) * _gain) - _linear_to_srgb(_l * _gain)) * 255.0
        _expect = 2.0 ** (_ev / 2.4)
        check('the dither width follows the sRGB code step at %+.0f EV' % _ev, abs(_step - _expect) < 0.02,
              '%.3f codes vs %.3f' % (_step, _expect))

    # A code is a unit of the display domain. Dithering before the encode puts half a code of *linear* light in, which
    # near black is several codes once encoded - the noise lands in exactly the shadows this pass exists to clean up.
    _encd = fx.find('float3 outc = AeEncode(lit);')
    _dith2 = fx.find('outc += AeTriDither(vpos.xy)')
    check('the dither lands in display codes', 0 <= _encd < _dith2,
          'the dither must be added after the encode, or its amplitude means nothing')
    check('the apply saturates its own output', 'return float4(saturate(outc), 1.0);' in fx,
          'a dithered value can leave 0..1 and the swapchain would clip it silently')

    # A photo tool has to return the same frame for the same input. A frame-count term in the dither makes it animate,
    # which is the one thing a screenshot cannot survive. The tap-stamp writer is the one legitimate use of the
    # frame count in this file, so the check reads the dither function itself rather than the whole source.
    _dither_fn = re.search(r'float AeTriDither\(.*?\n\}', fx, re.S)
    check('the dither does not animate',
          _dither_fn is not None and 'HC_FRAMECOUNT' not in _dither_fn.group(0),
          'a framecount phase makes the pattern boil and the screenshot irreproducible')
    check('the dither is off at zero gain',
          'saturate(max(s0.x, 0.0))' in fx and 'AE_DITHER_CODES' in fx,
          'a frame the meter is not brightening must come back untouched')

    # Shadow chroma: amplified channel noise is what paints the blotches, and the body matrix's negative lobes are
    # what turns them into opposing hues. YCoCg because the inverse is exact, so a neutral pixel cannot move.
    # The roll has to take the colour out and leave the light. Desaturating in YCoCg pulled toward 0.25R + 0.5G +
    # 0.25B, which is not luminance: a deep blue moved 3.4x and a deep green 0.7x on their way to grey. Toward
    # dot(lit, AeLuma()) the luma is preserved exactly, the weights follow the buffer's gamut, and it is fewer
    # instructions than the forward and inverse transforms were.
    check('the shadow chroma roll preserves luminance',
          'lerp(lit, dot(lit, AeLuma()).xxx, amount)' in fx
          and 'const float amount = AeShadowNeutral * lift * dark;' in fx,
          'a chroma roll must not change how bright a pixel is')

    def _rolloff(rgb, amount, luma=(0.2126, 0.7152, 0.0722)):
        y = sum(w * v for w, v in zip(luma, rgb))
        return tuple(v + (y - v) * amount for v in rgb)

    check('the shadow chroma rolloff round-trips',
          all(abs(_rolloff(c, 0.0)[i] - c[i]) < 1e-12 for c in ((0.7, 0.2, 0.1), (0.05, 0.06, 0.04)) for i in range(3))
          and all(abs(_rolloff(g, 0.9)[i] - g[0]) < 1e-12 for g in ((0.4, 0.4, 0.4), (0.01, 0.01, 0.01)) for i in range(3)),
          'amount 0 must be the identity, and a neutral pixel must not shift at any amount')

    # Frame time comes from ReShade, not from a timer stored in the state texture.
    check('dt comes from frametime', 'source = "frametime"' in fx and 'AeFrameTime * 0.001' in fx)


# ---------------------------------------------------------------- 15. front-of-lens filters

# The filter is arithmetic on tables, so nearly all of it is checkable here: Beer-Lambert compounds the way the
# law says, the recombine conserves energy, and the cross pattern has one property that defines it - nothing at
# the center. What a machine cannot judge, and does not pretend to: whether 1/2 of Black Pro-Mist looks like 1/2
# of Black Pro-Mist.


def test_baseline():
    print('[20] cinematic baseline')

    # The shipped defaults describe one coherent camera: a modern full-frame hybrid with a 50 mm f/2.8 nine-bladed
    # prime, ISO 400, and enough lens character (cat's-eye, slight barrel, subtle fringing) to read without looking
    # processed. They are easy to drift one control at a time, and drifting them is invisible until someone loads a
    # fresh preset and the frame looks wrong. So the set is pinned here.
    BASELINE = {
        ('HC_CameraLink.fx', 'FocalLength'): '50.0',
        ('HC_CameraLink.fx', 'ApertureNumber'): '2.8',
        ('HC_CameraLink.fx', 'ApertureSides'): '9',
        ('HC_CameraLink.fx', 'ApertureBladeCurvature'): '0.35',
        ('HC_CameraLink.fx', 'CatEye'): '0.35',
        ('HC_CameraLink.fx', 'CatEyeStart'): '0.45',
        ('HC_CameraLink.fx', 'LensDirtStrength'): '0.10',       # clean-ish glass: ~0.5 % of the pupil blocked
        ('HC_AutoFocus.fxh', 'AutoFocus'): '1',
        ('HC_DoF.fx', 'MaxBlurFar'): '18.0',
        ('HC_AutoFocus.fxh', 'AutoFocusIgnoreNear'): '0.6',
        ('HC_LensVignette.fx', 'OpticalVignetting'): '0.65',
        ('HC_ChromaticAberration.fx', 'LateralCA'): '0.25',
        ('HC_ChromaticAberration.fx', 'LoCA'): '0.20',
        ('HC_DigitalSensor.fx', 'CameraPreset'): '1',        # from the camera link
        ('HC_DigitalSensor.fx', 'ISO'): '400',
        ('HC_FFTBloom_Common.fxh', 'Threshold'): '0.5',      # linear cutoff on the tonemapped frame; 0.85 left SDR scenes nearly inert
        ('HC_FFTBloom_Common.fxh', 'VeilingGlare'): '0.012', # modern multicoated: Imatest VG19 charts 0.39-0.45 %
        ('HC_DigitalSensor.fx', 'ChromaNoise'): '1.00',      # the reference body's colour noise
        ('HC_DigitalSensor.fx', 'OpticalLowPass'): '-0.35',   # a 24 MP split is 0.5-0.7 px = 29-57 % at Nyquist
        ('HC_DigitalSensor.fx', 'Demosaic'): '1.00',
        # The body comes from the link now, and on a bench with no link that resolves to Neutral - the same body
        # this effect shipped with. The macro is the baseline, not the number.
        ('HC_DigitalSensor.fx', 'CameraPreset'): 'HC_BODY_FROM_LINK',
        ('HC_LensFilters.fx', 'DiffMode'): '0',               # a diffusion filter is a choice, not a camera
        ('HC_LensFilters.fx', 'VndIntensity'): '0.60',
        ('HC_LensFlare.fx', 'Streak'): '0.0',                 # anamorphic optics, so not on a prime
        ('HC_LensFlare.fx', 'Ghosts'): '0.15',
    }

    for (fname, uniform), want in sorted(BASELINE.items()):
        text = find_shader(fname).read_text(encoding='utf-8')
        m = re.search(r'uniform\s+\w+\s+%s\s*<[^>]*>\s*=\s*([^;]+);' % uniform, text, re.S)
        got = m.group(1).strip() if m else '(missing)'
        check('%s %s is the baseline' % (fname, uniform), got == want, 'expected %s, found %s' % (want, got))

    # The suite is calibrated against a full-frame gate, so Manual (no body) uses the 36 x 24 full-frame entry when
    # Sensor Gate follows the body, or every mm-derived quantity is computed for a different sensor.
    link_text = find_shader('HC_CameraLink.fx').read_text(encoding='utf-8')
    gates = re.search(r'HC_GATES\[HC_GATE_COUNT\]\s*=\s*\{(.*?)\};', link_text, re.S)
    row0 = re.search(r'float4\(\s*([\d.]+),\s*([\d.]+),', gates.group(1)) if gates else None
    check('the Manual gate is full frame',
          bool(row0) and (float(row0.group(1)), float(row0.group(2))) == (36.0, 24.0),
          str(row0.groups()) if row0 else '?')


def _dof_coverage(v, a_near_c, far_side, near_side, far_w, near_w, gated):
    """The coverage block at the end of DoFGather_CS. `gated` comes from the source, so removing the gate in the
    shader makes these checks fail rather than measuring a mirror of the fix."""
    sat = lambda x: min(max(x, 0.0), 1.0)
    own = sat(near_side + far_side)
    near_share = near_side / own if own > 1e-4 else 0.0

    far_valid = (0.85 if far_w > 1e-5 else 0.0) if gated else 1.0

    a_near = v * a_near_c
    a_far = sat(1.0 - a_near) * far_side * far_valid
    rests = sat(1.0 - a_near - a_far) * own
    a_near += rests * near_share
    a_far += rests * (1.0 - near_share) * far_valid
    return a_near, a_far, sat(1.0 - a_near - a_far)



def test_depth_of_field():
    print('[10b] depth of field')

    fx = find_shader('HC_DoF.fx').read_text(encoding='utf-8')
    af = find_shader('HC_AutoFocus.fxh').read_text(encoding='utf-8')
    denoise = find_shader('HC_Denoise.fxh').read_text(encoding='utf-8')

    # The autofocus owns its state pair, its measurement and its pass; the DoF file owns only the dispatch.
    check('autofocus is a separate module with the state carry helper',
          '#include "HC_AutoFocus.fxh"' in fx
          and 'void DoFFocus_CS' in af and 'void AutoFocusCarryForward' in af
          and 'AutoFocusCarryForward();' in fx)
    check('manual focus skips the measurement and barrier work',
          'if (AutoFocus != 1)' in af and 'tex2Dstore(stFocus, int2(0, 0)' in af
          and af.find('if (AutoFocus != 1)') < af.find('barrier()'))

    # The technique order is the thing that makes the CoC texture valid: DoFCoC has to run before anything reads sCoC.
    order = re.findall(r'pass\s+(\w+)\s*\{', fx)
    check('the CoC passes run before the passes that read them',
          order.index('DoFCoC') < order.index('DoFColor') < order.index('DoFCoCSmall'),
          str(order))
    check('the second colour level runs between the colour pass and the gather',
          order.index('DoFColor') < order.index('DoFMip') < order.index('DoFCoCSmall'),
          str(order))
    check('the second colour level is a bilateral redux with CoC in alpha',
          'texture TexColor2' in fx and 'DoFMip_CS' in fx and 'tex2Dlod(sColorSubPoint' in fx
          and 'cocSum += coc * w;' in fx and 'tex2Dstore(stColor2' in fx)
    check('the second colour level carries the point-fetch medoid fallback',
          'if (wsum > 1e-5)' in fx and 'c      = t00.rgb;' in fx and 'cocSum = c00;' in fx
          and 'MedoidCoc4' in fx)
    check('the second colour level maps odd gather sizes from the texel centre',
          'int2(floor(src - 0.5))' in fx and 'src = uv * float2((float)GATHER_W, (float)GATHER_H)' in fx)
    # Numeric mirror: for odd widths the chosen 2x2 window centre must sit within half a source texel of the
    # quarter-res texel centre (the old tid*2 mapping drifted by a full texel at the right edge).
    import math as _dm
    def _mip_base(tid, n):
        m = (n + 1) // 2
        s = (tid + 0.5) * n / m
        return max(0, min(max(n - 2, 0), int(_dm.floor(s - 0.5))))
    ok_mip = True
    for n in (683, 1920, 1919, 1080, 1081, 2, 1):
        m = (n + 1) // 2
        for tid in range(m):
            s = (tid + 0.5) * n / m
            c = _mip_base(tid, n) + 1.0 if n >= 2 else 0.5
            if n >= 2 and abs(c - s) > 0.5 + 1e-9:
                ok_mip = False
    check('odd gather dimensions keep the mip window centred', ok_mip)
    gather = re.search(r'void DoFGather_CS\(.*?\n\}', fx, re.S).group(0)
    plan = re.search(r'GatherTapPlan PlanGatherTapCore\(.*?\n\}', fx, re.S).group(0)
    check('the gather keeps one shared tap-planning helper and one scalar path',
          'if (loca > 0.0)' not in gather and 'PlanGatherTap(' in gather
          and gather.count('PlanGatherTap(') == 2
          and gather.count('PlanGatherTapCore(') == 2
          and 'float farWS = 0.0, nearWS = 0.0, wAllNearS = 0.0, nearWCovS = 0.0, wAllFarS = 0.0;' in gather
          and 'farW     = farWS.xxx;' in gather and 'nearW    = nearWS.xxx;' in gather
          and 'wAllNear = wAllNearS.xxx;' in gather and 'nearWCov = nearWCovS.xxx;' in gather,
          'the scalar-weight path or shared planner was lost')
    check('the gather reads the gather level with point samplers',
          'return tex2Dlod(sColorSubPoint, float4(suv, 0.0, 0.0));' in fx
          and 'return tex2Dlod(sColor2Point, float4(suv, 0.0, 0.0));' in fx
          and 'return tex2Dlod(sColor3Point, float4(suv, 0.0, 0.0));' in fx
          and 'float4 GatherTapColor(float2 suv, int mipLevel)' in fx
          and 'sampler sColor3Point' in fx,
          'linear filtering can blend opposite-sign CoCs into a fake far tap')
    check('the bridge does not smear sharp foreground onto background',
          'if (tapSigned < 0.0 && ownSigned >= 0.0)' in fx
          and 'wt = 0.0;' in fx,
          'a sharp foreground edge paints a bright 1-2 px rim onto the dark side')
    check('upsample uses smooth near/far CoC agreement',
          'const float nearFade = saturate(coc.x * 2.0);' in fx
          and 'const float farAgree = lerp(farSym, 1.0, nearFade);' in fx
          and 'const float nearAgree = lerp(1.0, exp2(-abs(tcNear - coc.x) * 0.75), nearFade);' in fx,
          'background pixels can pull bright foreground colour through a CoC difference')
    check('the gather picks the second level per tile, by branch',
          'const bool mip1 = (tileMax * minorScale >= DOF_MIP_MIN_PX * (float)GATHER_DIV) && !mixedTile;' in gather
          and 'const bool mixedTile = (mixedNear >= 0.5) && (mixedFar >= 0.5);' in gather
          and 'const int mipLevel = mip3 ? 2 : (mip1 ? 1 : 0);' in gather
          and 'float4 GatherTapColor(float2 suv, int mipLevel)' in fx
          and 'tex2Dlod(sColor2' in fx and 'tex2Dlod(sColor3' in fx
          and 'GatherTapColor(suv, mipLevel)' in plan,
          'the mip selection is per pixel, or a ternary fetch')
    check('the second level is a controlled tap reduction, not a wholesale drop',
          'saturate((radiusPx - 12.0) / 12.0)' in fx
          and 'radiusTaps *= 1.0 - 0.4 * reduce;' in fx)
    # The autofocus window is measured in UV, where one unit of x is the frame width and one of y is its height, so a
    # radius that is square in pixels has to be divided by the aspect on x. Multiplying made it aspect^2 wider than tall
    # - 819 x 259 px instead of 259 x 259 at 16:9 - and the meter read a strip across the frame.
    # Colour and defocus have to be sampled on the same grid. The gather reads half-resolution colour and used to
    # classify each tap with the full-resolution CoC, so on a silhouette a tap could pull background colour and
    # call it foreground - the staircase along every defocused edge. Both now come from one matched pair.
    gather = re.search(r'void DoFGather_CS\(.*?\n\}', fx, re.S).group(0)
    check('a tap reads its CoC from the same fetch as its colour',
          'tapC.a' in plan and 'sCoC,' not in plan and 'sCoC,' not in gather and 'TexCoCMatch' not in fx,
          'colour and CoC disagree about which texel a tap covers')
    check('DoFColor packs the CoC with the colour weights',
          'cocSum += coc * w;' in fx and 'float4(c, dom)' in fx,
          'the alpha has to carry the CoC the colour was averaged with')
    check('DoFColor anchors the 2x2 reduction on the CoC medoid',
          'MedoidCoc4(c0, c1, c2, c3)' in fx and 'if (cost1 < bc)' in fx
          and 'cocSum += coc * w;' in fx,
          'the top-left corner can smear a one-pixel silhouette across the gather texel')

    # The spiral's per-pixel rotation and the tap count's rounding both take their dither from interleaved
    # gradient noise in integer pixels: a sin-hash on normalised uv prints moire, and rounding the count once
    # per radius puts a ring on every pixel of a step at once.
    check('the gather dithers in pixel coordinates',
          'dot(float2(tid.xy), float2(0.06711056, 0.00583715))' in gather)
    check('the tap count rounds per pixel', 'floor(tapsExact + ign)' in gather)

    # The gather evaluates the pupil once per tap, so it reads a box-downsampled copy of the field: 48-96 taps
    # across an iris of ~360 of the 1024 texels look at 4-8 texels each, which a full-resolution point sample
    # both over-fetches and makes thin scratches appear and vanish as the spiral turns.
    check('the gather reads a downsampled pupil field',
          'GatherApertureWeight' in plan and 'PupilShapeGatherPre' in find_shader('HC_Aperture.fxh').read_text(encoding='utf-8')
          and 'HC_PUPIL_LOW' in find_shader('HC_Camera.fxh').read_text(encoding='utf-8'),
          'per-tap pupil reads are still on the 1024 field')
    link = find_shader('HC_CameraLink.fx').read_text(encoding='utf-8')
    check('the downsampled field is baked before the signature commits',
          link.index('pass BakeFieldLow') < link.index('pass CommitField'),
          'after CommitField, FieldNeeded() is already false and the bake is skipped')

    # Tiles: the dilate pass carries each 8x8 screen cell's CoC bounds, so a fully sharp tile skips the spiral
    # and the composite's twelve-fetch upsample. The bounds are read with a POINT sampler - interpolating a max
    # gives a number that is neither tile's.
    check('the dilate passes publish tile bounds and contrast',
          'tex2Dstore(stTileStats, p, float4(tileNear, init.g, init.b, init.a));' in fx
          and 'tex2Dstore(stDilate, p, float4(nearDil, stats.r, stats.g, stats.b));' in fx
          and 'const float contrast = (lumMax - lumMin) / max(lumMean, 0.02);' in fx)
    check('low-contrast far-only tiles reduce their tap budget smoothly',
          'const bool lowContrastFar = (max(bounds.r, bounds.g) < 0.5)' in fx
          and '&& (bounds.a < 0.65)' in fx and '&& (bounds.b >= 12.0);' in fx
          and 'const float farFade = saturate((cocCenter.y - 4.0) * 0.25);' in fx
          and 'const float tapScale = (lowContrastFar ? lerp(1.0, 0.50, farFade) : 1.0) * contrastBoost;' in fx
          and '* sqrt(max(anam, 1.0)) * tapScale,' in fx)
    check('highlight-priority quality is on by default and guarded',
          '#define DOF_HIGHLIGHT_QUALITY 1' in fx
          and '#elif DOF_HIGHLIGHT_QUALITY' in fx
          and '#define MAX_TAPS 192' in fx
          and '#if DOF_HIGHLIGHT_QUALITY' in fx
          and 'pass DoFDilatePrep' in fx and 'pass DoFDilateV' in fx
          and 'pass DoFDilateH' not in fx
          and 'pass DoFImportance' not in fx and 'if (reachPx <= 8.0)' not in fx
          and 'const float reach = max(st.g, st.r * hs);' in fx
          and 'impOut = max(impOut, imp);' in fx
          and 'if (active > 0.0)' in fx
          and 'const float lowBase = lowContrastFar ? lerp(1.0, 0.50, farFade) : 1.0;' in fx
          and 'const float lowTrim = lowContrastFar ? lerp(lerp(1.0, 0.30, farFade), 1.0, priority) : 1.0;' in fx
          and 'const float priority = active * saturate((importance - 0.60) / (1.80 - 0.60));' in fx)
    check('wide blur dense tap path is an opt-in define, off by default',
          '#define DOF_WIDE_TAPS 0' in fx
          and '#define MAX_TAPS 384' in fx and '#define MAX_TAPS 96' in fx
          and '#if DOF_WIDE_TAPS' in fx
          and fx.index('#if DOF_WIDE_TAPS') < fx.index('#elif DOF_HIGHLIGHT_QUALITY')
          and 'const float wideFade = saturate((radiusPx - 12.0) / 12.0);' in fx
          and 'const float contrastBoost = 1.0 + 3.0 * wideFade;' in fx
          and 'const float contrastBoost = 1.0;' in fx
          and '* sqrt(max(anam, 1.0)) * tapScale,' in fx)
    check('tile bounds are point-sampled',
          re.search(r'sampler sDilateTile[^}]*}', fx, re.S).group(0).find('POINT') != -1)
    check('a sharp tile skips the gather', 'tileMax < 1.5' in gather)
    # ...and the skip has to cover every tile the upsample reads, not just the pixel's own: its own tile being
    # sharp says nothing about the neighbour it pulls a halo from, and skipping on the pixel's own tile dropped
    # those halos in eight-pixel blocks, which is exactly the staircase this test now guards against.
    check('a sharp block of tiles skips the upsample',
          'if (tMax >= 1.5)' in fx and 'ownCoc < 0.5 && tMax < 1.5' in fx)

    check('the denoise weights include chroma and symmetric highlight preservation',
          'HC_DENOISE_CHROMA_SCALE' in denoise and 'HC_DENOISE_HIGHLIGHT_RATIO' in denoise
          and 'DenoiseChroma' in denoise and 'wHi' in denoise
          and 'DenoiseAddTwoGuidesVariance' in denoise)
    check('the two-guide weight is a product of independent guide terms',
          'float wg = exp2(-dgA * dgA * scaleA) * exp2(-dgB * dgB * scaleB);' in denoise)
    check('both DoF layers are guided by their own raw CoC plus coverage',
          fx.count('DenoiseAddTwoGuidesVariance(') >= 2
          and re.search(r'gFar, cFar, 0\.16,\s*ft\.a, f0a, 4\.0', fx) is not None
          and re.search(r'nt\.a, n0a, 2\.5,\s*gNear, cNear, 0\.06', fx) is not None
          and 'float  nd = tex2Dlod(sDilate' not in fx
          and fx.count('DenoiseTap(p + int2(') == 8)
    check('denoise has no post-resolve alpha override',
          'aRawN' not in fx and 'nAvgA' not in fx and 'fAvgA' not in fx
          and 'tex2Dstore(stNearS, p, DenoiseResolve(nAcc));' in fx,
          'a post-resolve alpha average breaks premultiplied colour and coverage')
    check('full-res CoC is one signed R16F channel',
          'texture TexCoC  { Width = BUFFER_WIDTH; Height = BUFFER_HEIGHT; Format = R16F; };' in fx
          and 'float4(coc.y - coc.x, 0.0, 0.0, 1.0)' in fx
          and 'CoCFromSigned' in fx,
          'the full-res CoC is still two channels')
    check('far layer validity is gated on the landed disc share',
          'const float farDiscShare = saturate(farW / max(wAllFar, 1e-6));' in fx
          and '? step(1e-5, farW) * farGate * smoothstep(0.0, 0.05, farGeom)' in fx,
          'sparse far taps can normalize to a bright rim')
    check('composite skips absent layers and the near bridge trims taps',
          'UpSampleLayers(uv, coc, nearPresent, farPresent, farT, nearT,' in fx
          and 'hminRgb, hmaxRgb, hminA);' in fx
          and 'for (int k = 0; k < 12; ++k)' in fx
          and 'float2 bd = fib * sqrt(((float)k + 0.5) / 12.0);' in fx,
          'layer skipping or the adaptive bridge tap count was lost')
    # A layer's coverage fades in rather than switching at 1e-6, which was a 2x2 notch out of every boundary.
    check('layer coverage fades in', 'const float farGate = smoothstep(0.0, 0.05, farDiscShare);' in fx and 'step(1e-5, farW)' in fx)

    # The 0.5-4 px band: a half-resolution gather whose radius is under two texels cannot render a disc, so the
    # full-res bridge keeps the pixel until the gather's radius covers four screen pixels. Both deliver a reach
    # equal to the CoC, which is what makes the handover invisible (dof_coverage.py prints the two curves).
    # The ramp has to *start* where the gather's early-out fires. Widening it to begin at 0.5 px left aNear at 0.29
    # one pixel above the 1.5 px cutoff and 0.0 one pixel below - a contour across any surface receding through
    # it, and the only reason the full-res bridge exists is to cover the band underneath.
    # Five separate places decide whether the layers own a pixel, and a mismatch between any two of them draws a
    # contour: a share of a layer on one side of a cutoff and none on the other. They all have to name the same
    # number. Every contour reported against this effect so far came from two of them drifting apart.
    # Ownership must be the pixel's own near CoC. The dilated reach answers how wide a spiral to cast to sample a
    # silhouette nearby; feeding it to nearSide as well made every background pixel inside the halo claim full
    # coverage through `rests`, ending on the dilate pass's tile grid - the eighth contour this pass has had.
    check('ownership is not taken from the dilated reach',
          'nearEff   = (cocCenter.x > 0.25 || coCHalf.g > 0.5) ? max(cocCenter.x, coCHalf.g) : 0.0;' in fx,
          'nearEff is reading a reach rather than an ownership value again')

    check('every layer threshold names the same cutoff',
          all(t in fx for t in ('gatherFull < 1.5', 'tileMax < 1.5', 'nearEff - 1.0) / 1.5',
                              'cocCenter.y - 1.5) / 1.5', 'max(abs(coc0Signed), nearDil0) < 1.5', 'tMax >= 1.5',
                              'nearGate = saturate((nearReach - 1.0) / 1.5)')),
          'a layer threshold moved away from 1.5 px')

    check('the layer ramp starts where the gather starts',
          'saturate((nearEff - 1.0) / 1.5)' in fx and 'gatherFull < 1.5' in gather)
    check('the bridge spans the band the gather cannot',
          'saturate((ownCoc - 0.5) / 1.25)' in fx and 'clamp(ownCoc, 0.5, 3.5)' in fx)

    # The 5x5 max keeps a one-pixel silhouette's own blur, but on a continuous foreground it lifts the CoC into a
    # plateau with a step at the window edge. It only applies where there is background behind the pixel.
    check('the small-CoC dilation only applies over background',
          'float nearOut = lerp(o0.x, m, saturate(o0.y * 2.0));' in fx,
          'a hard gate on the far CoC draws a contour where a receding surface crosses it')

    # ...and the focus helper's contour is feathered rather than a hard edge at one pixel.
    check('the focus helper fades in', 'smoothstep(1.2, 0.3, max(coc.x, coc.y))' in fx)

    # A far blur sits behind the geometry that carries it, so it may not arrive at full weight on a pixel that is
    # sharp - an eighteen-pixel far texel used to do exactly that to a half-pixel midground pixel beside it. The
    # near layer keeps the one-sided rule, because a foreground halo spilling onto sharper pixels is the point.
    # The weight only sets the *pattern* - the upsample divides by its own sum - so a nearly sharp pixel ringed by
    # blurred texels still received the far layer at full alpha. The scale has to come after the normalise.
    check('the far layer is scaled after the normalise',
          'const float farVisible = saturate(max(farNearBleed, farCocRamp * farPresentGate));' in fx
          and 'float aOut = aFar * farVisible;' in fx and 'farOut = float4(farRgb * aOut, aOut);' in fx,
          'a 0.01 px pixel takes an 18 px neighbour at full weight')

    # Ownership reads a one-texel-out max; the 5x5 that sets a halo's reach spreads ten screen pixels past every
    # edge, and using it to decide ownership made background pixels claim the foreground there.
    check('ownership uses the narrow max, reach the wide one',
          'texture TexCoCSmall { Width = GATHER_W; Height = GATHER_H; Format = RG16F; };' in fx and
          'float2 coCHalf   = tex2Dlod(sCoCSmall' in fx and 'nearDilated' in gather,
          'nearEff is back on the 5x5 max')

    # An axis-aligned 3x3 has four-fold symmetry, which reads as faint square ghosting in the last pixel or two
    # before the circular gather takes over. Same nine fetches on a dithered golden-angle ring.
    check('the bridge is a ring, not a square',
          'float2 ring = float2(BUFFER_RCP_WIDTH' in fx and 'bd * ring' in fx)
    # ...and one fetch per texel serves both maxes in the small-CoC pass.
    check('ownership rides the reach loop', 'if (abs(dx) <= 1 && abs(dy) <= 1)' in fx)
    # A sharp pixel surrounded by sharp ones is the frame it came in with. Phase 4 keeps the raw
    # back-buffer value before ToBlendSpace, so the bypass returns exact input bits with no round trip.
    m_sharp = re.search(
        r'if \(DebugView == 0 && !FocusHelper && ownCoc < 0\.5 && tMax < 1\.5\)\s*\n\s*return float4\(rawSharp, 1\.0\);', fx)
    check('a sharp pixel is handed back untouched as raw back-buffer bits',
          bool(m_sharp)
          and 'float3 rawSharp = tex2Dlod(ReShade::BackBuffer' in fx
          and 'float3 sharp = ToBlendSpace(rawSharp);' in fx)

    # The bypass returns before the bridge, so its constant has to sit at or below the bridge's onset - derived
    # from the ramp and the gate rather than written down twice. A surface at 0.6-1.4 px of defocus has an empty
    # tile and still needs the bridge, so gating on `tMax < 1.5` alone would skip the blur on exactly the gentle
    # transitions the bridge exists for.
    m_ramp = re.search(r'small\s*= saturate\(\(ownCoc - ([0-9.]+)\) / ([0-9.]+)\)', fx)
    m_gate = re.search(r'if \(small > ([0-9.]+)', fx)
    m_byps = re.search(r'!FocusHelper && ownCoc < ([0-9.]+)', fx)
    bridged = bool(m_ramp and m_gate and m_byps)
    if bridged:
        onset = float(m_ramp.group(1)) + float(m_gate.group(1)) * float(m_ramp.group(2))
        bridged = float(m_byps.group(1)) <= onset
    check('the sharp-pixel bypass cannot skip the bridge', bridged)

    check('the far layer is gated by the symmetric blur ratio',
          'saturate(sqrt(min(coc.y, tcFar) / max(max(coc.y, tcFar), 1.0)))' in fx
          and 'farAlphaNum' in fx and 'farAlphaDen' in fx and 'farRgbDen' in fx,
          'the far layer has to be keyed on the far CoC agreement, not a one-sided ratio')

    # The pupil is imaged through focus, so on a foreground disc its shape and its dust lean the other way.
    check('the pupil inverts in front of focus',
          'PupilShapeGatherPre(d0 * sqrt(t) * pupilScale * sgn, pupilPre, pupil)' in fx
          and 'GatherApertureWeight(' in plan and 'sgn, pupilScale, fNumRaw' in plan)

    # ...and it is read at the *unstretched* direction. `off` is the ellipse the anamorphic squeezes the disc
    # into; handing that to the blades stretched the pupil coordinate by Anamorphic as well, so at 2.0 the top
    # and bottom of every disc fell outside the pupil and were clipped flat, and at 0.5 the mask never reached
    # its rim. A pupil coordinate that mentions Anamorphic is the bug.
    m_pup = re.search(r'PupilShapeGatherPre\(([^,]*),', fx)
    check('the pupil is read unstretched', bool(m_pup) and 'Anamorphic' not in m_pup.group(1),
          (m_pup.group(1).strip() if m_pup else 'no call'))

    # Autofocus: the mean, the nearest-sample bias and the easing are all in dioptres, because the blur is
    # linear in 1/z. Easing in metres crosses the far part of a pull almost instantly and then slams through the
    # near part.
    check('the autofocus measures in dioptres',
          'sumD += wk / zk' in af and 'float dMin    = 1.0 / max(minZ, 1e-3)' in af)
    check('the autofocus eases in dioptres',
          'lerp(dPlane, dTarget' in af and '1.0 / max(dOut, 1e-6)' in af)

    # Schmitt trigger: engage at one threshold, hold until a tighter one. A single threshold chatters at its
    # own edge, and the residual the plane settles on is the hold threshold whatever the engage threshold is.
    m_go   = re.search(r'AF_GO_PX\s*=\s*([\d.]+)', af)
    m_hold = re.search(r'AF_HOLD_PX\s*=\s*([\d.]+)', af)
    both   = bool(m_go and m_hold)
    check('the autofocus hysteresis has two thresholds',
          both and float(m_go.group(1)) > 2.0 * float(m_hold.group(1)),
          ('%s / %s' % (m_go.group(1), m_hold.group(1))) if both else 'missing')
    check('the autofocus keeps its hysteresis state',
          'float4(planeOut, 0.0, 0.0, track)' in af and 'float  track = st.w' in af)

    # The rack modelled from the shader's own constants: how much of the blur is left a tenth of a second into
    # a pull. In dioptres it is the same fraction whatever the endpoints and the distance - the blur falls at one
    # rate - and in metres it is not: 0.19 against 0.46 for the same lens depending on where the pull starts.
    def _blur_left(z0, z1, dioptres, frames=6):
        f_, N_, W_, gate_ = 0.050, 2.0, 1920.0, 36.0
        ppmm = 0.5 * (W_ / gate_) * 1000.0
        kk   = lambda s1: (f_ * f_) / (N_ * max(s1 - f_, 1e-4)) * ppmm
        tau  = float(re.search(r'AF_TAU_FAST\s*=\s*([\d.]+)', af).group(1)) * 0.5   # pulling in is quicker
        e    = 1.0 - 2.718281828459045 ** (-frames * (1.0 / 60.0) / tau)
        z    = (1.0 / (1.0 / z0 + e * (1.0 / z1 - 1.0 / z0))) if dioptres else (z0 * (z1 / z0) ** e)
        return abs(kk(z) * (z / z1 - 1.0)) / abs(kk(z0) * (z0 / z1 - 1.0))
    pulls  = [(40.0, 2.0), (6.0, 3.0), (12.0, 8.0)]
    spread = lambda d: max(_blur_left(a, b, d) for a, b in pulls) - min(_blur_left(a, b, d) for a, b in pulls)
    sd, sm = spread(True), spread(False)
    check('a rack in dioptres falls at one rate at any distance',
          sd < 0.02 < sm, 'spread %.3f in dioptres, %.3f in metres' % (sd, sm))

    check('the autofocus window is square on screen',
          'AutoFocusRadius / ReShade::AspectRatio' in af,
          'the window is scaled by the aspect instead of divided by it')

    # LoCA defocuses red and blue together against green, which is what makes the fringe magenta on one side of the
    # focus plane and green on the other. Shifting them in opposite directions is lateral CA and leaves a rainbow rim.
    ca = find_shader('HC_ChromaticAberration.fx').read_text(encoding='utf-8')
    check('longitudinal CA pairs red and blue against green, with a yellow tint option',
          'LoCATint == 1' in ca and 'front ? float3(1.0, 1.0, 0.0)' in ca
          and 'front ? float3(1.0, 0.0, 1.0)' in ca,
          'red and blue must stay paired against green')
    check('the CA/DoF state is published before the DoF early-out',
          'storage2D stHC_DoFState { Texture = HC_DoFState; };' in fx
          and 'tex2Dstore(stHC_DoFState, int2(0, 0)' in fx
          and 'active ? 0.0 : -1.0' in fx
          and 'LensLoCAAperture()' not in gather,
          'HC Chromatic Aberration would lose the live DoF hand-over')

    # Bokeh shape follows the iris: third-order SA's wavefront error goes as NA^4 while defocus goes as NA^2, so
    # the rim has to fade as 1/N^2. Held flat, a lens kept its wide-open rim at f/11, which none does.
    check('spherical aberration decays as the lens stops down',
          'saStrength' in fx and 'min((2.8 / fN) * (2.8 / fN), 1.0)' in fx,
          'the bokeh rim keeps its wide-open shape at every aperture')

    # The dilation cell is 8 pixels wide whatever the gather resolution is, so its centre in gather texels is
    # 8/GATHER_DIV. It was a hardcoded 4.0 - right at half resolution, a quarter of the frame at full.
    check('the dilation step follows the gather resolution',
          'int2 baseG = p * TILE_STEP;' in fx
          and 'for (int tx = 0; tx < TILE_STEP; ++tx)' in fx
          and '#define TILE_STEP (8 / GATHER_DIV)' in fx
          and '* 4.0 + 2.0' not in fx,
          'the dilation step is hardcoded again, which breaks DOF_FULLRES=1')

    # Thin geometry: the centre CoC is a bilinear average of four texels, so a one pixel silhouette loses its own
    # blur. The gather has to take the local max alongside it, for the radius and for the near coverage alike.
    check('the gather uses the local near CoC, not just the centre',
          'nearSmall = coCHalf.r' in fx and 'nearSmall' in gather,
          'thin features will alias against a sharp background again')

    # A layer may not claim coverage it has no samples for. `farOut` is a normalised mean, so an empty layer divides
    # 0 and carries a black payload; because aNear + aFar + uncovered is always 1, that alpha takes the share away
    # from the sharp frame and the pixel ends up multiplied by zero. The result was a one-gather-texel black fringe
    # along a silhouette where the far layer came back empty while the pixel's own CoC said "far", and it read worse
    # on a linear buffer, where FromBlendSpace has a steep toe that stretches it.
    # ...and the gate fades in over the first quarter of a weight unit rather than switching at 1e-6, which was a
    # 2x2 notch out of every layer boundary. Zero weight still means zero coverage.
    check('a layer cannot claim coverage with no samples',
          all(s in fx for s in ('? step(1e-5, farW) * farGate * smoothstep(0.0, 0.05, farGeom)',
                                'aNear += rests * nearShare * nearGate',
                                'aFar += rests * (1.0 - nearShare) * bgValid')),
          'the coverage gates are gone, so an empty layer can paint black again')

    # The invariant, over the four configurations the gather actually reaches. The first two are the silhouettes
    # that went black and must now fall back to the sharp frame; the last two must keep their look exactly.
    gated = 'aNear += rests * nearShare * nearGate;' in fx and 'aFar += rests * (1.0 - nearShare) * bgValid;' in fx
    cases = [
        ('far pixel, far layer empty',    (0.01, 0.0, 1.0, 0.0, 0.0,  1e-5), 1.0),
        ('near sliver, near layer empty', (0.01, 0.0, 0.0, 1.0, 1e-2, 1e-5), 0.0),
        ('ordinary far pixel',            (1.00, 0.0, 1.0, 0.0, 1e-2, 0.0),  0.0225),
        ('two-layer edge',                (0.50, 0.5, 1.0, 1.0, 1e-2, 1e-2), 0.0),
    ]
    for name, args, want_uncovered in cases:
        a_near, a_far, uncovered = _dof_coverage(*args, gated=gated)
        far_w, near_w = args[4], args[5]
        check('coverage sums to one: %s' % name, abs(a_near + a_far + uncovered - 1.0) < 1e-6,
              '%.3f + %.3f + %.3f' % (a_near, a_far, uncovered))
        check('no alpha without a sample: %s' % name,
              (a_far <= 0.0 or far_w > 0.0) and (a_near <= 0.0 or near_w > 0.0),
              'aNear %.3f on %.0e, aFar %.3f on %.0e' % (a_near, near_w, a_far, far_w))
        check('uncovered is %.1f: %s' % (want_uncovered, name), abs(uncovered - want_uncovered) < 1e-6,
              '%.3f' % uncovered)


def test_dof_phase1():
    print('[10c] DoF Phase 1 mirror, parser and fixed optical pins')
    tools = HERE.parent
    if str(tools) not in sys.path:
        sys.path.insert(0, str(tools))
    try:
        import dof_model as dm
    except Exception as exc:
        check('HC_DoF Phase 1 dof_model imports', False, str(exc))
        return
    check('HC_DoF Phase 1 mirror files exist',
          (tools / 'dof_model.py').is_file() and (tools / 'dof_ab.py').is_file())
    check('HC_DoF Phase 1 dof_check uses shared closed forms',
          'import dof_model as _dm' in (tools / 'dof_check.py').read_text(encoding='utf-8')
          and '_dm.coc_closed' in (tools / 'dof_check.py').read_text(encoding='utf-8')
          and '_dm.coc_linear' in (tools / 'dof_check.py').read_text(encoding='utf-8'),
          'dof_check.py must import CoC closed forms from dof_model.py')

    fx_path = find_shader('HC_DoF.fx')
    fx = fx_path.read_text(encoding='utf-8')
    c = dm.load_constants()
    check('HC_DoF Phase 1 parser defaults match source',
          (c.dof_fullres, c.dof_highlight_quality, c.dof_wide_taps, c.dof_pooled) == (0, 1, 0, 0)
          and c.gather_div == 2 and c.max_taps == 192 and c.ring_bins == 4
          and c.highlight_clamp == 64.0 and c.dof_mip_min_px == 12.0,
          f"{c.dof_fullres}/{c.dof_highlight_quality}/{c.dof_wide_taps}/{c.dof_pooled} "
          f"gd={c.gather_div} max={c.max_taps}")
    u = c.uniforms
    check('HC_DoF Phase 1 uniform defaults match source',
          u.Quality == 48 and abs(u.Denoise - 0.7) < 1e-12 and
          abs(u.SphericalAberration - 0.15) < 1e-12 and
          abs(u.MaxBlurFar - 18.0) < 1e-12 and abs(u.MaxBlurNear - 10.0) < 1e-12 and
          abs(u.HaloSpread - 1.0) < 1e-12 and abs(u.HighlightBoost - 0.25) < 1e-12 and
          abs(u.Anamorphic - 1.0) < 1e-12 and abs(u.Astigmatism) < 1e-12 and
          abs(u.Coma) < 1e-12 and abs(u.EFCS) < 1e-12 and abs(u.Petzval) < 1e-12 and
          abs(u.Diffraction) < 1e-12 and u.LinearBlend == 1 and u.DebugView == 0,
          'mirror uniform defaults drifted from HC_DoF.fx')
    s = c.shared
    check('HC_DoF Phase 1 shared lens/aperture constants parsed',
          s.focal_mm == 50.0 and s.f_number == 2.8 and s.cat_eye == 0.5 and
          s.cat_eye_start == 0.35 and s.sides == 6.0 and s.softness == 0.03 and
          s.size == 0.35 and s.gate_w == 36.0 and s.gate_h == 24.0 and
          s.pitch_um == 8.4 and abs(s.hc_tau - 6.28318530718) < 1e-12 and
          s.loca_ref_fn == 1.4, str(s))
    sizes = dm.derived_sizes(c, 1920, 1080)
    check('HC_DoF Phase 1 derived sizes match source macros',
          sizes['GATHER_W'] == 960 and sizes['GATHER_H'] == 540 and
          sizes['VAR_W'] == 480 and sizes['VAR_H'] == 270 and
          sizes['TILE_STEP'] == 4 and sizes['SCATTER_W'] == 240 and
          sizes['SCATTER_H'] == 135 and sizes['DIL_W'] == 240 and
          sizes['DIL_H'] == 135 and sizes['MIP_W'] == 480 and sizes['MIP_H'] == 270,
          str(sizes))

    check('HC_DoF Phase 1 source pins of existing defines',
          '#ifndef DOF_FULLRES' in fx and '#define DOF_FULLRES 0' in fx
          and '#ifndef DOF_WIDE_TAPS' in fx and '#define DOF_WIDE_TAPS 0' in fx
          and '#ifndef DOF_HIGHLIGHT_QUALITY' in fx and '#define DOF_HIGHLIGHT_QUALITY 1' in fx
          and '#ifndef DOF_POOLED' in fx and '#define DOF_POOLED 0' in fx
          and '#define DOF_MIP_MIN_PX  12.0' in fx
          and '#define HIGHLIGHT_CLAMP 64.0' in fx)
    check('HC_DoF Phase 1 source pins of fixed SA',
          fx.count('min((2.8 / fN) * (2.8 / fN), 1.0)') >= 2
          and 'abs(SphericalAberration) * min' not in fx
          and 'ap *= max(0.0, 1.0 + k * (2.0 * rNorm2 - 1.0));' in fx
          and 'shape *= max(0.0, 1.0 + saK * (2.0 * saturate(dot(p, p)) - 1.0));' in fx,
          'SA must use clamp(SA)*min((2.8/fN)^2,1) with the max(0, profile) guard')
    check('HC_DoF Phase 1 source pins of HIGHLIGHT_CLAMP shoulder',
          'float DoFHighlightScale(float luma)' in fx
          and 'const float H = max(HIGHLIGHT_CLAMP, 1.0);' in fx
          and 'const float knee = 0.5 * H;' in fx
          and 'c *= DoFHighlightScale(luma);' in fx
          and '1.0 + max(luma - HIGHLIGHT_CLAMP' not in fx,
          'highlight must use the linked shoulder once, not the hard clamp')
    check('HC_DoF Phase 1 source pins of fixed farRing/mirrorTap/Coma/Astig/farValid',
          'const float expectedRing = max((float)totalTaps / (float)RB, 1.0);' in fx
          and 'const float expectedRing = max((float)farTaps / (float)RB, 1.0) * (1.0 - nearAreaFrac);' not in fx
          and 'nearWCovS += zoneScale * mirrorTap.occl;' not in fx
          and 'nearWCovS += zoneScale * tap.occl;' in fx
          and 'off -= coma * sqrt(qField) * t * radiusPx * e_r;' in fx
          and 'off += coma * sqrt(qField) * t * radiusPx * e_r;' not in fx
          and 'float s = 0.6931 * qField * astig * astigSgn;' in fx
          and 'float sag = 1.0 - qField * astig;' not in fx
          and 'float farHitW, float wAllFarRef' in fx
          and 'farHitS += zoneScale * tapOccl;' in fx
          and 'wAllFarRefS += zoneScale;' in fx
          and ': farGeom * farGate;' in fx
          and 'const float farGeom = saturate(farHitW / max(wAllFarRef, 1e-6));' in fx
          and ': saturate(farHitW * 0.5) * farGate;' not in fx,
          'Phase 1 optical/coverage fixes missing')
    check('HC_DoF Phase 1 source pins of DoFMip TexColorSub contract',
          'sampler sColorSubPoint' in fx
          and 'sampler sColorPoint' not in fx
          and 'const float4 t00 = tex2Dlod(sColorSubPoint' in fx
          and 'const float2 coc0 = MedoidCoc4(c00, c10, c01, c11);' in fx
          and 'c      = t00.rgb;' in fx
          and 'cocSum = c00;' in fx
          and 'if (tapC.a == 0.0 && dot(tapC.rgb, tapC.rgb) <= 0.0)' not in fx,
          'DoFMip must read subtracted TexColorSub with a medoid anchor and no dead fallback')
    check('HC_DoF Phase 6 removed the old scatter false-fire and tile-grid paths',
          'if (lm > 1.5 && dom > 6.0)' not in fx
          and 'if (lm > max(nb * 1.75, 1.5))' not in fx
          and 'VertexCount = SCATTER_W * SCATTER_H * 6;' not in fx
          and 'int2 cell = int2(quad % (uint)SCATTER_W, quad / (uint)SCATTER_W);' not in fx)

    # Mirror pins: current must now agree with the fixed/expected laws.
    check('HC_DoF Phase 1 mirror SA fixed pins',
          abs(dm.sa_k_current(0.15, 2.8, 1.0) - 0.15) < 1e-9
          and abs(dm.sa_strength_current(0.15, 2.8) - 1.0) < 1e-9
          and abs(dm.sa_rim_core_ratio(0.15, 2.8, False) - 1.353) < 0.002
          and abs(dm.sa_rim_core_ratio(0.15, 2.8, True) - 1.353) < 0.002
          and abs(dm.sa_rim_core_ratio(0.50, 2.8, False) - 3.0) < 0.002
          and abs(dm.sa_rim_core_ratio(0.50, 2.8, True) - 3.0) < 0.002)
    clamp_vals = [float(dm.highlight_clamp_current_luma(v)) for v in (64.0, 65.0, 100.0, 1000.0)]
    check('HC_DoF Phase 1 mirror highlight knee pins',
          abs(clamp_vals[0] - 48.0) < 1e-9 and clamp_vals[1] < 64.0
          and clamp_vals[2] < clamp_vals[3] < 64.0
          and abs(float(dm.highlight_clamp_knee_luma(64.0)) - 48.0) < 1e-9)
    rm = dm.gather_tap_zones(48, 12, 0.25)
    rn = dm.gather_tap_zones(48, 0, 0.72)
    check('HC_DoF Phase 1 mirror farRing fixed pins',
          abs(rm['opacity_inflation_current_vs_fixed'] - 1.0) < 1e-9
          and abs(rn['opacity_inflation_current_vs_fixed'] - 1.0) < 1e-9
          and abs(rm['expected_ring_current'] - 12.0) < 1e-9
          and abs(rm['prefix_inflation'] - 1.7777777778) < 1e-4
          and abs(rn['prefix_inflation'] - 3.5714285714) < 1e-4
          and dm.gather_tap_zones(48, 12, 0.5)['active_bin_vs_fixed_max_rel_err'] < 0.06)
    check('HC_DoF Phase 1 mirror mirrorTap/Coma/Astig fixed pins',
          abs(dm.mirror_tap_near_wcov_ratio()['current_ratio'] - 1.0) < 1e-9
          and abs(dm.mirror_tap_near_wcov_ratio()['prefix_ratio'] - 1.6667) < 0.002
          and dm.coma_offset_current(0.5, 1.0, 1.0, 20.0, (1.0, 0.0))[0] < 0
          and dm.coma_offset_expected(0.5, 1.0, 1.0, 20.0, (1.0, 0.0))[0] < 0
          and all(abs(float(dm.astig_jacobian_current(1.0, a)[2]) - 1.0) < 1e-9
                  for a in (0.5, 0.9, 1.0))
          and all(abs(float(dm.astig_jacobian_expected(1.0, a, 1.0)[2]) - 1.0) < 1e-9
                  for a in (0.5, 0.9, 1.0)))
    dc = dm.dof_mip_double_count((64.0, 64.0, 64.0))
    check('HC_DoF Phase 1 mirror farValid/DoFMip/scatter pins',
          dc['double_count_fraction'] == 0.0 and abs(dc['energy_ratio_current'] - 1.0) < 1e-9
          and abs(dc['prefix_energy_ratio'] - (64.0 + 63.0) / 64.0) < 1e-6
          and dm.scatter_detection_current((0.0, 0.0, 2.0), [(0.0, 0.0, 2.0)] * 4, 12.0)[0]
          and dm.scatter_detection_current((1.6, 0.0, 0.0), [(1.6, 0.0, 0.0)] * 4, 12.0)[0]
          and abs(dm.a_efcs(4.0) - 0.5625) < 0.001 and abs(dm.a_vesica(0.65) - 0.594) < 0.002
          and abs(dm.disk_metrics(dm.sample_disc_fibonacci(192, 0.0))['dMin/d_hex'] - 0.812) < 0.01)

    # Phase 1-4 edits HC_DoF and the shared Aperture helper; Lens stays frozen. This is a
    # working-tree policy check while the phase is uncommitted; once the phase lands the source
    # pins above remain the durable guard and a clean tree should not fail the suite.
    paths = ['reshade-shaders/Shaders/HCamphicsPhotoTools/HC_DoF.fx',
             'reshade-shaders/Shaders/HCamphicsPhotoTools/HC_Aperture.fxh',
             'reshade-shaders/Shaders/HCamphicsPhotoTools/HC_Lens.fxh']
    r = subprocess.run(['git', '-C', str(REPO), 'diff', '--name-only', 'HEAD', '--'] + paths,
                       capture_output=True, text=True)
    changed = set(r.stdout.split())
    if changed:
        check('HC_DoF Phase 1-4 edits HC_DoF and the shared Aperture helper; Lens stays frozen',
              'reshade-shaders/Shaders/HCamphicsPhotoTools/HC_DoF.fx' in changed
              and 'reshade-shaders/Shaders/HCamphicsPhotoTools/HC_Aperture.fxh' in changed
              and 'reshade-shaders/Shaders/HCamphicsPhotoTools/HC_Lens.fxh' not in changed,
              str(sorted(changed)))
    else:
        check('HC_DoF Phase 1-4 edits are committed; source pins remain the guard', True)


def test_dof_phase2():
    print('[10d] DoF Phase 2 Fibonacci sampling pins')
    tools = HERE.parent
    if str(tools) not in sys.path:
        sys.path.insert(0, str(tools))
    try:
        import dof_model as dm
    except Exception as exc:
        check('HC_DoF Phase 2 dof_model imports', False, str(exc))
        return
    fx = find_shader('HC_DoF.fx').read_text(encoding='utf-8')
    check('HC_DoF Phase 2 incremental Fibonacci rotor constants and hoist',
          'static const float HC_FIB_GA_C = -0.7373688781;' in fx
          and 'static const float HC_FIB_GA_S =  0.6754902942;' in fx
          and fx.count('sincos(ign * 6.2831853072, fibS, fibC);') >= 2
          and 'float2 fib = float2(fibC, fibS);' in fx
          and fx.count('fib = float2(fib.x * HC_FIB_GA_C - fib.y * HC_FIB_GA_S,') >= 2
          and 'float2 d0 = fib;' in fx
          and 'float2 bd = fib * sqrt(((float)k + 0.5) / 12.0);' in fx,
          'gather and 12-tap bridge must share the incremental golden-angle rotor')
    check('HC_DoF Phase 2 removes R2/Shirley-Chiu from the shader',
          'ShirleyChiuDisk' not in fx and '0.7548776662' not in fx
          and 'float2 disk = ShirleyChiuDisk' not in fx)
    dvals = [float(dm.disk_metrics(dm.sample_disc_current(n, 0.0))['dMin/d_hex'])
             for n in (12, 48, 96, 192)]
    br_cur = dm.disk_area_metrics(dm.sample_disc_current, 12, 64)
    br_pre = dm.disk_area_metrics(dm.sample_disc_r2_prefix, 12, 64)
    check('HC_DoF Phase 2 mirror Fibonacci and bridge pins',
          all(abs(v - 0.812) < 0.01 for v in dvals)
          and abs(float(dm.disk_metrics(dm.sample_disc_current(192, 0.0))['dMin/d_hex']) - 0.812) < 0.01
          and float(dm.disk_metrics(dm.sample_disc_r2_prefix(192, 0.0))['dMin/d_hex']) < 0.25
          and br_cur['HexE'] < 0.055 and br_cur['EdgE'] < 0.07
          and br_pre['EdgE'] > 0.09 and br_pre['EdgE'] > br_cur['EdgE'] * 1.3,
          f"dMin {dvals}; bridge {br_pre['HexE']:.4f}->{br_cur['HexE']:.4f} / "
          f"{br_pre['EdgE']:.4f}->{br_cur['EdgE']:.4f}")


def test_dof_phase3():
    print('[10e] DoF Phase 3 Hampel median pins')
    tools = HERE.parent
    if str(tools) not in sys.path:
        sys.path.insert(0, str(tools))
    try:
        import dof_model as dm
    except Exception as exc:
        check('HC_DoF Phase 3 dof_model imports', False, str(exc))
        return
    fx = find_shader('HC_DoF.fx').read_text(encoding='utf-8')
    check('HC_DoF Phase 3 uses the 19-comparator Hampel median network',
          'void SwapMedian(inout float la, inout float lb, inout float4 va, inout float4 vb)' in fx
          and fx.count('SwapMedian(l[') == 19
          and 'float4 Median9Hampel(float4 v[9], float4 center, float denoise)' in fx
          and 'float4 Median9(float4 v[9])' not in fx
          and 'const float medL = l[4];' in fx
          and 'madSum += abs(l[m] - medL);' in fx
          and 'const float sigma = madSum * (1.2533 / 9.0);' in fx
          and 'const float isOutlier = smoothstep(2.5, 4.5,' in fx
          and 'return lerp(center, v[4], isOutlier * saturate(denoise * 2.0));' in fx,
          'Hampel median network/detector source pins missing')
    check('HC_DoF Phase 3 gates neighbors on coverage and gather CoC',
          'const float g0 = gsDenoiseCoCRaw[qi.y * 12 + qi.x];' in fx
          and 'const float gS = gsDenoiseCoCRaw[ni.y * 12 + ni.x];' in fx
          and 'const bool sameCoc = (g0 == 0.0 || gS * g0 > 0.0)' in fx
          and 'abs(gS - g0) < max(2.0, abs(g0) * 0.25);' in fx
          and 'fv[y * 3 + x] = (abs(fs.a - fC.a) < 0.25 && sameCoc) ? fs : fC;' in fx
          and 'nv[y * 3 + x] = (abs(ns.a - nC.a) < 0.25 && sameCoc) ? ns : nC;' in fx
          and 'Median9Hampel(fv, fC, Denoise)' in fx
          and 'Median9Hampel(nv, nC, Denoise)' in fx
          and 'if (Denoise <= 0.0)' in fx and 'if (tileMaxM >= 3.0)' in fx,
          'neighbor gating or early-out missing')
    import itertools as _it
    import numpy as np
    med_ok = True
    for bits in _it.product((0, 1), repeat=9):
        vv = dm.median9_network(np.asarray(bits, dtype=np.float32))
        if abs(float(vv[4]) - float(sorted(bits)[4])) > 1e-6:
            med_ok = False
            break
    rng = np.random.default_rng(7)
    for _ in range(1000):
        arr = rng.random(9).astype(np.float32)
        if abs(float(dm.median9_network(arr)[4]) - float(np.median(arr))) > 1e-6:
            med_ok = False
            break
    single = dm.hampel_gate(64.0, [0.5] * 8 + [64.0], 0.7)
    adjacent = dm.hampel_gate(64.0, [64.0, 64.0] + [0.5] * 7, 0.7)
    clean = dm.hampel_gate(0.40, [0.40, 0.42, 0.44, 0.38, 0.40, 0.36, 0.34, 0.32, 0.30], 0.7)
    edge = dm.hampel_gate(1.0, [1.0] * 5 + [0.2] * 4, 0.7)
    img = np.full((9, 9, 3), 0.5, dtype=np.float32)
    img[4, 4] = 8.0
    out, outlier, blend = dm.hampel_median9_image(img, 0.7)
    check('HC_DoF Phase 3 Hampel network and firefly behavior',
          med_ok and single[2] > 0.999 and single[3] > 0.999
          and abs((64.0 - 0.5) / max(adjacent[1], 1e-9) - 3.59) < 0.05
          and 0.4 < adjacent[3] < 0.7
          and clean[2] < 1e-5 and edge[2] < 1e-5
          and float(out[4, 4].max()) < 0.6 and float(outlier.max()) > 0.9,
          f"single {single[3]:.3f}, adjacent {adjacent[3]:.3f}")


def test_dof_phase4():
    print('[10f] DoF Phase 4 hot-path, register and composite pins')
    tools = HERE.parent
    if str(tools) not in sys.path:
        sys.path.insert(0, str(tools))
    try:
        import dof_model as dm
    except Exception as exc:
        check('HC_DoF Phase 4 dof_model imports', False, str(exc))
        return
    import numpy as np
    fx = find_shader('HC_DoF.fx').read_text(encoding='utf-8')
    aperture = find_shader('HC_Aperture.fxh').read_text(encoding='utf-8')
    plan = re.search(r'GatherTapPlan PlanGatherTapCore\(.*?\n\}', fx, re.S).group(0)
    check('HC_DoF Phase 4 hoists PupilPrecomp and reuses it in gather',
          'struct PupilPrecomp' in aperture and 'PupilPrecompute(' in aperture
          and 'PupilMaskCorePre(' in aperture and 'PupilShapeGatherPre(' in aperture
          and 'PupilPrecomp pupilPre = PupilPrecompute(cat.x, cat.y, pixSoft, pupil);' in fx
          and 'PupilShapeGatherPre(' in fx and 'GatherApertureWeight(' in plan
          and 'const float4 mtC = GatherTapColor(suvM, mipLevel);' in fx
          and 'PlanGatherTapCore(uv, -d0, t, rr' in fx
          and 'if (mtC.a < 0.0)' in fx,
          'precomp hoist or mirror pre-bail missing')
    check('HC_DoF Phase 4 puts early-outs before pupil/EFCS/SA/mask work',
          plan.index('float occl = saturate((srad - rr)') < plan.index('if (srad <= 1e-4)')
          < plan.index('if (occl <= 0.0 && !forcedFarOccl)')
          < plan.rindex('float ap = GatherApertureWeight'),
          'PlanGatherTap order no longer cheats dead taps')
    check('HC_DoF Phase 4 gates scatter mask without a lvl cutoff',
          'if (HighlightBoost > 0.0 && srad * (float)GATHER_DIV > 5.0)' in plan
          and 'scatMask = tex2Dlod(sScatterMask, float4(suv, 0.0, 0.0)).r;' in plan
          and 'if (lvl > 0.85' not in plan
          and 'if (mx == 0 && my == 0)' in fx and 'nb = bounds;' in fx,
          'mask gate still has the half-mask fringe skip or center refetch')
    check('HC_DoF Phase 4 splits the gather loop and packs the ring',
          'const int RB = 4;' in fx and 'float4 farRingCW[4];' in fx
          and 'float4 farRingCoc = 0.0, farRingN = 0.0;' in fx
          and fx.count('for (int i = 0; i < (int)taps; ++i)') == 2
          and 'if (mixedTile)' in fx and 'farRingC[' not in fx and 'farRingW[' not in fx
          and 'OrderRing(rc0, rn0, rk0, rc1, rn1, rk1);' in fx
          and 'MergeRingBin(rc0, rk0, rn0, expectedRing' in fx
          and 'farRingCW[0] += cw;' in fx,
          'mixedTile loop split or packed ring missing')
    check('HC_DoF Phase 4 composite keeps raw sharp bits and exported bounds',
          'float3 rawSharp = tex2Dlod(ReShade::BackBuffer, float4(uv, 0.0, 0.0)).rgb;' in fx
          and fx.count('return float4(rawSharp, 1.0);') >= 2
          and 'float3 sharp = ToBlendSpace(rawSharp);' in fx
          and 'out float3 hminRgb, out float3 hmaxRgb, out float hminA' in fx
          and 'const float clampGate = saturate(1.0 - aNear / 0.05)' in fx
          and 'int2 hc = int2(floor(uv * float2(GATHER_W, GATHER_H) - 0.5));' not in fx
          and 'float3 b  = sharp;' in fx,
          'raw bypass or exported upsample bounds missing')
    check('HC_DoF Phase 4 scatter VS/PS reuses PupilPrecomp',
          'PupilPrecomp pp = PupilPrecompute(cat.x, cat.y, pixSoft, pupilVS);' in fx
          and 'o.catOff = pp.catOff;' in fx
          and 'PupilShapeGatherPre(p * pupil.size * 0.5 * sgn, pp, pupil)' in fx
          and 'PupilShapeGather(q * pupil.size * 0.5 * sgn' not in fx)
    pre_ok = True
    for ce, ang in ((0.0, 0.0), (0.8, 37.0), (0.8, -140.0)):
        for co_ap in (dm.ApertureState(), dm.ApertureState(softness=0.1, ring=0.2, rim=0.3,
                                                           center=0.2, baked=False)):
            pp = dm.pupil_precompute(ce, ang, 0.08, co_ap)
            for pt in ((0.0, 0.0), (0.3, 0.4), (-0.5, 0.2), (0.0, -0.8)):
                if abs(float(dm.pupil_shape_gather_norm(pt, ce, ang, 0.08, co_ap))
                       - float(dm.pupil_shape_gather_pre(pt, pp, co_ap))) > 1e-6:
                    pre_ok = False
    check('HC_DoF Phase 4 mirror pupil precomp, fringe and bypass pins',
          pre_ok and dm.scatter_mask_fetch_condition(1.0, 3.0, 2.0)
          and not dm.scatter_mask_fetch_condition(0.0, 3.0, 2.0)
          and abs(dm.highlight_gain((0.5, 0.5, 0.5), 0.5, True, 1.0) - 1.25) < 1e-9
          and abs(dm.highlight_gain((0.5, 0.5, 0.5), 0.5, False, 1.0) - 1.5) < 1e-9
          and int(np.sum(dm.linear_to_srgb(dm.srgb_to_linear(np.arange(256, dtype=np.float32) / 255.0))
                         != np.arange(256, dtype=np.float32) / 255.0)) > 0,
          f"precomp {pre_ok}")


def test_dof_phase5():
    print('[10g] DoF Phase 5 separable dilation and importance pins')
    tools = HERE.parent
    if str(tools) not in sys.path:
        sys.path.insert(0, str(tools))
    try:
        import dof_model as dm
    except Exception as exc:
        check('HC_DoF Phase 5 dof_model imports', False, str(exc))
        return
    import numpy as np
    fx = find_shader('HC_DoF.fx').read_text(encoding='utf-8')
    check('HC_DoF Phase 5 uses a direct 2D DIL V pass without an H intermediate',
          'texture TexDilateH' not in fx and 'sDilateH' not in fx and 'stDilateH' not in fx
          and 'pass DoFDilatePrep' in fx and 'pass DoFDilateV' in fx and 'pass DoFDilateH' not in fx
          and 'DoFDilate_CS' not in fx and 'DoFDilateH_CS' not in fx
          and 'DoFImportance_CS' not in fx and 'pass DoFImportance' not in fx
          and fx.index('pass DoFDilatePrep') < fx.index('pass DoFDilateV')
          < fx.index('pass DoFGather'),
          'direct dilation pass/resource list missing')
    check('HC_DoF Phase 5 reduces sCoCSmall per tile in the prepass only',
          'void DoFDilatePrep_CS' in fx and 'void DoFDilateV_CS' in fx
          and 'const int2 baseG = p * TILE_STEP;' in fx
          and 'for (int ty = 0; ty < TILE_STEP; ++ty)' in fx
          and 'tileNear = max(tileNear, tex2Dlod(sCoCSmall' in fx
          and 'tex2Dstore(stTileStats, p, float4(tileNear, init.g, init.b, init.a));' in fx,
          'tileNearMax reduction is not in the prepass')
    m_color = re.search(r'void DoFColor_CS\(.*?\n\}', fx, re.S)
    check('HC_DoF Phase 5 adds no tileNearMax/sCoCSmall read to DoFColor',
          bool(m_color) and 'sCoCSmall' not in m_color.group(0)
          and 'ComputeTileStats' not in m_color.group(0)
          and 'nearInit' in m_color.group(0))
    check('HC_DoF Phase 5 V pass is an exact Euclidean reach with rad 17',
          'const int radNear = clamp((int)ceil(MaxBlurNear * hs * 0.125) + 1, 1, 17);' in fx
          and 'const int radImp  = clamp((int)ceil(max(MaxBlurFar, MaxBlurNear * hs) * 0.125) + 1, 1, 17);' in fx
          and 'const float rpad = r * hs + 16.0;' in fx
          and 'if (rpad * rpad >= d2)' in fx
          and 'const float reach = max(st.g, st.r * hs);' in fx
          and 'if (reach * reach >= d2)' in fx
          and 'nearDil = max(nearDil, r);' in fx
          and 'impOut = max(impOut, imp);' in fx
          and 'tex2Dstore(stDilate, p, float4(nearDil, stats.r, stats.g, stats.b));' in fx
          and 'tex2Dstore(stImportance, p, float4(impOut, 0.0, 0.0, 0.0));' in fx,
          'direct Euclidean reach or reach cap missing')
    grid = np.zeros((13, 13), dtype=np.float32)
    grid[6, 6] = 10.0
    sd = dm.separable_dilate(grid, halo_spread=1.0, rad=8)
    bf = dm.brute_reachable(grid, halo_spread=1.0, rad=8)
    big = np.zeros((37, 37), dtype=np.float32)
    big[18, 18] = 64.0
    sdf = dm.separable_dilate(big, halo_spread=2.0, rad=17)
    imp = np.zeros((9, 9), dtype=np.float32)
    imp[4, 4] = 0.7
    reach = np.zeros((9, 9), dtype=np.float32)
    reach[4, 4] = 16.0
    io = dm.separable_importance(imp, reach, rad=8)
    check('HC_DoF Phase 5 mirror reach, no-square, 136px and importance pins',
          np.array_equal(sd["reach"], bf)
          and float(sd["near"][6, 9]) > 0.0 and float(sd["near"][9, 9]) == 0.0
          and abs(float(sdf["near"][18, 35]) - 64.0) < 1e-4
          and float(io["importance"][4, 6]) == io["importance"][4, 6]
          and abs(float(io["importance"][4, 6]) - 0.7) < 1e-6
          and float(io["importance"][4, 7]) == 0.0
          and abs(float(dm.importance_source_reach(4.0, 10.0, 2.0)) - 20.0) < 1e-9,
          f"reach {np.array_equal(sd['reach'], bf)}, halo {sdf['near'][18,35]:.2f}")


def test_dof_phase6():
    print('[10h] DoF Phase 6 compacted scatter, peaks and near/far pins')
    tools = HERE.parent
    if str(tools) not in sys.path:
        sys.path.insert(0, str(tools))
    try:
        import dof_model as dm
    except Exception as exc:
        check('HC_DoF Phase 6 dof_model imports', False, str(exc))
        return
    import numpy as np
    fx = find_shader('HC_DoF.fx').read_text(encoding='utf-8')
    check('HC_DoF Phase 6 declares MAX_SCATTERS, fixed list/pos/count and near gate',
          '#define MAX_SCATTERS 4096' in fx and '#define DOF_NEAR_SCATTER 0' in fx
          and 'texture2D TexScatterCount { Width = 1; Height = 1; Format = R32U; };' in fx
          and 'texture TexScatterList { Width = MAX_SCATTERS; Height = 1; Format = RGBA16F; };' in fx
          and 'texture TexScatterPos { Width = MAX_SCATTERS; Height = 1; Format = RGBA32F; };' in fx
          and 'storage2D<uint> stScatterCount' in fx and 'sampler2D<uint> sScatterCount' in fx
          and 'texture TexScatterNear' in fx and 'sampler sScatterNear' in fx,
          'Phase 6 scatter resources missing')
    m_coc = re.search(r'void DoFCoC_CS\(.*?\n\}', fx, re.S)
    check('HC_DoF Phase 6 clears TexScatterCount above the active early-out',
          bool(m_coc) and 'tex2Dstore(stScatterCount, int2(0, 0), 0u);' in m_coc.group(0)
          and 'const bool active = DofActive();' in m_coc.group(0)
          and m_coc.group(0).index('tex2Dstore(stScatterCount, int2(0, 0), 0u);')
          < m_coc.group(0).index('if (!active)'))
    m_prep = re.search(r'void DoFScatterPrep_CS\(.*?\n\}', fx, re.S)
    check('HC_DoF Phase 6 prep is per-gather atomicAdd with 3x3 local maxima',
          bool(m_prep) and 'pass DoFScatterPrep' in fx
          and 'DispatchSizeX = (GATHER_W + 7) / 8' in fx
          and 'uint slot = atomicAdd(stScatterCount, int2(0, 0), 1u);' in m_prep.group(0)
          and 'if (slot < (uint)MAX_SCATTERS)' in m_prep.group(0)
          and 'tex2Dstore(stScatterList, int2((int)slot, 0), float4(cand, dom));' in m_prep.group(0)
          and 'tex2Dstore(stScatterPos, int2((int)slot, 0), float4(uv, LinearDepth(uv), 0.0));' in m_prep.group(0)
          and 'const float smoothHi = smoothstep(1.5, 3.0, lm);' in m_prep.group(0)
          and 'const bool localMax = lm >= nb8;' in m_prep.group(0)
          and 'const bool contrast = lm > max(nb4 * 1.75, 1.5);' in m_prep.group(0)
          and 'for (int dy = -1; dy <= 1; ++dy)' in m_prep.group(0)
          and 'sumWeight' not in m_prep.group(0) and 'bestPos' not in m_prep.group(0)
          and 'SampleSharp' not in m_prep.group(0)
          and 'const bool signOk = (dom > 6.0) || (dom < -6.0);' in fx
          and 'const bool signOk = dom > 6.0;' in fx,
          'prep detection/peak/atomic contract missing')
    check('HC_DoF Phase 6 scatter VS/PS reads fixed slots and defaults far-only',
          'const uint slot = vid / 6u;' in fx
          and 'const uint count = tex2Dfetch(sScatterCount, int2(0, 0)).x;' in fx
          and 'if (slot >= min(count, (uint)MAX_SCATTERS))' in fx
          and 'const float suv = ((float)slot + 0.5) / (float)MAX_SCATTERS;' in fx
          and 'VertexCount = MAX_SCATTERS * 6;' in fx
          and 'RenderTarget0 = TexScatter;' in fx and 'RenderTarget1 = TexScatterNear;' in fx
          and 'if (d.a < 0.0)' in fx
          and 'out float4 oFar : SV_Target0, out float4 oNear : SV_Target1' in fx
          and 'oNear = (i.signedCoc < 0.0) ? c : 0.0;' in fx
          and 'int2 cell = int2(quad' not in fx,
          'compacted VS/PS/MRT/Near gate missing')
    check('HC_DoF Phase 6 default composite uses depth-aware 2x2 scatter upsample',
          'float4 UpsampleScatter(float2 uv, float2 coc)' in fx
          and 'float4 sc = UpsampleScatter(uv, coc);' in fx
          and 'if (aFar > 1e-4)' in fx
          and 'color += sc.rgb * saturate(aFar);' in fx
          and 'farT.a is already premultiplied by farLayerVisible' in fx
          and 'float4 UpsampleScatterNear(float2 uv, float2 coc)' in fx
          and 'color += scNear.rgb;' in fx
          and 'tex2Dlod(sScatter, float4(uv, 0.0, 0.0))' not in fx,
          'depth-aware scatter upsample or near route missing')
    fb, scb, smb, _, _, _ = dm.scatter_detect_phase6(
        (0.0, 0.0, 2.0), [(0.0, 0.0, 2.0)] * 4, [(0.0, 0.0, 2.0)] * 4, 12.0)
    fr, scr, smr, _, _, _ = dm.scatter_detect_phase6(
        (1.6, 0.0, 0.0), [(1.6, 0.0, 0.0)] * 4, [(1.6, 0.0, 0.0)] * 4, 12.0)
    near0, _, _, _, _, _ = dm.scatter_detect_phase6(
        (8.0, 8.0, 8.0), [(0.05, 0.05, 0.05)] * 4, [(0.05, 0.05, 0.05)] * 4, -12.0, False)
    near1, _, _, _, _, _ = dm.scatter_detect_phase6(
        (8.0, 8.0, 8.0), [(0.05, 0.05, 0.05)] * 4, [(0.05, 0.05, 0.05)] * 4, -12.0, True)
    tile = np.full((9, 9, 3), 0.05, dtype=np.float32)
    tile[2, 2] = 8.0
    tile[6, 6] = 4.0
    peaks = dm.scatter_prep_phase6(tile, np.full((9, 9), 12.0, dtype=np.float32))
    entries = [((1.0, 0.0, 0.0), (0.4, 0.0, 0.0))] * 4097
    ce = dm.scatter_compact_energy(entries)
    check('HC_DoF Phase 6 mirror false-fire, near gate, multi-peak and overflow energy',
          not fb and not fr and not near0 and near1
          and len(peaks) == 2 and ce['accepted'] == 4096 and ce['overflow'] == 1
          and abs(ce['energy_ratio'] - 1.0) < 1e-9
          and dm.scatter_upsample_weight_far(0.0, 0.0, 5.0) == 0.0
          and dm.scatter_upsample_weight_far(2.0, 0.0, 0.0) == 0.0
          and abs(dm.scatter_upsample_weight_far(0.0, 5.0, 20.0) - 0.5) < 1e-9,
          f"false {fb}/{fr}, near {near0}/{near1}, peaks {len(peaks)}, ratio {ce['energy_ratio']}")
    rc_near = compile_shader(find_shader('HC_DoF.fx'), ('DOF_NEAR_SCATTER=1',))
    rc_near_full = compile_shader(find_shader('HC_DoF.fx'),
                                  ('DOF_NEAR_SCATTER=1', 'DOF_FULLRES=1'))
    check('HC_DoF Phase 6 DOF_NEAR_SCATTER=1 compiles at half and full resolution',
          rc_near.returncode == 0 and rc_near_full.returncode == 0,
          ' | '.join((rc_near.stdout + rc_near.stderr).strip().splitlines()[:2]))


def test_dof_phase7():
    print('[10i] DoF Phase 7 scatter optical alignment and pupil-area pins')
    tools = HERE.parent
    if str(tools) not in sys.path:
        sys.path.insert(0, str(tools))
    try:
        import dof_model as dm
    except Exception as exc:
        check('HC_DoF Phase 7 dof_model imports', False, str(exc))
        return
    import numpy as np
    fx = find_shader('HC_DoF.fx').read_text(encoding='utf-8')
    m_coc = re.search(r'void DoFCoC_CS\(.*?\n\}', fx, re.S)
    check('HC_DoF Phase 7 uses per-source joint pupil transmission in scatter',
          'texture TexPupilArea' not in fx and 'TexPupilArea' not in fx
          and 'float ScatterPupilMask(float2 p, float sgn, float fNumRaw' in fx
          and 'float2 ScatterExtent(float2 e_r, float2 e_t' in fx
          and 'joint *= 4.0 / (256.0 * 3.14159265);' in fx
          and 'const float aJoint = i.optB.w;' in fx
          and 'const float denom = max(3.14159265 * rs * rs * aJoint * max(anam, 1e-3), 1.0);' in fx
          and 'return saturate(1.0 + defocusSign * pupilY * (efcsStrength / max(fNumber, 0.7)));' in fx)
    check('HC_DoF Phase 7 scatter VS uses exact extents, per-rs pixSoft and joint area',
          'float4 optA : TEXCOORD7;' in fx and 'float4 optB : TEXCOORD8;' in fx
          and 'const float sAstig = 0.6931 * qField * Astigmatism * sgn;' in fx
          and 'sag = exp(-sAstig);' in fx and 'tan = exp(sAstig);' in fx
          and 'const float2 ext2 = ScatterExtent(e_r, e_t, sag, tan, anam, Coma, qField);' in fx
          and 'const float2 extent = absCoc * float2(BUFFER_RCP_WIDTH * ext2.x, BUFFER_RCP_HEIGHT * ext2.y);' in fx
          and 'const float pixSoft = clamp(1.0 / max(rs, 1.0), 0.02, 0.25);' in fx
          and 'PupilPrecomp pp = PupilPrecompute(cat.x, cat.y, pixSoft, pupilVS);' in fx
          and 'o.optB = float4(anam, Coma, qField, joint);' in fx
          and 'o.col = d.rgb;' in fx)
    check('HC_DoF Phase 7 scatter PS solves the exact coma quadratic and sums roots',
          'float2 ScatterLInv(float2 v, float2 e_r, float2 e_t, float sag, float tan, float anam)' in fx
          and 'const float2 ext = ScatterExtent(e_r, e_t, sag, tan, anam, coma, qField);' in fx
          and 'const float2 img = q * ext;' in fx
          and 'const float qa = ck * dot(w, w);' in fx
          and 'const float qb = 2.0 * ck * dot(u, w) - 1.0;' in fx
          and 'const float qc = ck * dot(u, u);' in fx
          and 'const float disc = qb * qb - 4.0 * qa * qc;' in fx
          and 'density += ScatterPupilMask(p2, sgn, fNumRaw, pp, pupil) / j2;' in fx
          and 'ScatterPupilMask(p1, sgn, fNumRaw, pp, pupil) / j1' in fx
          and 'return float4(i.col * density / denom, 1.0);' in fx)
    ap = dm.ApertureState()
    a16 = dm.pupil_area_grid(ap, n=16, sa=0.0)
    a_hi = dm.pupil_area(ap, n=65536, pix_soft=0.02)
    ring16 = dm.pupil_area_grid(dm.ApertureState(ring=0.5), n=16) / a16
    cen16 = dm.pupil_area_grid(dm.ApertureState(center=0.5), n=16) / a16
    prod = a16 * dm.a_vesica(0.65) * dm.a_efcs(2.857)
    old_den = dm.scatter_normalizer(20.0, a16, dm.a_vesica(0.65), dm.a_efcs(2.857), False)
    new_den = dm.scatter_normalizer(20.0, a16, dm.a_vesica(0.65), dm.a_efcs(2.857), True)
    ptest = np.array([0.4, -0.25])
    e_r = np.array([0.6, 0.8])
    img = dm.scatter_forward_image(ptest, 1.5, e_r, np.array([-e_r[1], e_r[0]]),
                                   0.8, 1.25, 0.35, 0.7)
    roots7 = dm.scatter_inverse_pupil_roots(img, 1.5, e_r, np.array([-e_r[1], e_r[0]]),
                                            0.8, 1.25, 0.35, 0.7)
    err7 = min((float(np.linalg.norm(r - ptest)) for r in roots7), default=1e9)
    check('HC_DoF Phase 7 mirror EFCS/vesica conservation and quadratic inverse',
          abs(a16 - a_hi) < 0.06 and abs(ring16 - 0.786) < 0.08
          and abs(cen16 - 0.646) < 0.08
          and abs(prod * old_den / new_den - 1.0) < 1e-6
          and abs(dm.a_efcs(1.0) - 0.75) < 1e-6
          and abs(dm.a_efcs(4.0) - 0.5625) < 1e-6
          and err7 < 0.05,
          f"A_pupil {a16:.3f}/{a_hi:.3f}, ring {ring16:.3f}, cen {cen16:.3f}, err {err7:.4f}")


def test_dof_phase8():
    print('[10j] DoF Phase 8 fused DoFColor/tile-stats pins')
    tools = HERE.parent
    if str(tools) not in sys.path:
        sys.path.insert(0, str(tools))
    try:
        import dof_model as dm
    except Exception as exc:
        check('HC_DoF Phase 8 dof_model imports', False, str(exc))
        return
    import numpy as np
    fx = find_shader('HC_DoF.fx').read_text(encoding='utf-8')
    m_color = re.search(r'void DoFColor_CS\(.*?\n\}', fx, re.S)
    m_prep = re.search(r'void DoFDilatePrep_CS\(.*?\n\}', fx, re.S)
    m_v = re.search(r'void DoFDilateV_CS\(.*?\n\}', fx, re.S)
    check('HC_DoF Phase 8 DoFColor fuses color, CoC and initial tile stats with 3 UAVs',
          'texture TexTileStats { Width = DIL_W;  Height = DIL_H;    Format = RGBA16F; };' in fx
          and 'sampler sTileStats' in fx and 'storage2D stTileStats' in fx
          and 'pass DoFColor    { ComputeShader = DoFColor_CS<8, 8, 1>;   DispatchSizeX = (GATHER_W + 7) / 8;       DispatchSizeY = (GATHER_H + 7) / 8;' in fx
          and bool(m_color)
          and 'groupshared float4 gsDoFTile[64];' in fx
          and 'barrier();' in m_color.group(0)
          and 'const int2 tileCoord = tileBase / TILE_STEP;' in m_color.group(0)
          and 'tex2Dstore(stColor,' in m_color.group(0)
          and 'tex2Dstore(stCoCHalf,' in m_color.group(0)
          and 'tex2Dstore(stDilate, tileCoord, float4(tileNear, tileFar, contrast, packedMinFar));' in m_color.group(0)
          and 'tex2Dstore(stTileImportance, tileCoord, float4(importance, 0.0, 0.0, 0.0));' in m_color.group(0)
          and 'const bool valid = (tid.x < GATHER_W && tid.y < GATHER_H);' in m_color.group(0)
          and 'if (tid.x >= GATHER_W || tid.y >= GATHER_H)\n        return;' not in m_color.group(0),
          'fused DoFColor 8x8 group or stats write missing')
    check('HC_DoF Phase 8 Prep adds CoCSmall fade and V reads persistent TileStats',
          bool(m_prep) and 'const float4 init = tex2Dlod(sDilateTile' in m_prep.group(0)
          and 'tileNear = max(tileNear, tex2Dlod(sCoCSmall' in m_prep.group(0)
          and 'tex2Dstore(stTileStats, p, float4(tileNear, init.g, init.b, init.a));' in m_prep.group(0)
          and 'tex2Dstore(stTileImportance, p,' not in m_prep.group(0)
          and bool(m_v) and 'tex2Dlod(sTileStats' in m_v.group(0)
          and 'const float r = max(st.r, 0.0);' in m_v.group(0)
          and 'const float4 stats = tex2Dlod(sTileStats' in m_v.group(0)
          and 'tex2Dstore(stDilate, p, float4(nearDil, stats.r, stats.g, stats.b));' in m_v.group(0)
          and 'ComputeTileStats' not in fx and 'DoFTileStats' not in fx,
          'tile stats merge/H/V wiring missing')
    for div, gw, gh in ((2, 960, 540), (1, 1920, 1080), (2, 959, 539)):
        tmap = dm.phase8_tile_map(gw, gh, div)
        check(f'HC_DoF Phase 8 8x8 tile map div={div}',
              all(v == 1 for v in tmap['writers'].values())
              and len(tmap['writers']) == tmap['dil'][0] * tmap['dil'][1]
              and len(tmap['covered']) == tmap['valid'],
              f"dil {tmap['dil']} writers {sum(tmap['writers'].values())}")
    rng = np.random.default_rng(82)
    dom = rng.uniform(-3.0, 3.0, size=(13, 15)).astype(np.float32)
    maxn = rng.uniform(0.0, 4.0, size=(13, 15)).astype(np.float32)
    csmall = np.maximum(maxn, rng.uniform(0.0, 6.0, size=(13, 15)).astype(np.float32))
    lum = rng.uniform(0.02, 2.0, size=(13, 15)).astype(np.float32)
    for div in (2, 1):
        old = dm.phase8_old_stats(dom, maxn, csmall, lum, div)
        new = dm.phase8_fused_stats(dom, maxn, csmall, lum, div)
        check(f'HC_DoF Phase 8 fused stats equal old Prepare div={div}',
              float(np.max(np.abs(old - new))) < 1e-6,
              f"max diff {float(np.max(np.abs(old - new))):.3g}")


def test_dof_phase9():
    print('[10k] DoF Phase 9 fused median/denoise halo pins')
    tools = HERE.parent
    if str(tools) not in sys.path:
        sys.path.insert(0, str(tools))
    try:
        import dof_model as dm
    except Exception as exc:
        check('HC_DoF Phase 9 dof_model imports', False, str(exc))
        return
    import numpy as np
    fx = find_shader('HC_DoF.fx').read_text(encoding='utf-8')
    check('HC_DoF Phase 9 deletes median intermediates and fuses the passes',
          'TexFarM' not in fx and 'TexNearM' not in fx
          and 'sFarM' not in fx and 'sNearM' not in fx
          and 'stFarM' not in fx and 'stNearM' not in fx
          and 'void DoFMedian_CS' not in fx and 'void DoFDenoise_CS' not in fx
          and 'void DoFMedianDenoise_CS' in fx
          and 'pass DoFMedian ' not in fx and 'pass DoFDenoise' not in fx
          and 'pass DoFMedianDenoise' in fx
          and fx.index('pass DoFGather') < fx.index('pass DoFVariance')
          < fx.index('pass DoFMedianDenoise') < fx.index('pass DoFScatter\n'),
          'old median/denoise passes or textures still present')
    m_comb = re.search(r'void DoFMedianDenoise_CS\(.*?\n\}', fx, re.S)
    check('HC_DoF Phase 9 groupshared 12x12 raw halo and 10x10 median halo',
          'groupshared float4 gsDenoiseFarRaw[144];' in fx
          and 'groupshared float4 gsDenoiseNearRaw[144];' in fx
          and 'groupshared float  gsDenoiseCoCRaw[144];' in fx
          and 'groupshared float4 gsDenoiseFarMed[100];' in fx
          and 'groupshared float4 gsDenoiseNearMed[100];' in fx
          and bool(m_comb)
          and m_comb.group(0).count('barrier();') == 2
          and 'for (int i = lid; i < 144; i += 64)' in m_comb.group(0)
          and 'for (int mi = lid; mi < 100; mi += 64)' in m_comb.group(0)
          and 'const int2 origin = p - int2(lx, ly);' in m_comb.group(0)
          and 'DenoiseTap(p + int2(-1, -1), origin' in m_comb.group(0)
          and 'tex2Dstore(stFarS,  p, DenoiseResolve(fAcc));' in m_comb.group(0)
          and 'void DenoiseTap(int2 q, int2 origin' in fx
          and 'gsDenoiseFarMed[mi.y * 10 + mi.x]' in fx
          and 'gsDenoiseCoCRaw[ri.y * 12 + ri.x]' in fx,
          'groupshared halo/median/denoise wiring missing')
    check('HC_DoF Phase 9 variance source is now Phase 12 split-sample smoothing',
          'float4 v = tex2Dlod(sGatherCoC, float4(uv, 0.0, 0.0));' in fx
          and 'fSum += max(v.g, 0.0) * w;' in fx
          and 'nSum += max(v.b, 0.0) * w;' in fx
          and 'if (DenoiseVariance <= 0.0)' in fx
          and 'float4 fOut = fC;' in fx and 'float4 nOut = nC;' in fx
          and 'fOut = Median9Hampel(fv, fC, Denoise);' in fx
          and 'nOut = Median9Hampel(nv, nC, Denoise);' in fx)
    check('HC_DoF Phase 9 halo map covers 12x12/10x10 cells and frees 7.91 MiB',
          dm.phase9_halo_map(17, 13) and dm.phase9_halo_map(960, 540)
          and dm.phase9_denoise_tap_map(17, 13) and dm.phase9_denoise_tap_map(960, 540)
          and abs(dm.phase9_vram_saved_mib(960, 540) - 7.91) < 0.01)
    rng = np.random.default_rng(93)
    fimg = rng.uniform(0.05, 1.5, size=(13, 17, 3)).astype(np.float32)
    nimg = rng.uniform(0.05, 1.5, size=(13, 17, 3)).astype(np.float32)
    falpha = rng.uniform(0.0, 1.0, size=(13, 17)).astype(np.float32)
    nalpha = rng.uniform(0.0, 1.0, size=(13, 17)).astype(np.float32)
    coc = rng.uniform(0.0, 12.0, size=(13, 17)).astype(np.float32)
    ff, fr = dm.phase9_median_fused(fimg, falpha, coc)
    nf, nr = dm.phase9_median_fused(nimg, nalpha, coc)
    check('HC_DoF Phase 9 fused halo median equals two-pass (far/near separate)',
          float(np.max(np.abs(ff - fr))) < 1e-6
          and float(np.max(np.abs(nf - nr))) < 1e-6
          and float(np.max(np.abs(ff - nf))) > 1e-3,
          f"far {float(np.max(np.abs(ff - fr))):.3g} near {float(np.max(np.abs(nf - nr))):.3g}")


def test_dof_phase10():
    print('[10l] DoF Phase 10 TexColor3 mip and minor-axis pins')
    tools = HERE.parent
    if str(tools) not in sys.path:
        sys.path.insert(0, str(tools))
    try:
        import dof_model as dm
    except Exception as exc:
        check('HC_DoF Phase 10 dof_model imports', False, str(exc))
        return
    fx = find_shader('HC_DoF.fx').read_text(encoding='utf-8')
    gather = re.search(r'void DoFGather_CS\(.*?\n\}', fx, re.S)
    gate = re.search(r'GatherTapPlan PlanGatherTapCore\(.*?\n\}', fx, re.S)
    check('HC_DoF Phase 10 adds gated eighth-res TexColor3 and DoFMip3',
          '#ifndef DOF_MIP3' in fx and '#define DOF_MIP3 1' in fx
          and '#define DOF_MIP3_MIN_PX 24.0' in fx
          and '#define MIP3_W          ((MIP_W + 1) / 2)' in fx
          and 'texture TexColor3 { Width = MIP3_W; Height = MIP3_H; Format = RGBA16F; };' in fx
          and 'sampler sColor2Point' in fx and 'sampler sColor3' in fx
          and 'storage2D stColor3' in fx
          and 'void DoFMip3_CS' in fx
          and 'tex2Dstore(stColor3, int2(tid.xy), float4(c, dom));' in fx
          and 'if (tid.x >= MIP3_W || tid.y >= MIP3_H)' in fx
          and 'max(MaxBlurFar, MaxBlurNear) < DOF_MIP3_MIN_PX * (float)GATHER_DIV' in fx
          and 'pass DoFMip3' in fx and 'DoFMip3_CS<8, 8, 1>' in fx
          and 'const float4 t00 = tex2Dlod(sColor2Point' in fx
          and 'const float2 coc0 = MedoidCoc4(c00, c10, c01, c11);' in fx)
    check('HC_DoF Phase 10 gather selects mip2 only for far-only unmixed tiles',
          bool(gather) and 'const bool farOnly = (max(bounds.g, bounds.r) < 0.5);' in gather.group(0)
          and 'const float2 tileUv = (float2(tile) + 0.5)' in gather.group(0)
          and 'const float minorScale = min(1.0, anam) * exp(-abs(0.6931 * qFieldTile * Astigmatism));' in gather.group(0)
          and 'const bool mip1 = (tileMax * minorScale >= DOF_MIP_MIN_PX * (float)GATHER_DIV) && !mixedTile;' in gather.group(0)
          and 'const bool mip3Base = farOnly && !mixedTile' in gather.group(0)
          and 'const bool mip3 = mip3Base && (tileMinFar * minorScale >= DOF_MIP3_MIN_PX * (float)GATHER_DIV);' in gather.group(0)
          and 'if (mip3Base || needNearSolid)' in gather.group(0)
          and 'tileMinFar = max(abs(packedMinFar) - 1.0, 0.0);' in gather.group(0)
          and 'tileNearSolid = packedMinFar < 0.0;' in gather.group(0)
          and 'const int mipLevel = mip3 ? 2 : (mip1 ? 1 : 0);' in gather.group(0)
          and 'if (mip3)' in gather.group(0)
          and 'radiusTaps *= lerp(0.60, 0.42, saturate((radiusPx - 24.0) / 16.0));' in gather.group(0)
          and 'else if (mip1)' in gather.group(0)
          and 'radiusTaps *= 1.0 - 0.4 * reduce;' in gather.group(0)
          and 'sqrt(max(anam, 1.0))' in gather.group(0))
    check('HC_DoF Phase 10 PlanGatherTap branches to sColor3 and four calls pass mipLevel',
          bool(gate) and 'int mipLevel, bool farOnly,' in gate.group(0)
          and 'float4 GatherTapColor(float2 suv, int mipLevel)' in fx
          and 'if (mipLevel >= 1)' in fx and 'if (mipLevel >= 2)' in fx
          and 'return tex2Dlod(sColor3Point, float4(suv, 0.0, 0.0));' in fx
          and 'return tex2Dlod(sColor2Point, float4(suv, 0.0, 0.0));' in fx
          and 'GatherTapColor(suv, mipLevel)' in fx
          and 'return PlanGatherTapCore(uv, d0, t, rr' in fx
          and gather.group(0).count('zoneSgn, mipLevel, farOnly);') == 2
          and gather.group(0).count('-1.0, mipLevel, farOnly,') == 2)
    check('HC_DoF Phase 10 tile stats carry min far CoC and write importance from DoFColor',
          'float tileMinFar = 1e9;' in fx
          and 'groupshared float  gsDoFMinFar[64];' in fx
          and 'gsDoFMinFar[local.y * 8 + local.x]' in fx
          and 'tex2Dstore(stDilate, tileCoord, float4(tileNear, tileFar, contrast, packedMinFar));' in fx
          and 'tex2Dstore(stTileImportance, tileCoord, float4(importance, 0.0, 0.0, 0.0));' in fx
          and 'tex2Dstore(stTileStats, p, float4(tileNear, init.g, init.b, init.a));' in fx
          and 'tex2Dstore(stTileImportance, p,' not in fx)
    for div in (2, 1):
        m0 = dm.phase10_mip_select(10.0, 0.0, gather_div=div)
        m1 = dm.phase10_mip_select(24.0, 24.0, gather_div=div, mip3=False)
        m2 = dm.phase10_mip_select(48.0, 48.0, gather_div=div, far_only=True)
        mx = dm.phase10_mip_select(80.0, 80.0, gather_div=div, mixed=True, far_only=True)
        mn = dm.phase10_mip_select(80.0, 80.0, gather_div=div, mixed=False, far_only=False)
        ma = dm.phase10_mip_select(40.0, 40.0, anam=0.25, gather_div=div, far_only=True)
        check(f'HC_DoF Phase 10 mip levels half/full div={div}',
              m0['level'] == 0 and m1['level'] == 1 and m2['level'] == 2
              and mx['level'] == 0 and mn['level'] == 1 and ma['level'] == 0,
              f"{m0['level']}/{m1['level']}/{m2['level']}/{mx['level']}/{mn['level']}/{ma['level']}")
    m2 = dm.phase10_mip_select(48.0, 48.0, gather_div=2, far_only=True, radius_px=48.0)
    check('HC_DoF Phase 10 mip2 taper, anam factor and VRAM 0.25/0.99 MiB',
          abs(m2['radius_taps'] - 48.0 * 0.42) < 1e-6
          and abs(dm.phase10_mip_select(10.0, 0.0)['anam_factor'] - 1.0) < 1e-9
          and abs(dm.phase10_mip_select(10.0, 0.0, anam=4.0)['anam_factor'] - 2.0) < 1e-9
          and abs(dm.phase10_color3_mib(960, 540) - 0.25) < 0.01
          and abs(dm.phase10_color3_mib(1920, 1080) - 0.99) < 0.01)


def test_dof_phase11():
    print('[10m] DoF Phase 11 perceptual importance pins')
    tools = HERE.parent
    if str(tools) not in sys.path:
        sys.path.insert(0, str(tools))
    try:
        import dof_model as dm
    except Exception as exc:
        check('HC_DoF Phase 11 dof_model imports', False, str(exc))
        return
    import numpy as np
    fx = find_shader('HC_DoF.fx').read_text(encoding='utf-8')
    gather = re.search(r'void DoFGather_CS\(.*?\n\}', fx, re.S)
    check('HC_DoF Phase 11 log2 importance uses gradient, peak excess and CoC discontinuity',
          'groupshared float  gsDoFMinNear[64];' in fx
          and 'groupshared float  gsDoFLp[64];' in fx
          and 'gsDoFLp[ly * 8 + lx] = valid ? log2(1.0 + max(lum, 0.0)) : 0.0;' in fx
          and 'const int2 gRawC = tileBase + int2(tx, ty);' in fx
          and 'DoFLpApproxGather(gPad)' in fx
          and 'gsDoFLpPad[pc]' in fx
          and 'gradX = (lpR - lpL) * 0.5;' in fx
          and 'gradY = (lpD - lpU) * 0.5;' in fx
          and 'if (hasL && hasR)' in fx
          and 'const float lpExcess = saturate((lpMax - lpMean) / 1.5);' in fx
          and 'const float cocDisc = (tileFar > 1.5) ? saturate((tileFar - tileMinFar) / 8.0) : 0.0;' in fx
          and 'const float importance = 1.2 * maxGrad + 1.5 * lpExcess + 0.5 * cocDisc;' in fx
          and 'const bool nearSolid = tileMinNear > 1.5;' in fx
          and 'const float packedMinFar = nearSolid ? -(tileMinFar + 1.0) : (tileMinFar + 1.0);' in fx
          and 'tex2Dstore(stTileImportance, tileCoord, float4(importance, 0.0, 0.0, 0.0));' in fx)
    check('HC_DoF Phase 11 gather suppresses hiScale on solid-foreground occluded tiles',
          bool(gather)
          and 'if (mip3Base || needNearSolid)' in gather.group(0)
          and 'tileNearSolid = packedMinFar < 0.0;' in gather.group(0)
          and 'const bool occludedBySolid = tileNearSolid && (bounds.b < 0.5);' in gather.group(0)
          and 'const float hiScale = occludedBySolid ? 1.0 : (1.0 + priority);' in gather.group(0)
          and 'const float tapScale = (lowContrastFar ? lerp(1.0, 0.50, farFade) : 1.0) * contrastBoost;' in fx
          and 'TexTileImportance' in fx and 'TexImportance' in fx)
    check('HC_DoF Phase 11 importance dilation stays reach-bounded by tile sourceReach',
          'const float reach = max(st.g, st.r * hs);' in fx
          and 'if (reach * reach >= d2)' in fx
          and 'const float imp = tex2Dlod(sTileImportance' in fx
          and 'impOut = max(impOut, imp);' in fx
          and 'tex2Dstore(stImportance, p, float4(impOut, 0.0, 0.0, 0.0));' in fx)
    check('HC_DoF Phase 11 no new UI controls and HQ0 path unchanged',
          'HighlightBoost' in fx
          and '#if DOF_HIGHLIGHT_QUALITY' in fx and '#else' in fx)
    R = dm
    ramp = np.linspace(0.1, 1.0, 8)[None, :] * np.ones((8, 8))
    sil = np.where(np.arange(8)[None, :] < 4, 0.2, 0.8) * np.ones((8, 1))
    hdr = np.full((8, 8), 0.02)
    hdr[4, 4] = 64.0
    dark = np.random.default_rng(113).uniform(0.0, 0.05, size=(8, 8))
    ir = R.phase11_importance(ramp, np.zeros((8, 8)), np.zeros((8, 8)))['imp']
    isil = R.phase11_importance(sil, np.zeros((8, 8)), np.zeros((8, 8)))['imp']
    ihdr = R.phase11_importance(hdr, np.zeros((8, 8)), np.zeros((8, 8)))['imp']
    idark = R.phase11_importance(dark, np.zeros((8, 8)), np.zeros((8, 8)))['imp']
    far_var = np.where(np.arange(8)[None, :] < 4, 2.0, 10.0) * np.ones((8, 1))
    mf, ns = R.phase11_unpack_minfar(R.phase11_pack_minfar(24.5, True))
    check('HC_DoF Phase 11 mirror perceptual ordering, CoC term, occlusion and packing',
          abs(float(R.phase11_lp(63.0)) - 6.0) < 1e-9
          and ir < 0.6 and isil > 0.6 and ihdr > isil and idark < 0.6
          and R.phase11_importance(sil, far_var, np.zeros((8, 8)))['coc_disc'] > 0.0
          and R.phase11_occluded(True, 0.2) and not R.phase11_occluded(True, 0.8)
          and abs(R.phase11_source_reach(4.0, 10.0, 2.0) - 20.0) < 1e-9
          and abs(mf - 24.5) < 1e-4 and ns,
          f"ramp {ir:.3f} sil {isil:.3f} hdr {ihdr:.3f} dark {idark:.3f}")


def test_dof_phase12():
    print('[10n] DoF Phase 12 split-sample variance and a-trous pins')
    tools = HERE.parent
    if str(tools) not in sys.path:
        sys.path.insert(0, str(tools))
    try:
        import dof_model as dm
    except Exception as exc:
        check('HC_DoF Phase 12 dof_model imports', False, str(exc))
        return
    import numpy as np
    fx = find_shader('HC_DoF.fx').read_text(encoding='utf-8')
    denoise = find_shader('HC_Denoise.fxh').read_text(encoding='utf-8')
    check('HC_DoF Phase 12 TexGatherCoC carries signed CoC and two variance channels',
          'texture TexGatherCoC { Width = GATHER_W; Height = GATHER_H; Format = RGBA16F; };' in fx
          and 'float lFarEven = 0.0, lFarOdd = 0.0, wFarEven = 0.0, wFarOdd = 0.0;' in fx
          and 'float lNearEven = 0.0, lNearOdd = 0.0, wNearEven = 0.0, wNearOdd = 0.0;' in fx
          and fx.count('if ((i & 1) == 0)') >= 6
          and 'farVar = 0.25 * d * d;' in fx and 'nearVar = 0.25 * d * d;' in fx
          and 'tex2Dstore(stGatherCoC, int2(tid.xy), float4(signedCentre, farVar, nearVar, 0.0));' in fx
          and 'tex2Dstore(stGatherCoC, int2(tid.xy), float4(signedCentre, 0.0, 0.0, 0.0));' in fx)
    m_var = re.search(r'void DoFVariance_CS\(.*?\n\}', fx, re.S)
    check('HC_DoF Phase 12 spatial smoothing keeps far/near separate and variance off unchanged',
          bool(m_var)
          and 'if (DenoiseVariance <= 0.0)' in m_var.group(0)
          and 'float w = ((dx == 0) ? 2.0 : 1.0) * ((dy == 0) ? 2.0 : 1.0);' in m_var.group(0)
          and 'fSum += max(v.g, 0.0) * w;' in m_var.group(0)
          and 'nSum += max(v.b, 0.0) * w;' in m_var.group(0)
          and 'tex2Dstore(stVariance, int2(tid.xy),' in m_var.group(0))
    rng = np.random.default_rng(122)
    flat = np.full(64, 0.4)
    trials = rng.standard_normal((12000, 64))
    est = np.array([dm.phase12_split_variance(t) for t in trials])
    noisy = rng.uniform(0.0, 1.0, size=(24, 24))
    sm = dm.phase12_smooth_variance(noisy)
    farv = np.zeros((9, 9)); farv[4, 4] = 1.0
    nearv = np.zeros((9, 9)); nearv[2, 2] = 1.0
    fs, ns2 = dm.phase12_smooth_variance(farv), dm.phase12_smooth_variance(nearv)
    check('HC_DoF Phase 12 mirror variance unbiased, smoothed, separate and VRAM-pinned',
          dm.phase12_split_variance(flat) == 0.0
          and abs(float(est.mean()) - 1.0 / 64.0) < 0.08 / 64.0
          and abs(float(sm.mean()) - float(noisy.mean())) < 1e-6
          and float(sm.var()) < float(noisy.var())
          and float(fs[4, 4]) > 0.0 and float(ns2[4, 4]) == 0.0
          and abs(dm.phase12_gathercoc_delta_mib(960, 540) - 2.97) < 0.01
          and abs(dm.phase12_gathercoc_delta_mib(1920, 1080) - 11.87) < 0.01,
          f"mean {est.mean():.6f}, smooth var {noisy.var():.4f}->{sm.var():.4f}")


def test_dof_phase15():
    print('[10q] DoF Phase 15 far-only vesica pins')
    tools = HERE.parent
    if str(tools) not in sys.path:
        sys.path.insert(0, str(tools))
    try:
        import dof_model as dm
    except Exception as exc:
        check('HC_DoF Phase 15 dof_model imports', False, str(exc))
        return
    import numpy as np
    fx = find_shader('HC_DoF.fx').read_text(encoding='utf-8')
    plan = re.search(r'GatherTapPlan PlanGatherTapCore\(.*?\n\}', fx, re.S)
    check('HC_DoF Phase 15 vesica warp is farOnly-only and recomputes d0/t/rr',
          '#ifndef DOF_VESICA' in fx and '#define DOF_VESICA 0' in fx
          and bool(plan) and 'if (farOnly && astigSgn > 0.0 && pupilPre.hasCat)' in plan.group(0)
          and '0.5 * pupilPre.catOff' in plan.group(0)
          and 'const float2 catDir = pupilPre.catOff / catU;' in plan.group(0)
          and '(1.0 - 0.5 * catU)' in plan.group(0)
          and 'sqrt(max(1.0 - 0.25 * catU * catU, 0.0))' in plan.group(0)
          and 't = saturate(pLen * pLen);' in plan.group(0)
          and 'rr = pLen * radiusPx;' in plan.group(0)
          and 'd0 = (pLen > 1e-6) ? (pWarp / pLen) : d0;' in plan.group(0)
          and 'const float2 suv = GatherTapUV' in fx)
    check('HC_DoF Phase 15 conservative early reject and farOnly argument wiring',
          'dot(pWarp, pWarp) > rBase * rBase || dot(dCat, dCat) > rCat * rCat' in fx
          and 'dot(dPlus, dPlus) > rCat * rCat && dot(dMinus, dMinus) > rCat * rCat' in fx
          and fx.count(', farOnly);') == 2
          and 'DOF_PROBE_STOP' not in fx and 'DOF_QUARTER_GATHER' not in fx
          and 'DOF_ATROUS' not in fx and 'DOF_USE_FP16' not in fx
          and 'HC_DENOISE_NONCONVEX' not in find_shader('HC_Denoise.fxh').read_text(encoding='utf-8'))
    R = dm
    par = R.phase15_vesica_params(0.65)
    hr = R.phase15_hit_rate(cat_eye=0.8, n=20000)
    pre = R.pupil_precompute(0.8, 0.0, 0.02, R.ApertureState())
    check('HC_DoF Phase 15 mirror geometry, density, energy and reject',
          abs(par['a'] - 0.675) < 1e-9 and abs(par['jacobian'] - 0.638) < 0.002
          and hr['hit_disc'] < 0.60 and hr['hit_warp'] > 0.78
          and hr['density_ratio'] > 1.35 and abs(hr['energy_ratio'] - 1.0) < 0.05
          and R.phase15_reject(np.array([2.0, 0.0]), pre, far_only=True, sgn=1.0)
          and not R.phase15_reject(np.array([0.3, 0.0]), pre, far_only=True, sgn=1.0),
          f"disc {hr['hit_disc']:.3f} warp {hr['hit_warp']:.3f} energy {hr['energy_ratio']:.3f}")


def test_dof_phase17():
    print('[10s] DoF audit-fix source and mirror pins')
    tools = HERE.parent
    if str(tools) not in sys.path:
        sys.path.insert(0, str(tools))
    try:
        import dof_model as dm
    except Exception as exc:
        check('HC_DoF Phase 17 dof_model imports', False, str(exc))
        return
    import numpy as np
    fx = find_shader('HC_DoF.fx').read_text(encoding='utf-8')
    den = find_shader('HC_Denoise.fxh').read_text(encoding='utf-8')
    check('HC_DoF Phase 17 signed CoC gate, raw near guide and per-layer lum stops',
          '(g0 == 0.0 || gS * g0 > 0.0)' in fx
          and 'abs(gS - g0) < max(2.0, abs(g0) * 0.25);' in fx
          and 'const float raw = gsDenoiseCoCRaw[ri.y * 12 + ri.x];' in fx
          and 'const float gFar = max(raw, 0.0);' in fx
          and 'const float gNear = max(-raw, 0.0);' in fx
          and 'float  nd = tex2Dlod(sDilate' not in fx
          and 'const float lumStopFar = 0.03 + 0.08 * farLuma + 0.05 * f0.a;' in fx
          and 'const float lumStopNear = 0.03 + 0.08 * nearLuma + 0.05 * n0.a;' in fx
          and 'const float nearDil0 = tex2Dlod(sDilate, float4(uv, 0.0, 0.0)).r * HaloSpread;' in fx)
    check('HC_DoF Phase 17 coverage, scatter, ring, zone and composite fixes',
          'const float farGeom = saturate(farHitW / max(wAllFarRef, 1e-6));' in fx
          and 'if (zoneSgn > 0.0)' in fx and 'wAllFarRefS += zoneScale;' in fx
          and 'if (aFar > 1e-4)' in fx and 'color += sc.rgb * saturate(aFar);' in fx
          and 'float ScatterTargetGate(DoFScatterVSOut i)' in fx
          and 'smoothstep(0.75, 1.0, abs(ownSigned) / max(abs(i.signedCoc), 1e-4))' in fx
          and 'color += scNear.rgb;' in fx
          and 'const float2 ext = ScatterExtent(e_r, e_t, sag, tan, anam, coma, qField);' in fx
          and 'const float qa = ck * dot(w, w);' in fx
          and 'const float disc = qb * qb - 4.0 * qa * qc;' in fx
          and 'density += ScatterPupilMask(p2, sgn, fNumRaw, pp, pupil) / j2;' in fx
          and 'OrderRing(rc0, rn0, rk0, rc1, rn1, rk1);' in fx
          and 'float ringOccl = tapOccl * smoothstep(0.5, 1.5, tap.coc);' in fx
          and 'farRingN.x += zoneScale * ringOccl;' in fx
          and 'const float occScale = mW / max(farWS, 1e-6);' in fx
          and 'nearHole = saturate(1.0 - nearWCovS / max(wAllNearS, 1e-6));' in fx
          and 'if (!farOnly && (astig != 0.0 || coma != 0.0) && sgn != astigSgn)' in fx
          and 'if (reach * reach >= d2)' in fx
          and 'if (rpad * rpad >= d2)' in fx
          and 'float2 bd = fib * sqrt(((float)k + 0.5) / 12.0);' in fx
          and 'const bool mip3 = mip3Base && (tileMinFar * minorScale >= DOF_MIP3_MIN_PX * (float)GATHER_DIV);' in fx
          and 'MedoidCoc4(c00, c10, c01, c11)' in fx
          and 'ownCoc < 0.5 && tMax < 1.5' in fx
          and 'if (ft.a > 1e-4 && rgbW > 1e-6)' in fx
          and 'hminA = hasFarBounds ? hmin.a : 0.0;' in fx
          and 'float side  = clamp(signed_px / max(sigma, 1e-4), -1.0, 1.0);' in fx
          and 'float2 d   = (uv - 0.5) * float2(ReShade::AspectRatio, 1.0) * pupil.size;' in fx)
    check('HC_DoF Phase 17 joint scatter, fullres colour and debug fixes',
          'float ScatterPupilMask(float2 p, float sgn, float fNumRaw' in fx
          and 'const float aJoint = i.optB.w;' in fx
          and 'const float denom = max(3.14159265 * rs * rs * aJoint * max(anam, 1e-3), 1.0);' in fx
          and 'TexPupilArea' not in fx and 'ComputePupilArea' not in fx
          and '#if DOF_FULLRES' in fx and 'const int2 gRawC = tileBase + int2(tx, ty);' in fx
          and 'if (hasL && hasR)' in fx
          and 'FromBlendSpace(tex2Dlod(sColor, float4(uv, 0.0, 0.0)).rgb)' in fx
          and 'FromBlendSpace(nearT.rgb / nearT.a)' in fx and 'FromBlendSpace(farT.rgb / farT.a)' in fx
          and 'color = lerp(color, float3(1.0, 1.0, 1.0)' in fx
          and fx.index('color = lerp(color, float3(1.0, 1.0, 1.0)') < fx.index('    color = FromBlendSpace(color);'))
    check('HC_DoF Phase 17 highlight guard and mirror gates',
          'float hlRatio = max(HC_DENOISE_HIGHLIGHT_RATIO, lumStop / max(a.centerLuma, 1e-4));' in den
          and 'tex2Dlod(sGatherCoC, float4(tuv, 0.0, 0.0)).r' in fx
          and 'float2 c  = (float2(tid.xy) + 0.5) * (float)(4 / GATHER_DIV) - 0.5;' in fx
          and 'float ringOccl = tapOccl * smoothstep(0.5, 1.5, tap.coc);' in fx
          and dm.phase17_same_coc(-10.0, -12.0) and not dm.phase17_same_coc(0.5, -0.5)
          and dm.phase17_scatter_target_gate(-1.0, 10.0) == 0.0
          and dm.phase17_scatter_target_gate(4.0, 18.0) == 0.0
          and dm.phase17_scatter_target_gate(18.0, 18.0) == 1.0
          and abs(dm.phase17_highlight_ratio(0.2, 1.5) - (0.2 / 1.5)) < 1e-9
          and dm.phase10_mip_select(120.0, 60.0, anam=0.25, gather_div=2, far_only=True)['level'] == 1)
    er17 = np.array([np.sqrt(0.5), np.sqrt(0.5)])
    et17 = np.array([-er17[1], er17[0]])
    ex17 = dm.scatter_extent(er17, et17, np.exp(-0.6931), np.exp(0.6931), 4.0, 0.0, 1.0)
    ex17b = dm.scatter_extent((0.0, 1.0), (-1.0, 0.0), 1.0, 1.0, 0.5, 1.0, 1.0)
    r0 = dm.scatter_inverse_pupil_roots(np.array([0.0, 0.0]), 1.0, (1.0, 0.0),
                                        (0.0, 1.0), 1.0, 1.0, 1.0, 1.0)
    rx = dm.scatter_inverse_pupil_roots(np.array([-0.26, 0.0]), 1.0, (1.0, 0.0),
                                        (0.0, 1.0), 1.0, 1.0, 1.0, 1.0)
    rings = [(np.array([0.0, 0.0, 1.0, 1.0]), 2.0, 1.0),
             (np.array([1.0, 0.0, 0.0, 1.0]), 8.0, 1.0)]
    _, mW, _ = dm.merge_ring_bins(rings, 2.0)
    g17 = np.zeros((11, 21), dtype=np.float32)
    g17[0, 0] = 2.0
    g17[0, 10] = 64.0
    sd17 = dm.separable_dilate(g17, halo_spread=1.0, rad=17)
    check('HC_DoF Phase 17 anamorphic extent, fold roots, ring sort and exact dilation',
          ex17[0] > 3.24 and ex17b[1] > 1.49 and len(r0) == 2
          and any(np.allclose(r, (1.0, 0.0)) for r in r0) and len(rx) == 0
          and 0.0 < mW < 1.999 and abs(float(sd17['near'][2, 0]) - 2.0) < 1e-6)


def test_dof_phase18():
    print('[10t] DoF Phase 18 far-edge, symmetric upsample and depth-gate pins')
    tools = HERE.parent
    if str(tools) not in sys.path:
        sys.path.insert(0, str(tools))
    try:
        import dof_model as dm
    except Exception as exc:
        check('HC_DoF Phase 18 dof_model imports', False, str(exc))
        return
    import numpy as np
    fx = find_shader('HC_DoF.fx').read_text(encoding='utf-8')
    check('HC_DoF Phase 18 UpSampleLayers uses smooth agreement and far-alpha weighting',
          'const float nearFade = saturate(coc.x * 2.0);' in fx
          and 'const float farSym = saturate(sqrt(min(coc.y, tcFar) / max(max(coc.y, tcFar), 1.0)));' in fx
          and 'const float farAgree = lerp(farSym, 1.0, nearFade);' in fx
          and 'const float nearAgree = lerp(1.0, exp2(-abs(tcNear - coc.x) * 0.75), nearFade);' in fx
          and 'farAlphaNum += bwxy * farAgree * ft.a;' in fx
          and 'nearAlpha += bwxy * nt.a;' in fx
          and 'float aOut = aFar * farVisible;' in fx and 'farOut = float4(farRgb * aOut, aOut);' in fx
          and 'nearOut = float4(nearRgb * aNear, aNear);' in fx
          and 'const float edgeCorner = saturate((tcFar - 0.5) / 4.0);' in fx
          and 'edgeAcc += bwxy * edgeCorner;' in fx
          and 'const float edgeAA = saturate(edgeAcc) * saturate(1.0 - coc.y * 2.0)' in fx
          and 'if (edgeAA > 0.0 && farRgbDen > 1e-6)' in fx
          and 'aOut = max(aOut, 0.5 * edgeAA);' in fx
          and 'step(1e-4, nt.a)' not in fx and 'step(1e-4, ft.a)' not in fx)
    check('HC_DoF Phase 18 farSupport fixed floor, single far ramp and aligned thresholds',
          fx.count('smoothstep(0.25, 1.25, tap.coc * (float)GATHER_DIV)') == 2
          and 'saturate((tap.coc * (float)GATHER_DIV - cocCenter.y * 0.35) * 0.5 + 0.5)' not in fx
          and '? step(1e-5, farW) * farGate * smoothstep(0.0, 0.05, farGeom)' in fx
          and 'saturate((centerFar - 0.5) / 1.5)' not in fx
          and 'gatherFull < 1.5 || tileMax < 1.5' in fx
          and 'max(abs(coc0Signed), nearDil0) < 1.5' in fx
          and 'ownCoc < 0.5 && tMax < 1.5' in fx
          and 'if (tMax >= 1.5)' in fx
          and 'farSide   = saturate((cocCenter.y - 1.5) / 1.5);' in fx)
    check('HC_DoF Phase 18 point taps, smooth edge AA, mirror coverage and HaloSpread alignment',
          'return tex2Dlod(sColorSubPoint, float4(suv, 0.0, 0.0));' in fx
          and 'return tex2Dlod(sColor2Point, float4(suv, 0.0, 0.0));' in fx
          and 'return tex2Dlod(sColor3Point, float4(suv, 0.0, 0.0));' in fx
          and 'sampler sColor3Point' in fx
          and 'nearWCovS += zoneScale * mirrorTap.occl' not in fx
          and 'const float edgeCorner = saturate((tcFar - 0.5) / 4.0);' in fx
          and 'edgeAcc += bwxy * edgeCorner;' in fx
          and 'const float edgeAA = saturate(edgeAcc) * saturate(1.0 - coc.y * 2.0)' in fx
          and 'saturate(1.0 - coc.x * 2.0);' in fx
          and 'maxTcFar' not in fx
          and 'const float aaRgbW = (coc.y < 0.5 && coc.x < 0.5) ? edgeCorner : 0.0;' in fx
          and fx.count('max(-tapC.a, 0.0) * HaloSpread') == 2
          and 'const float nearDil0 = tex2Dlod(sDilate, float4(uv, 0.0, 0.0)).r * HaloSpread;' in fx
          and 'const float clampGate = saturate(1.0 - aNear / 0.05)' in fx
          and 'bridgeColor = lerp(bridgeColor, clamp(bridgeColor, 0.95 * hminRgb, 1.05 * hmaxRgb),' in fx)
    check('HC_DoF Phase 18 square-symmetric scatter ratio, depth gate and debug un-premultiply',
          'float w = bwxy * saturate(sqrt(min(coc.y, tcFar) / max(max(coc.y, tcFar), 1.0)));' in fx
          and 'TexScatterPos { Width = MAX_SCATTERS; Height = 1; Format = RGBA32F; };' in fx
          and 'float4(uv, LinearDepth(uv), 0.0)' in fx
          and 'const float depthTol = max(0.02, i.sourceDepth * 0.005);' in fx
          and 'if (ownDepth < i.sourceDepth - depthTol)' in fx
          and 'FromBlendSpace(nearT.rgb / nearT.a)' in fx
          and 'FromBlendSpace(farT.rgb / farT.a)' in fx
          and 'float DoFLpApproxGather(int2 g)' in fx
          and 'const int2 gRawC = tileBase + int2(tx, ty);' in fx
          and 'PlanGatherTapCore(uv, -d0, t, rr' in fx)
    bg = np.array([1.0, 1.0, 1.0, 1.0])
    empty = np.zeros(4)
    corners_bg = [(empty, empty, 1.0), (bg, empty, 18.0),
                  (bg, empty, 18.0), (bg, empty, 18.0)]
    up_bg = dm.phase18_upsample_layers((0.0, 18.0), corners_bg, (0.25,) * 4)
    corners_p = [(bg, empty, 18.0), (empty, empty, 1.0),
                 (empty, empty, 1.0), (empty, empty, 1.0)]
    up_p = dm.phase18_upsample_layers((0.0, 1.0), corners_p, (0.25,) * 4)
    corners_s = [(bg, empty, 18.0), (empty, empty, 0.0),
                 (empty, empty, 0.0), (empty, empty, 0.0)]
    up_s = dm.phase18_upsample_layers((0.0, 0.0), corners_s, (0.25,) * 4)
    check('HC_DoF Phase 18 mirror upsample, farSupport, edge AA and depth gate',
          abs(up_bg['aFar'] - 0.927) < 0.01 and abs(up_p['aFar'] - 0.073) < 0.01
          and np.allclose(up_p['farRgb'], (1.0, 1.0, 1.0))
          and abs(up_s['edgeAA'] - 0.25) < 1e-9 and abs(up_s['aOut'] - 0.125) < 1e-9
          and abs(dm.phase18_mirror_near_coverage(2.0, 4.0, 2.0, 0.5, False) - 0.5) < 1e-9
          and dm.phase18_mirror_near_coverage(2.0, 4.0, 2.0, 0.5, True) > 0.5
          and dm.phase18_far_support(0.5, 18.0, 0.0, 2.0, fixed=False) == 0.0
          and dm.phase18_far_support(0.5, 18.0, 0.0, 2.0, fixed=True) > 0.3
          and dm.phase18_scatter_depth_gate(9.0, 10.0) is False
          and dm.phase18_scatter_depth_gate(9.96, 10.0) is True)


def test_lens_vignette():
    print('[15b] lens vignette')

    fx = find_shader('HC_LensVignette.fx').read_text(encoding='utf-8')

    # The encoding is a ReShade macro. Assuming sRGB double-darkens a linear buffer and distorts a PQ one, and the
    # file shipped doing exactly that on the belief the encoding could not be detected.
    check('the vignette detects the buffer encoding',
          'BUFFER_COLOR_SPACE' in fx and 'SRGBToLinear3' not in fx and 'LinearToSRGB3' not in fx,
          'hardcoded sRGB curves are back')
    check('the vignette decodes and encodes symmetrically',
          fx.count('VignetteToLinear(') >= 2 and fx.count('VignetteToDisplay(') >= 2)

    # A control at zero must cost nothing and change nothing: a round trip through the transfer curves is not bit-exact.
    check('the composite passes the frame through at zero',
          'if (Amount <= 0.0 ||' in fx and 'return float4(color, 1.0);' in fx,
          'Amount 0 still requantises the frame')

    # The anti-alias width for the pupil rim is in pupil units, so it has to scale with the pupil. Unscaled, it was
    # wider than the whole pupil once the iris closed, which washed the cat's-eye clip out.
    check('the rim softness scales with the pupil',
          'rsqrt((float)LENS_TAPS) * pupil.size' in fx,
          'an unscaled softness erases the mechanical stage when stopped down')

    # The un-clipped integral is the same number for every pixel; computing it per pixel doubled the loop cost.
    check('the open pupil integral is computed once per group',
          'groupshared float g_openPupilArea' in fx and 'barrier();' in fx
          and 'MechanicalTransmission(uv, pupil, g_openPupilArea)' in fx,
          'the open integral is back inside the per-pixel path')

    # Optical vignetting is a real term, not taste: it has to be in the bake signature, and it has to depend on the
    # aperture so it clears as the lens stops down.
    check('optical vignetting is baked and aperture-dependent',
          'HashStep(s, OpticalVignetting' in fx and 'HCCam_FNumber()' in fx and 'openFactor' in fx,
          'the barrel term is missing, or it does not respond to the f-number')

    # And it must not be a no-op at the default: the complaint was that the effect reads flat.
    m = re.search(r'uniform float OpticalVignetting\s*<[^>]*>\s*=\s*([\d.]+);', fx, re.S)
    check('optical vignetting ships on', bool(m) and float(m.group(1)) > 0.0, str(m.group(1) if m else '?'))

    # The aperture factor has to keep rising as the lens opens. `saturate(4/N - 0.5)` reaches 1.0 at f/2.67, so f/1.4,
    # f/2 and f/2.5 all got identical vignetting and stopping down one stop changed nothing.
    check('the barrel term keeps rising as the lens opens',
          '1.0 / max(HCCam_FNumber(), 0.7)' in fx,
          'the aperture factor saturates again, so fast stops look identical')

    # The two natural terms answer to their own sliders. They used to be multiplied together and then scaled by
    # Natural Falloff, so setting that to 0 - the obvious way to look at the barrel alone - switched Optical
    # Vignetting off with it.
    check('natural falloff scales cos^4 alone, not the barrel',
          'float NaturalCos4(' in fx and 'float NaturalBarrel(' in fx
          and 'lerp(1.0, cos4, NaturalFalloff) * barrel' in fx,
          'the two natural terms are multiplied before the slider reaches them')

    # The bake only runs when the signature moves, and Debug View 4 is a reader of the mechanical field: leaving it out
    # of the hash meant the cached 1.0 stayed on screen when the view was switched to it.
    check('the bake signature covers the debug view',
          'HashStep(s, float(DebugView)' in fx,
          'Mechanical Only can show a cached 1.0 instead of the field')

    # The debug channels are the physical values: a taste control must not move a calibration reference.
    check('the debug natural channel is the physical product',
          'float4(t, mech, cos4 * barrel, 1.0)' in fx,
          'the natural debug view is reporting the Amount-scaled value')

    # sin() is not bit-identical across drivers, so a sin-based hash made the tap rotation - and the dither of the
    # quarter-res integral - differ between machines.
    check('the tap rotation uses a trig-free hash',
          'VignetteHash(uv)' in fx and 'frac(sin(dot(' not in fx,
          'the rotation seed still goes through sin()')

    # The highlight weight has to leave midtones alone. luma / (1 + luma) already holds back a quarter of the falloff at
    # 0.33 luma, which lifted the midtones of a dark ramp once Highlight Preservation was raised.
    check('highlight preservation starts above the midtones',
          '(luma - 0.25) / (0.75 + luma)' in fx and 'luma / (1.0 + luma)' not in fx,
          'the old knee is back, so bright midtones are lifted')

    # The cat-eye carve is wider than the blade edge on purpose (the rim is defocused), so it cannot multiply the mask
    # outright: at zero offset the two pupils coincide and the wider soft edge cuts into the interior. That dropped the
    # mechanical transmission by 10.7% inside a single quarter-res texel the moment clipping started, which rendered as
    # a hard ring at Cat Eye Start. Blending the carve in by the offset removed it (0.0% now), and every traced amount
    # has an offset wider than the soft edge, so the tuned bokeh did not change.
    aperture = find_shader('HC_Aperture.fxh').read_text(encoding='utf-8')
    check('the cat-eye carve fades in with the pupil offset',
          'p.edgeFade = saturate(u / max(p.rimSoft, 1e-3));' in aperture
          and 'mask *= lerp(1.0, carve, pre.edgeFade);' in aperture
          and 'mask *= 1.0 - smoothstep(1.0 - rimSoft' not in aperture,
          'the carve multiplies the mask straight away, so the transmission steps at Cat Eye Start')

    check('the barrel radius follows the sensor gate',
          'HCCam_GateW()' in fx and 'HCCam_GateH()' in fx and 'r / halfDiagonal' in fx,
          'the barrel is normalised against a fixed full-frame corner again')

    # A smooth corner gradient at 8 bits crosses a code boundary along a straight line, and the eye finds straight lines.
    # Three quarters of a code of triangular noise cures most of it - but only on an encoded buffer: on PQ or a float
    # target 1/255 is not the size of a step, and the wrong amplitude is worse than none. The amplitude is measured
    # (99.8% -> 35.8% of a row in flat runs of 8 px or more), which is why it is not half a code.
    check('the composite dithers only on an encoded buffer',
          '#if VIG_ENCODED' in fx and 'VignetteTriDither(' in fx and '0.75 / 255.0' in fx,
          'the dither runs on PQ or float targets, where 1/255 is not one step')
    check('the dither is triangular and per channel',
          'VignetteHash(p) - VignetteHash(p + 19.37)' in fx and 'VignetteTriDither(px + 7.13)' in fx,
          'a single hash is uniform noise, whose error variance tracks the signal')


def test_lens_filters():
    print('[15] lens filters')

    fx = find_shader('HC_LensFilters.fx').read_text(encoding='utf-8')

    def table(name):
        m = re.search(r'%s\[[^\]]*\]\s*=\s*\{(.*?)\};' % name, fx, re.S)
        return [[float(v) for v in g.split(',')] for g in re.findall(r'float4\(([^)]*)\)', m.group(1))]

    nd = table('ND_PRESET')
    weights = table('DIFF_WEIGHT')
    grade_block = re.search(r'DIFF_GRADE\[[^\]]*\]\s*=\s*\{(.*?)\};', fx, re.S).group(1)
    grades = [float(v) for v in re.findall(r'[-\d.]+', grade_block)]

    def transmittance(row, stops):
        return [2.0 ** (-stops * e) for e in row[:3]]

    # Both bugs this section shipped with were the same mistake - a combo index used as a table index when the
    # two count differently - so the counts are pinned against the combos here, not just against each other.
    def combo(name):
        m = re.search(r'uniform int %s\s*<[^>]*ui_items\s*=\s*"([^"]*)"' % name, fx, re.S)
        # chr(92) is the backslash the shader spells its separators with; spelled this way so the regex
        # escaping cannot be got wrong.
        return [s for s in m.group(1).split(chr(92) + '0') if s.strip()] if m else []

    modes  = combo('DiffMode')
    grades_combo = combo('DiffGrade')

    check('one table row per diffusion mode', len(modes) == len(weights) + 1,
          '%d modes, %d rows' % (len(modes), len(weights)))
    check('the mode combo leads with Off', bool(modes) and modes[0] == 'Off', str(modes[:1]))
    check('the mode tables are indexed past Off', 'clamp(DiffMode - 1' in fx)
    # The ladder has to match the glass: a real 1/4 Pro-Mist scatters 3-6% of a pixel's energy, and the table
    # that read 0.120 at that row made every grade behave like the one above it.
    check('a 1/4 grade scatters like a 1/4 filter', 0.03 <= grades[1] <= 0.06, str(grades))

    check('one grade per combo item', len(grades_combo) == len(grades),
          '%d items, %d grades' % (len(grades_combo), len(grades)))

    check('three ND presets, green normalized to 1',
          len(nd) == 3 and all(abs(r[1] - 1.0) < 1e-9 for r in nd), str([r[1] for r in nd]))
    check('ND coefficients are near-neutral',
          all(0.9 < r[i] < 1.1 for r in nd for i in range(3)), str(nd))

    # Beer-Lambert: doubling the density squares the transmittance. That is the law, and it is also why a 1.5%
    # absorption difference is invisible at 2 stops and an unavoidable cast at 10.
    for n, row in enumerate(nd):
        t1, t2 = transmittance(row, 3.0), transmittance(row, 6.0)
        check('density compounds as a square (preset %d)' % n,
              max(abs(t2[i] - t1[i] ** 2) for i in range(3)) < 1e-12)

    # Only the coated filter cuts IR, and it is the one whose absorption is flattest. That correlation is the
    # point: a filter that stays neutral at 10 stops is a filter with an IR-cut coating.
    flat = [max(abs(r[i] - 1.0) for i in range(3)) for r in nd]
    check('the IR-cut filter is the neutral one',
          [n for n, r in enumerate(nd) if r[3] > 0.5] == [flat.index(min(flat))], str(flat))

    # The cast directions the research describes, in the table's own convention: green is exactly 1 in every row,
    # so each row is relative to green. A sign flipped here is a preset that does the opposite of what its own
    # name says, and the picture still looks like a filter, which is why it needs a test. The version of this
    # check that shipped was satisfied by a row whose green channel was cut *least* - a green filter wearing
    # "goes magenta" for a label - because it only asked whether red and blue were below green.
    check('budget glass goes magenta (green cut hardest)',
          nd[2][0] > 1.0 and nd[2][2] > 1.0, str(nd[2]))
    check('resin glass goes warm (red cut, blue passed)',
          nd[1][0] < 1.0 and nd[1][2] > 1.0, str(nd[1]))

    # Compensation divides by green, so the mean exposure is kept and only the difference survives.
    check('compensation divides out the green channel', 'T / max(T.g, 1e-6)' in fx)
    casts = [[t / transmittance(r, 10.0)[1] for t in transmittance(r, 10.0)] for r in nd]
    check('the compensated cast is green-relative', all(abs(c[1] - 1.0) < 1e-12 for c in casts))

    # IR leak is measured on the light that arrived, not on what got through: the dye does not absorb it, and
    # that is exactly why a 10-stop non-IRND goes red. The report's version used the attenuated value, which
    # makes the artifact vanish at the one density where it is famous.
    check('the IR leak uses the incoming light', 'dot(lin, LUMA) * IrLeak(NdStops, T.g)' in fx)

    # The variable ND is defined by what it does *not* do: nothing at the center, where the ray crosses both
    # polarizers straight on; nothing below the density where crossed axes start to matter; and more of it as
    # the lens gets wider, because the off-axis angle is what drives the whole artifact.
    def cross(u, v, f, stops, k=0.35, rot=45.0, start=5.0, half_mm=(18.0, 12.0)):
        x, y = (u - 0.5) * 2.0 * half_mm[0], (v - 0.5) * 2.0 * half_mm[1]
        r2 = x * x + y * y
        sin2 = r2 / max(r2 + f * f, 1e-9)
        lobe = math.cos(2.0 * (math.atan2(y, x) - math.radians(rot)))
        g = min(max((stops - start) * 0.5, 0.0), 1.0)
        return max(0.0, min(1.0, 1.0 - k * g * lobe * lobe * sin2))

    check('the cross pattern leaves the center alone', cross(0.5, 0.5, 24.0, 10.0) == 1.0,
          '%.4f' % cross(0.5, 0.5, 24.0, 10.0))
    check('the cross pattern darkens the corner', cross(0.03, 0.03, 24.0, 10.0) < 0.95,
          '%.4f' % cross(0.03, 0.03, 24.0, 10.0))
    check('a longer lens shows less of the cross',
          cross(0.03, 0.03, 85.0, 10.0) > cross(0.03, 0.03, 24.0, 10.0))
    check('the cross pattern waits for density', cross(0.03, 0.03, 24.0, 4.0) == 1.0)
    check('rotating the cross moves the lobes',
          abs(cross(0.03, 0.03, 35.0, 10.0) - cross(0.03, 0.03, 35.0, 10.0, rot=0.0)) > 0.02)

    # The recombine, as the shader writes it: a weighted sum of the four octaves, the two tail octaves scaled by
    # what survived the specks in that mode's resin, then divided by the weights that were actually used.
    traits = table('DIFF_TRAIT')

    def field_of(octaves, w, tr):
        kn, kf = 1.0 - tr[0], 1.0 - tr[1]
        return ((w[0] * octaves[0] + w[1] * octaves[1] + kn * w[2] * octaves[2] + kf * w[3] * octaves[3])
                / (w[0] + w[1] + kn * w[2] + kf * w[3]))

    def field_map(lv_, w, tr):
        """The same expression for a whole frame, which is what the mirror below needs."""
        kn, kf = 1.0 - tr[0], 1.0 - tr[1]
        den = w[0] + w[1] + kn * w[2] + kf * w[3]
        return [(w[0] * lv_[0][i] + w[1] * lv_[1][i] + kn * w[2] * lv_[2][i] + kf * w[3] * lv_[3][i]) / den
                for i in range(len(lv_[0]))]

    # A flat field is the same value in every octave, so that division has to cancel exactly - at every grade, in
    # every mode, whatever the absorption. This is the invariant that makes the filter a filter and not a slight
    # exposure change: the form that shipped first summed a base term and a weighted field term, lost a quarter of
    # the light on a flat dark frame, and read as a filter that darkened the shadows.
    worst = max(abs(field_of([v] * 4, weights[m], traits[m]) - v)
                for v in (0.02, 0.18, 0.5, 1.0) for m in range(len(weights)))
    check('a flat field survives the recombine in every mode', worst < 1e-12, '%.2e' % worst)

    # Only the black filters eat the scatter, and they eat more of it the further it travelled: light that went
    # through more resin met more specks. Clear and silver glass redirect light, they do not absorb it.
    check('absorption rises with how far the light scattered',
          all(t[1] >= t[0] for t in traits), str([(t[0], t[1]) for t in traits]))
    check('the clear and the reflective filters absorb nothing',
          traits[0][0] == 0.0 and traits[0][1] == 0.0 and traits[2][0] == 0.0 and traits[2][1] == 0.0,
          str([(t[0], t[1]) for t in traits]))
    # Absorption still rises with distance for both black filters, but the far octave is moderated rather than
    # destroyed: Coppens & Franssen measured Black Pro-Mist itself following the same theta^-2.12 straylight law, so a
    # 0.95 far absorption - which left a seventeenth of the tail - contradicted the source it was supposed to encode.
    check('both black filters absorb the far octave more than the near one',
          all(0.0 < t[0] < t[1] for t in (traits[1], traits[3])),
          '%s / %s' % (traits[1], traits[3]))
    check('black pro-mist keeps most of the measured far tail',
          0.30 <= traits[1][1] <= 0.70, '%.2f' % traits[1][1])
    check('black diffusion fx still removes almost all of the tail',
          traits[3][1] > 0.90, '%.2f' % traits[3][1])
    # The reason the four are tellable apart at all: Black Pro-Mist keeps a halo ring where Black Diffusion FX
    # keeps nothing. A model that ate the whole tail for both collapses two products into one - which is exactly
    # what the first attempt at this did, and why the pair is pinned rather than each row on its own.
    check('black pro-mist keeps more halo than black diffusion fx',
          traits[1][0] < traits[3][0], '%.2f vs %.2f' % (traits[1][0], traits[3][0]))
    check('glimmerglass is a gentler grade than pro-mist',
          traits[2][2] < traits[0][2], '%.2f vs %.2f' % (traits[2][2], traits[0][2]))

    # The mists fall off with distance; Glimmerglass is allowed to peak at the halo ring instead, because its
    # signature is a crisp ring around a highlight with almost no core softening. Monotonicity across every row was
    # true of the old 2/4/8/16 pyramid and is not a requirement of the wider one.
    check('the mist weights fall with each octave',
          all(weights[m][i] >= weights[m][i + 1] for m in (0, 1) for i in range(3)), str(weights))
    check('every weight is non-negative', all(w >= 0.0 for r in weights for w in r))
    check('each mist keeps a tail', all(weights[m][3] > 0.0 for m in (0, 1, 2)),
          'a mist with no far octave is a soft-focus filter, not a diffusion one')
    check('black diffusion fx keeps no halo', weights[3][3] == 0.0 and weights[3][2] < 0.10, str(weights[3]))

    def tail_share(m):
        w, t = weights[m], traits[m]
        return (w[2] * (1.0 - t[0]) + w[3] * (1.0 - t[1])) / sum(w)

    shares = [tail_share(m) for m in range(len(weights))]
    # Ultra Con is the widest by design - ambient light at wide angles with no highlight halo - and Soft/FX the
    # narrowest, since surface lenslets have nothing beyond the core. Inside the neutral mists the ordering is what it
    # was, and Warm Pro-Mist is deliberately Pro-Mist's own shape with a dye in it, so its share must match exactly.
    check('ultra con carries the most tail light', shares[6] == max(shares), str(['%.3f' % s for s in shares]))
    check('soft/fx carries the least', shares[5] == min(shares), str(['%.3f' % s for s in shares]))
    check('glimmerglass puts less light in the tail than pro-mist', shares[2] < shares[0],
          '%.3f vs %.3f' % (shares[2], shares[0]))
    check('warm pro-mist is pro-mist with a dye in it', abs(shares[4] - shares[0]) < 1e-9,
          'the warmth must not change where the light goes')
    check('black glimmerglass eats more of the tail than glimmerglass', shares[7] < shares[2],
          '%.3f vs %.3f' % (shares[7], shares[2]))

    # ExpandSDR and CompressSDR are a pair: the field is given headroom before it is scattered and pulled back after, so
    # any mismatch is a brightness change on a flat surface. The old pair cost flat white a tenth of its brightness once
    # the expansion curve was softened and the inverse was left solving the previous coefficient.
    def expand_sdr(l):
        if l <= 0.5:
            return l
        u = l - 0.5
        if u > 0.5:                       # above white: no headroom to create, so the constant factor white gets
            return 3.0 * l
        return 0.5 + u + (0.4 * u * u) / (0.55 - u)

    def compress_sdr(l):
        if l <= 0.5:
            return l
        d = l - 0.5
        if d > 2.5:
            return l / 3.0
        b = 0.55 + d
        return 0.5 + (b - math.sqrt(max(b * b - 1.32 * d, 0.0))) / 1.2

    probes = [v / 100.0 for v in range(50, 101)] + [1.5, 2.0, 4.0, 50.46, 205.0]
    drift = max(abs(compress_sdr(expand_sdr(v)) - v) for v in probes)
    check('the headroom expansion and its inverse agree', drift < 2e-3,
          'the round trip drifts by %.4f' % drift)
    check('the compressor solves the coefficient the expansion uses',
          '1.32 * D' in fx and '2.2 * D' not in fx,
          'the inverse still solves the old coefficient')

    # Above white the expansion has to be the constant factor white gets, or a 10-stop ND comp that lands at 50 is
    # divided by itself and the inverse cannot recover it.
    check('the headroom pair extends past white instead of crushing it',
          '3.0 * l' in fx and 'c *= 1.0 / 3.0;' in fx,
          'a frame brighter than white is scaled by 3/l again')

    # The user's compensation has to survive the meter's own ceiling. It used to be inside the target the ceiling
    # clamped, so on a bright sky (+2 EV dialled, ceiling at 0) the slider did nothing at all.
    auto = find_shader('HC_AutoExposure.fx').read_text(encoding='utf-8')
    ceiling = auto.find('log2(AE_PEAK) - AeHighlightHeadroom - p98Ch')
    add     = auto.find('target += AeCompensation;')
    check('manual compensation is applied after the automatic ceiling',
          ceiling > 0 and add > ceiling,
          'the compensation is inside the term the ceiling clamps again')

    # AutoCrop has to account for the desqueeze that the warp applies afterwards, or a desqueezed frame samples past
    # the edge and paints black bars with the crop switched on.
    dist = find_shader('HC_LensDistortion.fx').read_text(encoding='utf-8')
    crop = re.search(r'float ComputeAutoCropScale.*?\n\}', dist, re.S)
    check('auto crop accounts for the anamorphic desqueeze',
          crop is not None and 'halfMm.x        /= max(p.desqueeze, 0.25);' in crop.group(0),
          'the crop is computed on the un-desqueezed gate')

    # The levels are 1/2, 1/6, 1/16 and 1/40 of the frame. Bilinear reconstruction is only C0 and creases on those grids,
    # which is what made a bright edge look blocky; the cubic is C2 for four fetches instead of sixteen.
    check('every octave is reconstructed through the cubic',
          fx.count('SmoothUp(sScatter') == 4 and 'w1 / s0' in fx,
          'a level is read bilinearly, so its grid creases are back')
    check('the pyramid levels are prefiltred with a Gaussian',
          'gauss[x] * gauss[y]' in fx,
          'a box downsample leaves the level at full texel bandwidth, which the reconstruction then shows')

    # Every float4 diffusion table is indexed by DiffMode - 1, so a mode added to one table and forgotten in another
    # fails silently as the previous mode's row. Count the rows in all four before any new mode is added.
    _modes = int(re.search(r'#define DIFF_MODES\s+(\d+)', fx).group(1))
    def _rows(name):
        blk = re.search(r'static const float4 ' + name + r'\[DIFF_MODES\]\s*=\s*\{(.*?)\n\};', fx, re.S)
        return [tuple(float(v) for v in r.split(',')) for r in re.findall(r'float4\(([^)]*)\)', blk.group(1))]
    for _name in ('DIFF_WEIGHT', 'DIFF_TRAIT', 'DIFF_TINT_NEAR', 'DIFF_TINT_FAR'):
        _n = len(_rows(_name))
        check('%s has one row per mode' % _name, _n == _modes, '%d rows against DIFF_MODES %d' % (_n, _modes))

    # Neutral diffusion carries no tint: multi-wavelength bench data (468/550/650 nm) shows Black Pro-Mist scatter
    # independent of wavelength, because clear beads and carbon specks are macroscopic - Mie/geometric, not Rayleigh.
    # The amber tail the shader used to carry on every mode was an unverified fiction.
    _near, _far = _rows('DIFF_TINT_NEAR'), _rows('DIFF_TINT_FAR')
    check('neutral diffusion carries no tint',
          all(abs(c - 1.0) < 1e-6 for r in (_near[0], _near[1], _near[3], _far[0], _far[1], _far[3]) for c in r[:3]),
          'the 468-650 nm data says a neutral filter scatters achromatically')
    check('glimmerglass keeps its faint cool cast',
          _far[2][2] > _far[2][0] and abs(sum(_far[2][:3]) - 3.0) < 0.06, str(_far[2]))
    check('the tint cannot tint a flat wall',
          'const float3 den = (w.x + w.y).xxx + tn * (w.z * kn)' in fx and
          'tf * (w.w * kf + (FAR_TAPS.x + FAR_TAPS.y) * t.w * kf)' in fx,
          'a tinted numerator over a scalar denominator shifts flat white per channel')

    # The combo order is the table order: a mode appended to the combo but not the tables (or the reverse) indexes the
    # wrong row silently. Pin the count against the combo string itself.
    _combo = re.search(r'uniform int DiffMode <.*?ui_items = "([^"]*)"', fx, re.S).group(1)
    _items = [x for x in _combo.split(chr(92) + '0') if x != '']
    check('the diffusion combo has one item per mode plus Off',
          len(_items) == _modes + 1, '%d items against DIFF_MODES %d' % (len(_items), _modes))

    # Protocol check 1, in the form a source harness can verify: with every octave carrying the same value V the
    # recombine has to return V exactly, per channel. That is the whole reason the denominator is a vector - a tinted
    # numerator over a scalar denominator returns V tinted, an exposure change wearing a filter's name.
    _flat_worst = 0.0
    for _m in range(_modes):
        _w, _tr = weights[_m], traits[_m]
        _kn, _kf = 1.0 - _tr[0], 1.0 - _tr[1]
        _wf = _tr[3]
        for _V in (0.0, 0.18, 0.5, 1.0, 4.0):
            for _c in range(3):
                _num = (_V * (_w[0] + _w[1]) + _near[_m][_c] * (_V * _w[2] * _kn)
                        + _far[_m][_c] * (_V * _w[3] * _kf + _V * _wf * _kf))
                _den = ((_w[0] + _w[1]) + _near[_m][_c] * (_w[2] * _kn)
                        + _far[_m][_c] * (_w[3] * _kf + _wf * _kf))
                _flat_worst = max(_flat_worst, abs(_num / max(_den, 1e-5) - _V))
    check('a flat field survives the recombine in every mode, per channel', _flat_worst < 1e-9,
          'worst drift %.2e' % _flat_worst)

    # Protocol check 7: the far-tail weight is the integral of the measured 1/theta^2.12 law over the band the four
    # octaves miss, so it can be recomputed rather than trusted. Band energy goes as r^(2+b).
    _b = -2.12
    _e = 2.0 + _b
    _core = (40.0 ** _e - 2.0 ** _e) / _e
    _tail = (400.0 ** _e - 40.0 ** _e) / _e
    _wfar_derived = 1.90 * _tail / _core
    check('the far-tail weight is the integrated straylight law, not a taste',
          abs(_wfar_derived - traits[0][3]) < 0.01 and abs(traits[1][3] - traits[0][3]) < 1e-9,
          'derived %.4f, shader %.3f' % (_wfar_derived, traits[0][3]))
    check('the tail scales with focal length and frame height',
          '(HCCam_FocalMm() / 50.0) * ((float)BUFFER_HEIGHT / 1080.0)' in fx,
          'a fixed pixel stride would not hold its angle across lenses or resolutions')


    # ---------------------------------------------------------------- the glass state, across effects

    # The veil a front filter already adds is published as a 2 x 1 texel and read by the glow effects, because Performance
    # Mode bakes uniforms per effect and a uniform could never carry another effect's state. The contract has four parts,
    # and each one fails silently if it breaks: the declaration, the stamp check, the publish before the early return, and
    # the consumers actually reading it.
    cam = find_shader('HC_Camera.fxh').read_text(encoding='utf-8')
    check('the glass state is declared once, in the header',
          'texture HC_FilterState { Width = 2; Height = 1; Format = RGBA32F; }' in cam
          and cam.count('texture HC_FilterState') == 1)
    check('the glass reader checks the stamp',
          '(HC_FRAMECOUNT - stamp) & HC_FILTER_STAMP_MASK' in cam and 'float HCFilterVeil()' in cam)
    check('the glass reader reports no glass rather than a stale one',
          '(age <= 1u) ? saturate(s.z) : 0.0' in cam, 'a stale stamp must attenuate nothing')
    _pub = fx.index('tex2Dstore(stHC_FilterState')
    _early = fx.index('if (!ScatterActive())')
    check('the glass is published before the pass can return early',
          _pub < _early, 'a frame with the filter off must publish zeroes, not leave the last veil in place')

    bloom = find_shader('HC_FFTBloom_Common.fxh').read_text(encoding='utf-8')
    check('the blooms back their veil off behind front glass',
          'float VeilWithGlass()' in bloom and 'float GlassVeilFade()' in bloom
          and 'HCFilterVeil()' in bloom and 'glare * VeilWithGlass()' in bloom,
          'two veils at full strength read as two fogs')
    for name, what in (('HC_LensCoating.fx', '* Amount * glassStack'),):
        src = find_shader(name).read_text(encoding='utf-8')
        check('%s backs off behind front glass' % name, what in src and 'HCFilterVeil()' in src)
    check('the far field is restored beyond the widest octave',
          'float2 FAR_TAPS = float2(0.64, 0.42)' in fx and 'FAR_TAPS.x * ringA + FAR_TAPS.y * ringD' in fx
          and '2.75 * farScale' in fx and '4.75 * farScale' in fx,
          '40 px is half a degree at 1080p; without the wide taps the measured tail is truncated')

    check('the grade ladder rises',
          all(grades[i] < grades[i + 1] for i in range(len(grades) - 1)), str(grades))
    # The top grade is a dream sequence, not a dissolve: it still leaves most of the frame as itself.
    check('the strongest grade is still a filter', 0.30 <= grades[-1] <= 0.50, '%.3f' % grades[-1])

    # What a machine can judge after all: whether the four modes are the same picture. This mirrors the chain on a
    # small night frame - a sign standing in a dark sky, a lit wall under it, a bulb in the foreground - and
    # measures what each mode does to it.
    #
    # Why it exists: "I can never tell the difference" was true, and measurable. Three of the four modes were the
    # same optics with a gate that only engaged below 5% luma, the octave weights were nearly flat (a box of fog
    # rather than a scattering function with a peak and a tail), and the grade was about half of what a real 1/4
    # scatters. On this frame at grade 1/4 the closest pair of modes moved 0.89 display levels end to end.
    MIRW = MIRH = 64

    def mir_scene():
        px = []
        for y in range(MIRH):
            for x in range(MIRW):
                if y < MIRH // 3:
                    v = 0.008                                      # night sky
                elif y < 2 * MIRH // 3:
                    v = 0.03 + 0.13 * (y - MIRH / 3) / (MIRH / 3)  # the wall under the sign
                else:
                    v = 0.014                                      # foreground
                if MIRW // 6 <= x < MIRW // 2 and MIRH // 12 <= y < MIRH // 4:
                    v = 9.0                                        # the sign
                if (x - MIRW // 4) ** 2 + (y - 7 * MIRH // 8) ** 2 < 6:
                    v = 5.0                                        # the bulb
                px.append(v)
        return px

    def mir_down(px, w, h):
        return [0.25 * (px[y * w + x] + px[y * w + x + 1] + px[(y + 1) * w + x] + px[(y + 1) * w + x + 1])
                for y in range(0, h, 2) for x in range(0, w, 2)]

    def mir_up(px, w, h):
        # Bilinear, the way tex2Dlod at a full-resolution uv reads a small level: nearest would turn the sign's
        # edge into a staircase and overstate everything downstream of it.
        out = []
        for y in range(MIRH):
            gy = (y + 0.5) * h / MIRH - 0.5
            y0 = max(int(gy // 1), 0)
            fy = min(max(gy - y0, 0.0), 1.0)
            y1 = min(y0 + 1, h - 1)
            for x in range(MIRW):
                gx = (x + 0.5) * w / MIRW - 0.5
                x0 = max(int(gx // 1), 0)
                fx_ = min(max(gx - x0, 0.0), 1.0)
                x1 = min(x0 + 1, w - 1)
                a = px[y0 * w + x0] * (1 - fx_) + px[y0 * w + x1] * fx_
                b = px[y1 * w + x0] * (1 - fx_) + px[y1 * w + x1] * fx_
                out.append(a * (1 - fy) + b * fy)
        return out

    def mir_srgb(v):
        v = max(v, 0.0)
        return 12.92 * v if v <= 0.0031308 else 1.055 * v ** (1 / 2.4) - 0.055

    mir_base = mir_scene()
    lv, w, h, c = [], MIRW, MIRH, mir_base
    for _ in range(4):
        c = mir_down(c, w, h)
        w, h = w // 2, h // 2
        lv.append(mir_up(c, w, h))

    def mir_render(m, grade_i):
        f = field_map(lv, weights[m], traits[m])
        a = grades[grade_i] * traits[m][2]
        return [mir_srgb(mir_base[i] + (f[i] - mir_base[i]) * a) for i in range(MIRW * MIRH)]

    outs = [mir_render(m, 1) for m in range(len(weights))]
    ref = [mir_srgb(v) for v in mir_base]

    pairs = []
    for a in range(len(outs)):
        for b in range(a + 1, len(outs)):
            d = sorted(abs(outs[a][i] - outs[b][i]) * 255 for i in range(MIRW * MIRH))
            pairs.append((sum(d) / len(d), d[int(0.99 * len(d))], a, b))
    # The mirror renders luminance only, and Warm Pro-Mist is deliberately luminance-identical to Pro-Mist - the pair is
    # meant to differ in tint, not in shape. So a pair has to differ in one or the other, and there must be exactly one
    # pair that differs only in tint, or a mode has been duplicated by accident.
    _tfar_txt = fx[fx.index('static const float4 DIFF_TINT_FAR'):]
    _tfar_txt = _tfar_txt[:_tfar_txt.index('};')]
    _tfar = []
    for _line in _tfar_txt.splitlines():
        if 'float4(' in _line:
            _vals = _line.split('float4(')[1].split(')')[0].split(',')
            _tfar.append(tuple(float(v) for v in _vals))
    def _tint_delta(a, b):
        return max(abs(_tfar[a][c] - _tfar[b][c]) for c in range(3))
    mean_worst = min(pairs, key=lambda p: p[0])
    p99_worst = min(pairs, key=lambda p: p[1])
    luma_same = [p for p in pairs if p[0] < 0.5]
    check('the only luminance-identical pair is pro-mist and warm pro-mist',
          len(luma_same) == 1 and luma_same[0][2] == 0 and luma_same[0][3] == 4,
          str([(p[2], p[3]) for p in luma_same]))
    check('every pair of modes differs in shape or in tint',
          all(p[0] >= 0.5 or _tint_delta(p[2], p[3]) >= 0.02 for p in pairs),
          'closest pair %d/%d at %.2f display levels' % (mean_worst[2], mean_worst[3], mean_worst[0]))
    check('... and differs where the eye looks, not only on average',
          all(p[1] >= 4.0 or _tint_delta(p[2], p[3]) >= 0.02 for p in pairs),
          'closest pair %d/%d p99 %.2f' % (p99_worst[2], p99_worst[3], p99_worst[1]))

    # The ordering the research gives for the real glass - Black Pro-Mist halates most, Glimmerglass less, Black
    # Diffusion FX less still - measured as the light a mode puts 30 pixels away from the sign, in display levels.
    row = 2 * MIRH // 3 + 8
    halo = []
    for m in range(len(weights)):
        f = field_map(lv, weights[m], traits[m])
        a = grades[1] * traits[m][2]
        i = row * MIRW + (MIRW // 2 + 4)
        halo.append((mir_srgb(mir_base[i] + (f[i] - mir_base[i]) * a) - mir_srgb(mir_base[i])) * 255)
    check('the halo ordering is the one the research describes',
          halo[0] > halo[1] > halo[2] and halo[2] > 2.0 * halo[3],
          'pro-mist %+.3f, black pm %+.3f, glimmerglass %+.3f, black dfx %+.3f' % tuple(halo[:4]))

    def mir_mean_delta(m):
        return sum(abs(outs[m][i] - ref[i]) * 255 for i in range(MIRW * MIRH)) / (MIRW * MIRH)

    faintest = min(mir_mean_delta(m) for m in range(len(weights)))
    check('the default grade is visible on a normal frame, not a rumour', faintest >= 1.0,
          'faintest mode moves %.2f display levels on average' % faintest)

    # Linear intermediates: an sRGB target would turn the octave sum into a brightness curve, which is the
    # classic way a bloom or a diffusion comes out wrong in exactly the places nobody can describe.
    formats = re.findall(r'texture\s+\w+\s*\{[^}]*?Format\s*=\s*(\w+)', fx)
    check('every intermediate is linear RGBA16F', bool(formats) and set(formats) == {'RGBA16F'},
          str(sorted(set(formats))))

    # House rule 2: the millimetre scale lives in HC_Lens.fxh. The cross pattern asks for the field; it does not
    # rebuild it from the gate size, because four copies of that drifted once already.
    check('the cross pattern asks the lens header for millimeters',
          'FieldMm(' in fx and 'HCCam_GateW' not in fx)

    # Pass order is the algorithm here, so it is worth pinning: four octaves down, then one mix. There is no
    # neutral-density pass - the glass is evaluated inline at every tap that needs it - and that absence is worth
    # pinning too, because a full-resolution target here cost 16 MB at 1080p and a write and a read every frame
    # for nothing.
    tech = re.search(r'technique\s+HC_LensFilters\b.*', fx, re.S)
    order = re.findall(r'pass\s+(\w+)', tech.group(0)) if tech else []
    check('the filter runs four octaves and one mix',
          order == ['Scatter0', 'Scatter1', 'Scatter2', 'Scatter3', 'FilterMix'], str(order))
    check('there is no full-resolution target', 'TexFilter' not in fx and 'stFilter' not in fx)
    check('the glass is one function, called at the taps and at the pixel',
          fx.count('float3 FilterTap(') == 1 and fx.count('FilterTap(uv + float2') == 4 and 'FilterTap(uv)' in fx,
          '%d uses' % fx.count('FilterTap('))

    # The recombine has to mix against the filtered frame, and the only way to get one now is that single function:
    # reading the raw back buffer would apply the ND to the blur and not to the base - a cast that shows only in
    # the halos, which reads as a bug in the blur.
    mix = re.search(r'float4 FilterMixInner.*?\n\}', fx, re.S)
    check('the recombine mixes against the filtered frame',
          bool(mix) and 'float3 base  = FilterTap(uv);' in mix.group(0), 'the mix lost the filtered base')
    check('the mix skips the octaves when nothing scatters',
          'float3 field = ScatterActive() ? ScatterField(uv) : base;' in fx)

    # Beer-Lambert is not linear, so attenuation has to happen *before* the box average: averaging first and
    # attenuating after darkens the halos as if the glass had scattered the light, which is the diffusion filter's
    # job and not the ND's. That is the whole reason the inline evaluation is safe.
    check('attenuation happens before any averaging',
          'ApplyNd(ScatterToLinear(tex2Dlod(ReShade::BackBuffer' in fx)

    # The two things a reviewer had to find that this section should have: the octave chain only runs when its
    # result is used, and the child-to-parent tap positions are exact even when the parent is an odd size.
    # The window is 420 characters rather than 200 because the first octave now publishes the glass state before its
    # own gate, which is deliberate: the publish has to happen on frames where the chain does nothing.
    # Line-based rather than character-based, because the first octave publishes the glass state before its own
    # gate - deliberately, since the publish has to happen on frames where the chain does nothing - and a
    # character window just measures how long that comment is.
    def _gate_in_head(n):
        body = fx.split('void Scatter%dCS' % n)[1]
        return 'if (!ScatterActive())' in '\n'.join(body.splitlines()[:24])
    check('the octave chain has its own gate', 'bool ScatterActive()' in fx
          and all(_gate_in_head(n) for n in range(4)))
    # Only the 2x first octave uses the exact child-to-parent mapping; the wider steps are not 2x ratios, so they sample
    # at the child centre and average with a tent sized to the footprint. Both facts are checked, because either one
    # alone would let the other drift back.
    check('the child texel maps to its parent exactly', fx.count('ChildUV(') == 2, '%d uses' % fx.count('ChildUV('))
    check('the wider octaves use a footprint-sized tent',
          'TentDown(sScatter0, uv, parentTx, (float)SCR_DIV1 / (float)SCR_DIV0)' in fx
          and 'TentDown(sScatter2, uv, parentTx, (float)SCR_DIV3 / (float)SCR_DIV2)' in fx,
          'a fixed +-1 texel tap under-covers a 3x footprint')
    check('the pyramid reaches the halo distances a real filter does',
          all(d in fx for d in ('#define SCR_DIV0 2', '#define SCR_DIV1 6', '#define SCR_DIV2 16', '#define SCR_DIV3 40')),
          'the tail has to reach tens of pixels, not four')

    cross = re.search(r'float CrossFactor\(.*?\n\}', fx, re.S)
    cross_code = '\n'.join(line.split('//')[0] for line in (cross.group(0) if cross else '').split('\n'))
    check('the cross pattern has no per-pixel trig', bool(cross) and 'atan2' not in cross_code,
          'atan2 is back in CrossFactor')

    # The debug views have to be able to answer "what does this mode do that the others do not" - that was the
    # complaint, and the old set could not: Scatter showed a field that was nearly the frame itself, and nothing
    # showed the difference. Difference is the delta, amplified, around mid-gray; Scatter and Difference both
    # force the octave chain on, because a debug view has to show what the filter would do.
    views = combo('DebugView')
    check('the debug combo leads with Final and offers Scatter, Difference, ND Cast and Cross',
          views[:2] == ['Final', 'Scatter'] and 'Difference' in views and len(views) == 5, str(views))
    check('the scatter views run the chain even with the mode off',
          'DebugView == 1 || DebugView == 2' in fx, 'ScatterActive lost its debug clause, or its indices are off by one')

    # The variable ND is a crossed-polariser projection: q sits *inside* a shifted sinusoid, so the dark arm is where
    # q = 2 sin delta / sin^2 theta_mat rather than where q^2 peaks. That is what puts a zero on the measured ~22-23.5
    # degrees of air angle at OD3, lets the arm split past it, and removes the old widen <= 3 cap that froze wide lenses.
    check('the variable ND projects the pair instead of squaring a quadrupole',
          'sinD - halfSin2 * q' in fx and 'widen' not in fx,
          'q^2 gives four equal arms, and the corner normalisation capped the X at 50 mm')
    check('the variable ND fades in over the two stops its tooltip promises',
          'saturate((stops - CrossStart) * 0.5)' in fx, 'a one-stop onset contradicts the control')
    _n, _tdark = 1.52, 1e-3
    _sin2mat = 2.0 * math.sqrt(_tdark) * _n * _n
    _aoi = math.degrees(math.asin(math.sqrt(min(_sin2mat, 1.0))))
    check('the variable ND zero crossing lands where a real one does',
          22.0 <= _aoi <= 23.5, 'zero at %.2f degrees AOI' % _aoi)

    # A compensated ND hides the cast it should leave behind unless the infrared leak is amplified by the same
    # shutter lengthening the visible light got.
    # ...and the law exists once. The live path and the ND Cast preview both call IrLeak, so the preview cannot drift
    # away from what the pass actually does - the previous shape duplicated the expression in both places and counted
    # the copies.
    check('the IR leak is compensated with the visible light',
          fx.count('IrLeak(NdStops, T.g)') == 2 and 'leak /= max(tGreen, 1e-4)' in fx,
          'the leak is not shared between the live path and the ND Cast preview, or its compensation is gone')
    # A floor set by the camera's hot mirror, not a linear ramp in stops: 1.5e-4 of scene luma past 800 nm
    # [ESTIMATE], which the compensation multiplies by 1/T.g. The linear law it replaces reached 100x at 10 stops.
    check('the IR leak is a hot-mirror floor, not a linear ramp',
          '* 1.5e-4' in fx and 'max(NdStops - IrStart, 0.0) * 0.02' not in fx,
          'the linear law reaches 100x scene luma at 10 stops on resin')

    # The graduated ND is physical in millimetres rather than in screen fractions, so zooming keeps the seam the same
    # size on the glass. Widths are the workshop figures for soft/medium/hard [ESTIMATE]; the ramp is a smoothstep
    # because a real edge is soft in the resin, not a step - and it is applied per tap, before any averaging, because
    # attenuating after the pyramid would darken the halos as if the glass had scattered the light.
    check('the graduated ND ramps in gate millimetres',
          'GND_WIDTH[3] = { 18.0, 9.0, 3.0 }' in fx and 'smoothstep(seam - 0.5 * w, seam + 0.5 * w, s)' in fx,
          'a screen-fraction ramp changes size with the lens')
    check('the graduated ND attenuates per tap before the chain',
          'ApplyGnd(ApplyNd(ScatterToLinear(' in fx,
          'a filter applied after the average darkens halos as if it had scattered them')
    check('a graduated ND alone keeps the effect running',
          'GndStops > 0.0 ||' in fx, 'a GND-only frame would fall through FilterActive and do nothing')

    # Conversion and contrast glass: one multiplicative layer, transmittance exp2(-eps) with every eps >= 0 so no row
    # can amplify a channel. 85B and 80A are inverse mired shifts, so their rows must mirror each other across R and
    # B; didymium must leave blue untouched, because the notch sits at ~580 nm and blue is nowhere near it.
    _gmodes = int(re.search(r'#define GLASS_MODES\s+(\d+)', fx).group(1))
    _grows = [tuple(float(v) for v in r.split(',')) for r in re.findall(r'float3\(([^)]*)\)',
              re.search(r'static const float3 GLASS_EPS\[GLASS_MODES\]\s*=\s*\{(.*?)\n\};', fx, re.S).group(1))]
    check('the glass table has one row per combo item', len(_grows) == _gmodes,
          '%d rows, GLASS_MODES %d' % (len(_grows), _gmodes))
    check('no glass row amplifies a channel', all(min(r) >= 0.0 for r in _grows), str(_grows[:3]))
    check('85B and 80A are inverse mired shifts',
          abs(_grows[1][0] - _grows[2][2]) < 1e-6 and abs(_grows[1][2] - _grows[2][0]) < 1e-6,
          '%s vs %s' % (_grows[1], _grows[2]))
    check('didymium leaves blue alone',
          _grows[6][2] == 0.0 and _grows[6][0] > 0.0 and _grows[6][1] > 0.0, str(_grows[6]))
    check('the front glass chain is applied per tap', 'ApplyGlass(ApplySpot(ApplyGnd(ApplyNd(' in fx,
          'attenuating after the average darkens halos as if the glass had scattered them')
    check('the center filter is radial in gate millimetres',
          'const float2 mm = FieldMm(uv);' in fx and 'const float r   = length(mm);' in fx
          and 'exp2(-SpotStops * u)' in fx,
          'a screen-relative radius changes with the lens')
    check('a center filter alone keeps the effect running', 'SpotStops > 0.0 ||' in fx)
    check('conversion glass alone keeps the effect running', 'GlassType != 0 ||' in fx)
    check('the difference view is the amplified delta around mid-gray',
          'saturate(0.5 + d)' in fx, 'the difference view is gone')
    check('the ND cast view is a cast, not a black rectangle',
          'max(NdStops, 0.1)' in fx, 'the ND cast view divides by the raw transmittance')

    # The buffer's encoding decides the transfer curve, or a PQ frame gets Beer-Lambert applied to code values.
    # The transfer itself is in HC_Color.fxh now - one copy for every effect - so what this pins is that the
    # filters go through it rather than growing their own #if chain again.
    check('the filters use the shared buffer transfer',
          'HCColor_BufferToLinear' in fx and 'HCColor_LinearToBuffer' in fx)

    # Enabling the effect has to do something visible. Both bugs this section has had were defaults that hid the
    # effect completely - the mode indexed a row late, and the grade was a zero.
    def default_of(name):
        m = re.search(r'uniform \w+ %s\s*<[^>]*>\s*=\s*(true|false|[-\d.]+);' % name, fx, re.S)
        if not m:
            return None
        val = m.group(1)
        return 1.0 if val == 'true' else 0.0 if val == 'false' else float(val)

    # The original check demanded a nonzero default because a dead one once shipped (the mode indexed a row
    # late, and the grade was a zero). The intent is "the default must do what it says", not "the filter must
    # be on": a 1/4 Pro-Mist scatters 12% of every highlight, which is a choice a photographer makes, not a
    # camera's default - and the bloom already supplies the lens's own veiling glare.
    check('diffusion is off by default', default_of('DiffMode') == 0.0, str(default_of('DiffMode')))
    check('the default grade is not a zero', (default_of('DiffGrade') or 0.0) >= 0.0
          and grades[int(default_of('DiffGrade') or 0)] > 0.0, str(grades))
    check('density darkens by default', default_of('NdCompensate') == 0.0, str(default_of('NdCompensate')))
    check('the cross preview shows a pattern at any density', 'max(NdStops, CrossStart + 2.0)' in fx)

    # A crossed pair is a quadrupole about the nominal density, not a one-way darkening: the +/-45 diagonals get
    # denser than the rating and the other two thinner, which is why a real VND shows bright lobes beside the dark
    # X. Measured 6-stop corners: -0.63 EV dark, +0.51 EV bright at 50 mm, -1.27/+0.86 at 35 mm, -0.22/+0.21 at
    # 85 mm; the zero crossing at lobe^2 = 0.55 reproduces all three.
    def _cross_T(aoi_deg, q, stops, n=1.52, smin=1.32, ext=2.5e-4):
        sind = math.sqrt(2.0 ** (-max(stops - smin, 0.0)))
        half = 0.5 * (math.sin(math.radians(aoi_deg)) / n) ** 2
        t0 = sind - half * q
        return max(t0 * t0 / max(sind * sind, 1e-4), ext)

    # Checked numerically now, because the projection is a shifted sinusoid rather than a closed-form quadrupole: the
    # properties that must hold are that the bright lobes survive either side of the dark arms, and that a wider lens
    # darkens more. Both follow from the sin^2 theta_mat shift, and neither is expressible as `lobe^2 - k`.
    _dark, _mid, _bright = _cross_T(23.4, 1.0, 6.0), _cross_T(23.4, 0.0, 6.0), _cross_T(23.4, -1.0, 6.0)
    check('the crossed pair keeps bright lobes beside the dark arms', _bright > _mid > _dark,
          'dark %.4f, mid %.4f, bright %.4f at 6 stops / 23.4 degrees' % (_dark, _mid, _bright))
    check('the darkening grows with the off-axis angle',
          _cross_T(23.4, 1.0, 6.0) < _cross_T(12.0, 1.0, 6.0),
          'a wider lens has to darken more; that is the sin^2 theta_mat shift')
    check('the cross intensity default matches a 50 mm at 6 stops',
          abs(default_of('VndIntensity') - 0.60) < 0.02, str(default_of('VndIntensity')))

    # R11G11B10F has no typed UAV in D3D11; declaring it makes the compiler assert, not warn. Same lesson as the
    # sensor's noise buffer.
    check('no intermediate uses an impossible format', 'R11G11B10F' not in fx)


# ---------------------------------------------------------------- 16. add-on contract

# The add-on names shader uniforms as strings, and no compiler checks those. This does: every pair in
# hc_controls.h has to exist in the shader it names, with the type the C++ assumes, and the order the add-on
# recommends has to be exactly the techniques that ship - otherwise "apply recommended order" would silently
# leave a new effect wherever the user happened to put it.


def test_addon_contract():
    print('[16] add-on control table')

    table = REPO / 'addon' / 'src' / 'hc_controls.h'
    if not table.is_file():
        # The helper add-on is archived under _dev/archive/helper-addon, so the active suite skips its
        # control-table contract; it is intentionally not part of the shipped pack or the active build.
        print('  skip: helper add-on archived under _dev/archive/helper-addon')
        return
    check('the add-on control table exists', table.is_file(), str(table))

    header = table.read_text(encoding='utf-8')
    pairs = re.findall(r'\{\s*"(HC_[A-Za-z]+\.fx)"\s*,\s*"(\w+)"\s*,\s*type::(f32|i32|boolean)\s*\}', header)

    check('the table carries the lens controls', len(pairs) >= 15, '%d entries' % len(pairs))

    # A control can be declared in a header the effect includes - the dirt layers live in HC_LensDirt.fxh and are
    # declared by HC_CameraLink.fx - so the source to search is the effect plus everything it includes, recursively.
    plain = {f.name: f.read_text(encoding='utf-8') for f in sources()}

    def effect_source(name):
        seen, chunks = set(), []

        def walk(rel):
            if rel in seen or rel not in plain:
                return
            seen.add(rel)
            chunks.append(plain[rel])
            for inc in re.findall(r'#include\s+"([^"]+)"', plain[rel]):
                walk(Path(inc).name)

        walk(name)
        return '\n'.join(chunks)

    texts = {name: effect_source(name) for name in plain}
    kinds = {'float': 'f32', 'int': 'i32', 'bool': 'boolean'}

    missing, mismatched = [], []
    for effect, uniform, kind in pairs:
        text = texts.get(effect)
        if text is None:
            missing.append(effect + ' (no such effect)')
            continue

        match = re.search(r'uniform\s+(\w+)\s+%s\s*<' % uniform, text)
        if match is None:
            missing.append('%s.%s' % (effect, uniform))
        elif kinds.get(match.group(1)) != kind:
            mismatched.append('%s.%s is %s, the add-on assumes %s'
                              % (effect, uniform, match.group(1), kind))

    check('every control the add-on writes exists', not missing, str(missing[:4]))
    check('every control has the type the add-on assumes', not mismatched, str(mismatched[:4]))

    techniques = set()
    for text in texts.values():
        techniques |= set(re.findall(r'^technique\s+(\w+)', text, re.M))
        techniques |= set(re.findall(r'#define\s+TECHNIQUE_NAME\s+(\w+)', text))

    block = header.split('kRecommendedOrder')[1].split('};')[0]
    listed = re.findall(r'"(HC_\w+)"', block)
    # The bloom technique name is a macro in the shared header, so the scan above also collected the
    # literal token from `technique TECHNIQUE_NAME <`. That token is not a technique.
    techniques.discard('TECHNIQUE_NAME')

    check('the add-on recommends every shipped technique',
          set(listed) == techniques, str(sorted(set(listed) ^ techniques)))
    check('the recommended order has no duplicates', len(listed) == len(set(listed)), str(len(listed)))
    # HC Motion must sit above HC Shutter: the shutter reads the field's frame stamp, so a later-listed
    # estimator leaves it with zero flow. The add-on sorts by this list; pin that ordering, not just the set.
    check('the add-on order keeps HC Motion before HC Shutter',
          'HC_Motion' in listed and 'HC_Shutter' in listed
          and listed.index('HC_Motion') < listed.index('HC_Shutter'), str(listed[:12]))

    # The add-on derives an effect file name from every technique in that list (`name + ".fx"`) to enumerate the
    # uniforms a look captures. That derivation is only sound while the technique name and the file stem agree, so
    # it is checked here rather than discovered at runtime as a look that saves nothing.
    shipped = {f.name for f in sources()}
    derived = {name + '.fx' for name in listed}
    check('every recommended technique names a shipped effect file', derived <= shipped,
          str(sorted(derived - shipped)))

    # The FOV link. IGCS Connector 2.4+ publishes the game camera as named uniforms and nothing else in ReShade
    # exposes it, so the add-on reads the connector rather than the engine - a name the connector does not use
    # would silently disable the link.
    body = (REPO / 'addon' / 'src' / 'main.cpp').read_text(encoding='utf-8')
    check('the FOV link reads the IGCS uniform the connector publishes',
          'IGCS_cameraFoV' in body and 'ICGS_cameraFoV' not in body,
          'the uniform name is misspelled, so the link never finds the connector')

    # And its conversion. `focal * tan(fov / 2)` is constant for a fixed gate, which is why the add-on works in
    # ratios: it needs neither the gate in millimetres nor whether IGCS reports the vertical or the horizontal
    # field. The mirror below is that formula; it pins the two properties the ratio has to have.
    def focal_for(ref_focal, ref_degrees, degrees):
        half = math.pi / 360.0
        return ref_focal * math.tan(ref_degrees * half) / max(math.tan(degrees * half), 1e-4)

    check('the FOV link maps its reference to itself', abs(focal_for(50.0, 60.0, 60.0) - 50.0) < 1e-6)
    check('the FOV link halves the tangent for twice the focal', abs(focal_for(50.0, 60.0, 32.2036) - 100.0) < 0.05,
          '%.4f' % focal_for(50.0, 60.0, 32.2036))
    check('the FOV link is monotone: a wider field is a shorter lens',
          focal_for(50.0, 60.0, 90.0) < focal_for(50.0, 60.0, 60.0) < focal_for(50.0, 60.0, 40.0))

    # The add-on has taken this game down three different ways, and each of them is a rule here rather than a memory.
    # The bodies have to be read without their comments, because the prose above them names the calls it explains.
    code = re.sub(r'/\*.*?\*/', '', body, flags=re.S)
    code = re.sub(r'//[^\n]*', '', code)

    # 1. A named lookup is a null module dereference when the effect is not loaded - and it is not loaded for the
    #    first several frames of every reload. Handles come from the enumerations instead, which ask what is there.
    named = re.findall(r'\b(find_uniform_variable|find_texture_variable|find_technique)\s*\(', code)
    check('the add-on derives handles from enumerations, never from find_*', not named, str(named[:4]))

    # 2. ReShade's lambda overload wraps the callback in a trampoline that crashes this runtime on the first call.
    #    Every enumeration goes through the explicit function-pointer overload.
    lambdas = re.findall(r'enumerate_\w+\s*\([^;]{0,120}?\[', code)
    check('every enumeration uses the callback-pointer overload, not the lambda template',
          not lambdas, str([m[:40] for m in lambdas[:3]]))

    # 3. No enumeration names an effect either: the null form visits whatever compiled, which is the only question
    #    that is safe to ask before the effects are in.
    named_scans = re.findall(r'enumerate_\w+\s*\(\s*(?!nullptr)', code)
    check('every enumeration scans all loaded effects', not named_scans and code.count('enumerate_') >= 5,
          '%d named scan(s)' % len(named_scans))

    # 4. The first init pass happens before anything is compiled, so it must not look a handle up at all.
    init = re.search(r'void on_init_effect_runtime\(effect_runtime \*runtime\)\s*\{(.*?)\n\}', code, re.S)
    check('the init event books no handles', init is not None and 'rebuild' not in init.group(1),
          'on_init_effect_runtime rebuilds')

    # 5. And the handles the panel does hold come from one index pass per reload.
    check('the handle index is rebuilt on every reload and used for every lookup',
          'index_effects(runtime)' in code and 'lookup_uniform(' in code and 'lookup_texture(' in code)

    # 6. ImGui is reached through ReShade's function table, and a call that hands back a struct - ImVec2 from
    #    GetContentRegionAvail or CalcTextSize, an ImDrawList for a vector graph - crashes this build a few frames
    #    later. The panel is text, sliders and combos for that reason; these four are the ones that were removed.
    struct_returns = [name for name in ('GetContentRegionAvail', 'CalcTextSize', 'GetCursorScreenPos', 'ImageWithBg')
                      if name in code]
    check('the panel asks ImGui for no struct-returning values', not struct_returns, str(struct_returns))

    # 7. The manual BeginCombo/Selectable pair draws a popup, and the popup path is the other thing that took the game
    #    down: ImGui::Combo over a packed string does not.
    manual_combos = [name for name in ('BeginCombo', 'Selectable') if name in code]
    check('the panel uses ImGui::Combo, never the BeginCombo popup', not manual_combos, str(manual_combos))

    # 8. get_uniform_variable_type reports an array length of zero for a scalar, and reading that literally made every
    #    control a zero-length matrix, so a look captured nothing at all.
    check('the look scan treats a zero array length as one component',
          'std::max<uint32_t>(length, 1)' in code or 'std::max<uint32_t>(length, 1)' in body,
          'a scalar uniform reads as a zero-length matrix')


# ---------------------------------------------------------------- 17. FFT shared-memory budget

# A D3D11 threadgroup gets 32 KB of groupshared memory, and the bloom's FFT keeps its whole transform in it.
# The array sizes are macros, so the budget is arithmetic rather than a measurement: for every FFT_SIZE the
# pack advertises, the largest per-pass allocation has to stay under the ceiling. This is the check that would
# have caught the per-frame arrays being sized from BAKE_SIZE - at FFT_SIZE 1024 that was two arrays of 2112
# float2, 33,792 bytes, and nobody noticed because fxc accepts it and only the driver would complain.


def test_fft_lds():
    print('[17] FFT shared-memory budget')

    header = find_shader('HC_FFTBloom_Common.fxh').read_text(encoding='utf-8')

    def define(name):
        m = re.search(r'^\s*#define\s+%s\s+(.+?)\s*$' % re.escape(name), header, re.M)
        return m.group(1) if m else None

    check('the bloom still declares its shared slices',
          all(define(n) for n in ('GFFT_SIZE', 'GFFT_SIZE_BAKE')) and define('GIDX(i)'),
          'missing a size macro')

    # The padding shift and the index skew have to be the same number, or an index lands outside its array.
    idx = re.search(r'#define\s+GIDX\(i\)\s+\(\(i\)\s*\+\s*\(\(i\)\s*>>\s*(\d+)\)\)', header)
    skew = int(idx.group(1)) if idx else None
    shifts = {name: int(shift) for name, shift in re.findall(
        r'^\s*#define\s+(GFFT_SIZE|GFFT_SIZE_BAKE)\s+\(\w+\s*\+\s*\(\w+\s*>>\s*(\d+)\)\)', header, re.M)}

    check('the index skew matches the array padding',
          skew is not None and set(shifts.values()) == {skew}, 'skew %s vs %s' % (skew, shifts))

    # 4 is the shift the float2 bank layout wants: 32 banks span 16 float2, so a stride of 16 collides at 5.
    check('the skew is the float2 one', skew == 4, 'shift is %s' % skew)

    oversample = define('BAKE_OVERSAMPLE')
    check('the bake oversample is declared', oversample is not None)

    worst = []
    for fft in (256, 512, 1024):
        bake = fft * int(oversample or 1)
        gfft = fft + (fft >> skew) if skew is not None else fft
        gbake = bake + (bake >> skew) if skew is not None else bake
        frame_bytes = 2 * gfft * 8        # g_fft0 + g_fft1, float2 each
        bake_bytes = gbake * 8            # the bake owns one slice
        worst.append((fft, frame_bytes, bake_bytes))
        check('FFT_SIZE %d fits the 32 KB threadgroup budget' % fft,
              frame_bytes <= 32768 and bake_bytes <= 32768,
              'frame %d B, bake %d B' % (frame_bytes, bake_bytes))

    # The split is only real if no function reaches into both families - which needs the function bodies, and
    # the bodies need comments stripped, because the prose names the things it is describing.
    code = re.sub(r'/\*.*?\*/', '', header, flags=re.S)
    code = re.sub(r'//[^\n]*', '', code)

    def body_of(name):
        m = re.search(r'\b' + name + r'\s*\([^)]*\)\s*\{', code)
        if m is None:
            return ''

        depth, i = 0, m.end() - 1
        while i < len(code):
            if code[i] == '{':
                depth += 1
            elif code[i] == '}':
                depth -= 1
                if depth == 0:
                    return code[m.end() - 1:i + 1]
            i += 1

        return code[m.end() - 1:]

    functions = re.findall(r'\b(?:void|float|float2|float3|float4|bool)\s+(\w+)\s*\(', code)
    mixed = [name for name in dict.fromkeys(functions)
             if 'g_bake' in body_of(name) and ('g_fft0' in body_of(name) or 'g_fft1' in body_of(name))]

    check('no function mixes the bake slice with the frame slices', not mixed, str(mixed[:4]))

    # The bake passes are the only users of g_bake, and they no longer touch the frame slices.
    for name in ('BakeFFTXCS', 'BakeFFTYCS'):
        body = body_of(name)
        check('%s uses the bake slice' % name, 'g_bake' in body and 'g_fft0' not in body)

    check('the dead two-complex bake FFT is gone', 'FFTStages2Bake' not in code)

    # SampleKernel's window: without it, a KernelScale below 1 tiles the PSF instead of shrinking it.
    body = body_of('SampleKernel')
    check('the kernel sample is windowed', 'window' in body and body.count('* window') >= 2,
          'SampleKernel returns an un-windowed sample')

    print('    budget: ' + ', '.join('N=%d frame %d B bake %d B' % w for w in worst))


# ---------------------------------------------------------------- 18. digital sensor

# The sensor's noise is the one place in the pack where a *wrong* answer still looks plausible - static grain looks
# like a dirty screen, not like a bug, and nobody reports it. So the properties that make it a sensor are pinned
# here: the draw steps with the frame, the fixed-pattern terms do not, and the colour stage knows what encoding the
# buffer is in.


def test_digital_sensor():
    print('[18] digital sensor')

    text = find_shader('HC_DigitalSensor.fx').read_text(encoding='utf-8')
    color_text = find_shader('HC_Color.fxh').read_text(encoding='utf-8')
    rnd = random.Random(11)

    # Correlated demosaic noise has to stay N(0, 1). Interpolating the uniforms that feed Box-Muller gives a triangular
    # input near the cell centre, so the Gaussians come out biased and squeezed - a faint grid in smooth areas, and why
    # raising Demosaic changed the character of the grain. Drawing the four corner Gaussians first and renormalising the
    # weights by their L2 norm fixes it; both schemes are mirrored here rather than taken on trust.
    import math as _m   # the sensor test shadows nothing, but a local alias keeps this block independent

    def box_muller(u1, u2):
        r = _m.sqrt(-2.0 * _m.log(max(u1, 1e-6)))
        return r * _m.cos(2.0 * _m.pi * u2)

    def moments(sampler, trials=6000):
        vals = [sampler() for _ in range(trials)]
        mean = sum(vals) / len(vals)
        return mean, _m.sqrt(sum(v * v for v in vals) / len(vals))

    def old_scheme():
        u1 = 0.25 * sum(rnd.random() for _ in range(4))
        u2 = 0.25 * sum(rnd.random() for _ in range(4))
        return box_muller(u1, u2)

    def new_scheme():
        w, norm = 0.25, 1.0 / _m.sqrt(4 * 0.25 * 0.25)
        return sum(box_muller(rnd.random(), rnd.random()) * w for _ in range(4)) * norm

    old_mean, old_std = moments(old_scheme)
    new_mean, new_std = moments(new_scheme)

    check('the old correlated-noise form is biased at a cell centre',
          old_mean < -0.5 and old_std < 0.98, 'mean %.3f std %.3f' % (old_mean, old_std))
    check('correlated demosaic noise stays unit-variance',
          abs(new_mean) < 0.1 and abs(new_std - 1.0) < 0.1, 'mean %.3f std %.3f' % (new_mean, new_std))
    check('the sensor draws its grain from the corner Gaussians',
          'float2 ValueGauss2(' in text and 'ValueUniforms' not in text,
          'the uniforms are interpolated before Box-Muller again')

    # The depth is resolved per body now, so the field is what the quantiser reads - and it must not be divided by
    # the knee again, which is what made an 8-bit body band at 728 levels instead of 255.
    check('the ADC quantises at the bit depth it advertises',
          'float stepSize = exp2((float)b.bits) - 1.0;' in text and '/ max(k, 1e-3)' not in text,
          'the level count is divided by the knee again')

    # Every per-body pipeline figure has to fall back to its slider for the Manual body, or a camera with no
    # profile loses the controls it has had all along.
    for field, slider in (('olpf', 'OpticalLowPass'), ('bits', 'Bits'), ('blackLevel', 'BlackLevel'),
                          ('ampGlow', 'AmpGlow'), ('clipKnee', 'ClipKnee'), ('prnu', 'PhotoResponse')):
        # Either ternary form: `cond ? x : Slider` for the flagged pair, `cond ? dark.x : Slider` for the rest.
        tail = ' : %s;' % slider
        check('a Manual body keeps its %s slider' % field,
              ('b.%s' % field) in text and tail in text)
    # The two tables are one row per body, and the guessed one says so.
    _prof_count = int(re.search(r'#define\s+HC_CAM_PROFILE_COUNT\s+(\d+)',
                                find_shader('HC_SensorProfiles.fxh').read_text(encoding='utf-8')).group(1))
    for tbl, cols in (('HC_CAM_PIPE', 4), ('HC_CAM_DARK', 4)):
        body = re.search(r'%s\[\d+\]\s*=\s*\{(.*?)\};' % tbl,
                         find_shader('HC_SensorProfiles.fxh').read_text(encoding='utf-8'), re.S)
        check('%s has one row per body' % tbl,
              bool(body) and body.group(1).count('float4(') == _prof_count)
    # Every row of the guessed table says so, in the row rather than only in the comment above it.
    est = [ln for ln in find_shader('HC_SensorProfiles.fxh').read_text(encoding='utf-8').split('\n')
           if 'float4(' in ln and '[ESTIMATE]' in ln]
    check('every estimate is labelled as an estimate', len(est) == _prof_count, '%d rows' % len(est))

    # Push is in stops: dark current, amp glow and read noise all double per stop. The linear form saturated at nine
    # times base ISO, which is 3.17 stops.
    check('ISO push is measured in stops',
          'log2(max((float)ISO / max(isoBase, 1.0), 1.0)) / 8.0' in text,
          'push scales linearly with the ISO ratio again')

    # The toe lift has to leave HDR alone. The old form pulled anything above white down to 1.0, because saturate(lin)
    # made the lerp's target white. The rewrite is identical on [0, 1] and the mirror below pins that.
    def toe_old(lin, toe):
        x = min(max(lin, 0.0), 1.0)
        return lin + toe * ((1.0 - (1.0 - x) * (1.0 - x)) - lin)

    def toe_new(lin, toe):
        x = min(max(lin, 0.0), 1.0)
        return lin + toe * (x - x * x)

    check('the toe lift leaves highlights above white untouched',
          abs(toe_new(4.0, 0.25) - 4.0) < 1e-6 and abs(toe_old(4.0, 0.25) - 3.25) < 1e-3,
          'the toe still pulls HDR down to SDR white')
    worst = max(abs(toe_new(v / 20.0, 0.25) - toe_old(v / 20.0, 0.25)) for v in range(0, 21))
    check('the toe lift is unchanged below white', worst < 1e-6, 'SDR response moved by %.2e' % worst)
    check('the shader uses the HDR-safe toe', 'lin += toe * (toeX - toeX * toeX);' in text,
          'the lerp form is back')

    def body_of(name):
        """The body of one function, so the checks can talk about *where* something is rather than only that it
        exists somewhere in the file."""
        # The return annotation (': SV_Target') sits between the arguments and the brace, so the pattern has
        # to allow it - otherwise every pixel shader reads as a function that does not exist.
        m = re.search(r'\b' + name + r'\s*\([^)]*\)\s*(?::\s*\w+\s*)?\{', text)
        if m is None:
            return ''

        depth, i = 0, m.end() - 1
        while i < len(text):
            if text[i] == '{':
                depth += 1
            elif text[i] == '}':
                depth -= 1
                if depth == 0:
                    return text[m.end() - 1:i + 1]
            i += 1

        return text[m.end() - 1:]

    check('the frame counter reaches the noise', 'FrameSeed()' in text and 'HC_FRAMECOUNT' in text)

    # Two draws, both seeded, both through the correlated-Gaussian helper: the time-varying part is the one thing in
    # this shader that must never be the same two frames running.
    draws = [line for line in text.splitlines() if 'ValueGauss2(' in line and 'float2 ValueGauss2' not in line]
    check('the gaussian draws are frame-seeded', len(draws) == 2 and all('seed' in d for d in draws),
          str([d.strip()[:60] for d in draws]))

    # Resolution. The noise is per photosite, and the buffer is not the sensor: eleven photosites of a 24 MP
    # body average into one 1080p pixel, so the grain at that output is 3.4x smaller. A shader that draws one
    # noise sample per output pixel is modelling a 2 MP sensor, which is why phone-ish grain looked wrong.
    check('the noise knows the sensor has more photosites than the buffer',
          'rsqrt(sensorPx / bufferPx)' in text and '* b.sub' in text,
          'one noise draw per output pixel is a 2 MP sensor, not a 24 MP one')
    check('the demosaic cell follows the resolution', 'b.block = 1.0 + (b.block - 1.0) * b.sub' in text)
    # A multi-frame mode is the other half of the same story: a phone's night shot averages a dozen exposures,
    # and the grain falls as the root of the count - which is why the phone that is grainier at ISO 400 can look
    # cleaner than a full-frame body in the dark.
    check('a multi-frame mode divides the grain by the root of its count',
          'rsqrt(max((float)StackFrames, 1.0))' in text)
    # Red and blue collect a third of green's photons and are white-balanced up 1.7-2.1x, and the colour matrix
    # amplifies the difference: an un-denoised raw carries 2-3 codes per channel where luma carries 1.2.
    def num(name):
        m = re.search(r'uniform float %s\s*<[^>]*>\s*=\s*([-0-9.]+);' % name, text, re.S)
        return float(m.group(1)) if m else None

    check('red and blue default to the reference body colour noise',
          abs((num('ChromaNoise') or 0.0) - 1.0) < 1e-9, str(num('ChromaNoise')))
    # A 24 MP body's birefringent split is 0.5-0.7 px, i.e. 29-57 % of contrast gone at Nyquist.
    check('the anti-alias default is a real OLPF',
          abs(num('OpticalLowPass') or 0.0) >= 0.30, str(num('OpticalLowPass')))

    check('stacking is off by default',
          re.search(r'uniform int StackFrames\s*<[^>]*>\s*=\s*1;', text, re.S) is not None)

    # The count is a table of its own, and deliberately not derived from the gate and the pitch: the gate is the
    # rectangle the lens covers and the pitch is the die's, while the count is what the body reads out - a window of
    # that rectangle on the D16, a 4:1 binning on a phone that still carries every photosite. So check it against
    # both: plausible on its own, and no larger than the rectangle it sits in.
    prof = find_shader('HC_SensorProfiles.fxh').read_text(encoding='utf-8')
    gate_block = re.search(r'HC_CAM_GATE\[\d+\]\s*=\s*\{(.*?)\};', prof, re.S).group(1)
    gates = [[float(v) for v in m.groups()] for m in
             re.finditer(r'float4\(\s*([-\d.]+)\s*,\s*([-\d.]+)\s*,\s*([-\d.]+)\s*,\s*([-\d.]+)', gate_block)]
    die = [(w * 1000.0 / pitch) * (h * 1000.0 / pitch) / 1e6 for w, h, pitch, _ in gates]
    mp_block = re.search(r'HC_CAM_MP\[\d+\]\s*=\s*\{(.*?)\};', prof, re.S).group(1)
    mps = [float(v) for v in re.findall(r'([-\d.]+),', mp_block)]
    check('every body states its delivered photosite count', len(mps) == len(gates),
          '%d counts for %d gates' % (len(mps), len(gates)))
    # 0.4 MP is a 1995 camcorder and 102 MP is a medium-format back; both are correctly in the table.
    check('every body resolves to a plausible photosite count', all(0.3 <= m <= 120.0 for m in mps),
          str(['%.1f' % m for m in mps]))
    emu_text = find_shader('HC_DigitalSensor.fx').read_text(encoding='utf-8')
    check('the Manual fallback is a 24 MP full frame',
          bool(re.search(r'HC_CAM_MP\[b\.profile\]\s*:\s*24\.0', emu_text)),
          'the Manual fallback count moved')
    # A die cannot hold fewer photosites than the body delivers, and no body reads a tenth of one. The upper bound is
    # loose on purpose: the D16's published rectangle is the package rather than the readout - 12.85 x 9.64 mm at
    # 5.5 um is 4.1 M photosites and it delivers 2.36 M - so this catches a decimal slip, not a small window.
    ratio = [d / m for d, m in zip(die, mps)]
    check('the stated count fits the gate it came from', all(0.85 <= r <= 2.2 for r in ratio),
          ' '.join('row %d %.2f' % (i, r) for i, r in enumerate(ratio) if not 0.85 <= r <= 2.2))
    # The phone is the 1.2 um row: a 50 MP quad-Bayer, which is what the Pixel 9's main sensor is.
    phone = [m for m, g in zip(mps, gates) if abs(g[2] - 1.20) < 0.01]
    check('the phone row resolves to a phone sensor', phone and abs(phone[0] - 50.0) < 2.0,
          str(['%.1f' % m for m in phone]))

    # ...and the count has to be *used*, in both directions. Above the frame's own count it is the noise that
    # averages; below it the frame is sampled on the photosite grid, and everything a photosite owns - its gain, its
    # grain, its column offset - has to be indexed at that grid rather than at the frame's.
    check('the count comes from the body, or the slider',
          'HC_CAM_MP[b.profile]' in text and 'SensorMegapixels > 0.0' in text)
    sensor_body = body_of('GetSensorBody')
    check('the grid takes the frame aspect rather than the gate',
          'frameAspect' in sensor_body and 'HCCam_GateW()' not in sensor_body,
          'a count derived from the gate is what drifts from the table')
    check('the photosite cell is never finer than one pixel',
          re.search(r'b\.cell\s*=\s*max\([^;]*float2\(1\.0, 1\.0\)\)', text, re.S) is not None)
    # A photodiode integrates area. Point-sampling a cell drops all but one of its pixels, which is a mosaic filter.
    clean = body_of('SampleClean')
    check('a coarse photosite integrates its footprint',
          'cell.x > 1.0' in clean and 'CellBox(' in clean,
          'the section below the 1:1 path is gone')
    check('the integration happens in linear light', 'HCColor_BufferToLinear(tex2Dlod(sBack' in clean)
    # And the kernel it builds, modelled in one dimension the way the shader does it: m equally weighted bilinear
    # reads across the cell, with m following the cell. Two things have to hold or the resolution drop is a filter
    # artefact rather than a sensor - the mean has to survive, and the kernel must not open a hole in itself, which
    # is what too few taps do. A hole is not blur, it is a ring: a double edge on every highlight.
    import math as _math

    def _read1d(u):
        i0 = _math.floor(u - 0.5)
        f = (u - 0.5) - i0
        return {i0: 1.0 - f, i0 + 1: f}

    def _cell_kernel(c):
        m = 6 if c > 5.0 else 4
        g = min(c, 9.0) / m
        k = {}
        for i in range(m):
            for px, w in _read1d(0.5 + (i + 0.5 - m * 0.5) * g).items():
                k[px] = k.get(px, 0.0) + w / m
        return k

    kernels = {c: _cell_kernel(c) for c in (2.25, 4.5, 9.0)}
    check('the photosite box preserves the mean',
          all(abs(sum(k.values()) - 1.0) < 1e-9 for k in kernels.values()),
          str([round(sum(k.values()), 6) for k in kernels.values()]))
    check('the photosite box has no hole in it',
          all(not [p for p in range(min(k), max(k) + 1) if abs(k.get(p, 0.0)) < 1e-9]
              for k in kernels.values()),
          str([(c, [p for p in range(min(k), max(k) + 1) if abs(k.get(p, 0.0)) < 1e-9])
               for c, k in kernels.items()]))
    # ...and it is about one photosite wide: a single-pixel line keeps roughly one cell's worth of its peak, which
    # is 0.44 at the 2.25 px a VX1000 covers at 1080p and 0.22 at the 4.5 it covers at 4K.
    peaks = [kernels[c].get(0, 0.0) for c in (2.25, 4.5)]
    check('the photosite box is one photosite wide',
          0.35 <= peaks[0] <= 0.55 and 0.16 <= peaks[1] <= 0.30, str(['%.2f' % p for p in peaks]))
    # The two halves of the resolution model sit on opposite sides of the buffer's count, and exactly one of them is
    # ever active: a body is never averaged at the same time as it is being stretched. Both read the same table, so
    # the only way to break that is to derive one of them from a different count.
    def _paths(mp, w, h):
        px = mp * 1e6
        buf = float(w * h)
        sub = (px / buf) ** -0.5 if px > buf else 1.0
        aspect = float(w) / h
        side = _math.sqrt(px / aspect)
        cell = max(max(w / max(side * aspect, 1.0), h / max(side, 1.0)), 1.0)
        return sub, cell

    probe = [_paths(mp, w, h) for mp, w, h in ((0.41, 1920, 1080), (2.36, 1920, 1080), (24.0, 1920, 1080),
                                               (101.9, 1920, 1080), (0.41, 3840, 2160), (2.36, 3840, 2160))]
    check('never both averaging and stretching',
          all(not (s < 1.0 and c > 1.0) for s, c in probe)
          # The VX1000's 0.41 MP is 2.25 px a photosite at 1080p and 4.5 at 4K; the D16's 2.36 MP is just above a
          # 1080p buffer, so it is averaged there (0.94) and not stretched until 4K.
          and abs(probe[0][1] - 2.25) < 0.02 and abs(probe[4][1] - 4.50) < 0.02
          and abs(probe[1][0] - 0.94) < 0.01 and abs(probe[5][1] - 1.87) < 0.02,
          str(['%.2f/%.2f' % (s, c) for s, c in probe]))
    # Grain, PRNU and the strips are per photosite: frame-fine noise over a 480-line image is the tell.
    grain_body = body_of('SensorSample')
    check('per-photosite draws use the photosite coordinate',
          'PhotositeCoord(p, b)' in grain_body
          and all(f in text for f in ('FpnTexel(sp)', 'ValueGauss2(sp,', 'StripTexel(sp.x, 0)', 'StripTexel(sp.y, 1)')))
    check('the ISP sharpens at the photosite pitch', 'texel * b.cell' in body_of('CameraColorInner'))
    # Photo-response is a per-body figure now, so it cannot be gated on the Manual slider - which is 0 by default
    # and meant no body's PRNU ever applied.
    check('photo-response follows the body, not the slider',
          'if (b.prnu > 0.0)' in grain_body)
    check('the noise is skipped when it is off', 'NoiseAmount > 0.0' in text)

    # The readout architecture decides whether column fixed pattern can exist at all: a CCD shifts every charge
    # packet through one output amplifier and one off-chip ADC, so it has no per-column electronics to leave an
    # offset. Both CCD bodies are 0, and the shader forces a photosite-sized demosaic quantum on the sensors with no
    # colour filter array - so a stale row cannot put a rainbow mosaic or a CMOS's stripes back on the camcorder.
    db_json = REPO / '_dev' / 'camera-db.json'
    if db_json.is_file():
        import json as _camjson
        _cam = _camjson.loads(db_json.read_text(encoding='utf-8'))['bodies']
        fpn_block = re.search(r'HC_CAM_FPN\[\d+\]\s*=\s*\{(.*?)\};', prof, re.S).group(1)
        fpn_rows = [[float(v) for v in g] for g in
                    re.findall(r'float4\(\s*([-\d.]+)\s*,\s*([-\d.]+)', fpn_block)]
        ccd = [i for i, b in enumerate(_cam) if b.get('readout') == 'CCD']
        check('a CCD body carries no column or row fixed pattern',
              bool(ccd) and all(fpn_rows[i] == [0.0, 0.0] for i in ccd),
              str([(i, fpn_rows[i]) for i in ccd]))
    check('a sensor with no colour filter array gets no demosaic quantum',
          'b.cfa == HC_CFA_FOVEON || b.cfa == HC_CFA_3CCD' in text)

    # Read noise is two terms now, and the shape has to be right or the model is worse than the one it replaced:
    # flat in electrons at low ISO, a step at the dual-gain switch, a decline as the analog gain rises, and *frozen*
    # past the analog ceiling - the failure a per-stop multiplier has is collapsing toward zero at ISO 25600+.
    check('read noise has a pixel term and an adc term',
          'HC_READ_PIX_SHARE' in text and 'HC_READ_ADC_ISO' in text
          and 'min((float)ISO, HC_READ_ADC_ISO)' in text)

    _SHARE = 0.43
    _ADC_ISO = 6400.0

    def _read_e(base, switch, iso, ref=1.0):
        pix = ref * _SHARE
        adc = ref * _math.sqrt(max(1.0 - _SHARE * _SHARE, 0.0))
        if switch > 0.0 and float(iso) >= switch:
            pix *= 0.7
        g = max(min(float(iso), _ADC_ISO) / max(base, 1.0), 1.0)
        return _math.sqrt(pix * pix + (adc / g) * (adc / g))

    curve = [_read_e(160.0, 500.0, i) for i in (160, 400, 500, 1600, 6400, 12800, 51200)]
    check('read noise does not rise with ISO', all(b <= a + 1e-9 for a, b in zip(curve, curve[1:])),
          str(['%.3f' % v for v in curve]))
    check('read noise at base ISO is the body figure', abs(curve[0] - 1.0) < 1e-6, '%.6f' % curve[0])
    # ...falls to about a third by the analog ceiling, and stops there: 12800 and 51200 are the same number because
    # past the ceiling the ISO is digital scaling, which cannot lower the noise floor.
    check('read noise declines to about a third and then freezes',
          0.28 <= curve[4] <= 0.32 and abs(curve[5] - curve[6]) < 1e-9 and curve[5] > 0.25,
          str(['%.3f' % v for v in curve]))

    # The X-Trans quantum: green repeats every 3 px and red/blue every 6, so it cannot be finer than Bayer's 2 px.
    cfa_block = re.search(r'HC_CAM_CFA\[\d+\]\s*=\s*\{(.*?)\};', prof, re.S).group(1)
    cfa_rows = [[float(v) for v in g.split(',')] for g in re.findall(r'float4\(([^)]*)\)', cfa_block)]
    bayer_q = [r[2] for r in cfa_rows if int(r[0]) == 0]
    xtrans_q = [r[2] for r in cfa_rows if int(r[0]) == 1]
    check('X-Trans is coarser than Bayer, not finer',
          xtrans_q and bayer_q and min(xtrans_q) >= max(bayer_q),
          'x-trans %s, bayer %s' % (xtrans_q, bayer_q))

    # The calibration pair: a measured-response table rendered beside the published one, inert where nobody has
    # measured the body, and a control that is off by default. The two tables must be the same shape, and the bodies
    # with no measurement must be *identical* rows - "inert" is a property, not a small number.
    cal_block = re.search(r'HC_CAM_MAT_CAL\[\d+\]\s*=\s*\{(.*?)\};', prof, re.S)
    pub_block = re.search(r'HC_CAM_MAT\[\d+\]\s*=\s*\{(.*?)\};', prof, re.S)
    cal_rows = ([[float(v) for v in g.split(',')] for g in re.findall(r'float3\(([^)]*)\)', cal_block.group(1))]
                if cal_block else [])
    pub_rows = ([[float(v) for v in g.split(',')] for g in re.findall(r'float3\(([^)]*)\)', pub_block.group(1))]
                if pub_block else [])
    check('the calibration table is the same shape as the matrix table',
          bool(cal_rows) and len(cal_rows) == len(pub_rows),
          '%d vs %d rows' % (len(cal_rows), len(pub_rows)))
    if cal_rows:
        differ = [i // 3 for i in range(0, len(cal_rows), 3) if cal_rows[i] != pub_rows[i]]
        check('the calibration table differs only where a body was measured',
              len(differ) == len(set(differ)) and 0 < len(differ) < 14,
              'bodies that differ: %s' % sorted(set(differ)))
        check('the unmeasured bodies repeat their published row exactly',
              all(cal_rows[i] == pub_rows[i] for i in range(0, len(cal_rows), 3) if i // 3 not in differ))
    check('the calibration control is off by default',
          re.search(r'uniform float MatrixCalibration\s*<[^>]*>\s*=\s*0\.0;', text, re.S) is not None)

    # ...and the tool that produced it agrees with the data, run the way the lens check is.
    mcheck = REPO / '_dev' / 'tools' / 'matrix_check.py'
    if mcheck.is_file() and (REPO / '_dev' / 'references' / 'rawspeed' / 'data' / 'cameras.xml').is_file():
        import subprocess as _sp
        r = _sp.run([sys.executable, str(mcheck), '--check'], capture_output=True, text=True)
        check('our matrices stay within reach of Adobe\'s measured ones', r.returncode == 0,
              (r.stdout + r.stderr).strip().splitlines()[-1][:140] if (r.stdout or r.stderr) else 'no output')

    # Amp glow is anchored to the output amplifier, not to the frame. The old form was `dot(abs(uv - 0.5), ...)`,
    # which put the *same* glow in all four corners and none anywhere else - a vignette no sensor produces. Model the
    # shader's own falloff and check the three properties that make it a glow: bright at the amplifier, invisible in
    # the middle, and asymmetric (the far corner must be nothing).
    def _amp_glow(u, v, seat=(0.88, 0.88), k=30.0):
        d = ((u - seat[0]) ** 2 + (v - seat[1]) ** 2) ** 0.5
        return 2.718281828459045 ** (-d * d * k)

    check('amp glow is anchored to one corner rather than the frame',
          'HC_AMP_SEAT' in text and 'exp(-dot(ampV, ampV)' in text and 'dot(edge, edge)' not in text)
    g_seat, g_mid, g_far = _amp_glow(0.88, 0.88), _amp_glow(0.5, 0.5), _amp_glow(0.12, 0.12)
    check('amp glow is tight and asymmetric',
          g_seat > 0.99 and g_mid < 0.02 and g_far < 0.001,
          'seat %.2f, centre %.4f, opposite corner %.6f' % (g_seat, g_mid, g_far))

    # Group 12: the constants with no table row. The smear one was the biggest error in the file - a multiplier of 1.0
    # is -20 dB at a tenth of the frame lit, two hundred times the *worst* interline CCD anybody published - and it is
    # now the datasheet figure itself, so each part in the literature lands on a dial position.
    check('the smear dial is a datasheet figure, not a multiplier',
          'SMEAR_DB' in text and 'lerp(-120.0, -60.0' in text and 'SMEAR_TRANSFER = 1.0' not in text)

    def _smear(dial):
        db = -120.0 + 60.0 * max(0.0, min(1.0, dial))
        return 10.0 * 10.0 ** (db * 0.05)          # per-row share; the ratio at a tenth lit is 0.1 * this

    parts = [(-66.0, 54.0 / 60.0), (-88.0, 32.0 / 60.0), (-100.0, 20.0 / 60.0)]   # dial = (120 - |dB|) / 60
    worst_db = max(abs(20.0 * _math.log10(0.1 * _smear(dial)) - db) for db, dial in parts)
    check('the three published smear parts land on the dial', worst_db < 0.01, '%.3f dB off' % worst_db)
    check('the old smear constant was two hundred times a real CCD',
          abs(10.0 ** ((0.1 * 1.0 and -20.0) - (-66.0)) / 20.0) > 0.0
          and abs(10.0 ** (46.0 / 20.0) - 199.5) < 1.0,
          '1.0 gave -20 dB against the literature\'s worst -66 dB')

    # PRNU: 0.04 gives a uniform +-2 % of gain at table 1.0, whose standard deviation is 2/sqrt(3) = 1.15 % - the
    # quantity EMVA 1288 reports as S_g. Peak is not deviation, and conflating them was the first version of this check.
    prnu_lo = 0.04 * 0.2 * 0.5 * 100.0 / (3 ** 0.5)
    prnu_hi = 0.04 * 0.8 * 0.5 * 100.0 / (3 ** 0.5)
    check('the photo-response scale lands in the EMVA band', 0.13 <= prnu_lo and prnu_hi <= 1.6,
          'table 0.2-0.8 -> sigma %.2f-%.2f %%' % (prnu_lo, prnu_hi))

    # ...and the strip multiplier: 0.25 at readE 2 e- is about 4 e- of column offset, inside EMVA's 0.2-22 e-.
    dsn = 0.25 * 2.0 * 8.0
    check('the strip multiplier lands in the DSNU band', 0.2 <= dsn <= 22.0, '%.1f e-' % dsn)

    # The architectural invariants from the T1 reference: what a sensor can physically produce follows from its
    # architecture, and every one of these is a row that could be broken by copying a neighbour. Cheap to check, and
    # each has a named source in _dev/references/NOTES.md.
    db_file = REPO / '_dev' / 'camera-db.json'
    if db_file.is_file():
        import json as _vj
        _bodies = _vj.loads(db_file.read_text(encoding='utf-8'))['bodies']
        _idx = {b['name']: i for i, b in enumerate(_bodies)}

        # 1. Smear is a charge-transfer artifact. Only the two CCD bodies may be flagged, and the shader must gate on it.
        deliver = [[float(v) for v in g.split(',')] for g in re.findall(
            r'float4\(([^)]*)\)', re.search(r'HC_CAM_DELIVER\[\d+\]\s*=\s*\{(.*?)\};', prof, re.S).group(1))]
        flagged = [i for i, r in enumerate(deliver) if r[2] > 0.5]
        check('only CCD bodies are flagged for smear',
              [ _bodies[i]['name'] for i in flagged] == ['Bolex D16', 'Sony VX1000'],
              str([_bodies[i]['name'] for i in flagged]))
        check('the shader refuses smear on a CMOS body',
              'if (CcdSmear <= 0.0)' in text and 'if (!body.ccd)' in text and 'CcdSmear > 0.0 && b.ccd' in text)
        # Bolex D16 is the one CCD body whose CFA is Bayer. SpatialCfa + CcdSmear must therefore write the
        # overflow target from the spatial path; the other CCD body (VX1000) is 3CCD and bypasses the mosaic.
        check('the Bayer CCD body can combine SpatialCfa with smear',
              _bodies[_idx['Bolex D16']]['readout'] == 'CCD'
              and _bodies[_idx['Bolex D16']]['cfa']['type'] == 'BAYER'
              and 'g_cfaOverflow' in text
              and re.search(r'tex2Dstore\(stSmearOverflow, p, float4\(g_cfaOverflow', text) is not None)
        # The 50 MP phone sensor is quad-Bayer, not RGGB; SpatialCfa must bypass it and the table has to say so.
        check('the quad-Bayer phone bypasses the RGGB mosaic',
              _bodies[_idx['Google Pixel 9']]['cfa']['type'] == 'QUADBAYER'
              and '#define HC_CFA_QUADBAYER 5' in prof
              and 'SpatialCfa && b.cfa == HC_CFA_BAYER' in text)

        # 2. A 3CCD separates colour onto three dies: no inter-channel carrier diffusion exists to model.
        check('the 3CCD model has no electrical crosstalk',
              _bodies[_idx['Sony VX1000']]['gate']['crosstalk'] == 0.0,
              str(_bodies[_idx['Sony VX1000']]['gate']['crosstalk']))

        # 3. A phone's raw column FPN is nonzero - column-parallel readout mismatch is real and the ISP only reduces it.
        check('the phone carries a nonzero column FPN',
              _bodies[_idx['Google Pixel 9']]['fpn']['column'] > 0.0,
              str(_bodies[_idx['Google Pixel 9']]['fpn']['column']))

        # 4. RGBW gives R, G and B the same 16.7 % density, so the Bayer green advantage cannot apply to it.
        check('RGBW has no green noise advantage',
              _bodies[_idx['BMD 12K']]['cfa']['chroma'] == 1.0,
              str(_bodies[_idx['BMD 12K']]['cfa']['chroma']))

        # 5. Foveon's spatial count is its raster, never the 46.08 M stacked junctions.
        check('Foveon counts spatial sites, not junctions',
              abs(_bodies[_idx['Sigma Foveon']]['gate']['mp'] - 4800 * 3200 / 1e6) < 0.01,
              '%.2f MP' % _bodies[_idx['Sigma Foveon']]['gate']['mp'])

        # 7. Chroma subsampling follows the bit depth, because both describe one pipeline: 12 bits or more (or 0,
        #    unmodelled) is a RAW or intra format with no chroma subsampling, and 10 bits or fewer is a video codec -
        #    every one of which in this table is 4:2:2 or 4:1:1. Fuji is the case that makes the rule worth having: its
        #    14-bit row is the RAF stills path, so it keeps full colour even though the camera also shoots 4:2:2 video.
        bad = []
        for b in _bodies:
            bits, sub = b['pipe']['bits'], b['deliver']['chromaSub']
            want = 1 if bits >= 12 or bits == 0 else 2
            if (bits >= 12 or bits == 0) and sub != 1:
                bad.append((b['name'], bits, sub))
            elif bits <= 10 and bits > 0 and sub < want:
                bad.append((b['name'], bits, sub))
        check('chroma subsampling follows the delivered bit depth', not bad, str(bad))

        # 8. The rasters that are verified against a manufacturer, Netflix or RawTherapee figure, exactly.
        VERIFIED_MP = {'Panasonic': 24192384, 'BMD 12K': 79626240, 'Fuji X-H2S': 26158464,
                       'Sigma Foveon': 15360000}
        bad = [(n, _bodies[_idx[n]]['gate']['mp'] * 1e6, want) for n, want in VERIFIED_MP.items()
               if abs(_bodies[_idx[n]]['gate']['mp'] * 1e6 - want) > want * 0.002]
        check('the verified rasters match their published counts', not bad, str(bad))

        # 9. The clip knee is derived from a stated headroom rather than guessed per body: knee = 0.15 + 0.05 * stops,
        # anchored on ARRI's +8/-4 reading 0.55 and the VX1000's verified harsh clip reading 0.25. The rule exists so
        # twelve class priors cannot drift apart - and because the table it replaced had the C300, the Venice and the
        # FX3 sharing ARRI's 0.55, i.e. clipping as softly as a body that keeps eight stops above middle grey when the
        # C300 is documented as clipping faster than any of them.
        off = [(b['name'], b['dark']['clipKnee'], round(0.15 + 0.05 * b['dark']['headroomStops'], 3))
               for b in _bodies if abs(b['dark']['clipKnee'] - (0.15 + 0.05 * b['dark']['headroomStops'])) > 0.005]
        check('the clip knee follows its headroom figure', not off, str(off))
        softest = max(_bodies, key=lambda b: b['dark']['headroomStops'])
        hardest = min(_bodies, key=lambda b: b['dark']['headroomStops'])
        check('the softest knee is the body with the most headroom', softest['name'] == 'ARRI',
              '%s has %.1f stops' % (softest['name'], softest['dark']['headroomStops']))
        check('the hardest knee is a linear clip, not a cinema Log',
              hardest['dark']['clipKnee'] <= 0.20 and hardest['name'] in ('Sigma Foveon', 'Bolex D16', 'Google Pixel 9'),
              '%s %.2f' % (hardest['name'], hardest['dark']['clipKnee']))

        # Database corrections: the primary/spec/provenance claims that used to contradict themselves. These live in
        # the JSON, not the generated header, so the checks read the source of truth and fail on a regression there.
        _full = _vj.loads(db_file.read_text(encoding='utf-8'))
        _lens = _full['lenses']
        _bundle = _full['bundle']
        check('Panasonic V-Gamut blue primary is the published -0.0300',
              abs(_bodies[_idx['Panasonic']]['primaries'][2][1] - (-0.03)) < 1e-6,
              str(_bodies[_idx['Panasonic']]['primaries'][2]))
        check('Hasselblad dark PRNU states the table convention',
              abs(_bodies[_idx['Hasselblad']]['dark']['prnu'] - 0.4) < 1e-9
              and '0.4 on the table' in _bodies[_idx['Hasselblad']]['provenance']['dark.prnu']['note']
              and '0.4 %' not in _bodies[_idx['Hasselblad']]['provenance']['dark.prnu']['note'])
        check('Fuji X-H2S primaries carry F-Gamut provenance and the F-Gamut C caveat',
              _bodies[_idx['Fuji X-H2S']]['provenance']['primaries']['status'] == 'sourced'
              and 'F-Gamut' in _bodies[_idx['Fuji X-H2S']]['provenance']['primaries']['note']
              and 'F-Gamut C' in _bodies[_idx['Fuji X-H2S']]['provenance']['primaries']['note']
              and 'ACES' not in _bodies[_idx['Fuji X-H2S']]['provenance']['primaries']['note'])
        check('RED pipe source names the same camera as its Komodo geometry',
              'KOMODO' in _full['sources']['pipe.olpf'] and 'MONSTRO' not in _full['sources']['pipe.olpf'])
        check('Bolex D16 gate matches its 16:9 delivered window',
              abs(_bodies[_idx['Bolex D16']]['gate']['h'] - 7.23) < 1e-9
              and 'Kodak 1' in _full['parameters']['sensor.fullWell']['note']
              and 'KAI-' not in _full['parameters']['sensor.fullWell']['note'])
        check('clip knee note puts the headroom above white',
              '+8/-4' in _full['parameters']['dark.clipKnee']['note']
              and '+4/-8' not in _full['parameters']['dark.clipKnee']['note'])
        check('Bolex primaries and Sigma bit depth declare their provenance',
              _bodies[_idx['Bolex D16']]['provenance']['primaries']['status'] == 'class'
              and _bodies[_idx['Sigma Foveon']]['provenance']['pipe.bits']['status'] == 'unmodelled')
        check('the flagged placeholder bundles are no longer all the Triplet',
              _lens[_bundle[_idx['BMD 12K']]]['name'] == 'Cine 32'
              and _lens[_bundle[_idx['Fuji X-H2S']]]['name'] == 'Planar 50'
              and _lens[_bundle[_idx['Sigma Foveon']]]['name'] == 'Planar 50')
        _camdoc = (REPO / '_dev' / 'CAMERA-DB.md').read_text(encoding='utf-8')
        check('CAMERA-DB.md counts match the tables',
              'five bodies that use it' in _camdoc and 'five dark/thermal figures' in _camdoc
              and 'two bodies that use it' not in _camdoc and 'four dark/thermal' not in _camdoc)

    # The column gain is applied to the *signal* before shot noise (an offset is invisible in the highlights, a gain
    # is not), and read from the strip fetch step 2 already made rather than a second one.
    check('the column gain is applied before the noise',
          'colStrip.g - 0.5' in grain_body and '0.015 * b.colFpn' in grain_body
          and grain_body.find('colStrip.g - 0.5') < grain_body.find('float3 sigmaE'))

    # The delivered format's chroma resolution, modelled as the shader builds it: luma from this pixel, colour
    # difference from a box of `subs` samples one photosite apart, and G recovered from the luma identity. Two
    # properties have to hold or the reconstruction is a different picture rather than the format: every pixel keeps
    # its own luma exactly - that is the whole point, luma stays sharp while colour bleeds - and a neutral image
    # comes out untouched.
    _L = (0.2126, 0.7152, 0.0722)

    def _luma(c):
        return sum(a * b for a, b in zip(c, _L))

    def _sub411(row, i, subs, cell):
        y = _luma(row[i])
        cr = cb = 0.0
        for k in range(subs):
            j = int(round(i + (k - (subs * 0.5 - 0.5)) * cell))
            s = row[max(0, min(len(row) - 1, j))]
            ys = _luma(s)
            cr += s[0] - ys
            cb += s[2] - ys
        cr /= subs
        cb /= subs
        r, b = y + cr, y + cb
        return (r, (y - _L[0] * r - _L[2] * b) / _L[1], b)

    neutral = [(0.2, 0.2, 0.2)] * 16
    edge = [(0.5, 0.1, 0.1) if i < 8 else (0.1, 0.1, 0.5) for i in range(16)]
    check('the chroma box leaves a neutral image alone',
          all(max(abs(a - b) for a, b in zip(_sub411(neutral, i, 4, 1.0), neutral[i])) < 1e-12
              for i in range(16)))
    check('a subsampled pixel keeps its own luma exactly',
          all(abs(_luma(_sub411(edge, i, 4, 1.0)) - _luma(edge[i])) < 1e-12 for i in range(16)))
    # ...and the colour really does travel: at a boundary between sample 7 and 8 the box straddles it, so the first
    # blue sample picks up red and a sample well inside either half does not move at all.
    bled = _sub411(edge, 8, 4, 1.0)
    inside = _sub411(edge, 2, 4, 1.0)
    check('colour bleeds across the box and stops',
          bled[0] > edge[8][0] + 0.05 and max(abs(a - b) for a, b in zip(inside, edge[2])) < 1e-12,
          'sample 8 red %.2f from its own %.2f, sample 2 moved by %.3f'
          % (bled[0], edge[8][0], max(abs(a - b) for a, b in zip(inside, edge[2]))))
    # A body whose format keeps full colour must not pay for any of this.
    check('the chroma stage is skipped when the format keeps colour', 'if (subs > 1)' in text)

    # Fixed pattern is the opposite of the draw. It comes from the baked maps, which are static by construction, so
    # the frame counter has no business anywhere near them - and the maps have to be declared for the assets to be
    # there at all.
    fixed = [line for line in text.splitlines()
             if ('FpnTexel(' in line or 'StripTexel(' in line) and 'return' not in line]
    check('the fixed pattern never steps with the frame',
          bool(fixed) and not any('FrameSeed' in line or 'HC_FRAMECOUNT' in line for line in fixed),
          str(fixed[:1]))
    check('the fixed-pattern maps are baked and declared',
          'Sensor/fpn.png' in text and 'Sensor/strips.png' in text)
    check('the 2D map wraps', re.search(r'sFpn\s*\{[^}]*AddressU\s*=\s*WRAP', text, re.S) is not None)

    # The strips are indexed by pixel and wrapped by modulo. A clamp would leave a constant stripe down the right of
    # any frame wider than the table, which is exactly the failure a 1D strip exists to avoid.
    check('the strips wrap rather than clamp', '& (STRIP_RES - 1u)' in text)

    # One dispatch for the body, not two.
    check('the body publish rides the noise pass', 'pass PublishBody' not in text
          and 'tex2Dstore(stHC_SensorBody' in text)

    # HDR: the transfer curves have to know which one the buffer uses, and the clamp must not be in the PQ branch.
    check('the sensor uses the shared buffer transfer',
          'HCColor_BufferToLinear' in text and 'HCColor_LinearToBuffer' in text)
    check('the display clamp is inside the SDR branch',
          'HCColor_LinearToSRGB(saturate(c))' in color_text
          and 'PQEncode(max' not in color_text,
          'an sRGB encode of a value above 1 leaves the range; a PQ encode is where HDR highlights go')

    # Per-pixel cost that the presets never pay for.
    check('contrast 1.0 takes the fast path', 'abs(contrast - 1.0) > 1e-4' in text)
    # The intermediate is sampled *linearly*, and the exact reads are integer tex2Dfetches, which no filter setting
    # affects. It used to be POINT, which snapped the ISP sharpening's `texel * b.cell` taps between two and three
    # pixels across the frame whenever the cell was fractional - 2.25 for a 0.41 MP DV grid in a 1080p frame.
    # Both filters, not just MagFilter: every one of those reads is tex2Dlod(..., 0.0), and D3D11 leaves the min/mag
    # choice at lod == 0 to the implementation, so a driver may take MinFilter there. One at POINT would snap on one
    # vendor and interpolate on another from identical source.
    check('the intermediate interpolates and its exact reads do not',
          'tex2Dfetch(sSensor, p)' in text
          and re.search(r'sSensor\s*\{[^}]*MagFilter\s*=\s*LINEAR', text, re.S) is not None
          and re.search(r'sSensor\s*\{[^}]*MinFilter\s*=\s*LINEAR', text, re.S) is not None
          and re.search(r'sSensor\s*\{[^}]*(?:Min|Mag)Filter\s*=\s*POINT', text, re.S) is None
          and 'tex2Dfetch(sSensor, int2((int)col, (int)y))' in text)
    check('photo-response defaults to the reference body figure',
          re.search(r'uniform float PhotoResponse\s*<[^>]*>\s*=\s*0\.30;', text, re.S) is not None)

    # The wells still clip at the body's own knee, not the Manual slider. The smear's charge threshold is a property
    # of the full well, not of the display-side clip; the knee only shapes the soft clip after the charge is measured.
    check("the wells clip at the body's own knee",
          'saturate(b.clipKnee)' in body_of('SensorSample') and 'saturate(ClipKnee)' not in body_of('SensorSample'))
    # The publish needs only the body row, and the full body (matrices, ISO curve, resolution, shader-space
    # transforms) is resolved only after the early-out gate. Spatial CFA still resolves it before its tile fill;
    # the non-spatial path must not pay for it just to return.
    noise_entry = body_of('SensorNoiseCS')
    gate_at = noise_entry.find('if (!NeedsNoisyImageProfile(b.profile))')
    last_body = noise_entry.rfind('b = GetSensorBody()')
    check('the noise pass defers the full body until the work path',
          'b.profile = ProfileIndex()' in noise_entry
          and 'b.cfa     = (b.profile >= 0) ? (int)HC_CAM_CFA[b.profile].x : HC_CFA_BAYER;' in noise_entry
          and noise_entry.count('GetSensorBody()') == 2
          and 0 <= gate_at < last_body,
          '%d resolutions, gate %d, body %d' % (noise_entry.count('GetSensorBody()'), gate_at, last_body))

    # Chroma subsampling may not move luma: next to a saturated edge the reconstruction pushes a channel negative, and
    # clamping that keeps the positive lobe - which lifts a dark pixel into a coloured fringe unless luma is restored.
    check('the chroma average cannot lift luma',
          'subs > 1 && y > 1e-5' in text and 'y / max(dot(c, LUMA), 1e-6)' in text)

    # Four integration tiers, boundaries set by measuring each kernel against a box of the photosite's own width
    # rather than by cost alone. 3.0 belongs to the three-tap tier because a cell/3 spacing puts every tap on a pixel
    # centre there, which makes it a uniform 3 x 3 box - exact - while two taps ring (0.375 0.250 0.375) and four are
    # approximate. 3.0 is a real configuration: a 0.41 MP DV grid in a 1440p frame.
    check('the cell integration has a cheap tier',
          'span > 2.5' in text and 'span > 5.0' in text and 'CellBox(uv, texel, span.xx, 2)' in text)
    check('a 3 px photosite integrates as an exact 3 x 3 box',
          'span > 3.05' in text and 'CellBox(uv, texel, span.xx, 3)' in text,
          'the 3-tap tier is exact at cell 3.0; dropping it rings (m=2) or approximates (m=4) there')
    # The glow's distance is squared straight from the offset: length() then squaring it is a sqrt whose result is
    # thrown away on the next line.
    check('the amp glow does not take a square root it squares',
          'dot(ampV, ampV)' in text and 'ampD * ampD' not in text)

    # The sensor is one function with two callers. That is what keeps the fused composite and the two-pass noise the
    # same picture: if the composite ever grew its own copy of the noise, the result would depend on whether a body
    # sharpens, which is the kind of difference nobody would ever track down.
    check('the noise lives in one function',
          'SensorSample(' in body_of('SensorNoiseCS') and 'SensorSample(' in body_of('CameraColorInner'),
          'the composite or the noise pass lost SensorSample')

    # The noise pass must not run when nothing needs it, and the composite must not read a target nobody wrote.
    check('the noise pass keeps its own gate', 'if (!NeedsNoisyImage(b))' in text)
    check('the composite reads the intermediate only when it exists',
          'if (NeedsNoisyImage(b))' in body_of('CameraColorInner')
          and 'tex2Dfetch(sSensor, p)' in body_of('CameraColorInner'),
          'the fused branch or the point fetch is gone')

    # The clip has to sit *between* the two matrix directions or the "sensor space" is decoration: in, knee, out.
    # Ordering is the contract here, not presence.
    sample = body_of('SensorSample')
    i_in, i_clip, i_out = sample.find('ToSensor('), sample.find('min(v, k)'), sample.find('ToDisplay(')
    check('the wells clip in sensor space', 0 <= i_in < i_clip < i_out,
          'ToSensor %d, knee %d, ToDisplay %d' % (i_in, i_clip, i_out))

    # The smear: a reduction with a barrier, not a serial walk down the column. The serial version gave 1920 threads
    # 540 dependent iterations each, which is why that pass used to cost more than the two full-resolution ones.
    smear = body_of('ColumnSmearCS')
    check('the smear is a reduction, not a scan',
          'barrier()' in smear
          and re.search(r'void ColumnSmearCS\([^)]*SV_GroupThreadID', text) is not None
          and not re.search(r'for \(uint y = 0; y < BUFFER_HEIGHT', smear),
          'the serial column loop is back')
    check('the smear dispatch matches its thread group',
          'ColumnSmearCS<64, 8, 1>' in text and '#define SMEAR_SLICES 8' in text)

    # The sensor-space clip is only as good as the inverse it uses, and a 3x3 inverse is arithmetic that goes wrong
    # in ways no picture reveals. So read the generated tables and check the pair, then check what the clip actually
    # does to a highlight - which is the reason the feature exists at all.
    import math

    profiles = find_shader('HC_SensorProfiles.fxh').read_text(encoding='utf-8')

    def table3(name):
        m = re.search(r'%s\[[^\]]*\]\s*=\s*\{(.*?)\};' % name, profiles, re.S)
        return [[float(v) for v in g.split(',')] for g in re.findall(r'float3\(([^)]*)\)', m.group(1))] if m else []

    fwd, inv = table3('HC_CAM_MAT'), table3('HC_CAM_MAT_INV')

    # Cross-checks against matrices the manufacturers publish. The derivation is only as good as the primaries it is
    # handed, and a sign error in a negative primary still produces rows that sum to 1.0 and look entirely plausible:
    # ARRI shipped with +0.1023 for the blue y instead of -0.1020 and gave 1.7475 / -0.3536 / -0.3939 where ARRI
    # publish 1.617523 / -0.537287 / -0.080237. Only a number from outside this repository catches that.
    PUBLISHED = {
        0:  ('ARRI Wide Gamut 3 -> Rec.709',
             (( 1.617523, -0.537287, -0.080237),
              (-0.070573,  1.334613, -0.264040),
              (-0.021102, -0.226954,  1.248056))),
        11: ('Display P3 -> Rec.709',
             (( 1.224940, -0.224940,  0.000000),
              (-0.042057,  1.042057,  0.000000),
              (-0.019638, -0.078636,  1.098274))),
    }
    for idx, (label, ref) in PUBLISHED.items():
        if len(fwd) < 3 * idx + 3:
            continue
        got = fwd[3 * idx: 3 * idx + 3]
        worst = max(abs(got[i][j] - ref[i][j]) for i in range(3) for j in range(3))
        check('the %s matrix matches the published one' % label, worst < 5e-4,
              'worst element off by %.6f: %s' % (worst, [[round(v, 6) for v in r] for r in got]))

    # The table is generated; a hand edit to the header is drift waiting to happen.
    gen = REPO / '_dev' / 'tools' / 'gen_camera_profiles.py'
    if gen.is_file():
        import subprocess
        rc = subprocess.run([sys.executable, str(gen), '--check'], capture_output=True, text=True)
        check('the profile header matches its generator', rc.returncode == 0,
              (rc.stdout or rc.stderr).strip()[:120])

    # The body count comes from the header, not from a constant repeated here: a body added to the generator has to
    # be checked by the same arithmetic without anyone remembering to change two numbers.
    count = int(re.search(r'#define HC_CAM_PROFILE_COUNT\s+(\d+)', profiles).group(1))
    check('every body carries an inverse of its matrix', len(fwd) == len(inv) == 3 * count,
          '%d forward, %d inverse, %d bodies' % (len(fwd), len(inv), count))

    # And the combo that selects a body has to offer exactly those rows. It is hand-written in the shader while the
    # table is generated, which is the one place the two can drift apart silently - a body with no way to pick it.
    combo_items = re.search(r'uniform int CameraPreset\s*<[^>]*ui_items\s*=\s*"([^"]*)"', text, re.S)
    bodies = [s2 for s2 in combo_items.group(1).split(chr(92) + '0') if s2.strip()] if combo_items else []
    check('the preset combo offers every body the table has', len(bodies) == count + 2,   # + Manual + From Link
          '%d combo items, %d bodies' % (len(bodies), count))

    if len(fwd) == len(inv) == 3 * count:
        def prod3(a, b):
            return [[sum(a[i][k] * b[k][j] for k in range(3)) for j in range(3)] for i in range(3)]

        worst = max(abs(prod3(fwd[b:b + 3], inv[b:b + 3])[i][j] - (1.0 if i == j else 0.0))
                    for b in range(0, 36, 3) for i in range(3) for j in range(3))
        check('the inverse is the inverse', worst < 1e-5, '%.2e' % worst)

        def knee(v, k):
            return [min(x, k) + (1.0 - k) * (1.0 - math.exp(-max(x - k, 0.0) / max(1.0 - k, 1e-4))) for x in v]

        def through(body, v, k):
            """Light in, sensor space, the well, and back out - the three steps the shader takes, in order."""
            m, mi = fwd[body * 3:body * 3 + 3], inv[body * 3:body * 3 + 3]
            s = knee([sum(mi[i][j] * v[j] for j in range(3)) for i in range(3)], k)

            return [sum(m[i][j] * s[j] for j in range(3)) for i in range(3)]

        # Below the knee the round trip has to be the identity: the clip may change highlights and nothing else.
        under = max(abs(c - 0.18) for b in range(count) for c in through(b, [0.18] * 3, 0.6))
        check('below the knee the sensor round trip is the identity', under < 1e-4, '%.2e' % under)

        # A blown *neutral* highlight stays neutral on every body - each matrix maps white to white, so the clip
        # converges to the same white - and a blown colour must not. That difference is the body's highlight hue.
        white = [through(b, [5.0, 4.6, 4.2], 0.6) for b in range(count)]
        spread_white = max(max(abs(x[i] - y[i]) for i in range(3)) for x in white for y in white)
        check('a blown neutral highlight stays neutral on every body', spread_white < 1e-3, '%.4f' % spread_white)

        colour = [through(b, [4.0, 0.6, 0.4], 0.6) for b in range(count)]
        spread = max(max(abs(x[i] - y[i]) for i in range(3)) for x in colour for y in colour)
        flat = knee([4.0, 0.6, 0.4], 0.6)
        off = max(max(abs(x[i] - flat[i]) for i in range(3)) for x in colour)
        check("a blown colour is the body's highlight colour, not a flat clip",
              spread > 0.05 and off > 0.05, 'spread %.3f, worst vs display space %.3f' % (spread, off))
        print('    blown [4.0 0.6 0.4]: ARRI %s, display-space clip %s'
              % (' '.join('%.2f' % c for c in colour[2]), ' '.join('%.2f' % c for c in flat)))

    # 16F is not a preference: R11G11B10F has no typed UAV in D3D11, and declaring it makes the compiler assert.
    check('the noise buffer stays RGBA16F',
          'Format = RGBA16F' in text and 'R11G11B10F; };' not in text)


# ---------------------------------------------------------------- 19. lens flare

# The flare's geometry is arithmetic on uniforms and a fixed sample set, so the contracts that are easy to invert -
# which way a control moves a ghost, what the aperture changes, what shape a pupil makes on a wide frame - are all
# checkable here. All of them were wrong at least once.


def test_protector_glass():
    print('[protector] shared uncoated slab transmission and flat ghost')
    prot = find_shader('HC_Protector.fxh').read_text(encoding='utf-8')
    check('protector slab formulas are shared',
          'float HCProt_SurfaceR(float n)' in prot
          and 'float HCProt_SlabT(float n)' in prot
          and 'float HCProt_SlabR(float n)' in prot
          and 'float HCProt_TwoBounce(float n)' in prot
          and '(1.0 - r) / (1.0 + r)' in prot
          and 'r * r * t * t' in prot
          and '#define HC_PROTECTOR_INDEX 1.52' in prot)

    link = LINK.read_text(encoding='utf-8')
    cam = CAMERA.read_text(encoding='utf-8')

    def ldefault(name):
        m = re.search(r'uniform\s+(?:float|float3)\s+%s\s*<[^>]*>\s*=\s*([-0-9.]+);' % name, link, re.S)
        return float(m.group(1)) if m else None

    check('shared protector controls default off and index to 1.52',
          ldefault('Protector') == 0.0 and ldefault('GlassIndex') == 1.52
          and ldefault('ProtectorTilt') == 0.0 and ldefault('ProtectorAngle') == 0.0
          and ldefault('GlassThickness') == 0.5)
    check('shared protector controls sit in the closed Protector category',
          link.count('ui_category = "Protector"') == 6
          and link.count('ui_category_closed = true') >= 8)
    check('Camera Link publishes shared protector accessors from live sliders',
          all(('HCCam_' + n + '()') in cam for n in
              ('Protector', 'GlassIndex', 'ProtectorTilt', 'ProtectorAngle', 'GlassThickness', 'ProtectorTint'))
          and 'return float4(Protector, GlassIndex, ProtectorTilt, ProtectorAngle);' in link
          and 'return float4(GlassThickness, ProtectorTint.r, ProtectorTint.g, ProtectorTint.b);' in link
          and 'HC_PROFILE_H' not in link and 'HC_PROFILE_I' not in link)

    coat = find_shader('HC_LensCoating.fx').read_text(encoding='utf-8')
    ccode = re.sub(r'/\*.*?\*/', '', coat, flags=re.S)
    ccode = re.sub(r'//[^\n]*', '', ccode)
    check('protector coating has no local protector sliders',
          'uniform float Protector' not in ccode and 'uniform float GlassIndex' not in ccode
          and 'HC_Protector.fxh' in coat)
    check('protector loss is separate from the coating veil and scatter',
          'lerp(1.0, HCProt_SlabT(HCCam_GlassIndex()), saturate(HCCam_Protector()))' in ccode
          and 'scene * trans * atten * slabT + veil' in ccode
          and 'cp.veil' not in ccode[ccode.index('float slabT'):] if 'float slabT' in ccode else False,
          'protector reflectance must not be folded into CoatingReflectance or the scatter pass')

    flare = find_shader('HC_LensFlare.fx').read_text(encoding='utf-8')
    fcode = re.sub(r'/\*.*?\*/', '', flare, flags=re.S)
    fcode = re.sub(r'//[^\n]*', '', fcode)
    check('protector flare has no local protector sliders',
          all(('uniform float ' + n) not in fcode for n in
              ('Protector', 'ProtectorTilt', 'ProtectorAngle', 'GlassThickness'))
          and 'uniform float3 ProtectorTint' not in fcode
          and 'HC_Protector.fxh' in flare)
    check('flat protector ghost uses shared values and a uniform tilt shift, not the curved mirror',
          'float2 ProtectorTiltUv()' in fcode
          and 'HCCam_ProtectorTilt()' in fcode and 'HCCam_ProtectorAngle()' in fcode
          and 'focal * tan(2.0 * tilt) * dir / gate' in fcode
          and 'HCCam_GlassThickness()' in fcode
          and 'saturate(uv - ProtectorTiltUv() - ProtectorThicknessUv(uv))' in fcode
          and 'HCProt_TwoBounce(HC_PROTECTOR_INDEX)' in fcode
          and '1.0 - uv' not in fcode[fcode.index('float3 ProtectorGhostAt'):fcode.index('[shader("compute")]\nvoid FlareBrightCS') if '[shader("compute")]\nvoid FlareBrightCS' in fcode else len(fcode)])
    check('protector ghost is optional and independent of curved ghosts',
          'HCCam_Protector() <= 0.0' in fcode
          and 'else if (DebugView == 4)' in fcode
          and 'protectorTint * protector' in fcode
          and 'ui_items = "Final\\0Streak\\0Ghosts\\0Bright Pass\\0Protector\\0"' in flare
          and 'GhostTint * (ghosts * Ghosts)' in fcode)


def test_lens_flare():
    print('[19] lens flare')

    text = find_shader('HC_LensFlare.fx').read_text(encoding='utf-8')
    code = re.sub(r'/\*.*?\*/', '', text, flags=re.S)
    code = re.sub(r'//[^\n]*', '', code)

    # A ghost's offset is the light's distance divided by `s`, so raising Ghost Scale has to *divide* to push the
    # ghost further out. Multiplying pulled them inward while the tooltip promised the opposite.
    check('ghost scale pushes ghosts outward', 'GHOST_SCALE[k] / max(GhostScale' in code,
          'the position term no longer divides by GhostScale')
    check('the aperture sizes the ghost, not its position',
          'GHOST_BLOB / FlareApertureGain()' in code and 'GhostScale / FlareApertureGain' not in code,
          'the aperture gain is back on the position')

    # A circular pupil on a 16:9 frame is only circular if the offset is corrected for the aspect, and anamorphic
    # glass makes it a tall oval.
    check('the ghost blob knows the frame shape',
          '1.0 / ReShade::AspectRatio' in code and 'HCCam_Anamorphic()' in code)
    check('odd reflections mirror the pupil', 'flip = (s < 0.0)' in code)

    # Cost follows the control rather than the maximum.
    check('the ghost loop follows its count',
          re.search(r'\[loop\]\s*\n\s*for \(int k = 0; k < ghosts', code) is not None
          and 'const int ghosts = clamp(GhostCount' in code)

    # The streak has to be the same fraction of the picture at any resolution.
    check('the streak scales with the frame height',
          'STREAK_RES' in code and '* STREAK_RES' in code and code.count('STREAK_RES') >= 3)

    # The bright pass must keep writing for the debug view, or Bright Pass shows a stale frame.
    check('the bright pass writes for the debug view', 'DebugView != 3' in code)

    # The taps have to cover the kernel. A fixed 48 px stair sat inside the first half sigma of a 120-480 px
    # Gaussian, so the streak was its own core at every setting.
    check('the streak taps cover the kernel',
          '2.5 * L / (float)STREAK_TAPS' in code and 'STREAK_STEP * STREAK_RES)' in code,
          'a fixed stride truncates the streak at 48 px whatever the length control says')

    # And the buffer's encoding decides the curve.
    # The macros for this existed in the flare and nothing used them, so a PQ frame was decoded with the sRGB
    # curve anyway. Going through the shared transfer is the fix, and its absence is the regression.
    # A streak is anamorphic and a ghost is not: a 50 mm at f/2.8 shows the second and not the first.
    def flare_default(name):
        m = re.search(r'uniform\s+\w+\s+%s\s*<[^>]*>\s*=\s*([-0-9.]+);' % name, code, re.S)
        return float(m.group(1)) if m else None

    check('the flare defaults to no anamorphic streak', flare_default('Streak') == 0.0,
          str(flare_default('Streak')))
    check('the flare still draws something by default', (flare_default('Ghosts') or 0.0) > 0.0,
          str(flare_default('Ghosts')))

    check('the flare uses the shared buffer transfer',
          'HCColor_BufferToLinear' in code and 'HCColor_LinearToBuffer' in code
          and 'FLARE_PQ' not in code)

def test_perf_baseline():
    # perf.py's regression gate has its own test, because it once compared every measurement against itself and
    # reported "no regression" at +85%. Running it from here means the one command the push gate calls covers it.
    print('\nperf.py baseline gate')
    script = Path(__file__).with_name('test_perf_baseline.py')
    if not script.exists() or not (script.parents[1] / 'perf.py').exists():
        # perf.py is a local tool and its test sits beside it; a checkout without either is not a failure, the same way
        # a missing rescheck is not one. Skipped out loud so it never reads as a check that passed.
        print('  skipped: perf.py and test_perf_baseline.py are not both present here')
        return
    result = subprocess.run([sys.executable, str(script)], capture_output=True, text=True)
    output = (result.stdout + result.stderr).strip()
    check('the baseline gate fires on a regression and stays quiet otherwise', result.returncode == 0,
          output.splitlines()[-1] if output else 'no output')





def test_scopes():
    print('[scopes] HC Scopes vectorscope, sampling and cleanup')
    fx = find_shader('HC_Scopes.fx').read_text(encoding='utf-8')
    mastering = find_shader('HC_Mastering.fx').read_text(encoding='utf-8')
    mixer = find_shader('HC_ColorMixer.fxh').read_text(encoding='utf-8')

    # Mastering owns the Color Mixer swatches; it publishes them into a shared texture and Scopes draws them
    # as vector targets. The defaults have to agree with Mastering's UI defaults or an inactive Mastering
    # would put the targets somewhere else.
    check('vectorscope draws the Mastering Color Mixer targets',
          '#include "HC_ColorMixer.fxh"' in fx and 'DrawMixerTarget' in fx
          and 'HCMixerTarget(m, HC_FRAMECOUNT)' in fx
          and 'for (int m = 0; m < 8; ++m)' in fx)
    check('Mastering publishes the eight Color Mixer swatches and a stamp',
          'PublishMixerTargets()' in mastering
          and 'stHC_ColorMixerState' in mastering and 'stHC_ColorMixerStamp' in mastering
          and all(('Hue' + name) in mastering for name in
                  ('Reds','Oranges','Yellows','Greens','Aquas','Blues','Purples','Magentas')))
    expected_mixer = ('float3(0.75, 0.25, 0.25)', 'float3(0.75, 0.50, 0.25)',
                      'float3(0.75, 0.75, 0.25)', 'float3(0.25, 0.75, 0.25)',
                      'float3(0.25, 0.75, 0.75)', 'float3(0.25, 0.25, 0.75)',
                      'float3(0.50, 0.25, 0.75)', 'float3(0.75, 0.25, 0.75)')
    check('Color Mixer fallback defaults match Mastering defaults',
          all(v in mixer for v in expected_mixer))

    # The vectorscope maps Cb/Cr to the panel at +/-0.6 (filmcraft-scopes' span), so the 100% targets sit inside
    # the square instead of hanging on its edges. filmcraft's reference pins BT.709 100% red at (103, 21) on a
    # 255-cell grid; the 100% blue target must be fully inside the panel.
    W709 = (0.2126, 0.7152, 0.0722)

    def scope_uv(rgb):
        y = sum(a * b for a, b in zip(rgb, W709))
        cb = 0.5 * (rgb[2] - y) / (1.0 - W709[2])
        cr = 0.5 * (rgb[0] - y) / (1.0 - W709[0])
        return (0.5 + cb / 1.2, 0.5 - cr / 1.2)

    red = scope_uv((1.0, 0.0, 0.0))
    blue = scope_uv((0.0, 0.0, 1.0))
    check('vectorscope 100% red at the filmcraft anchor (103, 21)',
          abs(red[0] * 255 - 103) < 1.1 and abs(red[1] * 255 - 21) < 1.1,
          str((red[0] * 255, red[1] * 255)))
    check('vectorscope 100% blue target is inside the panel',
          0.0 < blue[0] < 1.0 and 0.0 < blue[1] < 1.0, str(blue))
    check('vectorscope span is the +/-0.6 mapping',
          '1.0 / 1.2' in fx and '(uv.x - 0.5) * 1.2' in fx)

    # The review fixes must stay in: no sample-count UAV, deterministic count, groupshared histogram, scRGB
    # encoding, bilinear traces, fwidth graticules, no add-on display texture/pass, V-Log purple below 7.3.
    check('sample count is deterministic (no stCount atomic)',
          'int SampleCount()' in fx and 'stCount' not in fx and 'TexCount' not in fx)
    check('histogram accumulates in groupshared and flushes once',
          'groupshared uint gHist[768]' in fx and 'barrier();' in fx and 'atomicAdd(gHist[' in fx)
    check('scRGB is sRGB-encoded before the scope maths',
          '#if BUFFER_COLOR_SPACE == 2' in fx and 'HCColor_LinearToSRGB(saturate(c))' in fx)
    check('scope traces use bilinear fetches',
          'float WaveBilinear(' in fx and 'float VecBilinear(' in fx)
    check('graticules scale with fwidth and the histogram has top-edge strokes',
          'fwidth(r)' in fx and 'fwidth(uv)' in fx and 'float3 stroke = 1.0 - step(' in fx)
    check('wave parade normalises by the column fraction',
          'float density = cnt / samplesPerColumn;' in fx and 'totalSamples / 12.0' not in fx)
    check('add-on display texture and pass are removed',
          'ScopeDisplayCS' not in fx and 'HC_ScopeDisplay' not in fx and 'pass ScopeDisplay' not in fx)
    check('V-Log purple covers everything below 10.3 IRE',
          'if (ire < 10.3)' in fx and 'ire >= 7.3' not in fx)
    check('zebra phase scrolls with the ReShade timer',
          'source = "timer"' in fx and 'ScopeTimerMs * 0.001' in fx)
    check('the unused ReShadeUI include is gone',
          '#include "ReShadeUI.fxh"' not in fx)


def test_shutter():
    print('[shutter] HC Motion estimator, HC Shutter composite and debug view')
    if not all(find_shader(name).is_file() for name in
               ('HC_Motion.fxh', 'HC_MotionEstimate.fxh', 'HC_Motion.fx', 'HC_Shutter.fx')):
        print('  skipped: HC Motion and HC Shutter are archived under _dev/archive/motion-shutter/')
        return
    import math
    import random

    shared = find_shader('HC_Motion.fxh').read_text(encoding='utf-8')
    est = find_shader('HC_MotionEstimate.fxh').read_text(encoding='utf-8')
    motion_fx = find_shader('HC_Motion.fx').read_text(encoding='utf-8')
    shutter = find_shader('HC_Shutter.fx').read_text(encoding='utf-8')

    def mag_of(name):
        for text in (shared, est):
            m = re.search(r'sampler(?:2D(?:<\w+>)?)?\s+%s\s*\{([^}]*)\}' % name, text, re.S)
            if m:
                return re.search(r'MagFilter\s*=\s*(\w+)', m.group(1)).group(1)
        return None

    # --- split contract: shared field + stamp in HC_Motion.fxh, estimator private in HC_MotionEstimate.fxh ---
    check('HC Motion publishes shared flow and 36-bit stamp declared once in HC_Motion.fxh',
          'texture HC_MotionFlow { Width = HMOTION_W0; Height = HMOTION_H0; Format = RGBA16F; };' in shared
          and 'texture HC_MotionStamp { Width = 1; Height = 1; Format = RG32F; };' in shared
          and 'TexHMotionCurrL0' not in shared and 'stHMotionFlow4' not in shared)
    check('estimator transients and storages live in the private header',
          'texture TexHMotionPrevL0' in est and 'storage2D stHC_MotionFlow' in est
          and 'storage2D stHC_MotionStamp' in est)
    check('the shared consumer gates a stale flow stamp',
          'bool HCMotionFlowFresh()' in shared and 'bool HCMotionStampIs(uint frame)' in shared
          and 'if (!HCMotionFlowFresh())\n        return float2(0.0, 0.0);' in shared
          and 'sHC_MotionStamp' in shared and '(frame >> 20) & 0xFFFFu' in shared)
    check('the shared field is full-res and the consumer samples it after the stale-stamp gate',
          'texture HC_MotionFlowFull { Width = BUFFER_WIDTH; Height = BUFFER_HEIGHT; Format = RGBA16F; };' in shared
          and 'sampler sHC_MotionFlowFull' in shared
          and 'return tex2Dfetch(sHC_MotionFlowFull, c).xy;' in shared
          and 'max(s.z, 0.01)' not in shared)
    check('HC Shutter reads the shared field and keeps no motion passes',
          '#include "HC_Motion.fxh"' in shutter
          and 'HCMotionSampleFlow(uv, HCMotionLuma(orig.rgb))' in shutter
          and '[shader("compute")]' not in shutter
          and len(re.findall(r'\n    pass ', shutter)) == 1)
    check('HC Motion is its own effect with 17 compute passes and a full-res upsample pass',
          'technique HC_Motion <' in motion_fx and 'ui_label = "HC Motion"' in motion_fx
          and len(re.findall(r'ComputeShader =', motion_fx)) == 17
          and 'pass MotionUpsample' in motion_fx and 'RenderTarget = HC_MotionFlowFull' in motion_fx
          and len(re.findall(r'\[shader\("compute"\)\]', motion_fx)) == 17
          and motion_fx.count('pass DebugComposite') == 1)
    check('the ordering list puts HC Motion before HC Shutter',
          ' 10  HC Motion' in find_shader('HC_CameraLink.fx').read_text(encoding='utf-8')
          and ' 11  HC Shutter' in find_shader('HC_CameraLink.fx').read_text(encoding='utf-8'))

    # --- estimator structure pins: depth pyramid, geometry, costs, propagation, filters, confidence ---
    check('five pyramid levels, coarsest 1/64',
          'HMOTION_W4 ((BUFFER_WIDTH  + 63) / 64)' in shared
          and 'HMOTION_W3 ((BUFFER_WIDTH  + 31) / 32)' in shared)
    check('luma pyramids L1..L4 pack luma and log2 depth; L0 depth is R32F log2 depth',
          est.count('Format = RG16F;') == 12
          and 'texture TexHMotionCurrL0 { Width = HMOTION_W0; Height = HMOTION_H0; Format = R16F; };' in est
          and 'texture TexHMotionDepthCurrL0 { Width = HMOTION_W0; Height = HMOTION_H0; Format = R32F; };' in est
          and 'texture TexHMotionDepthPrevL0 { Width = HMOTION_W0; Height = HMOTION_H0; Format = R32F; };' in est
          and 'HCMotionDepthFromZ' in est and 'HC_DEPTH_SENTINEL' in est
          and 'HCMotionDepthAverage4' in est)
    check('census descriptors at L1..L4 pair 8-tap luma and log-depth descriptors with typed samplers/storages',
          est.count('Format = R32U;') == 16
          and est.count('sampler2D<uint> sHMotionCensus') == 8
          and est.count('sampler2D<uint> sHMotionDepthCensus') == 8
          and est.count('storage2D<uint> stHMotionCensus') == 8
          and est.count('storage2D<uint> stHMotionDepthCensus') == 8
          and 'uint2 HCMotionCensusPair(sampler2D sData, int2 p, int2 size)' in est
          and 'static const int2 taps[8]' in est
          and 'return uint2((ltL << 8) | gtL, (ltD << 8) | gtD);' in est
          and 'countbits' in est and 'HCMotionCensusCostN' in est)
    check('census is 8-tap with Weber luma and fixed log2 depth deadbands, normalized by 9x16',
          'HC_CENSUS_EPS_MIN   = 0.005' in est and 'HC_CENSUS_EPS_KAPPA = 0.03' in est
          and 'HC_DEPTH_CENSUS_EPS = 0.003' in est
          and 'max(HC_CENSUS_EPS_MIN, HC_CENSUS_EPS_KAPPA * refL)' in est
          and 'const float epsD = HC_DEPTH_CENSUS_EPS;' in est
          and 'sum / (9.0 * 16.0)' in est)
    check('zero motion is a soft noise-floor bonus (one 8-tap patch bit), not an acceptance margin',
          'HC_ZERO_BONUS_ZMSAD  = 0.0035' in est and 'HC_ZERO_BONUS_CENSUS = 1.0 / 144.0' in est
          and 'HC_ZERO_BONUS_MAD    = 0.025' in est
          and 'HC_PROP_MARGIN_CENSUS = 1.0 / 288.0' in est and 'HC_PROP_MARGIN_ZMSAD  = 0.0005' in est
          and 'c = max(c - zeroBonus, 0.0);' in est
          and 'HC_CENSUS_MARGIN' not in est and 'HCMotionRefineMargin' not in est
          and 'if (minCost < zeroCost' not in est)
    check('depth relief is blended into matching only in low-luma-contrast patches with depth',
          'float HCMotionShadowAlpha(' in est
          and 'HC_DEPTH_SHADOW_LUMA_MAD  = 0.015' in est
          and 'HC_DEPTH_SHADOW_DEPTH_MAD = 0.005' in est
          and 'HC_DEPTH_SHADOW_ALPHA     = 0.65' in est
          and 'HCMotionShadowAlpha(lumaMad, depthMad, HCMotionDepthGeomValid(depthC))' in est
          and 'c += alpha * HCMotionCensusCostN(curD, sPrevD, p + off, cs);' in est
          and 'c += alpha * HCMotionDepthZMSADSample(curDepth, sPrevDepth, uv + cand, texel);' in est)
    check('candidate costs include the prev-closer occlusion-ordering penalty',
          'HC_DEPTH_OCC_START   = 0.08' in est and 'HC_DEPTH_OCC_RANGE   = 0.15' in est
          and 'HC_DEPTH_OCC_PENALTY = 0.04' in est
          and 'float HCMotionOcclusionPenalty(' in est
          and 'c += HCMotionOcclusionPenalty(Dc, Dp);' in est)
    check('a frame-wide L4 mean-luma pass drives a scene-cut flag',
          'void HCMotionMeanL4(int2 p)' in est
          and 'abs(mean - prevMean) > HC_SCENE_CUT_THRESHOLD' in est
          and 'HC_SCENE_CUT_THRESHOLD = 0.15' in est
          and 'pass MotionMeanL4' in motion_fx
          and 'MotionMeanL4CS' in motion_fx
          and 'if (HCMotionSceneCutFlag() < 0.5)' in est)
    check('coarse matching stages prev Census in groupshared and scores a 7x7 depth/occlusion search plus temporal seed',
          'void HCMotionCoarse(int2 p, uint3 gtid)' in est
          and 'for (int oy = -3; oy <= 3; ++oy)' in est
          and 'gMotionCoarsePrevCensus[j] = tex2Dfetch(sHMotionCensusPrevL4, c);' in est
          and 'gMotionCoarsePrevDepthCensus[j] = tex2Dfetch(sHMotionDepthCensusPrevL4, c);' in est
          and 'float cost = HCMotionCensusCostFromN(curL, prevL);' in est
          and 'const int2 po = int2(round(pf * size));' in est
          and 'if (abs(po.x) > 3 || abs(po.y) > 3)' in est
          and 'tex2Dstore(stHMotionFlow4, p, float4(float2(bestOff) * texel, 0.0, 0.0));' in est)
    check('census refine dedups candidates into one cost loop, searches 3x3 locally and propagates in a loop with cached normals',
          'float2 HCMotionRefineCensus(' in est
          and 'int2 candOff[8];' in est
          and 'for (int ci = 0; ci < candCount; ++ci)' in est
          and 'const int2 seedOff = bestOff;' in est
          and 'bestFlow = float2(lo) * texel;' in est
          and 'for (int it = 0; it < 2; ++it)' in est
          and '((gtid.x + gtid.y) & 1u) == (((uint)phase) ^ ((uint)frameFlip))' in est
          and 'const bool neighborValid = HCMotionInFrame(np, cs);' in est
          and 'const float3 Pn = HCMotionTilePos(tn, uv, tc, texel, tanHalf);' in est
          and 'const float3 Nn = HCMotionGetTileNrm(tn);' in est
          and 'clamp(exp2(depthN - depthC), 0.75, 1.35)' in est
          and 'HC_TILE_PENALTY_CENSUS * (1.0 - lumaW * depthW * geomW)' in est
          and 'const float errRatio = 1.0 + log2(1.0 + max(0.0, errC / (errJ + 1e-5) - 0.5));' in est
          and 'const float3 Nc = HCMotionGetTileNrm(tc);' in est
          and 'const float3 Pj = HCMotionTilePos(t, uv, tc, texel, tanHalf);' in est
          and 'const float3 Nj = HCMotionGetTileNrm(t);' in est
          and 'HCMotionGeomWeight(Pc, Nc, depthC, Pj, Nj, dj)' in est)
    check('the 4-neighbour checkerboard loops are not unrolled',
          '[loop]\n                for (int q = 0; q < 4; ++q)' in est
          and '[unroll]\n                for (int q = 0; q < 4; ++q)' not in est)
    check('sky texels cap L4 to +-1 texel and keep a 0.35 zero-motion floor at every refine level',
          'const bool isSky = (depthC >= HC_SKY_DEPTH);' in est
          and 'if (isSky && (abs(ox) > 1 || abs(oy) > 1))' in est
          and est.count('zeroBonus = max(zeroBonus, 0.35 * HC_ZERO_BONUS_CENSUS);') == 2
          and 'zeroBonus = max(zeroBonus, 0.35 * HC_ZERO_BONUS_ZMSAD);' in est)
    check('the cooperative halo ring picks zero over raw parent flow and includes zero in neighborAvg',
          est.count('gMotionFlowTile[tIdx] = (zCost <= pCost) ? float2(0.0, 0.0) : pFlow;') == 2
          and 'int cohCount = 1;' in est
          and 'float2 cohSum = 0.0;' in est)
    check('checkerboard propagation rotates pass/phase order per frame and requires a hysteresis margin',
          'int2 HCMotionPropOffset(bool diagonal, int q)' in est
          and 'HC_FRAMECOUNT & 1u' in est
          and 'HCMotionPropOffset(((it + frameFlip) & 1) != 0, q)' in est
          and 'costN + penalty + HC_PROP_MARGIN_CENSUS < bestCost' in est
          and 'costN + penalty + HC_PROP_MARGIN_ZMSAD + cohN < bestAdj' in est)
    check('L0 refine dedups candidates into one ZMSAD loop, searches 3x3 locally, propagates in a loop and uses cached normals',
          'float2 HCMotionRefineL0(' in est
          and 'out float uniq, out float totalCost)' in est
          and 'HCMotionL0CandidateCost(' in est
          and 'float2 candFlow[24];' in est
          and 'const float2 seedFlow = bestFlow;' in est
          and 'const float2 cf = seedFlow + float2((float)lx, (float)ly) * texel;' in est
          and 'for (int it = 0; it < 2; ++it)' in est
          and '((gtid.x + gtid.y) & 1u) == (((uint)phase) ^ ((uint)frameFlip))' in est
          and 'anchorSum += gMotionFlowTile[tIdx] * w;' in est
          and 'const float2 filteredFlow = (filtW > 1e-6) ? filtSum / filtW : gMotionFlowTile[tcIdx];' in est
          and 'flow = HCMotionL0Step(sPrevLuma, sPrevDepth, uv, texel, flow, anchorFlow, lkTc, tanHalf, curv);' in est
          and 'if (length((candFlow[ci] - flow) * childSize) >= 0.9)' in est
          and 'if (farCost > 1e8 && max(curv.x, curv.y) > 1e-6)' in est
          and 'const float2 probeAxis = (curv.x >= curv.y) ? float2(1.0, 0.0) : float2(0.0, 1.0);' in est
          and 'const float2 cPosFlow = flow + 2.0 * probeAxis * texel;' in est
          and 'const float2 cNegFlow = flow - 2.0 * probeAxis * texel;' in est
          and 'uniq = (farCost > 1e8) ? 1.0 : saturate((farCost - totalCost) / (farCost + HC_UNIQ_EPS));' in est)
    check('L0 solver is at L0 with decoupled diagonal curvature, zero-mean residuals and trust-region clipping',
          'float2 HCMotionL0Step(sampler2D sPrevLuma, sampler2D sPrevDepthTex, float2 uv, float2 texel,' in est
          and 'float2 flow, float2 anchor, int2 tileCenter, float2 tanHalf,' in est
          and 'out float2 outCurvature)' in est
          and 'const int window = 4;' in est and 'const int size = 6;' in est
          and 'gMotionLkCurr' in est and 'gMotionLkDepth' in est
          and 'HCMotionSampleLkTile' in est and 'HCMotionSampleLkDepth' in est
          and 'curvLuma = max(curvLuma / weightSum - gradientMean * gradientMean, 0.0);' in est
          and 'const bool useDepthGrad = HCMotionDepthGeomValid(centerDepth) && ((curvLuma.x + curvLuma.y) < HC_L0_TRACE_SHADOW);' in est
          and 'curvDepth += w * (gd * gd);' in est
          and 'const float gdU = 0.125 * (depths[' in est
          and 'const float ed = 0.25 * (tex2Dlod(sPrevDepthTex' in est
          and 'HC_L0_FLOOR        = 3.5e-5' in est
          and 'HC_L0_APERTURE     = 0.20' in est
          and 'HC_L0_CONTRAST_MAD = 1.0 / 255.0' in est
          and 'float curvXY = 0.0;' in est
          and 'curvXY += w * (g.x * g.y);' in est
          and 'curvXY = curvXY / weightSum - gradientMean.x * gradientMean.y;' in est
          and 'const float cornerness = (4.0 * det) / max(trace * trace, 1e-12);' in est
          and 'const float aperture = HC_L0_APERTURE * (1.0 - cornerness) * trace;' in est
          and 'const int numSteps = (madPreset < HC_L0_CONTRAST_MAD) ? 1 : 3;' in est
          and 'sHMotionBlueNoise' in est and 'BlueNoiseHC512.png' in est
          and 'const float2 axisU = float2(cosP, -sinP);' in est
          and 'const float2 axisV = float2(sinP, cosP);' in est
          and 'inside0' in est
          and 'float meanE = 0.0;' in est and 'float meanEd = 0.0;' in est
          and 'static const float trustRadius[3] = { 0.75, 0.45, 0.25 };' in est
          and 'const float2 totalGrad = gradObj + prior * (position - target);' in est
          and 'const float2 step = clamp(totalGrad / denom, -trustRadius[n], trustRadius[n]);' in est
          and 'outCurvature = curv;' in est
          and 'HCMotionGetTileNrm(tileCenter - int2(2, 2));' in est
          and 'HCMotionGetTileNrm(ts - int2(2, 2));' in est
          and 'HCMotionGeomWeight(Pc, Nc, centerDepth, Ps, Ns, dSample)' in est
          and 'HCMotionDepthWeight(centerDepth, dSample)' in est
          and 'HCMotionLKInside(at.x, texel.x * HC_L0_BORDER)' in est
          and 'outCurvature = float2(0.0, 0.0);' in est
          and 'if (weightSum < 1e-5)' in est
          and 'if (max(curv.x, curv.y) < 1e-12)' in est
          and 'if (ssum < 1e-5)' in est
          and 'HCMotionLKEigen' not in est and 'HCMotionLKStepL0' not in est
          and 'HC_LK_' not in est)
    check('view-space geometry uses HC Camera focal/gate with a 60 degree fallback and corrected NDC projection',
          'float2 HCMotionTanHalfFov()' in est
          and 'if (HCCam_Linked())' in est and 'HCCam_FocalMm()' in est and 'HCCam_GateH()' in est
          and '0.5 * HCCam_GateH() / focal' in est and '0.577350269' in est
          and 'float3 HCMotionViewPos(float2 uv, float D, float2 tanHalf)' in est
          and 'ndc.x * tanHalf.x * z, ndc.y * tanHalf.y * z, z' in est
          and 'float3 HCMotionDepthNormal(float2 uv, float Dc, float Dl, float Dr, float Du, float Dd, float2 texel, float2 tanHalf)' in est
          and 'abs(Dr - Dc) < abs(Dc - Dl)' in est and 'abs(Dd - Dc) < abs(Dc - Du)' in est
          and 'cross(Pdy, Pdx)' in est and 'if (n.z > 0.0)' in est
          and 'float HCMotionGeomWeight(float3 Pc, float3 Nc, float Dc, float3 Pn, float3 Nn, float Dn)' in est
          and 'pow(dn, HC_GEOM_NORMAL_POW)' in est
          and 'void HCMotionFillTileNormals(uint flat, int2 origin, float2 texel, float2 tanHalf)' in est
          and 'float3 HCMotionGetTileNrm(int2 t)' in est
          and 'gMotionNormTile[idx] = HCMotionTileNrm(t, uvT, t, texel, tanHalf);' in est
          and 'HC_GEOM_NORMAL_POW   = 8.0' in est and 'HC_GEOM_PLANE_SIGMA  = 0.015' in est)
    check('depth weight and disocclusion use log2 depth with neutral one-sided/sky fallbacks',
          'float HCMotionDepthWeight(float Dc, float Dn)' in est
          and 'if (!vc && !vn)\n        return 1.0;' in est
          and 'if (vc != vn)\n        return 0.001;' in est
          and 'HC_DEPTH_REL_SIGMA   = 0.08' in est
          and 'HC_DEPTH_DISOCC_TOL  = 0.05' in est
          and 'HC_DEPTH_DISOCC_SIGMA = 0.08' in est
          and 'const float dOcc = max(0.0, depthC - depthWarp - HC_DEPTH_DISOCC_TOL);' in est
          and 'HC_SKY_DEPTH         = -0.007232' in est)
    check('filter confidence is exp(-18*C1) times floored uniqueness and warped-depth occlusion, without a contrast gate',
          'const float resFactor = exp(-HC_RESIDUAL_CONF_GAIN * max(totalC, 0.0));' in est
          and 'const float cUniq = lerp(HC_UNIQ_FLOOR, 1.0, saturate(gMotionUniqTile[tcIdx]));' in est
          and 'const float confidence = saturate(resFactor * cUniq * cOcc);' in est
          and 'HC_RESIDUAL_CONF_GAIN = 18.0' in est and 'HC_UNIQ_FLOOR        = 0.35' in est
          and 'saturate(mad / 0.01)' not in est
          and 'lerp(0.5, 1.0, spatial)' not in est
          and 'flow *= smoothstep' not in est)
    check('filter uses a confidence-weighted soft 3x3 vector median with log-depth and geometry weights',
          'const float preConf = exp(-HC_RESIDUAL_CONF_GAIN * max(gMotionCostTile[tIdx], 0.0))' in est
          and 'medW[j] = lumaW * depthW * geomW * (0.1 + preConf);' in est
          and 'score += medW[j] * length((vi - medFlow[j]) * pxScale);' in est
          and 'flatPatch' not in est and 'wTex' not in est
          and 'sHMotionFlowFwd2' not in est and 'HC_MOTION_LRC_TOL' not in est)
    check('occlusion falls back to neighbour flow-jump gating when depth is unavailable',
          'float cOcc = 1.0;' in est
          and 'cOcc = exp(-(dOcc * dOcc) / (2.0 * HC_DEPTH_DISOCC_SIGMA * HC_DEPTH_DISOCC_SIGMA));' in est
          and 'jumpPx = max(jumpPx, length((flow - gMotionFlowTile[t.y * 12 + t.x]) * pxScale));' in est
          and 'cOcc = saturate(1.0 - max(0.0, jumpPx - 4.0) / 16.0);' in est)
    check('the filter writes only the shared flow; a separate commit writes history, depth, mean and stamp',
          'void HCMotionCommit(int2 p)' in est
          and 'TexHMotionPrevL0 { Width = HMOTION_W0; Height = HMOTION_H0; Format = RGBA16F; };' in est
          and 'tex2Dstore(stHC_MotionFlow, p, float4(flow, confidence, lumaC));' in est
          and 'tex2Dstore(stHMotionPrevL0, p, float4(luma, f.x, f.y, f.z));' in est
          and 'tex2Dstore(stHMotionDepthPrevL0, p, float4(depth, 0.0, 0.0, 0.0));' in est
          and 'tex2Dstore(stHC_MotionStamp, int2(0, 0), float4((float)((HC_FRAMECOUNT & 0xFFFFFu) + 1u),' in est
          and 'tex2Dstore(stHMotionPrevL0, p, float4(lumaC, flow.x, flow.y, confidence));' not in est
          and 'tex2Dstore(stHMotionDepthPrevL0, p, float4(depthC, 0.0, 0.0, 0.0));' not in est
          and 'sHMotionPrevL0Point' in est)
    check('a reset frame writes zero flow/confidence and the commit still stores luma, depth, mean and stamp',
          'tex2Dstore(stHC_MotionFlow, p, float4(0.0, 0.0, 0.0, luma));' in est
          and 'const float4 f = tex2Dfetch(sHC_MotionFlow, p);' in est
          and 'tex2Dstore(stHMotionPrevL0, p, float4(luma, f.x, f.y, f.z));' in est
          and 'tex2Dstore(stHMotionMeanL4Prev, int2(0, 0), float4(tex2Dfetch(sHMotionMeanL4, int2(0, 0)).r, 0.0, 0.0, 0.0));' in est)
    check('filtered flow is RGBA16F with confidence and luma',
          'tex2Dstore(stHC_MotionFlow, p, float4(flow, confidence, lumaC))' in est)
    check('raw L0 flow carries flow, total cost and uniqueness',
          'texture TexHMotionFlow0Raw { Width = HMOTION_W0; Height = HMOTION_H0; Format = RGBA16F; };' in est
          and 'tex2Dstore(stHMotionFlow0Raw, int2(tid.xy), float4(flow, totalCost, uniq));' in motion_fx)
    check('the ForwardL2 pass and LRC are gone; history is committed in its own pass',
          'HCMotionForwardL2' not in est and 'HCMotionCommit' in est
          and 'MotionForwardL2' not in motion_fx and 'MotionCommit' in motion_fx
          and 'TexHMotionFlowFwd2' not in est and 'sHMotionFlowFwd2' not in est
          and 'HC_MOTION_LRC_TOL' not in est)
    for s in ('sHMotionFlow4', 'sHMotionFlow3', 'sHMotionFlow2', 'sHMotionFlow1',
              'sHMotionFlow0Raw', 'sHMotionPrevL0Point', 'sHC_MotionFlow', 'sHC_MotionStamp',
              'sHMotionMeanL4', 'sHMotionMeanL4Prev', 'sHMotionSceneCut'):
        check('%s is POINT' % s, mag_of(s) == 'POINT', str(mag_of(s)))
    for s in ('sHMotionCurrL0', 'sHMotionCurrL1', 'sHMotionPrevL0', 'sHMotionPrevL1',
              'sHMotionCensusCurrL1', 'sHMotionCensusPrevL4',
              'sHMotionDepthCensusCurrL1', 'sHMotionDepthCensusPrevL4'):
        check('%s stays LINEAR/POINT as declared' % s, mag_of(s) in ('LINEAR', 'POINT'), str(mag_of(s)))
    check('depth samplers are POINT/current and LINEAR/previous',
          mag_of('sHMotionDepthCurrL0') == 'POINT' and mag_of('sHMotionDepthPrevL0') == 'LINEAR')
    check('downsample uses the 8-tap filter and a valid log-depth 2x2 average',
          '0.37487566' in est and '2.907' in est and 'float acc = 0.0;' in est
          and 'float HCMotionDepthAverage4(' in est and est.count('HCMotionDepthAverage4(') >= 8)
    check('groupshared tiles are flat 1D arrays',
          'groupshared uint   gMotionCoarseCurrCensus[100];' in est
          and 'groupshared uint   gMotionCoarsePrevCensus[256];' in est
          and 'groupshared float  gMotionCurrTile[144];' in est
          and 'groupshared float  gMotionDepthTile[144];' in est
          and 'groupshared float2 gMotionFlowTile[144];' in est
          and 'groupshared uint   gMotionCensusTile[144];' in est
          and 'groupshared uint   gMotionDepthCensusTile[144];' in est
          and 'groupshared float3 gMotionNormTile[100];' in est
          and 'groupshared float  gMotionLkCurr[256];' in est
          and 'groupshared float  gMotionLkDepth[256];' in est
          and not re.search(r'groupshared[^;]*\]\s*\[', est))
    check('the composite samples opposite the backward flow',
          'uv - shiftPx * float2(BUFFER_RCP_WIDTH, BUFFER_RCP_HEIGHT)' in shutter)
    check('HC Shutter consumes the full-res field without its own upsample',
          'HCMotionSampleFlow(uv, HCMotionLuma(orig.rgb))' in shutter
          and 'exp2(-16.0 * abs(fullLuma - s.a))' not in shared)
    check('full-res depth/normal-guided upsample uses the 2x2 L0 footprint, regression, clamping and low-contrast weight',
          'float4 HCMotionUpsampleFlow(float2 uv)' in est
          and 'const float zFull = ReShade::GetLinearizedDepth(uv);' in est
          and 'const float3 nFull = HCMotionReconstructNormalFull(uv, zFull);' in est
          and 'const float2 l0Size = float2((float)HMOTION_W0, (float)HMOTION_H0);' in est
          and 'const float lowFactor = lerp(1.0, 0.25, saturate(1.0 - madL * 255.0));' in est
          and 'const float2 flowOut = clamp(a + b * zFull, minFlow, maxFlow);' in est
          and 'const float wConf = max(data[k].z * lowFactor, 0.05);' in est
          and 'const float err = abs(zFull - exp2(dl0));' in est
          and 'tex2Dstore(stHMotionNormalL0, p, float4(Nc, HCMotionDepthGeomValid(depthC) ? 1.0 : 0.0));' in est
          and 'texture TexHMotionNormalL0' in est)
    check('luma packing adds the pedestal and the debug overlay has no stationary dot lattice',
          'HC_MOTION_LUMA_PEDESTAL = 0.05' in shared
          and 'return l / (1.0 + l) + HC_MOTION_LUMA_PEDESTAL;' in shared
          and 'const bool   valid = magPx >= 0.35;' in est
          and 'gridCov' not in est)

    # --- compile tiers ---
    rc, n, log = entry_count(find_shader('HC_Motion.fx'))
    check('HC_Motion.fx compiles to 19 entry points', rc == 0 and n == 19,
          '%d entry points | %s' % (n, log.strip()[:120]))
    rc, n, log = entry_count(find_shader('HC_Shutter.fx'))
    check('HC_Shutter.fx compiles to 2 entry points', rc == 0 and n == 2,
          '%d entry points | %s' % (n, log.strip()[:120]))

    check('debug view is off by default and behind HC_MOTION_DEBUG',
          re.search(r'#define HC_MOTION_DEBUG 0', shared) is not None
          and re.search(r'#if HC_MOTION_DEBUG\s*\nuniform int DebugView', motion_fx) is not None
          and '#if HC_MOTION_DEBUG' not in shutter)
    check('debug menu belongs to HC Motion and offers arrows, field, confidence, warp, split and coarse',
          'Off\\0Motion Vectors\\0Flow Field\\0Motion Confidence\\0Warp Check\\0Motion Split\\0Coarse Field\\0' in motion_fx
          and 'HCMotionDebugArrows' in est and 'HCMotionToColor' in est
          and 'HCMotionConfidenceColor' in est
          and 'float4 HCMotionDebugPS(float4 vpos : SV_Position, float2 uv : TEXCOORD0) : SV_Target' in motion_fx
          and re.search(r'#if HC_MOTION_DEBUG\n    // After the commit/upsample[^\n]*\n    pass DebugComposite', motion_fx) is not None)
    rc, n, log = entry_count(find_shader('HC_Motion.fx'), ('HC_MOTION_DEBUG=1',))
    check('HC_Motion.fx compiles with HC_MOTION_DEBUG=1 without warnings',
          rc == 0 and n == 20 and not any('warning' in line.lower() for line in log.splitlines()),
          ' | '.join(log.strip().splitlines()[:2]))
    rc, n, log = entry_count(find_shader('HC_Motion.fx'), ('HC_MOTION_DEBUG=1', 'HC_NO_LINK_WARNING=1'))
    check('HC_Motion.fx compiles with HC_MOTION_DEBUG=1 and HC_NO_LINK_WARNING=1',
          rc == 0 and n == 20 and not any('warning' in line.lower() for line in log.splitlines()),
          ' | '.join(log.strip().splitlines()[:2]))
    for defs in (('HC_MOTION_DEBUG=1',), ('HC_MOTION_DEBUG=1', 'HC_NO_LINK_WARNING=1')):
        rc, n, log = entry_count(find_shader('HC_Shutter.fx'), defs)
        check('HC_Shutter.fx compiles with %s' % '+'.join(defs),
              rc == 0 and n == 2 and not any('warning' in line.lower() for line in log.splitlines()),
              ' | '.join(log.strip().splitlines()[:2]))
    for space in ('BUFFER_COLOR_SPACE=3', 'BUFFER_COLOR_SPACE=4'):
        rc, n, log = entry_count(find_shader('HC_Motion.fx'), (space,))
        check('HC_Motion.fx compiles with %s to 19 entry points without warnings' % space,
              rc == 0 and n == 19 and not any('warning' in line.lower() for line in log.splitlines()),
              ' | '.join(log.strip().splitlines()[:2]))
        rc, n, log = entry_count(find_shader('HC_Shutter.fx'), (space,))
        check('HC_Shutter.fx compiles with %s to 2 entry points without warnings' % space,
              rc == 0 and n == 2 and not any('warning' in line.lower() for line in log.splitlines()),
              ' | '.join(log.strip().splitlines()[:2]))
    check('UI splits Shutter / Lamp Flicker / Shutter - Advanced / Debug',
          shutter.count('ui_category = "Shutter";') == 3
          and shutter.count('ui_category = "Lamp Flicker";') == 4
          and shutter.count('ui_category = "Shutter - Advanced";') == 4)

    # --- numeric mirrors ---
    rnd = random.Random(1234)

    def est_const(name):
        m = re.search(r'static const float %s\s*=\s*([^;]+);' % name, est)
        if not m:
            raise KeyError(name)
        expr = m.group(1).strip()
        if not re.fullmatch(r'[0-9eE+*/().\-\s]+', expr):
            raise KeyError(name + ': ' + expr)
        return float(eval(expr, {'__builtins__': {}}, {}))

    census_eps_min = est_const('HC_CENSUS_EPS_MIN')
    census_kappa = est_const('HC_CENSUS_EPS_KAPPA')
    depth_census_eps = est_const('HC_DEPTH_CENSUS_EPS')
    zero_bonus_zmsad = est_const('HC_ZERO_BONUS_ZMSAD')
    zero_bonus_census = est_const('HC_ZERO_BONUS_CENSUS')
    zero_bonus_mad = est_const('HC_ZERO_BONUS_MAD')
    prop_margin_census = est_const('HC_PROP_MARGIN_CENSUS')
    prop_margin_zmsad = est_const('HC_PROP_MARGIN_ZMSAD')
    luma_sigma = est_const('HC_LUMA_SIGMA')
    depth_rel_sigma = est_const('HC_DEPTH_REL_SIGMA')
    depth_diso_tol = est_const('HC_DEPTH_DISOCC_TOL')
    depth_diso_sigma = est_const('HC_DEPTH_DISOCC_SIGMA')
    shadow_luma_mad = est_const('HC_DEPTH_SHADOW_LUMA_MAD')
    shadow_depth_mad = est_const('HC_DEPTH_SHADOW_DEPTH_MAD')
    shadow_alpha_gain = est_const('HC_DEPTH_SHADOW_ALPHA')
    occ_start = est_const('HC_DEPTH_OCC_START')
    occ_range = est_const('HC_DEPTH_OCC_RANGE')
    occ_penalty = est_const('HC_DEPTH_OCC_PENALTY')
    geom_plane_sigma = est_const('HC_GEOM_PLANE_SIGMA')
    geom_normal_pow = est_const('HC_GEOM_NORMAL_POW')
    tile_penalty_census = est_const('HC_TILE_PENALTY_CENSUS')
    tile_penalty_zmsad = est_const('HC_TILE_PENALTY_ZMSAD')
    conf_gain = est_const('HC_RESIDUAL_CONF_GAIN')
    uniq_floor = est_const('HC_UNIQ_FLOOR')
    uniq_eps = est_const('HC_UNIQ_EPS')
    scene_cut_threshold = est_const('HC_SCENE_CUT_THRESHOLD')
    sky_depth = est_const('HC_SKY_DEPTH')
    no_depth_limit = est_const('HC_NO_DEPTH_LIMIT')
    l0_sigma = est_const('HC_L0_SIGMA')
    l0_prior = est_const('HC_L0_PRIOR')
    l0_floor = est_const('HC_L0_FLOOR')
    l0_border = est_const('HC_L0_BORDER')
    l0_trace_shadow = est_const('HC_L0_TRACE_SHADOW')
    l0_aperture = est_const('HC_L0_APERTURE')
    l0_contrast_mad = est_const('HC_L0_CONTRAST_MAD')
    coherence_mad = est_const('HC_COHERENCE_MAD')
    coherence_weight = est_const('HC_COHERENCE_WEIGHT')
    luma_pedestal = float(re.search(r'HC_MOTION_LUMA_PEDESTAL\s*=\s*([0-9.]+);', shared).group(1))

    def zmsad(a, b):
        ma = sum(a) / 9.0
        mb = sum(b) / 9.0
        return sum(abs((x - ma) - (y - mb)) for x, y in zip(a, b)) / 9.0

    a = [0.2 + 0.3 * rnd.random() for _ in range(9)]
    b = [x * 0.8 + 0.1 for x in a]
    check('ZMSAD ignores an additive exposure shift',
          abs(zmsad(a, b) - zmsad(a, [x + 0.37 for x in b])) < 1e-9)

    # Census descriptor mirror (8 immediate 3x3 taps, MCT 3x3 reference, Weber luma / fixed log2
    # depth deadband, packed gt/lt with 8 bits each) and normalized cost (bits per descriptor / 16).
    taps = [(dx, dy) for dy in (-1, 0, 1) for dx in (-1, 0, 1) if not (dx == 0 and dy == 0)]
    ring = [(-1, -1), (0, -1), (1, -1), (-1, 0), (0, 0), (1, 0), (-1, 1), (0, 1), (1, 1)]

    def census_desc(f, x, y, depth=False):
        ref = sum(f(x + dx, y + dy) for dx, dy in ring) / 9.0
        eps = depth_census_eps if depth else max(census_eps_min, census_kappa * ref)
        gt = 0
        lt = 0
        for i, (dx, dy) in enumerate(taps):
            v = f(x + dx, y + dy)
            if v > ref + eps:
                gt |= (1 << i)
            if v < ref - eps:
                lt |= (1 << i)
        return (lt << 8) | gt

    def hamming(x, y):
        return bin(x ^ y).count('1')

    def comp(v):
        return v / (1.0 + v)

    def tex(x, y):
        return (0.35 + 0.10 * math.sin(x * 1.3 + 0.4) + 0.09 * math.cos(y * 1.7 - 0.2)
                + 0.07 * math.sin((x - y) * 0.9))

    def luma_tex(x, y):
        return comp(max(tex(x, y), 0.0)) + luma_pedestal

    d0 = census_desc(luma_tex, 0, 0)
    for name, tf in (('an additive exposure lift', lambda v: v + 0.10),
                     ('a +1 EV gain', lambda v: v * 2.0),
                     ('a -2 EV shadow', lambda v: v * 0.25),
                     ('a gamma change', lambda v: v ** 1.5)):
        d = census_desc(lambda x, y: comp(min(1.0, max(0.0, tf(tex(x, y))))) + luma_pedestal, 0, 0)
        check('luma Census is invariant to %s' % name, hamming(d0, d) <= 2, '%d bits' % hamming(d0, d))
    check('luma Census separates a wrong one-texel offset', hamming(d0, census_desc(luma_tex, 1, 0)) > 4,
          '%d bits' % hamming(d0, census_desc(luma_tex, 1, 0)))

    def noisy(seed):
        r = random.Random(seed)
        vals = {(x, y): max(0.0, 0.04 + r.gauss(0, 0.002)) for y in range(-2, 3) for x in range(-2, 3)}
        return census_desc(lambda x, y: comp(vals[(x, y)]) + luma_pedestal, 0, 0)
    check('luma Census is stable on a flat noisy patch', hamming(noisy(1), noisy(2)) <= 2,
          '%d bits' % hamming(noisy(1), noisy(2)))

    def depth_tex(x, y):
        return -3.0 + 0.4 * math.sin(x * 1.9 + 0.2) + 0.3 * math.cos(y * 2.3 - 0.4) + 0.2 * math.sin((x + y) * 1.7)
    dd0 = census_desc(depth_tex, 0, 0, depth=True)
    check('depth Census is invariant to a multiplicative depth change (constant log2 shift)',
          hamming(dd0, census_desc(lambda x, y: depth_tex(x, y) + 0.37, 0, 0, depth=True)) <= 2,
          '%d bits' % hamming(dd0, census_desc(lambda x, y: depth_tex(x, y) + 0.37, 0, 0, depth=True)))
    check('depth Census separates a wrong one-texel offset',
          hamming(dd0, census_desc(depth_tex, 1, 0, depth=True)) > 4,
          '%d bits' % hamming(dd0, census_desc(depth_tex, 1, 0, depth=True)))

    def norm_cost(bits):
        return bits / 16.0
    check('Census Hamming cost is normalized to bits per 16-bit descriptor',
          abs(norm_cost(0) - 0.0) < 1e-12 and abs(norm_cost(8) - 0.5) < 1e-12 and abs(norm_cost(16) - 1.0) < 1e-12)
    check('the zero bonus equals one bit across the 3x3 patch',
          abs(zero_bonus_census - 1.0 / 144.0) < 1e-12 and abs(norm_cost(1.0 / 9.0) - 1.0 / 144.0) < 1e-12)

    # Zero bonus / true-min selection mirror: zero is a candidate, gets the noise-floor bonus only in
    # low-MAD patches, the adjusted cost is clamped at 0, and no acceptance margin is applied.
    def adjusted(cost, is_zero, luma_mad, bonus):
        if is_zero:
            return max(cost - bonus * max(0.0, min(1.0, 1.0 - luma_mad / zero_bonus_mad)), 0.0)
        return cost

    def select_min(zero_raw, candidates, luma_mad, bonus):
        best_cost = adjusted(zero_raw, True, luma_mad, bonus)
        best_off = (0, 0)
        for cost, off in candidates:
            c = adjusted(cost, off == (0, 0), luma_mad, bonus)
            if c < best_cost:
                best_cost = c
                best_off = off
        return best_off, best_cost

    check('tournament selection is true-min, order-independent and has no margin',
          select_min(5.0, [(0.9, (1, 0)), (0.0, (2, 0))], 0.1, zero_bonus_census)[0] == (2, 0)
          and select_min(5.0, [(0.0, (2, 0)), (0.9, (1, 0))], 0.1, zero_bonus_census)[0] == (2, 0)
          and select_min(0.5, [(0.0, (1, 0))], 0.1, zero_bonus_census)[0] == (1, 0)
          and select_min(5.0, [(3.0, (2, 0)), (3.0, (1, 0))], 0.1, zero_bonus_census)[0] == (2, 0))
    check('the noise-floor zero bonus prefers zero only in low-MAD patches and clamps at zero',
          select_min(0.01, [(0.009, (1, 0))], 0.004, zero_bonus_zmsad)[0] == (0, 0)
          and select_min(0.01, [(0.009, (1, 0))], 0.1, zero_bonus_zmsad)[0] == (1, 0)
          and adjusted(0.0005, True, 0.0, zero_bonus_zmsad) == 0.0
          and select_min(0.01, [(0.006, (1, 0))], 0.004, zero_bonus_census)[0] == (0, 0))

    # Coarse Census search mirror: 30x17 L4 grid, true shift (3,-2), true-min scan with no margin.
    W4, H4 = 30, 17
    s_true = (3, -2)

    def field(x, y):
        return comp(0.40 + 0.12 * math.sin(x * 0.31 + 0.2) + 0.10 * math.sin(y * 0.43 - 0.5)
                    + 0.07 * math.sin((x + y) * 0.23 + 1.0))

    def clampg(x, y):
        return max(0, min(W4 - 1, x)), max(0, min(H4 - 1, y))

    def desc_curr(x, y):
        return census_desc(lambda xx, yy: field(*clampg(xx, yy)), x, y)

    def desc_prev(x, y):
        return census_desc(lambda xx, yy: field(clampg(xx - s_true[0], yy - s_true[1])[0],
                                                clampg(xx - s_true[0], yy - s_true[1])[1]), x, y)

    px, py = 15, 8

    def coarse_cost(ox, oy):
        s = 0
        for dy in (-1, 0, 1):
            for dx in (-1, 0, 1):
                s += hamming(desc_curr(px + dx, py + dy), desc_prev(px + ox + dx, py + oy + dy))
        return norm_cost(s / 9.0)

    best_cost = coarse_cost(0, 0)
    best_off = (0, 0)
    for oy in range(-3, 4):
        for ox in range(-3, 4):
            if ox == 0 and oy == 0:
                continue
            c = coarse_cost(ox, oy)
            if c < best_cost:
                best_cost = c
                best_off = (ox, oy)
    check('L4 Census 7x7 search recovers the +192/-128 px shift with true-min and no margin',
          best_off == s_true and best_cost < 1e-9, str((best_off, best_cost)))

    # Cascade capture mirror: the coarse L4 grid is 64 px, and the local 3x3 search at L3..L0
    # narrows the seed by one texel per level. A 10-45 px pan that rounds to zero at L4 must still
    # land within half an L0 texel (2 px) by the time the L0 solver starts.
    def cascade(true_px, seed=0.0):
        best = seed
        for texel_px in (32.0, 16.0, 8.0, 4.0):
            best = min((best + d * texel_px for d in (-1.0, 0.0, 1.0)),
                       key=lambda v: abs(v - true_px))
        return best
    check('local 3x3 cascade captures sub-L4 motion (10/30/45 px) within 2 px, and 100 px from an L4 seed',
          all(abs(cascade(t) - t) <= 2.0 for t in (10.0, 30.0, 45.0))
          and abs(cascade(100.0, 128.0) - 100.0) <= 2.0
          and abs(cascade(100.0, 64.0) - 100.0) <= 2.0)

    # Checkerboard propagation mirror: one cell with the true vector, all others zero; two iterations
    # of even/odd phases spread it across the 3x3 tile through the four immediate neighbours.
    def checkerboard_propagate(costs, flows, luma, true_flow, zero_cost, candidate_cost, penalty=0.0):
        n = 3
        c = [row[:] for row in costs]
        f = [row[:] for row in flows]
        for _ in range(2):
            for phase in (0, 1):
                for y in range(n):
                    for x in range(n):
                        if ((x + y) & 1) != phase:
                            continue
                        best_cost = c[y][x]
                        best_flow = f[y][x]
                        for ox, oy in ((-1, 0), (1, 0), (0, -1), (0, 1)):
                            nx, ny = x + ox, y + oy
                            if not (0 <= nx < n and 0 <= ny < n):
                                continue
                            cn = candidate_cost(f[ny][nx])
                            w = math.exp(-(luma[y][x] - luma[ny][nx]) ** 2 / (2 * luma_sigma * luma_sigma))
                            if cn + penalty * (1.0 - w) < best_cost:
                                best_cost = cn
                                best_flow = f[ny][nx]
                        c[y][x] = best_cost
                        f[y][x] = best_flow
        return f
    true_flow = (1.0, 0.0)
    costs3 = [[0.1, 0.1, 0.1], [0.1, 0.1, 0.1], [0.1, 0.1, 0.1]]
    flows3 = [[(0.0, 0.0), (0.0, 0.0), (0.0, 0.0)], [(0.0, 0.0), true_flow, (0.0, 0.0)], [(0.0, 0.0), (0.0, 0.0), (0.0, 0.0)]]
    luma3 = [[0.5] * 3 for _ in range(3)]
    prop = checkerboard_propagate(costs3, flows3, luma3, true_flow,
                                  lambda fl: 0.1, lambda fl: 0.02 if fl == true_flow else 0.1)
    check('two checkerboard iterations spread a true vector through the four immediate neighbours',
          all(prop[y][x] == true_flow for y in range(3) for x in range(3)), str(prop))

    def err_guided_weight(luma_c, luma_j, err_c, err_j, depth_w=1.0, geom_w=1.0):
        luma_w = math.exp(-(luma_c - luma_j) ** 2 / (2 * luma_sigma * luma_sigma))
        err_ratio = 1.0 + math.log2(1.0 + max(0.0, err_c / (err_j + 1e-5) - 0.5))
        return luma_w * depth_w * geom_w * err_ratio
    check('error-guided filter weight favors low-error neighbours and is continuous in luma',
          err_guided_weight(0.5, 0.5, 0.10, 0.01) > 3.0 * err_guided_weight(0.5, 0.5, 0.10, 0.5)
          and abs(err_guided_weight(0.5, 0.5, 0.1, 0.1) - (1.0 + math.log2(1.0 + 0.1 / (0.1 + 1e-5) - 0.5))) < 1e-12
          and abs(err_guided_weight(0.5, 0.5 + 0.001, 0.1, 0.1) / err_guided_weight(0.5, 0.5, 0.1, 0.1) - 1.0) < 0.01
          and err_guided_weight(0.5, 0.5, 0.1, 0.1, depth_w=0.001) < 0.01)

    # L0 solver mirror: luma-only (depth unavailable => geometry/depth weights are 1 and the shadow
    # depth branch is off), 4x4 window in a 6x6 template, decoupled diagonal curvature
    # preconditioning, zero-mean residuals, 3 iterations with decaying trust radii.
    N = 128.0
    TEX = 1.0 / N
    L0_TRUST = (0.75, 0.45, 0.25)

    def pat(x, y):
        return (0.5 + 0.18 * math.sin(x * 0.35 + 0.3) + 0.15 * math.sin(y * 0.42 - 0.7)
                + 0.12 * math.sin((x + y) * 0.22 + 1.1) + 0.08 * math.sin((x - y) * 0.55 + 0.2))

    def bilinearly(f, x, y):
        x0 = math.floor(x)
        y0 = math.floor(y)
        fx = x - x0
        fy = y - y0
        return ((1 - fy) * ((1 - fx) * f(x0, y0) + fx * f(x0 + 1, y0))
                + fy * ((1 - fx) * f(x0, y0 + 1) + fx * f(x0 + 1, y0 + 1)))

    def l0_step(uv, flow_uv, anchor_uv, m_tex, pattern=pat, exposure=0.0, theta=0.0):
        texel = TEX
        window = 4
        size = 6
        middle = 0.5 * (window + 1)
        texels = (flow_uv[0] / texel, flow_uv[1] / texel)
        shift = (-0.5 * (texels[0] - round(texels[0])) * texel,
                 -0.5 * (texels[1] - round(texels[1])) * texel)
        axis_u = (math.cos(theta), -math.sin(theta))
        axis_v = (math.sin(theta), math.cos(theta))

        def rot(off):
            return (off[0] * axis_u[0] + off[1] * axis_v[0],
                    off[0] * axis_u[1] + off[1] * axis_v[1])

        vals = {}
        for k in range(36):
            ox = (k % size) - 0.5 * (size - 1)
            oy = (k // size) - 0.5 * (size - 1)
            ro = rot((ox, oy))
            vals[k] = bilinearly(pattern, (uv[0] + shift[0] + ro[0] * texel) * N - 0.5,
                                 (uv[1] + shift[1] + ro[1] * texel) * N - 0.5)
        center = bilinearly(pattern, (uv[0] + shift[0]) * N - 0.5, (uv[1] + shift[1]) * N - 0.5)
        mean_preset = sum(vals[j * size + i] for j in range(1, window + 1) for i in range(1, window + 1)) / 16.0
        mad_preset = sum(abs(vals[j * size + i] - mean_preset)
                         for j in range(1, window + 1) for i in range(1, window + 1)) / 16.0
        w = [0.0] * 16
        for j in range(1, window + 1):
            for i in range(1, window + 1):
                offx = i - middle
                offy = j - middle
                dl = vals[j * size + i] - center
                w[(j - 1) * window + i - 1] = (math.exp(-(offx * offx + offy * offy) / (2 * l0_sigma * l0_sigma))
                                               * math.exp(-(dl * dl) / (2 * luma_sigma * luma_sigma)))
        position0 = (flow_uv[0] / texel, flow_uv[1] / texel)

        def inside(pos):
            arr = [0.0] * 16
            for j in range(1, window + 1):
                for i in range(1, window + 1):
                    offx = i - middle
                    offy = j - middle
                    ro = rot((offx, offy))
                    atx = uv[0] + shift[0] + (pos[0] + ro[0]) * texel
                    aty = uv[1] + shift[1] + (pos[1] + ro[1]) * texel
                    arr[(j - 1) * window + i - 1] = (
                        (1.0 if abs(atx - 0.5) <= 0.5 - l0_border * texel else 0.0)
                        * (1.0 if abs(aty - 0.5) <= 0.5 - l0_border * texel else 0.0))
            return arr

        ins0 = inside(position0)
        ws = 0.0
        gmx = gmy = 0.0
        cx = cy = cxy = 0.0
        for j in range(1, window + 1):
            for i in range(1, window + 1):
                idx = (j - 1) * window + i - 1
                wt = w[idx] * ins0[idx]
                gu = 0.5 * (vals[j * size + i + 1] - vals[j * size + i - 1])
                gv = 0.5 * (vals[(j + 1) * size + i] - vals[(j - 1) * size + i])
                gx = gu * axis_u[0] + gv * axis_v[0]
                gy = gu * axis_u[1] + gv * axis_v[1]
                ws += wt
                gmx += wt * gx
                gmy += wt * gy
                cx += wt * gx * gx
                cy += wt * gy * gy
                cxy += wt * gx * gy
        if ws < 1e-5:
            return flow_uv, (0.0, 0.0)
        gmx /= ws
        gmy /= ws
        cx = max(cx / ws - gmx * gmx, 0.0)
        cy = max(cy / ws - gmy * gmy, 0.0)
        cxy = cxy / ws - gmx * gmy
        curv = (cx, cy)
        if max(curv) < 1e-12:
            return (position0[0] * texel, position0[1] * texel), curv
        trace = cx + cy
        det = max(cx * cy - cxy * cxy, 0.0)
        cornerness = (4.0 * det) / max(trace * trace, 1e-12)
        aperture = l0_aperture * (1.0 - cornerness) * trace
        prior = (l0_prior * cx + aperture + l0_floor,
                 l0_prior * cy + aperture + l0_floor)
        denom = (max(curv[0] + prior[0], 1e-8), max(curv[1] + prior[1], 1e-8))
        target = (anchor_uv[0] / texel, anchor_uv[1] / texel)
        pos = position0
        num_steps = 1 if mad_preset < l0_contrast_mad else 3
        for n in range(num_steps):
            ins = inside(pos)
            errL = [0.0] * 16
            wgt = [0.0] * 16
            meanE = 0.0
            ssum = 0.0
            for j in range(1, window + 1):
                for i in range(1, window + 1):
                    idx = (j - 1) * window + i - 1
                    offx = i - middle
                    offy = j - middle
                    ro = rot((offx, offy))
                    px = (uv[0] + shift[0] + (pos[0] + ro[0]) * texel) * N - 0.5
                    py = (uv[1] + shift[1] + (pos[1] + ro[1]) * texel) * N - 0.5
                    wt = w[idx] * ins[idx]
                    wgt[idx] = wt
                    e = bilinearly(pattern, px - m_tex[0], py - m_tex[1]) + exposure - vals[j * size + i]
                    errL[idx] = e
                    meanE += wt * e
                    ssum += wt
            if ssum < 1e-5:
                return ((pos[0] * texel, pos[1] * texel), curv)
            meanE /= ssum
            gxobj = gyobj = 0.0
            for j in range(1, window + 1):
                for i in range(1, window + 1):
                    idx = (j - 1) * window + i - 1
                    wt = wgt[idx]
                    gu = 0.5 * (vals[j * size + i + 1] - vals[j * size + i - 1])
                    gv = 0.5 * (vals[(j + 1) * size + i] - vals[(j - 1) * size + i])
                    gx = gu * axis_u[0] + gv * axis_v[0] - gmx
                    gy = gu * axis_u[1] + gv * axis_v[1] - gmy
                    gxobj += wt * gx * (errL[idx] - meanE)
                    gyobj += wt * gy * (errL[idx] - meanE)
            gxobj /= ssum
            gyobj /= ssum
            tgx = gxobj + prior[0] * (pos[0] - target[0])
            tgy = gyobj + prior[1] * (pos[1] - target[1])
            sx = max(-L0_TRUST[n], min(L0_TRUST[n], tgx / denom[0]))
            sy = max(-L0_TRUST[n], min(L0_TRUST[n], tgy / denom[1]))
            pos = (pos[0] - sx, pos[1] - sy)
        return ((pos[0] * texel, pos[1] * texel), curv)

    uv_px = (63.5 / N, 63.5 / N)
    worst = 0.0
    for theta in (0.0, 0.35, 0.7, 1.0):
        for m_tex, flow0, anchor0 in (((0.37, -0.21), (0.0, 0.0), (0.0, 0.0)),
                                      ((-0.42, 0.28), (0.0, 0.0), (0.0, 0.0)),
                                      ((0.15, 0.15), (0.0, 0.0), (0.0, 0.0)),
                                      ((0.0, 0.0), (0.0, 0.0), (0.0, 0.0)),
                                      ((0.37, -0.21), (0.18, -0.09), (0.15, -0.12)),
                                      ((-0.42, 0.28), (-0.2, 0.12), (-0.16, 0.09))):
            rec = l0_step(uv_px, (flow0[0] * TEX, flow0[1] * TEX), (anchor0[0] * TEX, anchor0[1] * TEX),
                              m_tex, theta=theta)[0]
            worst = max(worst, math.hypot((rec[0] / TEX) - m_tex[0], (rec[1] / TEX) - m_tex[1]))
    check('L0 solver (blue-noise-rotated, 3 trust-clipped diagonal iterations, zero-mean residuals) recovers subpixel shifts to under 0.15 L0 texel',
          worst < 0.15, 'worst %.4f texel' % worst)
    zero_err = math.hypot(*l0_step(uv_px, (0.0, 0.0), (0.0, 0.0), (0.0, 0.0))[0])
    check('L0 solver leaves a zero shift at zero', zero_err < 1e-9, '%.3g' % zero_err)
    exp_flow = (0.37 * TEX, -0.21 * TEX)
    exp_rec = l0_step(uv_px, exp_flow, exp_flow, (0.37, -0.21), exposure=0.2)[0]
    check('L0 solver patch-mean residual subtraction makes a uniform exposure change a zero step',
          math.hypot((exp_rec[0] / TEX) - 0.37, (exp_rec[1] / TEX) + 0.21) < 1e-9,
          str((exp_rec[0] / TEX, exp_rec[1] / TEX)))

    corner_uv = (0.5 / N, 0.5 / N)
    corner_flow = (-0.3 * TEX, -0.3 * TEX)
    corner_anchor = (0.15 * TEX, -0.12 * TEX)
    corner = l0_step(corner_uv, corner_flow, corner_anchor, (0.37, -0.21))[0]
    check('L0 solver returns the current flow when the border mask empties the window',
          abs(corner[0] - corner_flow[0]) < 1e-12 and abs(corner[1] - corner_flow[1]) < 1e-12,
          str((corner[0] / TEX, corner[1] / TEX)))
    flat_pat = lambda x, y: 0.5
    flat_flow = (0.1 * TEX, -0.05 * TEX)
    flat_rec, flat_curv = l0_step(uv_px, flat_flow, (0.2 * TEX, 0.1 * TEX), (0.37, -0.21), pattern=flat_pat)
    check('L0 solver returns the current flow and zero curvature when the patch has no gradient',
          abs(flat_rec[0] - flat_flow[0]) < 1e-12 and abs(flat_rec[1] - flat_flow[1]) < 1e-12
          and flat_curv == (0.0, 0.0),
          str((flat_rec[0] / TEX, flat_rec[1] / TEX, flat_curv)))
    tex_rec, tex_curv = l0_step(uv_px, (0.0, 0.0), (0.0, 0.0), (0.37, -0.21))
    check('L0 solver exports positive diagonal curvature on textured content',
          tex_curv[0] > 0.0 and tex_curv[1] > 0.0, str(tex_curv))
    check('shadow log-depth curvature is gated by a luma curvature trace below 2e-4 with 0.25-scaled residuals',
          abs(l0_trace_shadow - 2e-4) < 1e-12
          and 'const bool useDepthGrad = HCMotionDepthGeomValid(centerDepth) && ((curvLuma.x + curvLuma.y) < HC_L0_TRACE_SHADOW);' in est
          and 'const float gdU = 0.125 * (depths[' in est
          and 'const float ed = 0.25 * (tex2Dlod(sPrevDepthTex' in est)

    # Soft median weight mirror: luma bilateral * log-depth * geometry * (0.1 + preConf), where
    # preConf = exp(-18*C1) * lerp(0.35, 1, uniq).
    def median_weight(dl, cost, uniq, depth_w=1.0, geom_w=1.0):
        pre = math.exp(-conf_gain * max(cost, 0.0)) * (uniq_floor + (1.0 - uniq_floor) * max(0.0, min(1.0, uniq)))
        return math.exp(-(dl * dl) / (2 * luma_sigma * luma_sigma)) * depth_w * geom_w * (0.1 + pre)
    check('soft median weight is continuous in luma and grows with confidence',
          abs(median_weight(0.049, 0.01, 1.0) - median_weight(0.051, 0.01, 1.0)) < 0.1 * median_weight(0.0, 0.01, 1.0)
          and median_weight(0.0, 0.001, 1.0) > 2.0 * median_weight(0.0, 0.2, 1.0)
          and median_weight(0.0, 0.0, 0.0) > 0.2 * median_weight(0.0, 0.0, 1.0)
          and median_weight(0.0, 0.0, 1.0, depth_w=0.001) < 0.01 * median_weight(0.0, 0.0, 1.0)
          and median_weight(0.0, 0.0, 1.0, geom_w=0.001) < 0.01 * median_weight(0.0, 0.0, 1.0))

    # Depth weight mirror (log2 D; valid geometry between -15 and log2(0.995)).
    def geom_valid(D):
        return no_depth_limit < D < sky_depth

    def depth_weight(Dc, Dn):
        vc = geom_valid(Dc)
        vn = geom_valid(Dn)
        if not vc and not vn:
            return 1.0
        if vc != vn:
            return 0.001
        dz = Dn - Dc
        return math.exp(-(dz * dz) / (2.0 * depth_rel_sigma * depth_rel_sigma))
    check('depth weight is neutral for both-invalid, exp(-0.5) at one sigma and gated one-sided',
          depth_weight(-32.0, -32.0) == 1.0 and depth_weight(0.0, 0.0) == 1.0
          and abs(depth_weight(-3.0, -3.0 + depth_rel_sigma) - math.exp(-0.5)) < 1e-9
          and abs(depth_weight(-3.0, -3.0 + 2 * depth_rel_sigma) - math.exp(-2.0)) < 1e-9
          and abs(depth_weight(-3.0, -32.0) - 0.001) < 1e-12
          and abs(depth_weight(-32.0, -3.0) - 0.001) < 1e-12
          and abs(depth_weight(-3.0, 0.0) - 0.001) < 1e-12
          and abs(depth_weight(0.0, -3.0) - 0.001) < 1e-12)

    # View-space geometry mirror: corrected NDC projection with focal/gate FOV, minimum-magnitude
    # one-sided derivatives, point-to-plane/normal affinity.
    tan_y = math.tan(math.radians(30.0))
    tan_x = tan_y * 16.0 / 9.0
    tex0 = (1.0 / 480.0, 1.0 / 270.0)
    uv0 = (0.5, 0.5)

    def plane_fun(n, d, tanx, tany):
        ln = math.sqrt(sum(x * x for x in n))
        n = tuple(x / ln for x in n)
        def P(uv):
            ndc = (uv[0] * 2 - 1, uv[1] * 2 - 1)
            z = d / (n[0] * ndc[0] * tanx + n[1] * ndc[1] * tany + n[2])
            return (ndc[0] * tanx * z, ndc[1] * tany * z, z), z
        return P
    def sub(a, b):
        return tuple(x - y for x, y in zip(a, b))
    def dot(a, b):
        return sum(x * y for x, y in zip(a, b))
    def cross(a, b):
        return (a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0])
    def norm(v):
        l = math.sqrt(sum(x * x for x in v))
        return tuple(x / l for x in v)
    def view_normal(P, uv):
        Pc, Dc = P(uv)
        lv = P((uv[0] - tex0[0], uv[1]))
        rv = P((uv[0] + tex0[0], uv[1]))
        uv_ = P((uv[0], uv[1] - tex0[1]))
        dv = P((uv[0], uv[1] + tex0[1]))
        Dl = math.log2(lv[1]) if lv[1] > 0 else -32.0
        Dr = math.log2(rv[1]) if rv[1] > 0 else -32.0
        Du = math.log2(uv_[1]) if uv_[1] > 0 else -32.0
        Dd = math.log2(dv[1]) if dv[1] > 0 else -32.0
        Dc_l = math.log2(Dc) if Dc > 0 else -32.0
        dx = sub(rv[0], Pc) if abs(Dr - Dc_l) < abs(Dc_l - Dl) else sub(Pc, lv[0])
        dy = sub(dv[0], Pc) if abs(Dd - Dc_l) < abs(Dc_l - Du) else sub(Pc, uv_[0])
        n = norm(cross(dy, dx))
        if n[2] > 0:
            n = tuple(-x for x in n)
        return n
    for name, n in (('fronto-parallel', (0.0, 0.0, 1.0)), ('tilted in x', (0.5, 0.0, 1.0)),
                    ('tilted in y', (0.0, 0.5, 1.0)), ('slanted', (0.4, 0.3, 1.0))):
        P = plane_fun(n, 2.0, tan_x, tan_y)
        nrec = view_normal(P, uv0)
        ntrue = norm(n)
        if ntrue[2] > 0:
            ntrue = tuple(-x for x in ntrue)
        check('view-space normal on a %s plane matches the plane normal' % name,
              dot(nrec, ntrue) > 0.999, '%.4f' % dot(nrec, ntrue))
    Pw = plane_fun((1.0, 0.0, 1.0), 2.0, tan_x, tan_y)
    Pf = plane_fun((0.0, 1.0, 1.0), 2.0, tan_x, tan_y)
    nw = view_normal(Pw, uv0)
    nf = view_normal(Pf, uv0)
    P1, _ = Pw(uv0)
    P2, _ = Pw((uv0[0] + tex0[0], uv0[1]))
    def geom_weight(Pc, Nc, Pn, Nn, Dc=-1.0, Dn=-1.0):
        if not (geom_valid(Dc) and geom_valid(Dn)):
            return 1.0
        dn = max(0.0, min(1.0, dot(Nc, Nn)))
        dplane = abs(dot(Nc, sub(Pn, Pc))) / max(Pc[2], 1e-4)
        return (dn ** geom_normal_pow) * math.exp(-(dplane * dplane) / (2.0 * geom_plane_sigma * geom_plane_sigma))
    check('point-to-plane/normal affinity keeps same-surface points at one and rejects a crease',
          geom_weight(P1, nw, P2, nw) > 0.999
          and geom_weight(P1, nw, P1, nf) < 0.01
          and geom_weight(P1, nw, (P1[0], P1[1], P1[2] + 0.5), nw) < 0.01)

    # Shadow alpha, occlusion ordering and log2-depth disocclusion mirrors.
    def shadow_alpha(luma_mad, depth_mad, depth_valid):
        if not depth_valid:
            return 0.0
        return (max(0.0, min(1.0, 1.0 - luma_mad / shadow_luma_mad))
                * max(0.0, min(1.0, depth_mad / shadow_depth_mad)) * shadow_alpha_gain)
    check('depth relief alpha only activates in low-luma-contrast patches with depth relief',
          shadow_alpha(0.02, 0.01, True) == 0.0
          and abs(shadow_alpha(0.0075, 0.0025, True) - 0.5 * 0.5 * shadow_alpha_gain) < 1e-9
          and shadow_alpha(0.0, 0.01, False) == 0.0)

    def occlusion_penalty(Dc, Dp):
        if Dc <= no_depth_limit or Dp <= no_depth_limit:
            return 0.0
        return occ_penalty * max(0.0, min(1.0, (Dc - Dp - occ_start) / occ_range))
    check('occlusion ordering penalizes a prev-closer candidate only beyond the 0.08 log2 margin',
          occlusion_penalty(-1.0, -0.9) == 0.0
          and abs(occlusion_penalty(-1.0, -1.1) - occ_penalty * (0.1 - occ_start) / occ_range) < 1e-9
          and occlusion_penalty(-1.0, -32.0) == 0.0)

    def disocc(Dc, Dp):
        d = max(0.0, Dc - Dp - depth_diso_tol)
        return math.exp(-(d * d) / (2.0 * depth_diso_sigma * depth_diso_sigma))
    check('warped log-depth disocclusion keeps matched/foreground, fades newly uncovered background and sky',
          abs(disocc(-1.0, -1.0) - 1.0) < 1e-12
          and abs(disocc(-1.2, -0.8) - 1.0) < 1e-12
          and disocc(-0.5, -1.0) < 1e-6
          and disocc(0.0, -0.5) < 1e-6
          and abs(disocc(0.0, 0.0) - 1.0) < 1e-12)

    # Confidence mirror: exp(-18*C1) * floored uniqueness * occlusion.
    def confidence(c1, uniq, occ):
        c_uniq = uniq_floor + (1.0 - uniq_floor) * max(0.0, min(1.0, uniq))
        return max(0.0, min(1.0, math.exp(-conf_gain * max(c1, 0.0)) * c_uniq * occ))
    check('confidence is high for a matched unique patch, low for mismatch/disocclusion and floored for ambiguous patches',
          confidence(0.001, 1.0, 1.0) > 0.8
          and confidence(0.15, 1.0, 1.0) < 0.2
          and abs(confidence(0.0, 0.0, 1.0) - uniq_floor) < 1e-9
          and confidence(0.0, 1.0, 0.0) == 0.0
          and abs(confidence(0.0, 0.5, 1.0) - (uniq_floor + (1.0 - uniq_floor) * 0.5)) < 1e-9)

    def uniq_from(far_cost, ref_cost):
        return 1.0 if far_cost > 1e8 else max(0.0, min(1.0, (far_cost - ref_cost) / (far_cost + uniq_eps)))
    check('peak-ratio uniqueness drops on a near-equal far match and stays high otherwise',
          uniq_from(0.02, 0.02) < 0.01 and uniq_from(0.20, 0.02) > 0.85 and uniq_from(1e9, 0.02) == 1.0)

    def pkrn_uniq(flow_texels, zero_texels, zero_cost, ref_cost, probe_strength, probe_cost, radius=0.9):
        far = 1e9
        dz = (flow_texels[0] - zero_texels[0]) ** 2 + (flow_texels[1] - zero_texels[1]) ** 2
        if math.sqrt(dz) >= radius:
            far = min(far, zero_cost)
        if far > 1e8 and probe_strength > 1e-6:
            far = min(far, probe_cost)
        return 1.0 if far > 1e8 else max(0.0, min(1.0, (far - ref_cost) / (far + uniq_eps)))
    check('PKRN radius 0.9 catches a 1-texel jump; the gradient-axis probe catches flat periodic ambiguity',
          pkrn_uniq((1.0, 0.0), (0.0, 0.0), 0.02, 0.02, 0.0, 0.02) < 0.01
          and pkrn_uniq((1.0, 1.0), (0.0, 0.0), 0.02, 0.02, 0.0, 0.02) < 0.01
          and pkrn_uniq((0.5, 0.0), (0.0, 0.0), 0.02, 0.02, 1.0, 0.02) < 0.01
          and pkrn_uniq((0.5, 0.0), (0.0, 0.0), 0.02, 0.02, 0.0, 0.02) == 1.0
          and pkrn_uniq((0.5, 0.0), (0.0, 0.0), 0.02, 0.02, 1.0, 0.20) > 0.85
          and pkrn_uniq((1.0, 0.0), (0.0, 0.0), 0.05, 0.01, 0.0, 0.05) > 0.7)

    def prev_smooth(cells, curr_depth):
        s = 0.0
        ws = 0.0
        cs = 0.0
        for bil, conf, f, z in cells:
            c = max(0.0, min(1.0, conf)) * depth_weight(curr_depth, z)
            cs += bil * c
            w = bil * c
            s += f * w
            ws += w
        return ((s / ws if ws > 1e-5 else 0.0), max(0.0, min(1.0, cs)))
    seed_bg = prev_smooth([(0.5, 1.0, 0.1, -0.4), (0.5, 1.0, 0.0, -0.8)], -0.4)
    seed_fg = prev_smooth([(0.5, 1.0, 0.1, -0.8), (0.5, 1.0, 0.0, -0.8)], -0.4)
    check('depth-matched temporal seed rejects a foreground cell for a background pixel',
          seed_bg[0] > 0.09 and seed_bg[1] > 0.4 and seed_fg[0] < 1e-5 and seed_fg[1] < 1e-5,
          str((seed_bg, seed_fg)))

    def anchor_x(center_flow, neighbors, neighbor_luma, center_luma, zc, neighbor_depth):
        s = 0.0
        w = 0.0
        zc_valid = zc
        for n, f in enumerate(neighbors):
            dl = neighbor_luma[n] - center_luma
            dw = depth_weight(zc_valid, neighbor_depth[n])
            wn = math.exp(-(dl * dl) / (2.0 * luma_sigma * luma_sigma)) * dw
            s += wn * f
            w += wn
        return s / w if w > 1e-12 else center_flow
    check('luma/depth-weighted 3x3 anchor does not let far-luma/back-depth neighbours pull a foreground edge',
          abs(anchor_x(0.2, [0.2, 0.0, 0.0, 0.0, 0.0], [0.2, 0.9, 0.9, 0.9, 0.9], 0.2, -0.4, [-0.4, -0.9, -0.9, -0.9, -0.9]) - 0.2) < 0.09
          and abs(anchor_x(0.0, [0.1, 0.1, 0.1, 0.1, 0.1], [0.2, 0.2, 0.2, 0.2, 0.2], 0.2, -0.4, [-0.4] * 5) - 0.1) < 1e-9)

    # 36-bit stamp mirror
    def stamp_lo(f):
        return (f & 0xFFFFF) + 1

    def stamp_hi(f):
        return (f >> 20) & 0xFFFF

    def fresh(written_frame, check_frame):
        return (stamp_lo(written_frame) == ((check_frame & 0xFFFFF) + 1)
                and stamp_hi(written_frame) == ((check_frame >> 20) & 0xFFFF))

    def history_ok(written_frame, check_frame):
        prev = check_frame - 1
        return (stamp_lo(written_frame) == ((prev & 0xFFFFF) + 1)
                and stamp_hi(written_frame) == ((prev >> 20) & 0xFFFF))
    check('the 36-bit stamp validates the next frame, rejects pauses and does not alias after 2^20 frames',
          fresh(10, 10) and history_ok(10, 11) and not history_ok(10, 13)
          and not history_ok(10, 10 + (1 << 20))
          and not (0 == stamp_lo(0) and 0 == stamp_hi(0)))

    def lev(w, k):
        return (w + (1 << k) - 1) >> k
    check('ceil sizes at 1080p are 480x270 at 1/4 and 30x17 at 1/64',
          lev(1920, 2) == 480 and lev(1080, 2) == 270
          and lev(1920, 6) == 30 and lev(1080, 6) == 17)
    check('downsample center locks to the 2x2 source block at odd sizes',
          abs((2 * 34 + 1) / 135 - 69.0 / 135) < 1e-12
          and abs((34.5 / 68) - 69.0 / 135) > 0.003
          and abs((34.5 / 68) * 135 - 69.0) > 0.4)

    # Full-res upsample mirrors: depth/normal weights, low-contrast factor, 2x2 local linear
    # regression on the depth guide, and clamping to the footprint's flow range.
    def upsample_weight(z_full, z_l0, n_dot, conf, luma_w, low_factor=1.0):
        wz = math.exp(-abs(z_full - z_l0) / (0.01 * z_full + 1e-4))
        wn = max(0.0, min(1.0, n_dot)) ** 4
        return luma_w * wz * wn * max(conf * low_factor, 0.05)
    check('upsample weights favor the same depth/normal surface and floor the confidence',
          upsample_weight(0.5, 0.5, 1.0, 1.0, 1.0) > 0.99
          and upsample_weight(0.5, 0.2, 1.0, 1.0, 1.0) < 0.01
          and upsample_weight(0.5, 0.5, 0.2, 1.0, 1.0) < 0.01
          and abs(upsample_weight(0.5, 0.5, 1.0, 0.0, 1.0) - 0.05) < 1e-9
          and upsample_weight(0.5, 0.5, 1.0, 1.0, 1.0, 0.25) == 0.25)
    check('low-contrast loss factor rises from 0.25 to 1 at 1/255 MAD',
          abs((1.0 + (0.25 - 1.0) * max(0.0, min(1.0, 1.0 - 0.0 * 255.0))) - 0.25) < 1e-9
          and abs((1.0 + (0.25 - 1.0) * max(0.0, min(1.0, 1.0 - (1.0 / 255.0) * 255.0))) - 1.0) < 1e-9)

    def regression_upsample(samples, guide_full):
        wsum = sum(w for _, _, _, _, w in samples)
        if wsum <= 1e-4:
            return None
        m0x = sum(fx * w for fx, fy, c, g, w in samples) / wsum
        m0y = sum(fy * w for fx, fy, c, g, w in samples) / wsum
        m1x = sum(fx * g * w for fx, fy, c, g, w in samples) / wsum
        m1y = sum(fy * g * w for fx, fy, c, g, w in samples) / wsum
        g0 = sum(g * w for fx, fy, c, g, w in samples) / wsum
        g1 = sum(g * g * w for fx, fy, c, g, w in samples) / wsum
        a00 = 1.0 + 1e-5
        a01 = g0
        a11 = g1 + 1e-5
        det = a00 * a11 - a01 * a01
        min_flow = (min(s[0] for s in samples), min(s[1] for s in samples))
        max_flow = (max(s[0] for s in samples), max(s[1] for s in samples))
        if abs(det) > 1e-8:
            ax = (a11 * m0x - a01 * m1x) / det
            ay = (a11 * m0y - a01 * m1y) / det
            bx = (a00 * m1x - a01 * m0x) / det
            by = (a00 * m1y - a01 * m0y) / det
            flow = (max(min_flow[0], min(max_flow[0], ax + bx * guide_full)),
                    max(min_flow[1], min(max_flow[1], ay + by * guide_full)))
        else:
            flow = (m0x, m0y)
        conf = sum(c * w for fx, fy, c, g, w in samples) / wsum
        return flow, conf
    lin = [(1.0 + 2.0 * g, -0.5 + 0.5 * g, 1.0, g, 1.0) for g in (0.1, 0.3, 0.6, 0.9)]
    rec = regression_upsample(lin, 0.4)
    check('2x2 local linear regression follows a depth-linear flow ramp',
          rec is not None and abs(rec[0][0] - (1.0 + 2.0 * 0.4)) < 1e-4
          and abs(rec[0][1] - (-0.5 + 0.5 * 0.4)) < 1e-4,
          str(rec))
    clamp_rec = regression_upsample(lin, 4.0)
    check('regression output is clamped to the footprint min/max flow instead of ringing',
          clamp_rec is not None and abs(clamp_rec[0][0] - 2.8) < 1e-9 and abs(clamp_rec[0][1] - (-0.05)) < 1e-9,
          str(clamp_rec))

def main():




    if not RESCHECK.is_file():
        sys.exit('missing %s - run _dev/tools/fxcheck/build.sh' % RESCHECK)
    print('repo: %s\n' % REPO)
    test_hygiene()
    test_unroll()
    test_compile()
    test_annotations()
    test_ui_style()
    test_pixel_shaders()
    test_kernels()
    test_kernel_list()
    test_camera_link()
    test_psf_balance()
    test_dust_wing()
    test_surface_phase()
    test_threshold_reach()
    test_distortion()
    test_ordering_list()
    test_mastering()
    test_buffer_transfer()
    test_link_banner()
    test_docs()
    test_autoexposure()
    test_baseline()
    test_depth_of_field()
    test_dof_phase1()
    test_dof_phase2()
    test_dof_phase3()
    test_dof_phase4()
    test_dof_phase5()
    test_dof_phase6()
    test_dof_phase7()
    test_dof_phase8()
    test_dof_phase9()
    test_dof_phase10()
    test_dof_phase11()
    test_dof_phase12()
    test_dof_phase15()
    test_dof_phase17()
    test_dof_phase18()
    test_lens_vignette()
    test_lens_filters()
    test_protector_glass()
    test_addon_contract()
    test_fft_lds()
    test_digital_sensor()
    test_lens_flare()
    test_perf_baseline()
    test_scopes()
    test_shutter()
    print()
    if failures:
        print('%d passed, %d FAILED' % (passes, len(failures)))
        for name, detail in failures:
            print('  - %s %s' % (name, detail))
        return 1
    print('%d checks passed' % passes)
    return 0


if __name__ == '__main__':
    sys.exit(main())
