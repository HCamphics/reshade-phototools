#!/usr/bin/env python3
"""Headless per-pass GPU profiler for the HCamphics PhotoTools pack.

    python3 _dev/tools/perf.py HC_DigitalSensor --res 1080p
    python3 _dev/tools/perf.py HC_DigitalSensor --case vx1000 --res 4k --stats

Runs a dummy D3D11 host or the real SponzaUnity player under Wine with the patched ReShade 6.9
(full add-on build, API version 22) injected. ReShade streams its own per-pass timestamp-query
results via the HC Bench add-on and reports min / median / p95 GPU milliseconds for every technique
total and every pass. The Wine window runs in the offscreen nested-KWin lab by default, so the main
desktop is not taken over; the add-on writes schema v2 perf.json. Use --no-lab only as a development
escape hatch.

Why the staging: ReShade compiles *every* .fx under EffectSearchPaths at startup - ~60 s for the full
pack - and one compile error floods the log (and, under --stats, the ACO dump). So each run gets a fresh
run_shaders/ holding the two ReShade common headers, the shared .fxh files, and only the .fx files that
case's technique list names. Real copies, never symlinks: ReShade skips file symlinks when scanning.

Two toolchain facts this depends on, both verified here:
  * ReShade needs D3DCompile to turn FX into DXBC. Wine's own d3dcompiler_47 is vkd3d-shader, which
    rejects this pack's compute shaders ("Store to indexed TGSM"); Microsoft's d3dcompiler_47 must be
    in the prefix and overridden native. setup_prefix() checks.
  * PerformanceMode stays off. It bakes uniform values in as constants, which almost nobody enables and which is not
    the shader a user runs; measuring it would flatter the pack against its own real-world cost.
"""

import argparse
import atexit
import copy
import json
import math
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
SCHEMA_VERSION = 2
BASELINE_SCHEMA_VERSION = 2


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


