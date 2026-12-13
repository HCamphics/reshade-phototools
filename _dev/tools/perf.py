#!/usr/bin/env python3
"""Headless per-pass GPU profiler for the HCamphics PhotoTools pack.

    python3 _dev/tools/perf.py HC_DigitalSensor --res 1080p
    python3 _dev/tools/perf.py HC_DigitalSensor --case vx1000 --res 4k --stats

Runs a dummy D3D11 host under Wine with ReShade injected and a timestamp-probing add-on, and reports
min / median / p95 GPU milliseconds per pass. No game, no DRM, no desktop.

Why the staging: ReShade compiles *every* .fx under EffectSearchPaths at startup - ~60 s for the full
pack - and one compile error floods the log (and, under --stats, the ACO dump). So each run gets a fresh
run_shaders/ holding the two ReShade common headers, the shared .fxh files, and only the .fx files that
case's technique list names. Real copies, never symlinks: ReShade skips file symlinks when scanning.

Two toolchain facts this depends on, both verified here:
  * ReShade needs D3DCompile to turn FX into DXBC. Wine's own d3dcompiler_47 is vkd3d-shader, which
    rejects this pack's compute shaders ("Store to indexed TGSM"); Microsoft's d3dcompiler_47 must be
    in the prefix and overridden native. setup_prefix() checks.
  * PerformanceMode=1 bakes uniform values in as constants, which is what gameplay does, so that is what
    we measure - and it means every case needs its own compiled shader.
"""

import argparse
import copy
import json
import os
import re
import shutil
import subprocess
import sys
import time
from pathlib import Path

BENCH = Path(__file__).resolve().parent / "bench"  # the harness lives beside this script
REPO = BENCH.parents[2]
PACK = REPO / "reshade-shaders" / "Shaders" / "HCamphicsPhotoTools"
TEXTURES = REPO / "reshade-shaders" / "Textures"
RESOLUTIONS = {"720p": (1280, 720), "1080p": (1920, 1080), "1440p": (2560, 1440), "4k": (3840, 2160)}


def find_wine():
    if env := os.environ.get("HC_BENCH_WINE"):
        return Path(env)
    found = []
    for root in (Path.home() / ".steam/steam/steamapps/common",
                 Path.home() / ".steam/debian-installation/steamapps/common"):
        found += sorted(root.glob("Proton*/files/bin/wine"))
    if not found:
        sys.exit("perf.py: no Proton wine found - set HC_BENCH_WINE to a wine binary")
    return found[-1]


def find_common_headers():
    """ReShade.fxh / ReShadeUI.fxh: the pack includes them, so they must sit at the search root."""
    for cand in (PACK, PACK.parent, Path.home() / "Desktop/reshade-shaders/Shaders"):
        if (cand / "ReShade.fxh").exists() and (cand / "ReShadeUI.fxh").exists():
            return cand
    sys.exit("perf.py: cannot find ReShade.fxh/ReShadeUI.fxh")


def wine_env(pfx):
    env = dict(os.environ)
    env["WINEPREFIX"] = str(pfx)
    env["WINEDEBUG"] = "-all"
    return env


def setup_prefix(wine):
    """Create the Wine prefix once and make sure a Microsoft d3dcompiler_47 is in it."""
    pfx = BENCH / "pfx"
    if not (pfx / "drive_c/windows/system32").exists():
        print("[perf] creating Wine prefix (first run only, ~1 min) ...")
        subprocess.run([str(wine), "wineboot", "--init"], env=wine_env(pfx), check=False,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=900)

    d3dc = pfx / "drive_c/windows/system32/d3dcompiler_47.dll"
    if not d3dc.exists() or d3dc.stat().st_size < 2_000_000:
        sys.exit(
            f"perf.py: {d3dc} is missing or is Wine's vkd3d-shader build, which cannot compile this "
            "pack's compute shaders.\nCopy Microsoft's d3dcompiler_47.dll there, then:\n"
            "  wine reg add 'HKCU\\Software\\Wine\\DllOverrides' /v d3dcompiler_47 /d native /f")
    return pfx



