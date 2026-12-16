#!/usr/bin/env python3
"""addon_check.py - load an add-on into the real ReShade scene and read what ReShade says about it.

The add-on had no runtime evidence: `build.sh` proving it compiles says nothing about whether ReShade
loads it, and the panel's own plan listed "whether the panel draws" as unverified. The bench already
launches a Windows player with ReShade 6.9 injected, so this reuses that launch and reads the one file
that cannot lie about it: ReShade.log.

    python3 _dev/tools/addon_check.py addon/build/HCPhototoolsHelper.dll
    python3 _dev/tools/addon_check.py <addon> --windowed --keep    # leave it up for a screenshot

What it asserts, in order:

  1. the module is picked up at all ("Loading add-on from '<path>'")
  2. ReShade accepts its API version ("Registered add-on "<NAME>" ... API version NN")
  3. no ERROR line mentions the module
  4. the effect runtime came up ("Recreated runtime environment"), which is what the add-on indexes

Anything it cannot prove is printed as a numbered `?` line rather than passed silently. The scene's
config files and log are snapshotted first and restored afterwards, and a copy of the run's log is left
in .afk/logs/ because that log is the evidence.
"""

import argparse
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import time
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
BENCH = REPO / "_dev" / "tools" / "bench"
STATE = REPO / ".afk" / "logs"

# The files a run rewrites. ReShade saves settings on exit and the scene keeps its preset beside the exe,
# so a gate that did not restore these would quietly change what the next perf run measures.
SCENE_FILES = ("ReShade.ini", "ReShadePreset.ini", "active_preset.ini")


def scene_folder(name):
    """A folder name under the bench, or a path (absolute, or relative to the repo)."""
    for candidate in (Path(name), REPO / name, BENCH / name):
        if candidate.is_dir():
            return candidate.resolve()
    sys.exit("scene '%s' is not a folder" % name)


def player_exe(folder):
    exes = sorted(p for p in folder.glob("*.exe") if "CrashHandler" not in p.name)
    if not exes:
        sys.exit("no player in %s" % folder)
    return exes[0]


def wine_binary():
    """HC_BENCH_WINE, else the Proton the bench MCP uses, else the one run-sponza-unity.sh uses."""
    if os.environ.get("HC_BENCH_WINE"):
        return os.environ["HC_BENCH_WINE"]
    steam = Path.home() / ".steam" / "debian-installation" / "steamapps" / "common"
    for name in ("Proton Hotfix", "Proton 11.0", "Proton - Experimental"):
        candidate = steam / name / "files" / "bin" / "wine"
        if candidate.is_file():
            return str(candidate)
    sys.exit("no wine found; set HC_BENCH_WINE")


def snapshot(folder):
    saved = {}
    for name in SCENE_FILES:
        path = folder / name
        saved[name] = path.read_bytes() if path.is_file() else None
    log = folder / "ReShade.log"
    saved["ReShade.log"] = log.read_bytes() if log.is_file() else None
    return saved


def restore(folder, saved):
    for name, blob in saved.items():
        path = folder / name
        if blob is None:
            if path.exists():
                path.unlink()
        else:
            path.write_bytes(blob)


def install(addon, folder):
    """Copy the module in under the name ReShade will enumerate. Returns the path written."""
    if addon.suffix not in (".dll", ".addon", ".addon64", ".addon32"):
        sys.exit("%s is not a DLL or add-on" % addon)
    target = folder / (addon.stem + ".addon64")
    shutil.copyfile(addon, target)
    return target


def launch(folder, exe, windowed):
    env = dict(os.environ, WINEPREFIX=str(BENCH / "pfx"), WINEDEBUG="-all")
    argv = [wine_binary(), str(exe), "-screen-width", "1920", "-screen-height", "1080",
            "-screen-fullscreen", "0" if windowed else "1", "-logFile", "/tmp/sponza_unity.log"]
    return subprocess.Popen(argv, cwd=str(folder), env=env,
                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                            start_new_session=True)


