#!/usr/bin/env python3
"""
update_packs.py - install and update ReShade effect packs from the official package list.

The list is crosire's own, the one the ReShade setup tool reads:

    https://raw.githubusercontent.com/crosire/reshade-shaders/list/EffectPackages.ini

Each entry says which zip to download, which folder it belongs in and which effects to deny, so nothing
here has to be maintained by hand when a pack moves or is added. The zip is what upstream publishes, so
this needs no git and no history - which is just as well, since the packs in reshade-shaders/Shaders were
unzipped, not cloned.

Two local policies sit on top of the list:

  1. **Every pack gets its own folder.** Some entries install straight into `Shaders/` (SweetFX, UniqFX,
     AdvancedAutoHDR); here they are redirected to `Shaders/<Pack>/`, which keeps the folder removable in
     one move and stops the root filling up with thousands of unrelated filenames. The one exception is
     the standard effects package: ReShade.fxh, ReShadeUI.fxh, Blending.fxh and SMAA.fxh are #included by
     name from every other pack, so that one stays at the root of the search path.
  2. **Packs the list does not know about are left alone.** Patreon packs and one-off downloads have no
     upstream to compare against; they are reported and skipped, never guessed at.
  3. **Nothing is deleted unless asked.** A file upstream no longer ships might be a rename, or a header
     another pack still includes; `--prune` decides, and the shared root is never pruned at all.

Usage
    python3 tools/update_packs.py --list                 # every package, its folder, installed or not
    python3 tools/update_packs.py                        # dry run over the installed packs
    python3 tools/update_packs.py --apply                # update them (replaced files kept as .bak-<stamp>)
    python3 tools/update_packs.py --add                  # dry run over the missing ones too
    python3 tools/update_packs.py --add --only Depth3D --apply
    python3 tools/update_packs.py --prune --apply        # also delete what upstream dropped
    python3 tools/update_packs.py --refresh --list       # re-download the list first

Never touches a folder it did not install, and never discards an old version without keeping a copy.
"""

import argparse
import filecmp
import re
import shutil
import sys
import tempfile
import time
import urllib.error
import urllib.request
import zipfile
from pathlib import Path

MANIFEST_URL = 'https://raw.githubusercontent.com/crosire/reshade-shaders/list/EffectPackages.ini'
CACHE = Path.home() / '.cache' / 'hc-shader-packs' / 'EffectPackages.ini'
DEFAULT_ROOT = Path.home() / 'Desktop' / 'reshade-shaders' / 'Shaders'

# Shared base library - ReShade.fxh and friends are included by name from every other pack, so it has to
# stay flat at the root of the effect search path.
KEEP_FLAT = {'Standard effects'}

# Package name -> folder already in use, where the list's own naming differs from what is on disk.
ALIAS = {
    'reshade-shaders by Barbatos': 'Barbatos Bachiko',
    'The Anagrama Collection by nullfractal': 'Anagrama',
    'LumeniteFX': 'Lumenite',
}

# Installed packs with a public repository the list does not know about: folder -> archive URL.
EXTRA = {
    'Xaymar': 'https://github.com/Xaymar/ReShade-Shaders/archive/HEAD.zip',
}

SHADER_SUFFIXES = ('.fx', '.fxh', '.hlsl')
TEXTURE_SUFFIXES = ('.png', '.jpg', '.jpeg', '.dds', '.tga', '.bmp')

# -------------------------------------------------------------------------------------------
# the package list

REFRESH = False


def fetch_manifest():
    """The package list: network into the cache, falling back to the last good copy."""
    CACHE.parent.mkdir(parents=True, exist_ok=True)
    if CACHE.is_file() and not REFRESH:
        return CACHE.read_text(encoding='utf-8'), 'cache'
    try:
        req = urllib.request.Request(MANIFEST_URL, headers={'User-Agent': 'update_packs'})
        with urllib.request.urlopen(req, timeout=30) as r:
            text = r.read().decode('utf-8')
    except (urllib.error.URLError, OSError) as ex:
        if CACHE.is_file():
            print('could not refresh the package list (%s), using the cached copy\n' % ex)
            return CACHE.read_text(encoding='utf-8'), 'cache'
        sys.exit('could not download the package list: %s' % ex)
    CACHE.write_text(text, encoding='utf-8')
    return text, 'network'