def split_passes(text):
    """Rewrite every technique into one technique per pass.

    ReShade fires no per-pass event and dispatch/draw are never raised for its own passes, so the only way to
    time a pass is to make it a technique. The prefix of the file (uniforms, functions) is kept verbatim; only
    the technique blocks at the end are replaced.
    """
    first = re.search(r'^technique\s+\w+', text, re.M)
    if not first:
        return text, []

    out, names, pos = [], [], first.start()
    while True:
        m = re.search(r'^technique\s+(\w+)\s*(?:<[^>]*>)?\s*\{', text[pos:], re.M)
        if not m:
            break
        name = m.group(1)
        open_brace = pos + m.end() - 1
        depth, i = 0, open_brace
        while i < len(text):
            if text[i] == '{':
                depth += 1
            elif text[i] == '}':
                depth -= 1
                if depth == 0:
                    break
            i += 1
        body, j, idx = text[open_brace + 1:i], 0, 0
        while True:
            pm = re.search(r'^\s*pass\s+(\w+)\s*\{', body[j:], re.M)
            if not pm:
                break
            p_open = j + pm.end() - 1
            d, k = 0, p_open
            while k < len(body):
                if body[k] == '{':
                    d += 1
                elif body[k] == '}':
                    d -= 1
                    if d == 0:
                        break
                k += 1
            label = f"{name}__{idx}_{pm.group(1)}"
            out.append(f"technique {label} {{\n    pass {pm.group(1)} {body[p_open:k + 1]}\n}}")
            names.append(label)
            idx += 1
            j = k + 1
        pos = i + 1

    return text[:first.start()] + "\n\n" + "\n\n".join(out) + "\n", names


def stage_shaders(fx_files, common, split_file=None):
    """run_shaders/: common headers at the root, pack headers + only the named effects in the subfolder."""
    run = BENCH / "run_shaders"
    if run.exists():
        shutil.rmtree(run)
    (run / "HCamphicsPhotoTools").mkdir(parents=True)
    for name in ("ReShade.fxh", "ReShadeUI.fxh"):
        shutil.copy2(common / name, run / name)
    for header in PACK.glob("*.fxh"):
        shutil.copy2(header, run / "HCamphicsPhotoTools" / header.name)
    split_names = []
    for fx in fx_files:
        src, dst = PACK / fx, run / "HCamphicsPhotoTools" / fx
        if split_file and fx == split_file:
            text, split_names = split_passes(src.read_text(encoding="utf-8", errors="replace"))
            dst.write_text(text, encoding="utf-8")
        else:
            shutil.copy2(src, dst)
    return run, split_names


def write_ini(run, techniques, uniforms, defines):
    """ReShade.ini + active_preset.ini.

    Paths are absolute `Z:` paths: a relative `.**` path and a `;`-separated list were both silently
    rejected by ReShade 6.8 in testing - no effects found and no error logged.
    """
    zed = "Z:" + str(run)
    (BENCH / "ReShade.ini").write_text(
        "[ADDON]\nAddonPath=.\nDisabledAddons=\n\n"
        "[GENERAL]\n"
        f"EffectSearchPaths={zed}\\\\**\n"
        f"TextureSearchPaths=Z:{TEXTURES}\n"
        "PerformanceMode=1\nPresetPath=.\\active_preset.ini\nStartupPresetPath=.\\active_preset.ini\n"
        "PresetTransitionDelay=0\nSkipTutorial=1\nShowClock=0\nShowFPS=0\n\n"
        "[INPUT]\nForceShortcutModifiers=1\n",
        encoding="utf-8")

    lines = ["Techniques=" + ",".join(techniques), ""]
    for effect, values in uniforms.items():
        lines.append(f"[{effect}]")
        if defines:
            lines.append("PreprocessorDefinitions=" + ";".join(defines))
        for key, value in values.items():
            lines.append(f"{key}={value}")
        lines.append("")
    (BENCH / "active_preset.ini").write_text("\n".join(lines), encoding="utf-8")


def pass_names(fx_names):
    """Pass names in declaration order, per technique - the order draws/dispatches are submitted in."""
    names = []
    for fx in fx_names:
        text = (PACK / fx).read_text(encoding="utf-8", errors="replace")
        for tech in re.finditer(r"\btechnique\s+\w+\s*\{", text):
            depth, i = 0, tech.end() - 1
            while i < len(text):
                if text[i] == '{':
                    depth += 1
                elif text[i] == '}':
                    depth -= 1
                    if depth == 0:
                        break
                i += 1
            names += re.findall(r"\bpass\s+(\w+)\s*\{", text[tech.end():i])
    return names


def stats_for(passes, names):
    rows = []
    for i, values in enumerate(passes):
        label = names[i] if i < len(names) else f"pass_{i}"
        rows.append((label, values))
    return rows