def stop(process):
    if process.poll() is not None:
        return
    try:
        os.killpg(os.getpgid(process.pid), signal.SIGTERM)
    except ProcessLookupError:
        return
    try:
        process.wait(timeout=10)
    except subprocess.TimeoutExpired:
        try:
            os.killpg(os.getpgid(process.pid), signal.SIGKILL)
        except ProcessLookupError:
            pass


def wait_for_log(log, patterns, timeout, process):
    """Poll the log until every pattern in `patterns` has matched, the process dies, or time runs out."""
    deadline = time.time() + timeout
    text = ""
    while time.time() < deadline:
        if log.is_file():
            text = log.read_text(errors="replace")
            if all(p.search(text) for p in patterns.values()):
                return text, True
        if process.poll() is not None:
            text = log.read_text(errors="replace") if log.is_file() else text
            return text, False
        time.sleep(0.5)
    return text, False


ANSI = re.compile(r"\x1b\[[0-9;]*m")
ADDON_LINE = re.compile(r"add-on|Addon|addon")
ERROR_LINE = re.compile(r"\|\s*ERROR\s*\|")
REGISTERED = re.compile(r'Registered add-on "([^"]+)" v([0-9.]+) using ReShade API version (\d+)')
LOADING = re.compile(r"Loading add-on from '([^']+)'")
RUNTIME = re.compile(r"ReShade version '([^']+)'")
RUNTIME_UP = re.compile(r"Recreated runtime environment on runtime")
EFFECT_COMPILED = re.compile(r"Successfully compiled '([^']+)'")