def write_ini(run, techniques, uniforms, defines, target=None):
    """ReShade.ini + active_preset.ini in the folder ReShade will load them from: bench/ for the dummy host, the
    player's own folder for a scene.

    Paths are absolute `Z:` paths: a relative `.**` path and a `;`-separated list were both silently
    rejected by ReShade 6.8 in testing - no effects found and no error logged.
    """
    target = target or BENCH
    zed = "Z:" + str(run)
    (target / "ReShade.ini").write_text(
        "[ADDON]\nAddonPath=.\nDisabledAddons=\n\n"
        "[GENERAL]\n"
        f"EffectSearchPaths={zed}\\\\**\n"
        f"TextureSearchPaths=Z:{TEXTURES}\n"
        # PerformanceMode used to fold uniforms into compile-time constants on D3D; 6.9 no longer does (it now only
        # reaches GLSL/SPIR-V specialization constants). Users rarely turn it on either way, and a baked build is not
        # the shader anyone ships, so the bench runs with it off.
        "PerformanceMode=0\nPresetPath=.\\active_preset.ini\nStartupPresetPath=.\\active_preset.ini\n"
        "PresetTransitionDelay=0\nSkipTutorial=1\nShowClock=0\nShowFPS=0\n\n"
        # ReShade 6.9 draws a first-run banner over the top of the frame until the tutorial advances. It is cosmetic
        # for timing and spoils every capture, so the generated ini marks the tutorial done (6.9 feature; older
        # builds ignore the key).
        "[OVERLAY]\nTutorialProgress=5\n\n"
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
    (target / "active_preset.ini").write_text("\n".join(lines), encoding="utf-8")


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


class PerfResultError(ValueError):
    """perf.json is malformed or carries no usable samples."""


class ParsedPerf:
    """Timing rows and their provenance from one perf.json result."""

    def __init__(self, schema, rows, counts, drift, kinds):
        self.schema = schema
        self.rows = rows            # [(row name, {"min", "median", "p95"})]
        self.counts = counts        # (declared, measured)
        self.drift = drift          # [(row name, percent change)]
        self.kinds = kinds          # row name -> "total" | "pass" | "v1"


PASS_SEPARATOR = " / "


def _ms_number(value, where):
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        raise PerfResultError(f"{where}: expected a number of ms, got {value!r}")
    number = float(value)
    if not math.isfinite(number):
        raise PerfResultError(f"{where}: non-finite ms value {value!r}")
    return number


def _ms_list(value, where):
    if not isinstance(value, list):
        raise PerfResultError(f"{where}: expected a list of ms values, got {type(value).__name__}")
    return [_ms_number(item, f"{where}[{i}]") for i, item in enumerate(value)]


def _stats_from_sorted(column):
    if not column:
        raise PerfResultError("cannot summarise an empty timing column")
    return {
        "min": column[0],
        "median": column[len(column) // 2],
        "p95": column[min(len(column) - 1, int(len(column) * 0.95))],
    }


def _drift_from_values(values):
    """Median of the first half of the samples against the second half, in percent."""
    half = len(values) // 2
    first = sorted(values[:half])
    second = sorted(values[half:])
    if not first or not second:
        return None
    a = first[len(first) // 2]
    b = second[len(second) // 2]
    return ((b - a) / a * 100.0) if a > 1e-9 else 0.0


def _unique_label(base, used):
    if base not in used:
        used.add(base)
        return base
    suffix = 2
    while f"{base} #{suffix}" in used:
        suffix += 1
    label = f"{base} #{suffix}"
    used.add(label)
    return label


def _parse_v1_result(result, labels):
    frames = result.get("passes_ms")
    if not isinstance(frames, list):
        raise PerfResultError("schema v1 perf.json has no 'passes_ms' list")
    if not frames:
        raise PerfResultError("schema v1 perf.json recorded no frames ('passes_ms' is empty)")
    frame_lists = []
    for fi, frame in enumerate(frames):
        if not isinstance(frame, list):
            raise PerfResultError(f"schema v1 perf.json: passes_ms[{fi}] is not a list")
        frame_lists.append([_ms_number(v, f"passes_ms[{fi}][{pi}]") for pi, v in enumerate(frame)])

    measured = len(frame_lists[0])
    if measured == 0:
        raise PerfResultError("schema v1 perf.json recorded frames with no pass columns")
    declared = len(labels)
    rows, drift, kinds = [], [], {}
    half = len(frame_lists) // 2
    for i in range(measured):
        label = labels[i] if i < declared else f"interval_{i}"
        column = sorted(frame[i] for frame in frame_lists if i < len(frame))
        rows.append((label, _stats_from_sorted(column)))
        kinds[label] = "v1"
        first = sorted(frame[i] for frame in frame_lists[:half] if i < len(frame))
        second = sorted(frame[i] for frame in frame_lists[half:] if i < len(frame))
        if first and second:
            a = first[len(first) // 2]
            b = second[len(second) // 2]
            drift.append((label, ((b - a) / a * 100.0) if a > 1e-9 else 0.0))
    return ParsedPerf(1, rows, (declared, measured), drift, kinds)


def _parse_v2_result(result):
    techniques = result.get("techniques")
    if not isinstance(techniques, list):
        raise PerfResultError("schema v2 perf.json has no 'techniques' list")
    if not techniques:
        raise PerfResultError("schema v2 perf.json contains no techniques")

    metadata = {}
    for key in ("warmup_frames", "target_frames", "recorded_frames", "origin_start", "origin_end"):
        if key in result:
            value = result[key]
            if isinstance(value, bool) or not isinstance(value, int) or value < 0:
                raise PerfResultError(
                    f"schema v2 perf.json field {key!r}: expected a non-negative integer, got {value!r}")
            metadata[key] = value

    parsed = []
    for ti, tech in enumerate(techniques):
        if not isinstance(tech, dict):
            raise PerfResultError(f"schema v2 perf.json: technique[{ti}] is not an object")
        name = tech.get("name")
        if not isinstance(name, str) or not name.strip():
            raise PerfResultError(f"schema v2 perf.json: technique[{ti}] has no name")

        pass_names = tech.get("pass_names")
        passes_ms = tech.get("passes_ms")
        if not isinstance(pass_names, list):
            raise PerfResultError(f"technique {name!r}: 'pass_names' is not a list")
        if not isinstance(passes_ms, list):
            raise PerfResultError(f"technique {name!r}: 'passes_ms' is not a list")
        if len(pass_names) != len(passes_ms):
            raise PerfResultError(
                f"technique {name!r}: {len(pass_names)} pass names but {len(passes_ms)} pass timing rows")

        total_values = _ms_list(tech.get("total_ms"), f"technique {name!r} total_ms")
        if not total_values:
            raise PerfResultError(f"technique {name!r}: total_ms has no samples")
        origins = None
        if "origin_frames" in tech:
            raw_origins = tech["origin_frames"]
            if not isinstance(raw_origins, list):
                raise PerfResultError(f"technique {name!r}: 'origin_frames' is not a list")
            origins = []
            for oi, origin in enumerate(raw_origins):
                if isinstance(origin, bool) or not isinstance(origin, int) or origin < 0:
                    raise PerfResultError(
                        f"technique {name!r} origin_frames[{oi}]: expected a non-negative integer, got {origin!r}")
                origins.append(origin)
            if len(origins) != len(total_values):
                raise PerfResultError(
                    f"technique {name!r}: {len(origins)} origin_frames entries but "
                    f"{len(total_values)} total_ms samples")

        pass_arrays = []
        # passes_ms is row-per-pass: passes_ms[pass_index][sample_index], aligned with pass_names.
        for pi, row in enumerate(passes_ms):
            values = _ms_list(row, f"technique {name!r} passes_ms[{pi}]")
            if not values:
                raise PerfResultError(f"technique {name!r} pass {pi}: passes_ms row has no samples")
            if len(values) != len(total_values):
                raise PerfResultError(
                    f"technique {name!r} pass {pi}: {len(values)} samples vs {len(total_values)} "
                    "total_ms samples (arrays must align)")
            pass_arrays.append(values)
        parsed.append((name, pass_names, total_values, pass_arrays, origins))

    target_frames = metadata.get("target_frames")
    recorded_frames = metadata.get("recorded_frames")
    if target_frames is not None and target_frames > 0:
        if recorded_frames is not None:
            if recorded_frames < target_frames:
                raise PerfResultError(
                    f"incomplete v2 recording window: recorded_frames {recorded_frames} < "
                    f"target_frames {target_frames}")
            if recorded_frames > target_frames:
                raise PerfResultError(
                    f"invalid v2 recording window: recorded_frames {recorded_frames} > "
                    f"target_frames {target_frames}")
        for name, _, total_values, _, _ in parsed:
            if len(total_values) < target_frames:
                raise PerfResultError(
                    f"incomplete v2 recording for technique {name!r}: {len(total_values)} samples < "
                    f"target_frames {target_frames}")
            if len(total_values) > target_frames:
                raise PerfResultError(
                    f"invalid v2 recording for technique {name!r}: {len(total_values)} samples > "
                    f"target_frames {target_frames}")

    has_origin_metadata = "origin_start" in metadata or "origin_end" in metadata
    origin_union = set()
    for name, _, _, _, origins in parsed:
        if origins is None:
            if has_origin_metadata:
                raise PerfResultError(
                    f"technique {name!r}: origin_frames missing while origin_start/origin_end are present")
            continue
        origin_union.update(origins)
    if has_origin_metadata:
        if not origin_union:
            raise PerfResultError(
                "v2 perf.json has origin_start/origin_end but no origin_frames to verify them against")
        if "origin_start" in metadata and metadata["origin_start"] != min(origin_union):
            raise PerfResultError(
                f"origin_start {metadata['origin_start']} does not match min origin_frames {min(origin_union)}")
        if "origin_end" in metadata and metadata["origin_end"] != max(origin_union):
            raise PerfResultError(
                f"origin_end {metadata['origin_end']} does not match max origin_frames {max(origin_union)}")
    if recorded_frames is not None and origin_union:
        if recorded_frames != len(origin_union):
            raise PerfResultError(
                f"recorded_frames {recorded_frames} does not match distinct origin_frames count "
                f"{len(origin_union)}")

    rows, drift, kinds = [], [], {}
    totals = [name for name, *_ in parsed]
    # Preserve unique technique names and deterministically suffix duplicate names from different effects.
    used = set(totals)
    seen = set()
    total_labels = []
    for name in totals:
        if name not in seen:
            seen.add(name)
            total_labels.append(name)
            continue
        suffix = 2
        while f"{name} #{suffix}" in used:
            suffix += 1
        label = f"{name} #{suffix}"
        used.add(label)
        total_labels.append(label)

    declared = sum(len(pass_names) for _, pass_names, _, _, _ in parsed)
    measured = sum(len(pass_arrays) for _, _, _, pass_arrays, _ in parsed)
    for (name, pass_names, total_values, pass_arrays, _), total_label in zip(parsed, total_labels):
        rows.append((total_label, _stats_from_sorted(sorted(total_values))))
        kinds[total_label] = "total"
        drift_value = _drift_from_values(total_values)
        if drift_value is not None:
            drift.append((total_label, drift_value))
        for pi, (raw_name, values) in enumerate(zip(pass_names, pass_arrays)):
            if isinstance(raw_name, str) and raw_name.strip():
                pass_label = raw_name.strip()
            else:
                pass_label = f"pass_{pi}"
            label = _unique_label(f"{total_label}{PASS_SEPARATOR}{pass_label}", used)
            rows.append((label, _stats_from_sorted(sorted(values))))
            kinds[label] = "pass"
            drift_value = _drift_from_values(values)
            if drift_value is not None:
                drift.append((label, drift_value))
    return ParsedPerf(2, rows, (declared, measured), drift, kinds)


def ensure_expected_techniques(parsed, expected):
    """A measured case must emit every requested technique (plus the link), not just whichever ones compiled."""
    if parsed.schema != SCHEMA_VERSION or not expected:
        return
    totals = [name for name, kind in parsed.kinds.items() if kind == "total"]
    missing = [
        label for label in expected
        if not any(name == label or name.startswith(label + " #") for name in totals)
    ]
    if missing:
        raise PerfResultError(f"schema v2: expected technique(s) did not emit: {', '.join(missing)}")


def parse_perf_result(result, labels=()):
    """Parse either the current v1 passes_ms matrix or the v2 per-technique result."""
    if not isinstance(result, dict):
        raise PerfResultError(f"perf.json root is {type(result).__name__}, expected an object")
    schema = result.get("schema")
    if schema == SCHEMA_VERSION:
        parsed = _parse_v2_result(result)
        ensure_expected_techniques(parsed, list(labels))
        return parsed
    if schema in (None, 1):
        return _parse_v1_result(result, list(labels))
    raise PerfResultError(f"unsupported perf.json schema {schema!r}")


def baseline_case_is_v2(entry):
    """Per-case migration marker: only a dict with schema == 2 and a rows dict is v2."""
    return (isinstance(entry, dict) and entry.get("schema") == BASELINE_SCHEMA_VERSION
            and isinstance(entry.get("rows"), dict))


def split_baseline_total(old, technique):
    """Sum numeric v1 split-pass rows (`<technique>__<idx>_<pass>`) as the old technique total."""
    prefix = f"{technique}__"
    values = []
    for key, value in old.items():
        if (isinstance(key, str) and key.startswith(prefix)
                and not isinstance(value, bool) and isinstance(value, (int, float))
                and math.isfinite(value)):
            values.append(value)
    return sum(values) if values else None


def load_baseline(path):
    if not path.exists():
        return {}
    try:
        baseline = json.loads(path.read_text())
    except (OSError, json.JSONDecodeError) as exc:
        sys.exit(f"perf.py: cannot read baseline {path}: {exc}")
    if not isinstance(baseline, dict):
        sys.exit(f"perf.py: baseline {path} is not a JSON object")
    return baseline


def scene_target(scene):
    """Resolve a scene to (folder, exe). A scene is a player folder under bench/ (or an absolute path):
    SponzaUnity holds SponzaUnity.exe next to the ReShade proxy. None means the synthetic D3D11 host."""
    if scene is None:
        return BENCH, BENCH / "bench_host.exe"

    folder = Path(scene)
    if not folder.is_absolute():
        folder = BENCH / folder
    if not folder.is_dir():
        sys.exit(f"perf.py: no scene folder at {folder}")

    # The Unity player, not the crash handler or a stray tool beside it.
    exes = [p for p in sorted(folder.glob("*.exe")) if "CrashHandler" not in p.name]
    if not exes:
        sys.exit(f"perf.py: no .exe in scene folder {folder}")
    return folder, exes[0]


def run_case(wine, pfx, case, width, height, warmup, frames, timeout, keep_cache, log_path, stage_all=False,
             scene=None, link=True):
    """One measured run. Returns (rows, elapsed, log text, counts, drift, schema, row kinds)."""
    # `link` exists only for the T1 measurement: with the link absent the pupil is evaluated analytically instead of
    # fetched, which is the only way to price that fetch. It is not a shipping mode - every real run includes the link.
    techniques = [t for t in case["techniques"] if link or not t.startswith("HC_CameraLink@")]
    fx_files = [t.split("@", 1)[1] if "@" in t else t for t in techniques]

    # Every effect in the pack reads the camera and lens state the link publishes; without it they fall back to
    # 50 mm f/2.8 and paint the requirement banner over the frame. So the link is always part of a run, first in the
    # chain, even when a case does not name it.
    if link and not any(t.startswith("HC_CameraLink@") for t in techniques):
        techniques = ["HC_CameraLink@HC_CameraLink.fx"] + list(techniques)
        fx_files   = ["HC_CameraLink.fx"] + fx_files
    # --all stages every effect so the overlay shows the whole pack; the pass names still come from
    # this case's technique list, because only those techniques are enabled.
    stage_files = sorted(p.name for p in PACK.glob("*.fx")) if stage_all else fx_files
    # No pass splitting. ReShade only reports per-technique time, so splitting the effect into one technique per pass
    # was the only way to see individual passes - but it changes the graph that runs, and the user wants what ships.
    # The staged copy is now the real effect: one row for the measured technique, plus the link ahead of it.
    split_file = None
    common = find_common_headers()
    run, split_names = stage_shaders(stage_files, common, split_file)
    if split_names:
        techniques = [x for x in techniques if not x.endswith("@" + split_file)] + \
                     [f"{n}@{split_file}" for n in split_names]
    labels = [x.split("@")[0] for x in techniques]
    folder, exe = scene_target(scene)
    write_ini(run, techniques, case.get("uniforms", {}), case.get("defines", []), target=folder)

    # A player loads ReShade add-ons from its own folder, so the timing add-on has to sit next to the exe.
    if folder != BENCH:
        shutil.copy2(BENCH / "bench.addon64", folder / "bench.addon64")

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
    if folder == BENCH:
        # The synthetic host renders until the add-on terminates it, and takes the frame budget as its watchdog.
        argv = [str(wine), str(exe), str(width), str(height), "2000000"]
    else:
        # A real player: fullscreen at the measured resolution, so the swapchain is exactly that size and the window
        # manager cannot letterbox or scale it. The add-on quits it after the frames.
        argv = [str(wine), str(exe),
                "-screen-width", str(width), "-screen-height", str(height), "-screen-fullscreen", "1"]
    with open(log_path, "wb") as log:
        proc = subprocess.run(argv, env=env, cwd=str(folder),
                              stdout=log, stderr=subprocess.STDOUT, timeout=timeout)
    elapsed = time.time() - started
    text = log_path.read_text(errors="replace")

    if not out_json.exists():
        detail = "\n".join(l for l in text.splitlines() if "bench_" in l or "vkd3d:" in l or "err:" in l)[-1500:]
        raise RuntimeError(f"no perf.json after {elapsed:.0f}s (wine exit {proc.returncode})\n{detail}")

    try:
        result = json.loads(out_json.read_text())
    except (OSError, json.JSONDecodeError) as exc:
        raise PerfResultError(f"cannot parse {out_json}: {exc}") from exc
    parsed = parse_perf_result(result, labels)
    return parsed.rows, elapsed, text, parsed.counts, parsed.drift, parsed.schema, parsed.kinds


def print_table(case, res, rows, elapsed, counts, drift=None, kinds=None):
    declared, measured = counts
    print(f"\n{case}  {res[0]}x{res[1]}  ({elapsed:.1f}s wall)")
    width = max(20, max((len(name) for name, _ in rows), default=0))
    header = "pass" if kinds is None else "row"
    print(f"{header:<{width}}{'min':>9}{'median':>9}{'p95':>9}")
    total = {"min": 0.0, "median": 0.0, "p95": 0.0}
    for name, values in rows:
        print(f"{name:<{width}}{values['min']:>9.3f}{values['median']:>9.3f}{values['p95']:>9.3f}")
        # v2 rows include both technique totals and per-pass rows; summing everything would double-count passes.
        if kinds is None or kinds.get(name) == "total":
            for key in total:
                total[key] += values[key]
    print(f"{'TOTAL':<{width}}{total['min']:>9.3f}{total['median']:>9.3f}{total['p95']:>9.3f}")
    if drift:
        worst = max(drift, key=lambda kv: abs(kv[1]))
        mean = sum(abs(v) for _, v in drift) / len(drift)
        print(f"  drift first->second half: worst {worst[0]} {worst[1]:+.1f}%  (mean |drift| {mean:.1f}%)")
    if measured < declared:
        if kinds is None:
            print(f"  note: {declared} passes declared, {measured} submitted - a pass is disabled at runtime, "
                  "so later names may be shifted")
        else:
            print(f"  note: {declared} passes declared, {measured} measured across techniques")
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
    ap.add_argument("--seconds", type=float, default=0.0,
                    help="record for this many seconds instead of --frames; what a real scene needs")
    ap.add_argument("--timeout", type=int, default=900)
    ap.add_argument("--stats", action="store_true", help="cold run, print ACO VGPR/spill counts")
    ap.add_argument("--all", action="store_true",
                    help="stage the whole pack, not just this case (interactive use: slow, and the two FFT effects currently fail to compile)")
    ap.add_argument("--scene", help="run in a player folder under bench/ (e.g. SponzaUnity) instead of the dummy host")
    ap.add_argument("--no-link", action="store_true",
                    help="drop HC_CameraLink from the chain (T1 probe: analytic pupil versus the baked-field fetch)")
    ap.add_argument("--no-lab", action="store_true",
                    help="run on the main display instead of the offscreen lab (development escape hatch; "
                         "HC_BENCH_NO_LAB=1 does the same)")
    ap.add_argument("--save-baseline", action="store_true")
    ap.add_argument("--check-baseline", action="store_true")
    args = ap.parse_args(argv)

    if args.res in RESOLUTIONS:
        width, height = RESOLUTIONS[args.res]
    elif re.fullmatch(r"\d+x\d+", args.res):
        width, height = (int(v) for v in args.res.split("x"))
    else:
        sys.exit(f"perf.py: bad --res {args.res!r}")

    # --seconds is a convenience over the frame count the add-on actually counts. The scene runs at whatever rate it
    # runs, so this assumes ~60 fps and the printed wall time says what really happened; erring long is the point
    # (a steady sample), never short.
    frames = args.frames
    if args.seconds and args.seconds > 0:
        frames = max(60, int(args.seconds * 60.0))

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

    lab = None
    if args.no_lab or os.environ.get("HC_BENCH_NO_LAB", "").lower() in ("1", "true", "yes"):
        print("[perf] lab=disabled (WARNING: running on the main display)")
    else:
        try:
            sys.path.insert(0, str(Path(__file__).resolve().parent))
            from lab import Lab, LabError
        except ImportError as exc:
            sys.exit(f"perf.py: cannot import the offscreen lab ({exc}); use --no-lab only if you accept "
                     "running on the main display")
        try:
            lab = Lab(width, height)
            existing = lab.status()
            if existing and existing.get("children"):
                sys.exit("perf.py: the offscreen lab has a manual scene running; close it first "
                         "(python3 _dev/tools/lab.py stop)")
            started = lab.ensure()
            state = lab.status()
            if started:
                atexit.register(lab.stop)
            print(f"[perf] lab={'started' if started else 'reused'} display=:{state['display']} "
                  f"wayland={state['wayland']} size={state['width']}x{state['height']}")
            os.environ.update(lab.env())
        except LabError as exc:
            sys.exit(f"perf.py: offscreen lab failed: {exc}\n"
                     "Fix the lab, or use --no-lab only if you accept running on the main display.")

    wine = find_wine()
    pfx = setup_prefix(wine)
    print(f"[perf] wine={wine}\n[perf] prefix={pfx}")

    # Per-scene baseline: a real player and the synthetic host are different measurements of the same effect, so
    # they must not share a row or one silently overwrites the other's numbers.
    baseline_file = BENCH / (f"baseline_{args.scene}.json" if args.scene else "baseline.json")
    baseline = load_baseline(baseline_file)
    # Deep copy, not dict(...): a shallow copy shares the per-effect dict, so recording this run's medians would
    # overwrite the very baseline the comparison reads one line later - the check would then compare a measurement
    # against itself, delta 1.0 every time, and never fire. That is exactly how it failed silently before.
    new_baseline = copy.deepcopy(baseline)
    failures = []
    compared = 0
    skipped = []
    v1_sanity_missing = []
    sanity_failed = False
    saw_v2 = False

    if args.check_baseline and not baseline:
        print(f"[perf] no baseline at {baseline_file} - nothing to compare against")

    for name, case in wanted.items():
        log_path = BENCH / f"bench_{args.effect}_{name}.log"
        try:
            case_run = run_case(wine, pfx, case, width, height, args.warmup, frames,
                                args.timeout, keep_cache=not args.stats, log_path=log_path,
                                stage_all=args.all, scene=args.scene, link=not args.no_link)
        except PerfResultError as exc:
            print(f"[perf] ERROR: {args.effect}/{name}: {exc}", file=sys.stderr)
            return 1
        if len(case_run) == 5:  # keep the old five-value stub shape working
            rows, elapsed, text, counts, drift = case_run
            schema, kinds = 1, {}
        else:
            rows, elapsed, text, counts, drift, schema, kinds = case_run
        saw_v2 = saw_v2 or schema == 2
        print_table(name, (width, height), rows, elapsed, counts, drift, kinds if schema == 2 else None)
        if args.stats:
            print_aco_stats(text)

        if args.check_baseline:
            effect_cases = baseline.get(args.effect, {})
            case_entry = effect_cases.get(name) if isinstance(effect_cases, dict) else None
            case_is_v2_baseline = baseline_case_is_v2(case_entry)
            effect_total_compared = False
            if not isinstance(effect_cases, dict) or name not in effect_cases:
                skipped.append(f"{name}: no baseline row for effect {args.effect!r}")
            elif not isinstance(case_entry, dict):
                skipped.append(f"{name}: baseline row for effect {args.effect!r} is not a mapping")
            else:
                old = case_entry["rows"] if case_is_v2_baseline else case_entry
                for pass_name, values in rows:
                    row_kind = (kinds or {}).get(pass_name, "v1")
                    v1_sanity_case = schema == 2 and not case_is_v2_baseline
                    if v1_sanity_case and row_kind != "total":
                        skipped.append(f"{name}/{pass_name}: skipped - pass rows are not compared against a "
                                       "v1 baseline (technique totals only)")
                        continue
                    if pass_name in old:
                        old_ms = old[pass_name]
                    elif v1_sanity_case and row_kind == "total":
                        old_ms = split_baseline_total(old, pass_name)
                        if old_ms is None:
                            skipped.append(f"{name}/{pass_name}: no technique-total row in the v1 baseline")
                            continue
                    else:
                        if v1_sanity_case:
                            skipped.append(f"{name}/{pass_name}: no technique-total row in the v1 baseline")
                        else:
                            skipped.append(f"{name}/{pass_name}: no baseline row for this "
                                           f"{'row' if schema == 2 else 'pass'}")
                        continue
                    if (isinstance(old_ms, bool) or not isinstance(old_ms, (int, float))
                            or not math.isfinite(old_ms)):
                        skipped.append(f"{name}/{pass_name}: baseline value {old_ms!r} is not a number")
                        continue
                    if v1_sanity_case and pass_name == args.effect:
                        # The row exists, so this total was checked even if it falls inside the noise floor.
                        effect_total_compared = True
                    if old_ms <= 0.03:
                        skipped.append(f"{name}/{pass_name}: baseline {old_ms:.3f} ms is inside the "
                                       f"timer noise floor")
                        continue
                    compared += 1
                    delta = values["median"] / old_ms
                    if delta > 1.08:
                        failures.append(f"{name}/{pass_name}: {old_ms:.3f} -> {values['median']:.3f} ms "
                                        f"({(delta - 1) * 100:.0f}%)")
            if schema == 2 and not case_is_v2_baseline and not effect_total_compared:
                v1_sanity_missing.append(name)

        # Recorded after the comparison, so the order cannot bring the aliasing bug back if the copy is ever undone.
        case_rows = {p: v["median"] for p, v in rows}
        if schema == 2:
            new_baseline.setdefault(args.effect, {})[name] = {
                "schema": BASELINE_SCHEMA_VERSION, "rows": case_rows}
        else:
            new_baseline.setdefault(args.effect, {})[name] = case_rows

    if args.save_baseline:
        new_baseline.pop("schema", None)
        baseline_file.write_text(json.dumps(new_baseline, indent=2, sort_keys=True))
        print(f"\n[perf] baseline saved to {baseline_file}")

    if args.check_baseline:
        unit = "row(s)" if saw_v2 else "pass(es)"
        print(f"\n[perf] baseline: {compared} {unit} compared")
        for line in skipped:
            print("  skipped: " + line)
        if v1_sanity_missing:
            print(f"[perf] v1 baseline sanity check did not compare the measured effect total "
                  f"{args.effect!r} for case(s): {', '.join(v1_sanity_missing)}")
            sanity_failed = True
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
    if sanity_failed:
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
