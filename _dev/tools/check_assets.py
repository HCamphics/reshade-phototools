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
import sys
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


def main():
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    shaders_root = find_root(Path(sys.argv[1]).expanduser().resolve())
    textures_root = shaders_root / 'Textures'

    files = [p for p in shaders_root.rglob('*') if p.suffix.lower() in ('.fx', '.fxh')]
    if not files:
        sys.exit('no shader files under %s' % shaders_root)

    index = {}
    for p in textures_root.rglob('*'):
        if p.is_file():
            index.setdefault(p.name.lower(), p)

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
            rel = ref.replace('\\', '/')
            direct = textures_root / rel
            byname = index.get(Path(rel).name.lower())
            if not (direct.is_file() or byname):
                missing.append((f.name, ref))

    for fname, ref in missing:
        print('MISSING  %-26s %s' % (fname, ref))
    print('%d references checked, %d missing' % (checked, len(missing)))
    return 1 if missing else 0


if __name__ == '__main__':
    sys.exit(main())
