#!/usr/bin/env python3
"""Offscreen test lab for ReShade/game benchmarks and GUI checks.

Runs a nested KWin Wayland compositor on its virtual framebuffer, with a private
session bus and its own Xwayland display. Nothing here changes the main KWin
session or its outputs; the main monitor is not used.

The lab is used automatically by perf.py and the bench MCP. Manual use:

    python3 _dev/tools/lab.py start
    python3 _dev/tools/lab.py run -- xterm
    python3 _dev/tools/lab.py screenshot -o /tmp/lab.png
    python3 _dev/tools/lab.py xdotool click 100 100
    python3 _dev/tools/lab.py stop

Input injection for native Wayland windows is not covered by xdotool; launch
X11 apps (Wine, Chrome with X11, xterm) or extend the driver with KWin's
org_kde_kwin_fake_input protocol. Screenshots use KWin's ScreenShot2 interface
via spectacle; KWin's --virtual backend does not expose the portal/PipeWire
screencast path.
"""
from __future__ import annotations

import argparse
import atexit
import fcntl
import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path

STATE_DIR = Path(os.environ.get("HC_LAB_STATE", Path(tempfile.gettempdir()) / f"hc-lab-{os.getuid()}")).resolve()
STATE_FILE = STATE_DIR / "state.json"
LOCK_FILE = STATE_DIR / "lock"
WAYLAND_SOCKET = "wayland-lab"


class LabError(RuntimeError):
    pass


def _ensure_dir() -> None:
    STATE_DIR.mkdir(parents=True, exist_ok=True)
    try:
        STATE_DIR.chmod(0o700)
    except OSError:
        pass


class _Lock:
    def __enter__(self):
        _ensure_dir()
        self._f = open(LOCK_FILE, "a+")
        fcntl.flock(self._f, fcntl.LOCK_EX)
        return self

    def __exit__(self, *_):
        try:
            fcntl.flock(self._f, fcntl.LOCK_UN)
        finally:
            self._f.close()