def parse_manifest(text):
    """[NN] sections -> one dict per package. InstallPath is a Windows path, with backslashes."""
    parts = re.split(r'(?m)^\[(\d+)\]\s*$', text)
    out = []
    for num, body in zip(parts[1::2], parts[2::2]):
        def field(key):
            m = re.search(r'(?m)^%s=(.*)$' % key, body)
            return m.group(1).strip() if m else ''

        if not field('PackageName'):
            continue
        out.append({
            'id': num,
            'name': field('PackageName'),
            'description': field('PackageDescription'),
            'install': field('InstallPath'),
            'texture_install': field('TextureInstallPath'),
            'url': field('DownloadUrl'),
            'repo': field('RepositoryUrl'),
            'deny': {v.strip() for v in field('DenyEffectFiles').split(',') if v.strip()},
        })
    return out


def folder_name(pkg):
    """Where the package lives on disk: the list's InstallPath, or a folder if it installs flat."""
    if pkg['name'] in ALIAS:
        return ALIAS[pkg['name']]
    tail = re.split(r'[\\/]', pkg['install'].rstrip('\\/'))[-1]
    if tail and tail.lower() != 'shaders':
        return tail
    if pkg['name'] in KEEP_FLAT:
        return ''
    # flat package: derive a folder from the name, dropping the author and the filler noun
    stem = re.split(r'\s+by\s+', pkg['name'])[0]
    stem = re.sub(r'(?i)\s+(effects|shaders)$', '', stem)
    return stem.replace(' ', '')


def is_installed(folder, root, installed):
    """A flat package has no folder of its own; it counts as installed if the base headers are there."""
    if folder:
        return folder in installed
    return any(root.glob('*.fxh'))


def load_packages():
    text, source = fetch_manifest()
    pkgs = parse_manifest(text)
    for folder, url in EXTRA.items():
        pkgs.append({'id': 'x', 'name': folder, 'description': 'local extra', 'install': '',
                     'texture_install': '', 'url': url, 'repo': url.split('/archive/')[0],
                     'deny': set()})
    return pkgs, source



# -------------------------------------------------------------------------------------------
# downloading and unpacking

SKIP_NAMES = {'.git', '.github', '.gitignore', '.gitattributes', '.vscode', '.idea', '__pycache__'}


def download(url, dest):
    try:
        req = urllib.request.Request(url, headers={'User-Agent': 'update_packs'})
        with urllib.request.urlopen(req, timeout=120) as r, open(dest, 'wb') as f:
            shutil.copyfileobj(r, f)
        return dest
    except (urllib.error.URLError, OSError) as ex:
        print('       download failed: %s' % ex)
        return None


def find_dir(root, wanted, suffixes):
    """The directory holding this package's files, the way the ReShade installer finds it.

    A directory named `wanted` anywhere in the archive wins (outermost first). Failing that, the
    shallowest directory that contains a file with one of `suffixes` is used - some repos just drop
    their .fx files at the top of the tree.
    """
    named = [p for p in root.rglob(wanted) if p.is_dir()]
    if named:
        return min(named, key=lambda p: len(p.parts))
    holders = [p.parent for p in root.rglob('*') if p.is_file() and p.suffix.lower() in suffixes]
    if not holders:
        return None
    return min(holders, key=lambda p: len(p.relative_to(root).parts))


def shader_root(root):
    """The deepest directory that still holds every shader file.

    `Shaders/SweetFX/*.fx` means the pack's own folder is `SweetFX`, not `Shaders`; without this the files
    would land in `Shaders/SweetFX/SweetFX/`. A pack that drops its .fx straight into `Shaders/` (qUINT,
    Depth3D) has no common subdirectory and is left where it is.
    """
    rel = [p.relative_to(root).parts for p in root.rglob('*')
           if p.is_file() and p.suffix.lower() in SHADER_SUFFIXES]
    if not rel:
        return root
    prefix = rel[0][:-1]
    for parts in rel[1:]:
        while prefix and tuple(parts[:len(prefix)]) != prefix:
            prefix = prefix[:-1]
    return root.joinpath(*prefix) if prefix else root


