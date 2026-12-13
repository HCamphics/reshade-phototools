#!/usr/bin/env python3
"""
check_assets.py - verify that every texture the shader references exists in the tree.

A missing `source = "..."` texture does not degrade: ReShade logs
"Source '...' was not found" and skips the entire effect. This test turns that runtime
failure into a build failure.

Usage
    python3 tools/check_assets.py <repo-or-game-root>

The root is searched for a `reshade-shaders` directory; every `.fx`/`.fxh` under it is
scanned for `source = "<path>"` and each path is resolved against the `Textures` folder
the way ReShade's recursive TextureSearchPaths does.
"""

import re
import shutil
import sys
import tempfile
from pathlib import Path

SOURCE_RE = re.compile(r'source\s*=\s*"([^"]+)"')
# Textures are named through macros as often as through literals; only the ones that name a
# texture matter here.
DEFINE_RE = re.compile(r'#define\s+(?:KERNEL_TEXTURE\w*|LENS_DIRT_TEXTURE)\s+"([^"]+)"')


def find_root(start):
    for p in [start, *start.parents]:
        if (p / 'reshade-shaders').is_dir():
            return p / 'reshade-shaders'
    sys.exit('no reshade-shaders directory found at or above %s' % start)


def check_tree(start):
    """Every reference in the tree at `start`: returns (missing [(shader, ref)], references checked)."""
    shaders_root = find_root(Path(start).expanduser().resolve())
    textures_root = shaders_root / 'Textures'

    files = [p for p in shaders_root.rglob('*') if p.suffix.lower() in ('.fx', '.fxh')]
    if not files:
        sys.exit('no shader files under %s' % shaders_root)

    # Keyed by the path relative to Textures, not by basename. ReShade resolves `source` against each search root,
    # so a reference that names the wrong folder is a missing texture at runtime - it just used to pass here because
    # some file with that basename existed somewhere under Textures. Lower-cased because the pack runs on Windows,
    # where the lookup is case-insensitive.
    index = {}
    by_name = {}
    for p in textures_root.rglob('*'):
        if p.is_file():
            index[p.relative_to(textures_root).as_posix().lower()] = p
            by_name.setdefault(p.name.lower(), p)

    missing, checked = [], 0
    for f in sorted(files):
        text = f.read_text(encoding='utf-8', errors='replace')
        refs = SOURCE_RE.findall(text) + DEFINE_RE.findall(text)
        for ref in refs:
            # `source = "..."` is also how a uniform binds to a runtime value - `frametime`, `framecount`,
            # a key toggle. Those are not files. Every texture this pack declares has an extension.
            if '.' not in ref:
                continue

            checked += 1
            rel = ref.replace('\\', '/').lstrip('/')
            if '/' in rel:
                found = index.get(rel.lower())
            else:
                # A bare filename is what ReShade's recursive search resolves anywhere under the root, so it keeps
                # that meaning; only a reference that names folders has to name the right ones.
                found = textures_root / rel if (textures_root / rel).is_file() else by_name.get(rel.lower())
            if not found:
                missing.append((f.name, ref))

    return missing, checked


def selftest():
    """Prove the folder rule on a throwaway tree, so the check cannot quietly go back to basenames."""
    tmp = Path(tempfile.mkdtemp(prefix='asset-check-'))
    try:
        shaders = tmp / 'reshade-shaders' / 'Shaders'
        kernels = tmp / 'reshade-shaders' / 'Textures' / 'Kernels'
        shaders.mkdir(parents=True)
        kernels.mkdir(parents=True)
        (kernels / 'a.dds').write_bytes(b'')
        fx = shaders / 'T.fx'

        def run(ref):
            fx.write_text('texture T < source = "%s"; > { Width = 1; Height = 1; Format = RGBA8; };\n' % ref)
            missing, checked = check_tree(tmp)
            return bool(missing), checked

        fails = 0
        for ref, missing_expected, what in (
                ('Kernels/a.dds', False, 'the right folder passes'),
                ('Wrong/Kernels/a.dds', True, 'a wrong folder fails'),
                ('kernels/a.dds', False, 'a different letter case passes'),
                ('a.dds', False, 'a bare filename still resolves anywhere')):
            got, checked = run(ref)
            ok = got == missing_expected and checked == 1
            print(('  ok   ' if ok else '  FAIL ') + what)
            fails += 0 if ok else 1
        return 1 if fails else 0
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def main():
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    missing, checked = check_tree(sys.argv[1])
    for fname, ref in missing:
        print('MISSING  %-26s %s' % (fname, ref))
    print('%d references checked, %d missing' % (checked, len(missing)))
    return 1 if missing else 0


if __name__ == '__main__':
    sys.exit(selftest() if sys.argv[1:2] == ['--selftest'] else main())
