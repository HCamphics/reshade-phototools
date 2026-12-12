#!/usr/bin/env python3
"""
link_shaders.py - wire the repo's shaders and textures into a test game, with links instead of copies.

    python3 _dev/tools/link_shaders.py                  # link into the Sponza test box
    python3 _dev/tools/link_shaders.py --game <path>    # link into any other game folder
    python3 _dev/tools/link_shaders.py --check          # verify an existing wiring, exit 1 if broken
    python3 _dev/tools/link_shaders.py --unlink         # remove the links it made (never anything else)

Why per-item links and not one link for the whole `reshade-shaders` folder: ReShade's own
`ReShade.fxh` and `ReShadeUI.fxh` do NOT ship inside this pack - they live in the game's shared
Shaders root. Pointing the game's whole `reshade-shaders` at this repo therefore removes the only
copy of them and every effect fails with "could not open included file 'ReShade.fxh'". That is
exactly what happened once. So this links the pack folder and its textures one at a time and takes
the two shared headers from the stock library.

What gets linked, all by symlink so an edit here is live in the game:

    <game>/reshade-shaders/Shaders/ReShade.fxh          -> stock library
    <game>/reshade-shaders/Shaders/ReShadeUI.fxh        -> stock library
    <game>/reshade-shaders/Shaders/HCamphicsPhotoTools   -> this repo
    <game>/reshade-shaders/Textures/Kernels             -> this repo
    <game>/reshade-shaders/Textures/RequirementWarning.png -> this repo
    <game>/HCPhototoolsHelper.addon64                   -> this repo's add-on, when it has been built
"""

import argparse
import os
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[1]
PACK = Path('reshade-shaders/Shaders/HCamphicsPhotoTools')
TEXTURES = Path('reshade-shaders/Textures')
ADDON_BUILD = Path('addon/build/HCPhototoolsHelper.dll')
STOCK_DEFAULT = Path.home() / 'Desktop' / 'reshade-shaders'
GAME_DEFAULT = REPO / '_dev' / 'SponzaCrytekBox'


def plan(repo, stock):
    """Every link this tool owns: (link path relative to the game, target).

    The texture entries are discovered rather than listed. A directory the pack ships but this tool does not link is a
    texture ReShade cannot find, and a missing `source = "..."` does not degrade - it makes ReShade skip the whole
    effect. That is exactly how HC Digital Sensor came to be skipped: Sensor/ was added to the repo and never added
    here, so the game had no Sensor/ and the effect silently never loaded.
    """
    entries = [
        (Path('reshade-shaders/Shaders/ReShade.fxh'),         stock / 'Shaders/ReShade.fxh'),
        (Path('reshade-shaders/Shaders/ReShadeUI.fxh'),       stock / 'Shaders/ReShadeUI.fxh'),
        (Path('reshade-shaders/Shaders/HCamphicsPhotoTools'), repo / PACK),
    ]

    textures = repo / TEXTURES
    for item in sorted(textures.iterdir()):
        entries.append((Path('reshade-shaders/Textures') / item.name, item))

    # The add-on lives beside the game executable, not inside reshade-shaders/, and ReShade only loads *.addon* names -
    # the suffix has to carry the bitness. Only when it has actually been built, so a fresh clone without a compiler
    # does not fail --check over a file it was never going to have.
    addon = repo / ADDON_BUILD
    if addon.is_file():
        entries.append((Path('HCPhototoolsHelper.addon64'), addon))

    return entries


def make(link, target, force):
    if not target.exists():
        return 'MISSING TARGET %s' % target
    if link.is_symlink():
        if link.resolve() == target.resolve():
            return 'ok'
        link.unlink()
    elif link.exists():
        if not force:
            return 'REFUSED (real path, use --force) %s' % link
        if link.is_dir():
            return 'REFUSED (real directory) %s' % link
        link.unlink()

    link.parent.mkdir(parents=True, exist_ok=True)
    os.symlink(target, link)
    return 'linked'



def unlink(link):
    if link.is_symlink():
        link.unlink()
        return 'removed'
    if link.exists():
        return 'left alone (real path)'
    return 'absent'


INCLUDE_RE = __import__('re').compile(r'#include\s+"([^"]+)"')


def includes_reachable(pack, game):
    """Every include in the pack must resolve: sibling file, the game's Shaders root, or the stock root."""
    root = game / 'reshade-shaders' / 'Shaders'
    missing = []
    for f in sorted(list(pack.glob('*.fx')) + list(pack.glob('*.fxh'))):
        for inc in INCLUDE_RE.findall(f.read_text(encoding='utf-8', errors='replace')):
            if not ((f.parent / inc).is_file() or (root / inc).is_file() or (root / Path(inc).name).is_file()):
                missing.append((f.name, inc))
    return missing