def parse(log_text):
    lines = [ANSI.sub("", line) for line in log_text.splitlines()]
    report = {"runtime": None, "loaded": [], "registered": [], "errors": [],
              "addon_lines": [], "runtime_up": False, "pack_effects": []}

    for line in lines:
        runtime = RUNTIME.search(line)
        if runtime:
            report["runtime"] = runtime.group(1)
        loading = LOADING.search(line)
        if loading:
            report["loaded"].append(loading.group(1).rsplit("\\", 1)[-1])
        registered = REGISTERED.search(line)
        if registered:
            report["registered"].append(
                {"name": registered.group(1), "version": registered.group(2), "api": int(registered.group(3))})
        if ERROR_LINE.search(line):
            report["errors"].append(line.strip())
        if ADDON_LINE.search(line):
            report["addon_lines"].append(line.strip())
        if RUNTIME_UP.search(line):
            report["runtime_up"] = True
        compiled = EFFECT_COMPILED.search(line)
        if compiled:
            report["pack_effects"].append(compiled.group(1).rsplit("\\", 1)[-1])

    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("addon", nargs="?", help="the .dll build.sh wrote (not needed with --attach)")
    parser.add_argument("--scene", default="SponzaUnity",
                        help="a bench scene name, or a path to any folder holding ReShade.log")
    parser.add_argument("--exe", help="player to launch (default: the first *.exe that is not the crash handler)")
    parser.add_argument("--attach", action="store_true",
                        help="do not launch anything: parse the ReShade.log already in the scene folder. Use this "
                             "after launching the game yourself, which is the only way anything outlives a tool call")
    parser.add_argument("--expect", help="the NAME the add-on exports (default: any registered add-on)")
    parser.add_argument("--timeout", type=float, default=120.0)
    parser.add_argument("--settle", type=float, default=60.0,
                        help="seconds to wait after registration for the effect runtime to come up")
    parser.add_argument("--windowed", action="store_true", help="windowed, for a screenshot afterwards")
    parser.add_argument("--keep", action="store_true", help="leave the scene up and the module installed")
    parser.add_argument("--json", action="store_true")
    args = parser.parse_args()

    if not args.attach and not args.addon:
        sys.exit("give the .dll to install, or --attach to read an existing log")
    addon = Path(args.addon).resolve() if args.addon else None
    if addon is not None and not addon.is_file():
        sys.exit("no such file: %s" % addon)
    folder = scene_folder(args.scene)

    if args.attach:
        log = folder / "ReShade.log"
        if not log.is_file():
            sys.exit("no ReShade.log in %s" % folder)
        report = parse(log.read_text(errors="replace"))
        checks = [
            ("module enumerated", any(n.endswith(".addon64") for n in report["loaded"])),
            ("API version accepted", bool([r for r in report["registered"]
                                           if args.expect is None or r["name"] == args.expect])),
            ("no ERROR line for the module", not [e for e in report["errors"] if "add-on" in e.lower()]),
            ("effect runtime came up", report["runtime_up"]),
        ]
        print("ReShade %s in %s" % (report["runtime"] or "?", folder.name))
        for line in report["addon_lines"]:
            print("  " + line)
        if report["pack_effects"]:
            print("  %d effect(s) compiled" % len(report["pack_effects"]))
        print()
        for label, ok in checks:
            print("  %s %s" % ("PASS" if ok else "FAIL", label))
        tail = [ANSI.sub("", l) for l in log.read_text(errors="replace").splitlines() if l.strip()][-3:]
        print("\n  last lines:")
        for line in tail:
            print("    " + line.strip()[:140])
        print("\n  ? a crash leaves no line behind: the log simply stops where the frame stopped")
        return 0 if all(ok for _, ok in checks) else 1

    exe = folder / args.exe if args.exe else player_exe(folder)
    if not exe.is_file():
        sys.exit("no such player: %s" % exe)

    STATE.mkdir(parents=True, exist_ok=True)
    saved = snapshot(folder)
    target = install(addon, folder)
    log = folder / "ReShade.log"
    if log.is_file():
        log.unlink()

    process = None
    try:
        process = launch(folder, exe, args.windowed)
        text, settled = wait_for_log(log, {"loading": LOADING, "registered": REGISTERED},
                                     args.timeout, process)
        if settled and args.settle > 0:
            # Registration happens before the swapchain exists, so the runtime line arrives seconds later,
            # after the pack's compute shaders have compiled. Waiting for it is what makes check 4 real.
            text, _ = wait_for_log(log, {"runtime": RUNTIME_UP}, args.settle, process)
        report = parse(text)

        # The log is the evidence, so it is kept even though the scene's own copy is restored.
        if log.is_file():
            shutil.copyfile(log, STATE / (time.strftime("%Y%m%d-%H%M%S") + "-" + addon.stem + ".log"))
    finally:
        if not args.keep:
            if process is not None:
                stop(process)
            restore(folder, saved)
            target.unlink(missing_ok=True)

    mine = [r for r in report["registered"] if args.expect is None or r["name"] == args.expect]
    module_errors = [e for e in report["errors"] if addon.stem.lower() in e.lower()
                     or "add-on" in e.lower()]

    checks = [
        ("module enumerated", target.name in report["loaded"]),
        ("API version accepted", bool(mine)),
        ("no ERROR line for the add-on", not module_errors),
        ("effect runtime came up", report["runtime_up"]),
    ]

    if args.json:
        print(json.dumps({"report": report, "checks": checks, "settled": settled}, indent=2))
    else:
        print("ReShade %s in %s" % (report["runtime"] or "?", folder.name))
        for line in report["addon_lines"]:
            print("  " + line)
        print()
        for label, ok in checks:
            print("  %s %s" % ("PASS" if ok else "FAIL", label))
        if report["pack_effects"]:
            print("\n  %d effect(s) compiled: %s" % (
                len(report["pack_effects"]), ", ".join(report["pack_effects"][:8])))
        unknown = [label for label, ok in checks if not ok]
        if report["errors"]:
            print("\n  %d ERROR lines in the log:" % len(report["errors"]))
            for line in report["errors"][:10]:
                print("    " + line)
        if not settled:
            print("\n  ? the log settled without reaching registration within %.0fs" % args.timeout)
        print("\n  ? whether the panel draws is not visible in a log: run with --keep --windowed and screenshot")
        if unknown:
            print("\n" + "addon_check: FAILED")
        else:
            print("\naddon_check: passed")

    return 0 if all(ok for _, ok in checks) else 1


if __name__ == "__main__":
    sys.exit(main())