def unpack(zip_path, workdir):
    with zipfile.ZipFile(zip_path) as z:
        z.extractall(workdir)
    shaders = find_dir(workdir, 'Shaders', SHADER_SUFFIXES)
    textures = find_dir(workdir, 'Textures', TEXTURE_SUFFIXES)
    if shaders is not None:
        shaders = shader_root(shaders)
    return shaders, textures


def scan(path, recursive=True, deny=()):
    """{relative name: path} for the files that belong to a pack, ignoring repo furniture."""
    if not path.is_dir():
        return {}
    walker = path.rglob('*') if recursive else path.glob('*')
    out = {}
    for p in walker:
        if not p.is_file() or p.name in deny:
            continue
        rel = p.relative_to(path)
        if any(part in SKIP_NAMES or part.startswith('.') for part in rel.parts):
            continue
        if p.name.lower().startswith(('readme', 'license', 'licence', 'changelog', 'credits')):
            continue
        if p.suffix.lower() == '.md':
            continue
        out[str(rel)] = p
    return out


def compare(old_root, new_root, recursive=True, deny=()):
    a = scan(old_root, recursive, deny)
    b = scan(new_root, recursive, deny)
    added = sorted(set(b) - set(a))
    removed = sorted(set(a) - set(b))
    changed = sorted(n for n in set(a) & set(b) if not filecmp.cmp(a[n], b[n], shallow=False))
    return b, added, removed, changed


def report(added, removed, changed):
    for label, names in (('changed', changed), ('added', added), ('removed', removed)):
        for n in names[:8]:
            print('       %-8s %s' % (label, n))
        if len(names) > 8:
            print('       %-8s ... %d more' % (label, len(names) - 8))



def apply_update(target, new_files, added, changed, removed, prune):
    """Write the upstream files, keeping a copy of everything being replaced or deleted.

    In place rather than wholesale, so a folder that also holds hand-renamed or hand-added files (a
    `Foo.fx_` someone disabled, a personal preset) keeps them. Files upstream no longer ships are only
    deleted with --prune: a rename upstream and a file someone still includes look identical from here.
    """
    stamp = time.strftime('%Y%m%d-%H%M%S')
    backup = target.with_name('%s.bak-%s' % (target.name, stamp))
    saved = 0
    for rel in list(changed) + (list(removed) if prune else []):
        src = target / rel
        if src.is_file():
            dst = backup / rel
            dst.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(src, dst)
            saved += 1
    if prune:
        for rel in removed:
            (target / rel).unlink()
    for rel in added + changed:
        dst = target / rel
        dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(new_files[rel], dst)
    if saved:
        print('       %d replaced file(s) kept in %s/' % (saved, backup.name))


def install_textures(textures_dir, dest, deny):
    files = scan(textures_dir, deny=deny)
    for rel, src in files.items():
        dst = dest / rel
        dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(src, dst)
    return len(files)


def is_flat_install(pkg):
    """True when the list would install this package straight into Shaders/."""
    return re.split(r'[\\/]', pkg['install'].rstrip('\\/'))[-1].lower() == 'shaders'