def check(game, stock, repo):
    bad = 0
    for rel, target in plan(repo, stock):
        link = game / rel
        if not target.exists():
            print('  MISSING TARGET  %-52s -> %s' % (rel, target)); bad += 1
        elif not link.is_symlink():
            print('  NOT LINKED      %-52s %s' % (rel, 'exists as a real path' if link.exists() else 'absent'))
            bad += 1
        elif link.resolve() != target.resolve():
            print('  WRONG TARGET    %-52s -> %s' % (rel, link.resolve())); bad += 1
        else:
            print('  ok              %s' % rel)

    pack = game / 'reshade-shaders' / 'Shaders' / PACK.name
    if pack.is_dir():
        missing = includes_reachable(pack, game)
        for name, inc in missing:
            print('  UNRESOLVED      %-20s #include "%s"' % (name, inc)); bad += 1
        print('  includes        %s' % ('all resolve' if not missing else '%d unresolved' % len(missing)))

        # Every texture the shaders name has to resolve under the game's TextureSearchPath, searched recursively the
        # way ReShade searches it. In game this is not a warning: a texture that cannot be found makes ReShade skip
        # the entire effect, and the only sign is one ERROR line in ReShade.log.
        textures_root = game / 'reshade-shaders' / 'Textures'
        present = set()
        for root, _dirs, files in __import__('os').walk(textures_root, followlinks=True):
            present.update(f.lower() for f in files)
        untextured = []
        for f in sorted(list(pack.glob('*.fx')) + list(pack.glob('*.fxh'))):
            for ref in __import__('re').findall(r'source\s*=\s*"([^"]+)"', f.read_text(encoding='utf-8', errors='replace')):
                if '.' not in ref:
                    continue
                if Path(ref).name.lower() not in present:
                    untextured.append((f.name, ref))
        for name, ref in untextured:
            print('  NO TEXTURE      %-20s source = "%s"' % (name, ref)); bad += 1
        print('  textures        %s' % ('all resolve' if not untextured else '%d unresolved' % len(untextured)))

    ini = game / 'ReShade.ini'
    if ini.is_file():
        text = ini.read_text(encoding='utf-8', errors='replace')
        for key, want in (('EffectSearchPaths', 'reshade-shaders\\Shaders'),
                          ('TextureSearchPaths', 'reshade-shaders\\Textures')):
            line = next((l for l in text.splitlines() if l.startswith(key + '=')), '')
            ok = want in line
            print('  ini %-16s %s' % (key, 'ok' if ok else 'does not contain ' + want))
            bad += 0 if ok else 1
    else:
        print('  note            no ReShade.ini yet - ReShade writes it on first run')

    return bad


def main():
    ap = argparse.ArgumentParser(description='Link this repo into a ReShade game folder.')
    ap.add_argument('--game', type=Path, default=GAME_DEFAULT)
    ap.add_argument('--stock', type=Path, default=STOCK_DEFAULT,
                    help='the library that holds ReShade.fxh and ReShadeUI.fxh')
    ap.add_argument('--repo', type=Path, default=REPO)
    ap.add_argument('--check', action='store_true', help='verify only, change nothing')
    ap.add_argument('--unlink', action='store_true', help='remove the links this tool made')
    ap.add_argument('--force', action='store_true', help='replace a real file that is in the way')
    args = ap.parse_args()

    game = args.game.expanduser().resolve()
    stock = args.stock.expanduser().resolve()
    repo = args.repo.expanduser().resolve()

    if not game.is_dir():
        sys.exit('no such game folder: %s' % game)

    if args.check:
        print('checking %s' % game)
        return 1 if check(game, stock, repo) else 0

    if args.unlink:
        for rel, _ in plan(repo, stock):
            print('  %-8s %s' % (unlink(game / rel), rel))
        return 0

    if not (stock / 'Shaders/ReShade.fxh').is_file():
        sys.exit("stock library without ReShade.fxh: %s (pass --stock)" % stock)

    print('linking %s' % game)
    failed = 0
    for rel, target in plan(repo, stock):
        state = make(game / rel, target, args.force)
        print('  %-28s %s' % (state, rel))
        failed += state.startswith(('MISSING', 'REFUSED'))

    (game / 'reshade-shaders' / 'Textures').mkdir(parents=True, exist_ok=True)
    print()
    bad = check(game, stock, repo)
    print()
    if failed or bad:
        print('wiring incomplete - see above')
        return 1
    print('linked: edits here are live in %s' % game.name)
    return 0


if __name__ == '__main__':
    sys.exit(main())