def run_case(wine, pfx, case, width, height, warmup, frames, timeout, keep_cache, log_path, stage_all=False):
    """One measured run. Returns (rows, stderr) where rows is [(pass name, stats)]."""
    techniques = case["techniques"]
    fx_files = [t.split("@", 1)[1] if "@" in t else t for t in techniques]
    # --all stages every effect so the overlay shows the whole pack; the pass names still come from
    # this case's technique list, because only those techniques are enabled.
    stage_files = sorted(p.name for p in PACK.glob("*.fx")) if stage_all else fx_files
    # The last effect in the chain is the one being measured: split its technique so each pass becomes its own
    # technique, which is the only way to time a pass (ReShade raises no per-pass event, and draw/dispatch never
    # fire for its own passes). Chained prerequisites such as HC_CameraLink stay intact ahead of it.
    split_file = None if stage_all else fx_files[-1]
    common = find_common_headers()
    run, split_names = stage_shaders(stage_files, common, split_file)
    if split_names:
        techniques = [x for x in techniques if not x.endswith("@" + split_file)] + \
                     [f"{n}@{split_file}" for n in split_names]
    labels = [x.split("@")[0] for x in techniques]
    write_ini(run, techniques, case.get("uniforms", {}), case.get("defines", []))

    if not keep_cache:
        for cache in (BENCH / "pfx/drive_c/users").glob("*/Temp/ReShade"):
            shutil.rmtree(cache, ignore_errors=True)

    out_json = BENCH / "perf.json"
    out_json.unlink(missing_ok=True)

    env = wine_env(pfx)
    env["HC_BENCH_WARMUP"] = str(warmup)
    env["HC_BENCH_FRAMES"] = str(frames)
    env["HC_BENCH_OUT"] = str(out_json)
    env["DXVK_STATE_CACHE"] = "0" if not keep_cache else env.get("DXVK_STATE_CACHE", "")
    if not keep_cache:
        env["MESA_SHADER_CACHE_DISABLE"] = "1"
        env["RADV_DEBUG"] = "shaderstats"

    started = time.time()
    with open(log_path, "wb") as log:
        proc = subprocess.run([str(wine), str(BENCH / "bench_host.exe"), str(width), str(height), "2000000"],
                              env=env, cwd=str(BENCH), stdout=log, stderr=subprocess.STDOUT, timeout=timeout)
    elapsed = time.time() - started
    text = log_path.read_text(errors="replace")

    if not out_json.exists():
        detail = "\n".join(l for l in text.splitlines() if "bench_" in l or "vkd3d:" in l or "err:" in l)[-1500:]
        raise RuntimeError(f"no perf.json after {elapsed:.0f}s (wine exit {proc.returncode})\n{detail}")

    result = json.loads(out_json.read_text())
    declared = len(labels)
    measured = len(result["passes_ms"][0]) if result["passes_ms"] else 0
    rows = []
    for i in range(measured):
        column = sorted(f[i] for f in result["passes_ms"] if i < len(f))
        rows.append((labels[i] if i < declared else f"interval_{i}", {
            "min": column[0],
            "median": column[len(column) // 2],
            "p95": column[min(len(column) - 1, int(len(column) * 0.95))],
        }))
    return rows, elapsed, text, (declared, measured)


def print_table(case, res, rows, elapsed, counts):
    declared, measured = counts
    print(f"\n{case}  {res[0]}x{res[1]}  ({elapsed:.1f}s wall)")
    print(f"{'pass':<20}{'min':>9}{'median':>9}{'p95':>9}")
    total = {"min": 0.0, "median": 0.0, "p95": 0.0}
    for name, values in rows:
        print(f"{name:<20}{values['min']:>9.3f}{values['median']:>9.3f}{values['p95']:>9.3f}")
        for key in total:
            total[key] += values[key]
    print(f"{'TOTAL':<20}{total['min']:>9.3f}{total['median']:>9.3f}{total['p95']:>9.3f}")
    if measured < declared:
        print(f"  note: {declared} passes declared, {measured} submitted - a pass is disabled at runtime, "
              "so later names may be shifted")
    if not rows:
        print("  note: no passes measured")


def print_aco_stats(text):
    keys = ("Instruction Count", "Code Size", "VGPRs", "SGPRs", "Spilled VGPRs", "Spilled SGPRs", "Scratch size")
    hits = [line.strip() for line in text.splitlines() if any(k in line for k in keys)]
    if hits:
        print("\nACO (later compile kept per shader):")
        for line in hits[:40]:
            print("  " + line)
    else:
        print("\nACO: no shaderstats in the log (needs RADV_DEBUG=shaderstats and a cold Mesa cache)")


def main(argv=None):
    ap = argparse.ArgumentParser(description="Headless per-pass GPU profiler for reshade-phototools")
    ap.add_argument("effect", help="effect name as it appears in perf_cases.json, e.g. HC_DigitalSensor")
    ap.add_argument("--case", help="run only this case (default: every case for the effect)")
    ap.add_argument("--res", default="1080p", help=f"one of {', '.join(RESOLUTIONS)} or WxH")
    ap.add_argument("--warmup", type=int, default=300, help="frames before recording (RDNA2 clock ramp)")
    ap.add_argument("--frames", type=int, default=100)
    ap.add_argument("--timeout", type=int, default=900)
    ap.add_argument("--stats", action="store_true", help="cold run, print ACO VGPR/spill counts")
    ap.add_argument("--all", action="store_true",
                    help="stage the whole pack, not just this case (interactive use: slow, and the two FFT effects currently fail to compile)")
    ap.add_argument("--save-baseline", action="store_true")
    ap.add_argument("--check-baseline", action="store_true")
    args = ap.parse_args(argv)

    if args.res in RESOLUTIONS:
        width, height = RESOLUTIONS[args.res]
    elif re.fullmatch(r"\d+x\d+", args.res):
        width, height = (int(v) for v in args.res.split("x"))
    else:
        sys.exit(f"perf.py: bad --res {args.res!r}")

    cases_file = BENCH / "perf_cases.json"
    if not cases_file.exists():
        sys.exit("perf.py: missing perf_cases.json")
    table = json.loads(cases_file.read_text())
    if args.effect not in table:
        sys.exit(f"perf.py: {args.effect} is not in perf_cases.json ({', '.join(sorted(table))})")

    wanted = table[args.effect]
    if args.case:
        if args.case not in wanted:
            sys.exit(f"perf.py: no case {args.case!r} for {args.effect} ({', '.join(sorted(wanted))})")
        wanted = {args.case: wanted[args.case]}

    wine = find_wine()
    pfx = setup_prefix(wine)
    print(f"[perf] wine={wine}\n[perf] prefix={pfx}")

    baseline_file = BENCH / "baseline.json"
    baseline = json.loads(baseline_file.read_text()) if baseline_file.exists() else {}
    # Deep copy, not dict(...): a shallow copy shares the per-effect dict, so recording this run's medians would
    # overwrite the very baseline the comparison reads one line later - the check would then compare a measurement
    # against itself, delta 1.0 every time, and never fire. That is exactly how it failed silently before.
    new_baseline = copy.deepcopy(baseline)
    failures = []
    compared = 0
    skipped = []

    if args.check_baseline and not baseline:
        print(f"[perf] no baseline at {baseline_file} - nothing to compare against")

    for name, case in wanted.items():
        log_path = BENCH / f"bench_{args.effect}_{name}.log"
        rows, elapsed, text, counts = run_case(wine, pfx, case, width, height, args.warmup, args.frames,
                                               args.timeout, keep_cache=not args.stats, log_path=log_path,
                                               stage_all=args.all)
        print_table(name, (width, height), rows, elapsed, counts)
        if args.stats:
            print_aco_stats(text)

        if args.check_baseline:
            if name not in baseline.get(args.effect, {}):
                skipped.append(f"{name}: no baseline row for effect {args.effect!r}")
            else:
                old = baseline[args.effect][name]
                for pass_name, values in rows:
                    if pass_name not in old:
                        skipped.append(f"{name}/{pass_name}: no baseline row for this pass")
                        continue
                    if old[pass_name] <= 0.03:
                        skipped.append(f"{name}/{pass_name}: baseline {old[pass_name]:.3f} ms is inside the "
                                       f"timer noise floor")
                        continue
                    compared += 1
                    delta = values["median"] / old[pass_name]
                    if delta > 1.08:
                        failures.append(f"{name}/{pass_name}: {old[pass_name]:.3f} -> {values['median']:.3f} ms "
                                        f"({(delta - 1) * 100:.0f}%)")

        # Recorded after the comparison, so the order cannot bring the aliasing bug back if the copy is ever undone.
        new_baseline.setdefault(args.effect, {})[name] = {p: v["median"] for p, v in rows}

    if args.save_baseline:
        baseline_file.write_text(json.dumps(new_baseline, indent=2, sort_keys=True))
        print(f"\n[perf] baseline saved to {baseline_file}")

    if args.check_baseline:
        print(f"\n[perf] baseline: {compared} pass(es) compared")
        for line in skipped:
            print("  skipped: " + line)
        if compared == 0:
            # A gate that compares nothing and exits 0 is worse than no gate: it says "no regression" about a run it
            # never looked at. The skip lines above say which key or case drifted, which is the whole diagnosis.
            print("[perf] nothing was compared - the baseline does not describe this run, so this is not a pass")
            return 1

    if failures:
        print("\n[perf] REGRESSIONS")
        for line in failures:
            print("  " + line)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())