def main():
    global REFRESH
    ap = argparse.ArgumentParser(description='install and update ReShade effect packs from the official list')
    ap.add_argument('--root', type=Path, default=DEFAULT_ROOT, help='shader folder (default: %(default)s)')
    ap.add_argument('--list', action='store_true', help='list every package and whether it is installed')
    ap.add_argument('--apply', action='store_true', help='write changes (default is a dry run)')
    ap.add_argument('--add', action='store_true', help='also install packages not installed yet')
    ap.add_argument('--only', help='comma separated folder or package names')
    ap.add_argument('--textures', action='store_true', help='also copy the Textures/ a package ships')
    ap.add_argument('--prune', action='store_true',
                    help='delete files upstream dropped (default: keep them)')
    ap.add_argument('--refresh', action='store_true', help='re-download the package list first')
    args = ap.parse_args()
    REFRESH = args.refresh

    root = args.root.expanduser().resolve()
    if not root.is_dir():
        sys.exit('no shader folder at %s' % root)
    installed = {p.name for p in root.iterdir() if p.is_dir()}

    pkgs, source = load_packages()
    by_folder = {}
    for pkg in pkgs:
        folder = folder_name(pkg)
        if folder in by_folder:
            print('warning: %s and %s both want %s, keeping the first'
                  % (by_folder[folder]['name'], pkg['name'], folder))
            continue
        by_folder[folder] = pkg
    print('%d packages in the list (%s), %d packs installed\n' % (len(by_folder), source, len(installed)))

    if args.list:
        for folder, pkg in by_folder.items():
            where = 'Shaders/%s' % folder if folder else 'Shaders/ (flat, shared base)'
            print('%s %-22s %-32s %s'
                  % ('+' if is_installed(folder, root, installed) else '-',
                     folder or '(root)', where, pkg['name']))
        orphans = sorted(n for n in installed if n not in by_folder)
        if orphans:
            print('\nno upstream in the list (left alone): %s' % ', '.join(orphans))
        print('\n+ installed, - missing (add with --add)')
        return 0

    only = [s.strip().lower() for s in args.only.split(',')] if args.only else None
    counts = {'updated': 0, 'added': 0, 'same': 0, 'skipped': 0}
    print('%s\n' % ('applying' if args.apply else 'dry run - nothing is written (add --apply)'))

    for folder, pkg in by_folder.items():
        if only and not any(o in folder.lower() or o in pkg['name'].lower() for o in only):
            continue
        present = is_installed(folder, root, installed)
        if not present and not args.add:
            continue

        print('  %-22s %-26s %s' % (folder or '(root)', 'Shaders/%s' % folder if folder else 'the root',
                                    pkg['url']))
        if not pkg['url']:
            print('       no download URL in the list, skipped')
            counts['skipped'] += 1
            continue
        if pkg['name'] not in KEEP_FLAT and is_flat_install(pkg):
            print('       flat in the list -> gets its own folder')
        if not present:
            print('       not installed yet')

        with tempfile.TemporaryDirectory() as tmp:
            zip_path = download(pkg['url'], Path(tmp) / 'package.zip')
            if zip_path is None:
                counts['skipped'] += 1
                continue
            try:
                shaders, textures = unpack(zip_path, Path(tmp) / 'unpacked')
            except zipfile.BadZipFile as ex:
                print('       not a zip (%s), skipped' % ex)
                counts['skipped'] += 1
                continue
            if shaders is None:
                print('       no shader files in the archive, skipped')
                counts['skipped'] += 1
                continue

            target = root / folder if folder else root
            new_files, added, removed, changed = compare(
                target, shaders, recursive=bool(folder), deny=pkg['deny'])

            if not (added or removed or changed):
                print('       up to date')
                counts['same'] += 1
                continue

            prune = args.prune and bool(folder)
            print('       %d changed, %d added, %d removed'
                  % (len(changed), len(added), len(removed)))
            report(added, removed, changed)
            if removed and not prune:
                if folder:
                    print('       keeping %d file(s) upstream dropped (--prune deletes them)' % len(removed))
                else:
                    print('       keeping %d file(s) upstream dropped - the root is shared with every pack'
                          % len(removed))

            if args.apply:
                apply_update(target, new_files, added, changed, removed, prune)
                counts['updated' if present else 'added'] += 1

            if textures is None:
                continue
            if not args.textures:
                print('       note: upstream also ships Textures/ (copy with --textures)')
            elif folder:
                dest = root.parent / 'Textures' / folder
                n = install_textures(textures, dest, pkg['deny'])
                print('       %d texture(s) -> %s/' % (n, dest.name))
            else:
                print('       note: shared base ships Textures/, install those by hand')

    print('\n%s: %d updated, %d new, %d already current, %d skipped'
          % ('done' if args.apply else 'dry run',
             counts['updated'], counts['added'], counts['same'], counts['skipped']))
    return 0


if __name__ == '__main__':
    sys.exit(main())