def _read_state() -> dict | None:
    try:
        return json.loads(STATE_FILE.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None


def _write_state(state: dict) -> None:
    tmp = STATE_FILE.with_suffix(".tmp")
    tmp.write_text(json.dumps(state, indent=2, sort_keys=True), encoding="utf-8")
    os.replace(tmp, STATE_FILE)


def _pid_cmd(pid: int) -> str:
    try:
        return Path(f"/proc/{pid}/cmdline").read_bytes().replace(b"\0", b" ").decode("utf-8", "replace")
    except OSError:
        return ""


def _alive(pid: int, needle: str) -> bool:
    if not isinstance(pid, int) or pid <= 0:
        return False
    try:
        os.kill(pid, 0)
    except OSError:
        return False
    return needle in _pid_cmd(pid)


def _state_alive(state: dict | None) -> bool:
    return bool(state and _alive(state.get("pid", -1), "kwin_wayland")
                and _alive(state.get("dbus_pid", -1), "dbus-daemon"))


def _free_display() -> int:
    for n in range(1, 100):
        if not Path(f"/tmp/.X11-unix/X{n}").exists() and not Path(f"/tmp/.X{n}-lock").exists():
            return n
    raise LabError("no free X11 display number in :1..:99")


def _runtime_dir() -> Path:
    candidates = []
    if os.environ.get("XDG_RUNTIME_DIR"):
        candidates.append(Path(os.environ["XDG_RUNTIME_DIR"]))
    candidates.append(Path(f"/run/user/{os.getuid()}"))
    candidates.append(STATE_DIR / "run")
    for p in candidates:
        try:
            if p.exists() and os.access(p, os.W_OK | os.X_OK):
                return p
            p.mkdir(parents=True, exist_ok=True)
            if os.access(p, os.W_OK | os.X_OK):
                return p
        except OSError:
            continue
    return STATE_DIR


def _log_tail(path: Path, n: int = 8) -> str:
    try:
        return "\n".join(path.read_text(encoding="utf-8", errors="replace").splitlines()[-n:])
    except OSError:
        return "(no log)"


def _kill(pid: int, group: bool = False) -> None:
    try:
        if group:
            os.killpg(pid, signal.SIGTERM)
        else:
            os.kill(pid, signal.SIGTERM)
    except OSError:
        return
    deadline = time.time() + 3.0
    while time.time() < deadline:
        try:
            if group:
                os.killpg(pid, 0)
            else:
                os.kill(pid, 0)
        except OSError:
            return
        time.sleep(0.05)
    try:
        if group:
            os.killpg(pid, signal.SIGKILL)
        else:
            os.kill(pid, signal.SIGKILL)
    except OSError:
        pass


class Lab:
    def __init__(self, width: int = 1920, height: int = 1080):
        self.width = int(width)
        self.height = int(height)

    def _env_for(self, state: dict) -> dict:
        env = dict(os.environ)
        env.update({
            "DISPLAY": f":{state['display']}",
            "WAYLAND_DISPLAY": state["wayland"],
            "DBUS_SESSION_BUS_ADDRESS": state["bus_address"],
            "XDG_RUNTIME_DIR": state["runtime_dir"],
            "XDG_SESSION_TYPE": "wayland",
            "XDG_CURRENT_DESKTOP": "KDE",
            "XDG_SESSION_DESKTOP": "KDE",
        })
        return env

    def env(self) -> dict:
        state = _read_state()
        if not _state_alive(state):
            raise LabError("lab is not running - use Lab().ensure() or `lab.py start`")
        return self._env_for(state)

    def status(self) -> dict | None:
        state = _read_state()
        if _state_alive(state):
            return state
        return None

    def ensure(self, restart_if_size: bool = True) -> bool:
        """Make sure a lab of this size is running. Return True if this call started it."""
        with _Lock():
            state = _read_state()
            if _state_alive(state):
                if not restart_if_size or (state.get("width") == self.width and state.get("height") == self.height):
                    return False
                self._stop_locked(state)
            elif state:
                # The recorded process is gone; clean stale artefacts before starting.
                self._clean_locked(state)
            return self._start_locked()

    def start(self, force: bool = False) -> dict:
        with _Lock():
            state = _read_state()
            if _state_alive(state):
                if not force and state.get("width") == self.width and state.get("height") == self.height:
                    return state
                self._stop_locked(state)
            elif state:
                self._clean_locked(state)
            self._start_locked()
            return _read_state() or {}

    def stop(self) -> None:
        with _Lock():
            state = _read_state()
            if state and _state_alive(state):
                self._stop_locked(state)
            elif state:
                self._clean_locked(state)

    def screenshot(self, output: str | os.PathLike | None = None, timeout: float = 30.0) -> Path:
        state = _read_state()
        if not _state_alive(state):
            raise LabError("lab is not running - use Lab().ensure() or `lab.py start`")
        out = Path(output) if output else STATE_DIR / "screenshot.png"
        if not out.is_absolute():
            out = Path.cwd() / out
        out.parent.mkdir(parents=True, exist_ok=True)
        env = self._env_for(state)
        try:
            p = subprocess.run(["spectacle", "-b", "-n", "-i", "-o", str(out)], env=env,
                               capture_output=True, text=True, timeout=timeout)
        except (OSError, subprocess.SubprocessError) as exc:
            raise LabError(f"screenshot failed: {exc}") from exc
        if p.returncode != 0 or not out.exists() or out.stat().st_size == 0:
            detail = (p.stderr or p.stdout or "").strip().splitlines()[-3:]
            raise LabError("screenshot produced no usable image (rc=%s, %s)" %
                           (p.returncode, " | ".join(detail)))
        return out

    def record_child(self, pid: int) -> None:
        """Remember a process started in the lab so stop can close it with the lab."""
        with _Lock():
            state = _read_state()
            if not _state_alive(state):
                return
            children = state.get("children", [])
            if pid not in children:
                children.append(int(pid))
                state["children"] = children
                _write_state(state)

    def run(self, argv: list[str], timeout: float | None = None, check: bool = False) -> int:
        self.ensure()
        env = self.env()
        try:
            p = subprocess.run([str(a) for a in argv], env=env, timeout=timeout)
        except FileNotFoundError as exc:
            raise LabError(str(exc)) from exc
        if check and p.returncode != 0:
            raise LabError(f"command exited {p.returncode}: {' '.join(map(str, argv))}")
        return p.returncode

    # --- internal, called with the state lock held ---

    def _start_locked(self) -> bool:
        _ensure_dir()
        # Remove stale wayland socket files for our fixed socket only.
        runtime = _runtime_dir()
        for name in (WAYLAND_SOCKET, WAYLAND_SOCKET + ".lock"):
            try:
                (runtime / name).unlink()
            except OSError:
                pass
        display = _free_display()
        bus = subprocess.run(["dbus-daemon", "--session", "--fork", "--print-address=1", "--print-pid=1"],
                             capture_output=True, text=True, timeout=15)
        if bus.returncode != 0:
            raise LabError("could not start private dbus-daemon: " + (bus.stderr or bus.stdout).strip())
        lines = [x.strip() for x in bus.stdout.splitlines() if x.strip()]
        if len(lines) < 2:
            raise LabError("dbus-daemon did not report an address and pid: " + bus.stdout)
        bus_address, dbus_pid = lines[0], int(lines[1])
        kwin_log = STATE_DIR / "kwin.log"
        kwin_log.write_text("", encoding="utf-8")
        env = dict(os.environ)
        for key in ("DISPLAY", "WAYLAND_DISPLAY"):
            env.pop(key, None)
        env.update({
            "DBUS_SESSION_BUS_ADDRESS": bus_address,
            "XDG_RUNTIME_DIR": str(runtime),
            "XDG_SESSION_TYPE": "wayland",
            "XDG_CURRENT_DESKTOP": "KDE",
            "XDG_SESSION_DESKTOP": "KDE",
            "XMODIFIERS": "@im=none",
            "QT_IM_MODULE": "none",
            "GTK_IM_MODULE": "none",
            "SDL_IM_MODULE": "none",
        })
        argv = ["kwin_wayland", "--virtual", "--width", str(self.width), "--height", str(self.height),
                "--scale", "1", "--socket", WAYLAND_SOCKET, "--xwayland",
                "--xwayland-display", f":{display}", "--no-lockscreen",
                "--no-global-shortcuts", "--no-kactivities"]
        log = open(kwin_log, "w", encoding="utf-8")
        proc = subprocess.Popen(argv, env=env, stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT,
                                start_new_session=True, cwd=str(STATE_DIR))
        state = {
            "pid": proc.pid,
            "dbus_pid": dbus_pid,
            "display": display,
            "wayland": WAYLAND_SOCKET,
            "bus_address": bus_address,
            "runtime_dir": str(runtime),
            "width": self.width,
            "height": self.height,
            "children": [],
            "log": str(kwin_log),
        }
        _write_state(state)
        ok = False
        deadline = time.time() + 20.0
        while time.time() < deadline:
            if proc.poll() is not None:
                break
            if (runtime / WAYLAND_SOCKET).exists() and Path(f"/tmp/.X11-unix/X{display}").exists():
                env_check = dict(env, DISPLAY=f":{display}", WAYLAND_DISPLAY=WAYLAND_SOCKET)
                try:
                    r = subprocess.run(["xdpyinfo", "-display", f":{display}"], env=env_check,
                                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=2)
                    if r.returncode == 0:
                        ok = True
                        break
                except (OSError, subprocess.SubprocessError):
                    pass
            time.sleep(0.2)
        if not ok:
            # Leave a message; clean up what this call started.
            tail = _log_tail(kwin_log)
            try:
                os.killpg(proc.pid, signal.SIGTERM)
            except OSError:
                pass
            _kill(dbus_pid)
            _write_state(state)
            self._clean_locked(state)
            raise LabError("nested KWin did not start a lab display within 20 s:\n" + tail)
        # Xwayland can answer xdpyinfo a moment before KWin is ready to manage the first
        # native window. Let the private compositor settle; otherwise a fullscreen Wine
        # window can hit BadWindow during its first map/unmap.
        time.sleep(1.0)
        return True

    def _stop_locked(self, state: dict) -> None:
        # Close player/helper processes first while their X/Wayland connection is still alive.
        for pid in state.get("children", []):
            try:
                os.kill(int(pid), signal.SIGTERM)
            except OSError:
                pass
        _kill(int(state["pid"]), group=True)
        _kill(int(state["dbus_pid"]))
        self._clean_locked(state)

    def _clean_locked(self, state: dict) -> None:
        runtime = Path(state.get("runtime_dir", "")) if state.get("runtime_dir") else None
        if runtime:
            for name in (state.get("wayland", WAYLAND_SOCKET), state.get("wayland", WAYLAND_SOCKET) + ".lock"):
                try:
                    (runtime / name).unlink()
                except OSError:
                    pass
        display = state.get("display")
        if isinstance(display, int):
            for path in (Path(f"/tmp/.X11-unix/X{display}"), Path(f"/tmp/.X{display}-lock")):
                try:
                    path.unlink()
                except OSError:
                    pass
        try:
            STATE_FILE.unlink()
        except OSError:
            pass


def stop_lab() -> None:
    Lab().stop()


def _print_status(state: dict | None) -> int:
    if not state:
        print("lab: idle")
        return 1
    print("lab: running")
    print(f"  display  :{state['display']}")
    print(f"  wayland  {state['wayland']}")
    print(f"  size     {state['width']}x{state['height']}")
    print(f"  kwin pid {state['pid']}")
    print(f"  dbus pid {state['dbus_pid']}")
    print(f"  bus      {state['bus_address']}")
    print(f"  log      {state['log']}")
    return 0


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description="Offscreen nested-KWin test lab")
    sub = ap.add_subparsers(dest="cmd", required=True)

    p = sub.add_parser("start", help="start the lab (reuses a same-size lab)")
    p.add_argument("--width", type=int, default=1920)
    p.add_argument("--height", type=int, default=1080)
    p.add_argument("--force", action="store_true", help="restart even if the lab is already running")

    sub.add_parser("stop", help="stop the lab and its private session bus")
    p = sub.add_parser("status", help="show whether the lab is running")
    p = sub.add_parser("env", help="print the lab environment as shell exports")
    p.add_argument("--json", action="store_true")

    p = sub.add_parser("run", help="run a command with the lab environment")
    p.add_argument("--width", type=int, default=1920)
    p.add_argument("--height", type=int, default=1080)
    p.add_argument("command", nargs=argparse.REMAINDER)

    p = sub.add_parser("screenshot", help="capture the lab to a PNG")
    p.add_argument("-o", "--output", help="PNG path")
    p = sub.add_parser("xdotool", help="run xdotool inside the lab display")
    p.add_argument("args", nargs=argparse.REMAINDER)

    args = ap.parse_args(argv)
    try:
        if args.cmd == "start":
            state = Lab(args.width, args.height).start(force=args.force)
            _print_status(state)
            return 0
        if args.cmd == "stop":
            Lab().stop()
            print("lab: stopped")
            return 0
        if args.cmd == "status":
            return _print_status(Lab().status())
        if args.cmd == "env":
            env = Lab().env()
            if args.json:
                print(json.dumps(env, indent=2, sort_keys=True))
            else:
                print("export DISPLAY=%s" % json.dumps(env["DISPLAY"]))
                print("export WAYLAND_DISPLAY=%s" % json.dumps(env["WAYLAND_DISPLAY"]))
                print("export DBUS_SESSION_BUS_ADDRESS=%s" % json.dumps(env["DBUS_SESSION_BUS_ADDRESS"]))
                print("export XDG_RUNTIME_DIR=%s" % json.dumps(env["XDG_RUNTIME_DIR"]))
            return 0
        if args.cmd == "run":
            cmd = list(args.command)
            if cmd and cmd[0] == "--":
                cmd = cmd[1:]
            if not cmd:
                raise LabError("run needs a command after --")
            return Lab(args.width, args.height).run(cmd)
        if args.cmd == "screenshot":
            out = Lab().screenshot(args.output)
            print(str(out))
            return 0
        if args.cmd == "xdotool":
            cmd = list(args.args)
            if cmd and cmd[0] == "--":
                cmd = cmd[1:]
            if not cmd:
                raise LabError("xdotool needs arguments")
            return Lab().run(["xdotool"] + cmd)
    except LabError as exc:
        print(f"lab.py: {exc}", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
