import os
import math
import configparser
import numpy as np
import dearpygui.dearpygui as dpg
from PIL import Image

# ==============================================================================
#  PRESET DATA (Mirrors HC_CameraLink.fx & HC_Mastering.fx)
# ==============================================================================

CAMERA_BODIES = {
    "Custom": {
        "iso": 800, "gamut": "sRGB", "mount": "Universal", "crop": 1.0,
        "read_noise": 1.8, "spec": "Manual body parameters"
    },
    "ARRI Alexa Mini LF": {
        "iso": 800, "gamut": "ARRI LogC", "mount": "LPL", "crop": 0.98,
        "read_noise": 1.1, "spec": "LPL Mount | Base 800 EI | LogC3 Wide Gamut"
    },
    "Sony FX3 / A7S III": {
        "iso": 640, "gamut": "Sony S-Gamut", "mount": "E-Mount", "crop": 1.0,
        "read_noise": 1.3, "spec": "E-Mount | Dual Base 640/12800 | S-Gamut3.Cine"
    },
    "RED Komodo 6K": {
        "iso": 800, "gamut": "RED IPP2", "mount": "RF", "crop": 1.33,
        "read_noise": 1.6, "spec": "RF Mount | Global Shutter | IPP2 RWG"
    },
    "Kodak Vision3 500T (5219)": {
        "iso": 500, "gamut": "Cineon Film", "mount": "PL", "crop": 1.45,
        "read_noise": 2.4, "spec": "35mm Motion Picture | Tungsten | Halation + Grain"
    },
}

LENS_PRESETS = {
    "Custom": {
        "focal": 50.0, "fstop": 2.0, "blades": 7, "curvature": 0.0,
        "catseye": 0.15, "distortion": -0.02, "ca": 0.25, "coating": "Multi-Coated",
        "uses_dds": False, "dds_kernel": "None"
    },
    "Helios 44-2 58mm f/2": {
        "focal": 58.0, "fstop": 2.0, "blades": 8, "curvature": 0.15,
        "catseye": 0.55, "distortion": -0.04, "ca": 0.65, "coating": "Single-Coated",
        "uses_dds": False, "dds_kernel": "None"
    },
    "Cooke Panchro/i 40mm T2.3": {
        "focal": 40.0, "fstop": 2.3, "blades": 9, "curvature": 0.45,
        "catseye": 0.20, "distortion": -0.015, "ca": 0.20, "coating": "Multi-Coated",
        "uses_dds": False, "dds_kernel": "None"
    },
    "Atlas Orion 65mm 2x Anamorphic": {
        "focal": 65.0, "fstop": 2.0, "blades": 10, "curvature": 0.25,
        "catseye": 0.40, "distortion": -0.06, "ca": 0.50, "coating": "Multi-Coated",
        "uses_dds": True, "dds_kernel": "anamorphic_oval_2x.dds"
    },
    "Canon FD 50mm f/1.4 S.S.C.": {
        "focal": 50.0, "fstop": 1.4, "blades": 8, "curvature": 0.30,
        "catseye": 0.35, "distortion": -0.025, "ca": 0.45, "coating": "Single-Coated",
        "uses_dds": False, "dds_kernel": "None"
    },
    "Vintage Uncoated 35mm f/2.8": {
        "focal": 35.0, "fstop": 2.8, "blades": 6, "curvature": -0.10,
        "catseye": 0.30, "distortion": -0.05, "ca": 0.80, "coating": "Uncoated",
        "uses_dds": True, "dds_kernel": "vintage_starburst_6.dds"
    },
}

SENSOR_PRESETS = {
    "Custom": (35.0, 12.0),           # Matches your sketch's 35 mm x 12 mm default
    "Full Frame 35mm (36x24)": (36.0, 24.0),
    "ARRI Open Gate (36.7x25.5)": (36.7, 25.5),
    "Super 35 (24.9x18.7)": (24.9, 18.7),
    "VistaVision (37.7x25.2)": (37.7, 25.2),
    "2.39:1 Scope Crop (36x15.1)": (36.0, 15.1),
    "Micro Four Thirds (17.3x13)": (17.3, 13.0),
    "Medium Format 65 (54.1x25.6)": (54.1, 25.6),
}

CAMERA_SETUPS = {
    "Custom": None,
    "Deakins Open Gate": {
        "body": "ARRI Alexa Mini LF",
        "lens": "Cooke Panchro/i 40mm T2.3",
        "sensor": "ARRI Open Gate (36.7x25.5)",
    },
    "70s Soviet Street": {
        "body": "Kodak Vision3 500T (5219)",
        "lens": "Helios 44-2 58mm f/2",
        "sensor": "Full Frame 35mm (36x24)",
    },
    "Sci-Fi Anamorphic": {
        "body": "RED Komodo 6K",
        "lens": "Atlas Orion 65mm 2x Anamorphic",
        "sensor": "2.39:1 Scope Crop (36x15.1)",
    },
}

MASTERING_LUTS = [
    "None",
    "Blade Runner 2049 (Teal/Amber)",
    "The Batman (Bleach Silver)",
    "Dune (Warm Desert Print)",
    "Matrix (1999 Green Print)",
    "Kodak 2383 Print Emulation",
]

# ==============================================================================
#  APPLICATION STATE
# ==============================================================================

state = {
    "setup": "Custom",
    "body": "Custom",
    "lens": "Custom",
    "sensor": "Custom",
    "preview_mode": "aperture",  # "aperture" or "psf"

    # Sensor
    "sensor_w": 35.0,
    "sensor_h": 12.0,

    # Lens & Aperture
    "focal": 50.0,
    "fstop": 2.0,
    "blades": 7,
    "curvature": 0.0,
    "catseye": 0.15,
    "distortion": -0.02,
    "ca": 0.25,
    "coating": "Multi-Coated",
    "uses_dds": False,
    "dds_kernel": "None",

    # Camera Body
    "iso": 800,
    "gamut": "sRGB",
    "read_noise": 1.8,

    # Lens filter (the front-of-lens glass: HC_LensFilters)
    "filter_type": "None",
    "filter_strength": 0.0,

    # Lens dirt (HC_CameraLink's Lens Dirt strength, and the bloom's scatter). The map is generated here
    # rather than authored, so the controls below are the make_dust.py arguments.
    "dirt_source": "Generated (live)",
    "dirt_amount": 0.0,
    "dirt_seed": 7,
    "dirt_size": 256,
    "dirt_density": 1.0,

    # Mastering
    "lut": "None",
    "pre_balancing": 0.50,
    "amount": 0.50,

    # Advanced / Add-on settings
    "addon_macro": True,
    "auto_disable_unused": True,
    "experimental_volumetric": False,
}

TEX_SIZE = 140
INITIAL_TEX_DATA = np.zeros((TEX_SIZE, TEX_SIZE, 4), dtype=np.float32)
INITIAL_TEX_DATA[:, :, 3] = 1.0


# ==============================================================================
#  PROCEDURAL APERTURE / PSF TEXTURE GENERATOR (Simulates Shader Bake)
# ==============================================================================

def generate_aperture_texture() -> np.ndarray:
    """Generates a 140x140 RGBA float32 texture simulating TexHC_AperturePreview
    or TexBloomKernel from HC_CameraLink.fx / HC_FFTBloom.fx."""
    lin = np.linspace(-1.0, 1.0, TEX_SIZE, dtype=np.float32)
    yy, xx = np.meshgrid(lin, lin, indexing="ij")
    rr = np.sqrt(xx**2 + yy**2)
    theta = np.arctan2(yy, xx)

    mode = state["preview_mode"]
    n = max(3, int(state["blades"]))
    curv = float(state["curvature"])
    catseye = float(state["catseye"])

    # Polygonal aperture radius in polar coordinates
    sector = 2.0 * math.pi / n
    # Rotate so flat/vertex matches clean framing
    rot_theta = theta + math.pi / 2.0
    local_a = np.mod(rot_theta + sector * 0.5, sector) - sector * 0.5
    poly_r = np.cos(sector * 0.5) / np.maximum(np.cos(local_a), 1e-4)

    # Blend between polygon and circle using blade curvature
    radius = 0.68
    target_r = radius * ((1.0 - curv) * poly_r + curv * 1.0)

    # Optional cat's-eye optical vignetting offset
    if catseye > 0.001:
        r_ce = np.sqrt((xx - catseye * 0.38) ** 2 + yy**2)
        mask_ce = r_ce <= (radius * 1.05)
    else:
        mask_ce = np.ones_like(rr, dtype=bool)

    if mode == "aperture":
        # Crisp anti-aliased pupil mask (simulates HC_CameraLink.fx bake)
        edge = (target_r - rr) * (TEX_SIZE * 0.45)
        alpha_mask = np.clip(edge + 0.5, 0.0, 1.0) * mask_ce.astype(np.float32)

        img = np.zeros((TEX_SIZE, TEX_SIZE, 4), dtype=np.float32)
        img[:, :, 0] = alpha_mask
        img[:, :, 1] = alpha_mask
        img[:, :, 2] = alpha_mask
        img[:, :, 3] = 1.0
        return img.ravel()
    else:
        # Simulated FFT Bloom PSF / Diffraction Spike Pattern
        pupil = (rr <= target_r * 0.72) & mask_ce
        core = np.exp(-(rr**2) / (2.0 * (0.045**2)))

        # Diffraction spikes perpendicular to each aperture blade edge
        spikes = np.zeros_like(rr)
        for i in range(n):
            ang = i * (math.pi / n)
            perp = np.abs(xx * math.cos(ang) + yy * math.sin(ang))
            along = np.abs(-xx * math.sin(ang) + yy * math.cos(ang))
            spikes += np.exp(-perp * 42.0) * np.exp(-along * 2.6)

        # Anamorphic horizontal streak if DDS anamorphic kernel is active
        if "anamorphic" in state["dds_kernel"]:
            streak = np.exp(-np.abs(yy) * 38.0) * np.exp(-np.abs(xx) * 1.4)
            psf_r = core * 0.7 + streak * 0.35 + spikes * 0.12
            psf_g = core * 0.8 + streak * 0.55 + spikes * 0.14
            psf_b = core * 1.0 + streak * 1.15 + spikes * 0.18
        else:
            val = np.clip(core * 0.95 + spikes * (0.28 / math.sqrt(n)) + pupil * 0.05, 0.0, 1.0)
            psf_r = val * 1.00
            psf_g = val * 0.96
            psf_b = val * 0.90

        img = np.zeros((TEX_SIZE, TEX_SIZE, 4), dtype=np.float32)
        img[:, :, 0] = np.clip(psf_r, 0.0, 1.0)
        img[:, :, 1] = np.clip(psf_g, 0.0, 1.0)
        img[:, :, 2] = np.clip(psf_b, 0.0, 1.0)
        img[:, :, 3] = 1.0
        return img.ravel()


def refresh_aperture_preview():
    # If DDS kernel library is active, lock preview mode to "psf" per spec
    if state["uses_dds"]:
        state["preview_mode"] = "psf"
        dpg.set_value("combo_preview_mode", "psf")
        dpg.configure_item("combo_preview_mode", enabled=False)
        dpg.set_value("lbl_dds_lock", f"Locked to DDS: {state['dds_kernel']}")
        dpg.configure_item("lbl_dds_lock", show=True)
    else:
        dpg.configure_item("combo_preview_mode", enabled=True)
        dpg.configure_item("lbl_dds_lock", show=False)

    dpg.set_value("tex_aperture_preview", generate_aperture_texture())


DUST_TEX = 96
INITIAL_DUST_DATA = np.zeros((DUST_TEX, DUST_TEX, 4), dtype=np.float32)
INITIAL_DUST_DATA[:, :, :3] = 1.0
INITIAL_DUST_DATA[:, :, 3] = 1.0


# ==============================================================================
#  PROCEDURAL LENS DUST (ported from _dev/tools/make_dust.py)
#
#  The shader treats the map as *transmission*: `dirt = lerp(1, saturate(dust * Gain), Strength)` multiplies
#  the pupil, so bright is a clean lens and dark is dirt. It samples the map with WRAP and lets Dust Tiling
#  repeat it, so every layer here is periodic by construction - integer-frequency sinusoids, wrapped
#  positions, and any disc near an edge repeated on the opposite side.
#
#  The logic is the standalone tool's, unchanged in substance. What the UI adds is a density multiplier on
#  the particle counts, a size argument, and a cache so moving a slider does not rebuild the map.
# ==============================================================================

DUST_TARGET = dict(p50=0.85, p10=0.55, dirty=0.06)   # p50 at least, p10 at least, dirty fraction at most


def _periodic_field(size, rng, count=14, octaves=(1, 2, 3, 5)):
    """Sum of integer-frequency cosines - exactly periodic over `size`, so it tiles seamlessly."""
    y, x = np.mgrid[0:size, 0:size] / float(size)
    field = np.zeros((size, size), dtype=np.float64)
    for _ in range(count):
        f = octaves[rng.integers(len(octaves))]
        fx, fy = rng.integers(-f, f + 1), rng.integers(-f, f + 1)
        if fx == 0 and fy == 0:
            continue
        field += rng.uniform(0.3, 1.0) * np.cos(2.0 * np.pi * (fx * x + fy * y)
                                                + rng.uniform(0, 2 * np.pi))
    field -= field.min()
    return field / max(field.max(), 1e-9)


def _add_speck(cover, cx, cy, radius, strength, blur=0.15, lobes=0.0, phase=0.0):
    """One occulting particle: a disc with a narrow soft edge, tiled so a disc crossing an edge is not
    clipped. A particle is a disc, not a Gaussian - only defocus softens its edge, and that crispness is
    most of what makes a map read as dirt rather than as airbrush."""
    size = cover.shape[0]
    reach = min(int(np.ceil(radius * 1.6)) + 1, size // 2)

    xs = np.arange(cx - reach, cx + reach + 1) % size
    ys = np.arange(cy - reach, cy + reach + 1) % size
    dx = (np.arange(cx - reach, cx + reach + 1) - cx)[None, :]
    dy = (np.arange(cy - reach, cy + reach + 1) - cy)[:, None]

    r = np.hypot(dy, dx)
    edge = radius * (1.0 + lobes * np.cos(3.0 * np.arctan2(dy, dx) + phase))
    ramp = max(blur * radius, 0.6)                    # sub-pixel particles keep a soft ramp
    blob = strength * np.clip((edge - r) / ramp + 0.5, 0.0, 1.0)

    sub = cover[np.ix_(ys, xs)]
    cover[np.ix_(ys, xs)] = 1.0 - (1.0 - sub) * (1.0 - blob)


def _add_fibre(cover, x0, y0, x1, y1, bend, width, strength):
    """A short hair: a quadratic Bezier walked in small steps, each a tiny speck."""
    mx, my = (x0 + x1) * 0.5 - (y1 - y0) * bend, (y0 + y1) * 0.5 + (x1 - x0) * bend
    steps = int(max(abs(x1 - x0), abs(y1 - y0)) * 1.5) + 8
    for i in range(steps + 1):
        t = i / steps
        bx = (1 - t) ** 2 * x0 + 2 * (1 - t) * t * mx + t * t * x1
        by = (1 - t) ** 2 * y0 + 2 * (1 - t) * t * my + t * t * y1
        taper = strength * (0.35 + 0.65 * np.sin(np.pi * t))
        _add_speck(cover, int(round(bx)), int(round(by)), width, taper, blur=0.5)


def _grain(size, rng, cell=2):
    """Periodic bilinear value noise at `cell` texels - the fine texture every real surface has, and the
    thing that stops a synthetic map from looking painted."""
    n = max(size // cell, 2)
    g = rng.random((n, n))
    i = np.arange(size) / float(cell)
    i0 = np.floor(i).astype(int) % n
    i1 = (i0 + 1) % n
    f = i - np.floor(i)
    fy, fx = f[:, None], f[None, :]
    a, b = g[np.ix_(i0, i0)], g[np.ix_(i0, i1)]
    c, d = g[np.ix_(i1, i0)], g[np.ix_(i1, i1)]
    return (a * (1 - fx) + b * fx) * (1 - fy) + (c * (1 - fx) + d * fx) * fy


def generate_dust_map(size=256, seed=7, density=1.0):
    """make_dust(size, seed), with the particle counts scaled by `density` and by the map size.

    Density is the one addition: the standalone tool bakes one map and the shader's Dust Strength does the
    rest, but a panel that can only produce one map is a panel with one button. Counts scale, weights do not,
    so the map stays sparse and transmission-like rather than becoming uniformly dirty.
    """
    size = max(int(size), 64)
    density = max(float(density), 0.0)
    scale = size / 1024.0                    # a 256 map wants the same look, not the same texel counts
    rng = np.random.default_rng(int(seed))
    cover = np.zeros((size, size), dtype=np.float64)

    # 1. specks: log-uniform sizes so pinpricks dominate. Dust does not fall evenly - it collects in clusters
    #    along wipe marks and in corners, with a scatter of loners between them.
    for _ in range(max(2, int(38 * density * scale))):
        gx, gy = rng.integers(size), rng.integers(size)
        spread = rng.uniform(18, 90) * scale
        for _ in range(rng.integers(10, 45)):
            _add_speck(cover, int(gx + rng.normal(0, spread)) % size,
                       int(gy + rng.normal(0, spread)) % size,
                       0.5 * (7.0 ** rng.random()) * scale, rng.uniform(0.45, 1.0),
                       blur=rng.uniform(0.10, 0.30), phase=rng.uniform(0.0, 2.0 * np.pi))

    for _ in range(max(20, int(1100 * density * scale * scale))):
        r = 0.5 * (9.0 ** rng.random()) * scale          # 0.5 .. 4.5 px at 1024
        _add_speck(cover, rng.integers(size), rng.integers(size), max(r, 0.4),
                   rng.uniform(0.30, 0.90), blur=rng.uniform(0.10, 0.35),
                   lobes=(rng.uniform(0.0, 0.10) if r > 3.0 * scale else 0.0),
                   phase=rng.uniform(0.0, 2.0 * np.pi))

    # 2. smudges: the same particles seen far out of focus - large, faint, barely there
    for _ in range(max(1, int(6 * density * scale))):
        _add_speck(cover, rng.integers(size), rng.integers(size), rng.uniform(90, 260) * scale,
                   rng.uniform(0.05, 0.13), blur=1.0,
                   lobes=rng.uniform(0.0, 0.2), phase=rng.uniform(0.0, 2.0 * np.pi))

    # 3. hairs: thin and faint - a strong hair draws an obvious arc across every bokeh ball
    for _ in range(max(1, int(9 * density * scale))):
        x0, y0 = rng.integers(size), rng.integers(size)
        _add_fibre(cover, x0, y0,
                   x0 + int(rng.integers(-260, 260) * scale), y0 + int(rng.integers(-260, 260) * scale),
                   rng.uniform(-0.4, 0.4), max(rng.uniform(0.4, 0.8) * scale, 0.5),
                   rng.uniform(0.25, 0.55))

    cover = np.clip(cover, 0.0, 1.0)

    # 4. transmission: what is not occluded, dimmed by a faint wipe pattern and fine grain
    wipe = 0.86 + 0.14 * _periodic_field(size, rng, count=10)
    dust = (1.0 - cover) * wipe
    dust *= 1.0 - 0.05 * _grain(size, rng, cell=2)
    return np.clip(dust, 0.0, 1.0)


def dust_stats(dust, min_dirty=0.003):
    """The standalone tool's targets, as numbers the panel can show instead of a printout.

    `min_dirty` is the one thing the tool never needed and the panel does: a map with almost no specks is a bug to
    the tool, which bakes exactly one map, and an intentional choice to a user who slid Density down. The floor
    scales with how much dust was asked for; the ceiling - too dirty to read as transmission - does not.
    """
    flat = dust.ravel()
    p10, p50, p90 = np.percentile(flat, [10, 50, 90])
    dirty = float((flat < 0.5).mean())

    seam = max(np.abs(dust[:, 0] - dust[:, -1]).mean(), np.abs(dust[0, :] - dust[-1, :]).mean())
    step = max(np.abs(np.diff(dust, axis=1)).mean(), np.abs(np.diff(dust, axis=0)).mean())

    ok = (p50 >= DUST_TARGET["p50"] and p10 >= DUST_TARGET["p10"]
          and min_dirty <= dirty <= DUST_TARGET["dirty"] and seam < 2.0 * step)

    return dict(p10=p10, p50=p50, p90=p90, dirty=dirty, seam=seam, step=step, ok=ok)


def _box_fit(dust, n):
    """Box-average down to the preview size: nearest-neighbour would alias the specks into confetti."""
    k = max(int(dust.shape[0] // n), 1)
    return dust[:n * k, :n * k].reshape(n, k, n, k).mean(axis=(1, 3))


def dust_to_rgba(dust, n):
    """Grayscale -> the raw float RGBA texture Dear PyGui wants."""
    g = np.clip(_box_fit(dust, n), 0.0, 1.0).astype(np.float32)
    rgba = np.empty(g.shape + (4,), dtype=np.float32)
    rgba[:, :, 0] = rgba[:, :, 1] = rgba[:, :, 2] = g
    rgba[:, :, 3] = 1.0
    return rgba.ravel()


TEXTURE_DIR = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..",
                           "reshade-shaders", "Textures", "LensDirt")

# The shipped map, plus the live generator. A file dropped into Textures/LensDirt by hand needs its name added
# here - the real add-on would list the folder.
DUST_SOURCES = ["Generated (live)", "dust.png"]

_dirt_cache = {"key": None, "map": None}


def _min_dirty():
    """How few dirty pixels are still plausible.

    The tool's floor is 0.3%, which exists to catch a map with *no* specks in it - a generator bug. The panel's
    Density slider makes a nearly clean lens an intentional choice, so scaling that floor with density was the
    wrong answer: at low density the map lands right on the boundary and flickers between the two verdicts.
    What the panel actually needs to catch is nothing at all, which is a dirty fraction of exactly zero.
    """
    return 0.0002


def _generated_map():
    key = (state["dirt_seed"], state["dirt_size"], state["dirt_density"])
    if _dirt_cache["key"] != key:
        _dirt_cache["map"] = generate_dust_map(state["dirt_size"], state["dirt_seed"], state["dirt_density"])
        _dirt_cache["key"] = key
    return _dirt_cache["map"]


def current_dust_map():
    """(map, note): the generated map, or the shipped PNG when one is selected and readable."""
    source = state["dirt_source"]
    if source.startswith("Generated"):
        return _generated_map(), None

    try:
        with Image.open(os.path.join(TEXTURE_DIR, source)) as img:
            return np.asarray(img.convert("L"), dtype=np.float64) / 255.0, None
    except Exception as exc:
        return _generated_map(), "cannot read %s (%s) - showing the generated map" % (source, exc)


def refresh_dirt_preview():
    if not dpg.does_item_exist("tex_dirt_preview"):
        return

    dust, note = current_dust_map()
    dpg.set_value("tex_dirt_preview", dust_to_rgba(dust, DUST_TEX))

    st = dust_stats(dust, _min_dirty())
    text = "p50 %.3f   p10 %.3f   dirty %.1f%%   %s" % (
        st["p50"], st["p10"], 100.0 * st["dirty"], "in targets" if st["ok"] else "outside the targets")
    if note:
        text += "\n" + note

    dpg.set_value("txt_dirt_status", text)
    dpg.configure_item("txt_dirt_status", color=(130, 215, 150, 255) if st["ok"] else (230, 190, 95, 255))


# ==============================================================================
#  SENSOR GATE DRAWLIST RENDERER (Simulates ImDrawList Vector Preview)
# ==============================================================================

def refresh_sensor_preview():
    if not dpg.does_item_exist("draw_sensor_gate"):
        return
    dpg.delete_item("draw_sensor_gate", children_only=True)

    canvas_w, canvas_h = 156, 108
    # Outer dark housing
    dpg.draw_rectangle(
        (2, 2), (canvas_w - 2, canvas_h - 2),
        color=(72, 74, 78, 255), fill=(52, 53, 56, 255),
        rounding=4.0, thickness=1.5, parent="draw_sensor_gate"
    )
    # Inner gate bezel frame (Full-Frame / Open-Gate reference frame)
    pad_x, pad_y = 14, 12
    gate_x1, gate_y1 = pad_x, pad_y
    gate_x2, gate_y2 = canvas_w - pad_x, canvas_h - pad_y
    dpg.draw_rectangle(
        (gate_x1, gate_y1), (gate_x2, gate_y2),
        color=(130, 132, 136, 255), fill=(42, 43, 46, 255),
        thickness=1.2, parent="draw_sensor_gate"
    )

    # Scale active sensor dimensions relative to max reference gate (55mm x 38mm)
    max_ref_w, max_ref_h = 56.0, 38.0
    sw = max(4.0, float(state["sensor_w"]))
    sh = max(4.0, float(state["sensor_h"]))

    avail_w = (gate_x2 - gate_x1) - 12
    avail_h = (gate_y2 - gate_y1) - 12
    scale = min(avail_w / max_ref_w, avail_h / max_ref_h)

    box_w = max(14.0, sw * scale)
    box_h = max(10.0, sh * scale)
    cx, cy = canvas_w * 0.5, canvas_h * 0.5 + 3.0

    sx1, sy1 = cx - box_w * 0.5, cy - box_h * 0.5
    sx2, sy2 = cx + box_w * 0.5, cy + box_h * 0.5

    # Active sensor silicon rectangle (warm beige-gray from your mockup)
    dpg.draw_rectangle(
        (sx1, sy1), (sx2, sy2),
        color=(165, 155, 148, 255), fill=(196, 185, 176, 255),
        thickness=1.0, parent="draw_sensor_gate"
    )

    # Top width label (e.g., "35 mm")
    w_txt = f"{int(sw) if sw.is_integer() else round(sw, 1)} mm"
    dpg.draw_text(
        (cx - len(w_txt) * 3.2, sy1 - 15),
        w_txt, color=(235, 235, 235, 255), size=13, parent="draw_sensor_gate"
    )

    # Right height label (e.g., "12 mm")
    h_txt = f"{int(sh) if sh.is_integer() else round(sh, 1)} mm"
    dpg.draw_text(
        (sx2 + 5, cy - 6),
        h_txt, color=(235, 235, 235, 255), size=13, parent="draw_sensor_gate"
    )


# ==============================================================================
#  PRESET SYNC, TECHNIQUE AUTO-DISABLE & .INI EXPORT
# ==============================================================================

def update_active_effects_status():
    """Simulates runtime->set_technique_state() auto-disabling unused shaders."""
    ca_active = state["ca"] > 0.001
    dist_active = abs(state["distortion"]) > 0.001
    filt_active = state["filter_type"] != "None" and state["filter_strength"] > 0.001
    dirt_active = state["dirt_amount"] > 0.001
    lut_active = state["lut"] != "None" and state["amount"] > 0.001

    if not state["auto_disable_unused"]:
        summary = "Auto-toggle OFF: all HC_* techniques left enabled."
    else:
        disabled = []
        if not ca_active:
            disabled.append("HC_ChromaticAberration")
        if not dist_active:
            disabled.append("HC_LensDistortion")
        if not filt_active:
            disabled.append("HC_LensFilters")
        if not lut_active:
            disabled.append("HC_Mastering")
        summary = (
            "Auto-disabled: " + ", ".join(disabled)
            if disabled else "All HC_* techniques active for current rig."
        )

    if dpg.does_item_exist("txt_auto_status"):
        dpg.set_value("txt_auto_status", summary)

    # Lens dirt is not a technique: it is one uniform on HC_CameraLink and one on the bloom, so it is reported in
    # its own section rather than in the disabled list above.
    if dpg.does_item_exist("txt_filter_status"):
        dpg.set_value("txt_filter_status",
                      "HC_LensFilters: %s" % ("front filter on" if filt_active else "neutral - nothing to do"))

    if dpg.does_item_exist("txt_dirt_note"):
        dpg.set_value("txt_dirt_note",
                      "Dust Amount 0: Lens Dirt strength 0, so the map is never sampled."
                      if not dirt_active else "Lens Dirt on: HC_CameraLink strength, and the bloom's scatter.")


def sync_ui_from_state():
    dpg.set_value("combo_setup", state["setup"])
    dpg.set_value("combo_body", state["body"])
    dpg.set_value("combo_lens", state["lens"])
    dpg.set_value("combo_sensor", state["sensor"])

    # Camera body widgets
    dpg.set_value("txt_body_spec", CAMERA_BODIES[state["body"]]["spec"])
    dpg.set_value("sld_iso", state["iso"])
    dpg.set_value("combo_gamut", state["gamut"])
    dpg.set_value("sld_noise", state["read_noise"])
    dpg.configure_item("grp_body_custom", show=(state["body"] == "Custom"))

    # Lens widgets
    dpg.set_value("sld_focal", state["focal"])
    dpg.set_value("sld_fstop", state["fstop"])
    dpg.set_value("sld_blades", state["blades"])
    dpg.set_value("sld_curvature", state["curvature"])
    dpg.set_value("sld_catseye", state["catseye"])
    dpg.set_value("sld_distortion", state["distortion"])
    dpg.set_value("sld_ca", state["ca"])
    dpg.set_value("combo_coating", state["coating"])
    dpg.set_value("chk_uses_dds", state["uses_dds"])
    dpg.configure_item("grp_lens_custom", show=(state["lens"] == "Custom"))

    # Sensor widgets
    dpg.set_value("sld_sensor_w", state["sensor_w"])
    dpg.set_value("sld_sensor_h", state["sensor_h"])
    dpg.configure_item("grp_sensor_custom", show=(state["sensor"] == "Custom"))

    # Mastering widgets
    dpg.set_value("combo_lut", state["lut"])
    dpg.set_value("sld_pre_bal", state["pre_balancing"])
    dpg.set_value("sld_amount", state["amount"])

    # Lens filter and lens dirt, which are separate sections now: the filter is a technique, the dirt is a map
    # plus a uniform on the link.
    dpg.set_value("combo_filter", state["filter_type"])
    dpg.set_value("sld_filter_strength", state["filter_strength"])
    dpg.set_value("sld_dirt_amount", state["dirt_amount"])
    dpg.set_value("combo_dirt_source", state["dirt_source"])
    dpg.set_value("inp_dirt_seed", state["dirt_seed"])
    dpg.set_value("combo_dirt_size", str(state["dirt_size"]))
    dpg.set_value("sld_dirt_density", state["dirt_density"])

    refresh_aperture_preview()
    refresh_sensor_preview()
    refresh_dirt_preview()
    update_active_effects_status()


def apply_body_preset(body_name: str):
    state["body"] = body_name
    p = CAMERA_BODIES[body_name]
    state["iso"] = p["iso"]
    state["gamut"] = p["gamut"]
    state["read_noise"] = p["read_noise"]


def apply_lens_preset(lens_name: str):
    state["lens"] = lens_name
    p = LENS_PRESETS[lens_name]
    state["focal"] = p["focal"]
    state["fstop"] = p["fstop"]
    state["blades"] = p["blades"]
    state["curvature"] = p["curvature"]
    state["catseye"] = p["catseye"]
    state["distortion"] = p["distortion"]
    state["ca"] = p["ca"]
    state["coating"] = p["coating"]
    state["uses_dds"] = p["uses_dds"]
    state["dds_kernel"] = p["dds_kernel"]


def apply_sensor_preset(sensor_name: str):
    state["sensor"] = sensor_name
    w, h = SENSOR_PRESETS[sensor_name]
    state["sensor_w"] = w
    state["sensor_h"] = h


# ==============================================================================
#  CALLBACKS
# ==============================================================================

def on_setup_changed(sender, app_data):
    state["setup"] = app_data
    cfg = CAMERA_SETUPS.get(app_data)
    if cfg is not None:
        apply_body_preset(cfg["body"])
        apply_lens_preset(cfg["lens"])
        apply_sensor_preset(cfg["sensor"])
    else:
        state["body"] = "Custom"
        state["lens"] = "Custom"
        state["sensor"] = "Custom"
    sync_ui_from_state()


def on_body_changed(sender, app_data):
    state["setup"] = "Custom"
    apply_body_preset(app_data)
    sync_ui_from_state()


def on_lens_changed(sender, app_data):
    state["setup"] = "Custom"
    apply_lens_preset(app_data)
    sync_ui_from_state()


def on_sensor_changed(sender, app_data):
    state["setup"] = "Custom"
    apply_sensor_preset(app_data)
    sync_ui_from_state()


def on_preview_mode_changed(sender, app_data):
    state["preview_mode"] = app_data
    refresh_aperture_preview()


def on_roll_dirt_seed(sender, app_data):
    """A different map without typing a number - which is the point of generating in the panel."""
    state["dirt_seed"] = int(np.random.default_rng().integers(0, 100000))
    dpg.set_value("inp_dirt_seed", state["dirt_seed"])
    refresh_dirt_preview()


def on_dirt_size_changed(sender, app_data):
    state["dirt_size"] = int(app_data)
    refresh_dirt_preview()


def on_generate_dirt(sender, app_data):
    # The button has to do something even when nothing changed, so drop the cache rather than regenerate by
    # luck.
    _dirt_cache["key"] = None
    refresh_dirt_preview()


def on_export_dirt(sender, app_data):
    """Writes the map beside the mockup, and refuses one the statistics call wrong.

    The standalone tool raises instead of shipping a map outside its targets; a panel should not be more
    permissive than the thing it replaces, and a bad map is invisible until it is in a game.
    """
    dust, _ = current_dust_map()
    st = dust_stats(dust, _min_dirty())

    if not st["ok"]:
        dpg.set_value("txt_dirt_status", "not written: outside the targets (p50 %.3f, dirty %.1f%%)"
                      % (st["p50"], 100.0 * st["dirty"]))
        dpg.configure_item("txt_dirt_status", color=(230, 120, 110, 255))
        return

    out_dir = os.path.join(os.path.dirname(os.path.abspath(__file__)), "out")
    os.makedirs(out_dir, exist_ok=True)

    if state["dirt_source"].startswith("Generated"):
        name = "dust_%d_%d.png" % (int(state["dirt_seed"]), int(state["dirt_size"]))
    else:
        name = state["dirt_source"]

    path = os.path.join(out_dir, name)
    Image.fromarray((np.clip(dust, 0.0, 1.0) * 255).astype(np.uint8)).save(path, optimize=True)

    dpg.set_value("txt_dirt_status", "wrote %s (%.0f KB)" % (path, os.path.getsize(path) / 1024))
    dpg.configure_item("txt_dirt_status", color=(130, 215, 150, 255))


def on_param_changed(sender, app_data, user_data):
    state[user_data] = app_data
    if user_data in ("blades", "curvature", "catseye", "uses_dds"):
        refresh_aperture_preview()
    elif user_data in ("sensor_w", "sensor_h"):
        refresh_sensor_preview()
    elif user_data in ("dirt_seed", "dirt_size", "dirt_density", "dirt_source"):
        refresh_dirt_preview()
    update_active_effects_status()


def on_export_ini_preset(sender, app_data):
    """Exports a standalone ReShade-compatible .ini preset file that persists
    even if the user removes the add-on."""
    os.makedirs("Presets/Phototools", exist_ok=True)
    raw_name = dpg.get_value("inp_preset_name").strip() or "Custom_Rig"
    safe_name = "".join(c for c in raw_name if c.isalnum() or c in ("_", "-", " ")).strip().replace(" ", "_")
    path = os.path.join("Presets/Phototools", f"{safe_name}.ini")

    cfg = configparser.ConfigParser()
    cfg.optionxform = str  # preserve exact HLSL uniform casing
    cfg["HC_CameraLink.fx"] = {
        "SensorSizeMM": f"{state['sensor_w']:.2f},{state['sensor_h']:.2f}",
        "FocalLengthMM": f"{state['focal']:.2f}",
        "ApertureFStop": f"{state['fstop']:.2f}",
        "ApertureBlades": str(int(state["blades"])),
        "BladeCurvature": f"{state['curvature']:.3f}",
        "CatsEyeVignette": f"{state['catseye']:.3f}",
        "SensorBaseISO": f"{state['iso']}",
    }
    cfg["HC_Mastering.fx"] = {
        "PreBalanceRatio": f"{state['pre_balancing']:.2f}",
        "Amount": f"{state['amount']:.2f}",
    }

    with open(path, "w", encoding="utf-8") as f:
        cfg.write(f)

    dpg.set_value("txt_export_status", f"Saved standalone .ini -> {path}")


def on_apply_preprocessor(sender, app_data):
    macro_val = "1" if state["addon_macro"] else "0"
    dpg.set_value("txt_preproc_status", f"Applied ADDON={macro_val} & triggered shader reload.")


# ==============================================================================
#  RESIDE / DEAR IMGUI DARK THEME STYLING
# ==============================================================================

def setup_reshade_theme():
    with dpg.theme() as global_theme:
        with dpg.theme_component(dpg.mvAll):
            # Matches ReShade / Dear ImGui classic dark styling from your mockup
            dpg.add_theme_color(dpg.mvThemeCol_WindowBg, (23, 25, 29, 245))
            dpg.add_theme_color(dpg.mvThemeCol_ChildBg, (28, 30, 35, 255))
            dpg.add_theme_color(dpg.mvThemeCol_Border, (62, 66, 74, 190))
            dpg.add_theme_color(dpg.mvThemeCol_TitleBg, (36, 62, 99, 255))
            dpg.add_theme_color(dpg.mvThemeCol_TitleBgActive, (44, 77, 122, 255))
            dpg.add_theme_color(dpg.mvThemeCol_FrameBg, (43, 58, 79, 215))
            dpg.add_theme_color(dpg.mvThemeCol_FrameBgHovered, (56, 76, 104, 240))
            dpg.add_theme_color(dpg.mvThemeCol_FrameBgActive, (66, 92, 128, 255))
            dpg.add_theme_color(dpg.mvThemeCol_Header, (44, 77, 122, 220))
            dpg.add_theme_color(dpg.mvThemeCol_HeaderHovered, (58, 96, 148, 240))
            dpg.add_theme_color(dpg.mvThemeCol_HeaderActive, (68, 112, 172, 255))
            dpg.add_theme_color(dpg.mvThemeCol_SliderGrab, (140, 145, 152, 255))
            dpg.add_theme_color(dpg.mvThemeCol_SliderGrabActive, (180, 186, 196, 255))
            dpg.add_theme_color(dpg.mvThemeCol_Button, (44, 77, 122, 220))
            dpg.add_theme_color(dpg.mvThemeCol_ButtonHovered, (58, 96, 148, 255))
            dpg.add_theme_color(dpg.mvThemeCol_Text, (232, 235, 240, 255))

            dpg.add_theme_style(dpg.mvStyleVar_WindowRounding, 4.0)
            dpg.add_theme_style(dpg.mvStyleVar_FrameRounding, 2.0)
            dpg.add_theme_style(dpg.mvStyleVar_ItemSpacing, 6.0, 5.0)
            dpg.add_theme_style(dpg.mvStyleVar_WindowPadding, 10.0, 8.0)

        with dpg.theme_component(dpg.mvSliderFloat):
            dpg.add_theme_color(dpg.mvThemeCol_FrameBg, (72, 74, 78, 215))
            dpg.add_theme_color(dpg.mvThemeCol_FrameBgHovered, (88, 90, 96, 235))

        with dpg.theme_component(dpg.mvSliderInt):
            dpg.add_theme_color(dpg.mvThemeCol_FrameBg, (72, 74, 78, 215))
            dpg.add_theme_color(dpg.mvThemeCol_FrameBgHovered, (88, 90, 96, 235))

    dpg.bind_theme(global_theme)


# ==============================================================================
#  MAIN UI BUILDER
# ==============================================================================

def build_ui():
    dpg.create_context()
    setup_reshade_theme()

    # Register dynamic texture simulating ReShade's resource_view -> ImTextureID
    with dpg.texture_registry():
        dpg.add_raw_texture(
            width=TEX_SIZE,
            height=TEX_SIZE,
            default_value=INITIAL_TEX_DATA.ravel(),
            format=dpg.mvFormat_Float_rgba,
            tag="tex_aperture_preview",
        )
        # The dust map, same mechanism: a float RGBA the generator rewrites in place.
        dpg.add_raw_texture(
            width=DUST_TEX,
            height=DUST_TEX,
            default_value=INITIAL_DUST_DATA.ravel(),
            format=dpg.mvFormat_Float_rgba,
            tag="tex_dirt_preview",
        )

    PANEL_W = 292

    with dpg.window(
        label="Phototools Helper",
        tag="win_phototools",
        width=PANEL_W,
        height=760,
        pos=(24, 20),
        no_collapse=False,
    ):
        # ----------------------------------------------------------------------
        # 1. MASTER CAMERA SETUP
        # ----------------------------------------------------------------------
        dpg.add_text("Camera Setup")
        dpg.add_combo(
            items=list(CAMERA_SETUPS.keys()),
            default_value="Custom",
            width=-1,
            tag="combo_setup",
            callback=on_setup_changed,
        )
        dpg.add_separator()

        # ----------------------------------------------------------------------
        # 2. CAMERA BODY (Metadata readout + Custom sliders when Custom)
        # ----------------------------------------------------------------------
        dpg.add_text("Camera body")
        dpg.add_combo(
            items=list(CAMERA_BODIES.keys()),
            default_value="Custom",
            width=-1,
            tag="combo_body",
            callback=on_body_changed,
        )
        dpg.add_text(
            CAMERA_BODIES["Custom"]["spec"],
            tag="txt_body_spec",
            color=(155, 165, 180, 255),
            wrap=PANEL_W - 24,
        )
        with dpg.group(tag="grp_body_custom", show=True):
            dpg.add_slider_int(
                label="Base ISO", tag="sld_iso", default_value=800,
                min_value=100, max_value=12800, width=155,
                callback=on_param_changed, user_data="iso"
            )
            dpg.add_combo(
                label="Gamut", tag="combo_gamut",
                items=["sRGB", "ARRI LogC", "Sony S-Gamut", "RED IPP2", "Cineon Film"],
                default_value="sRGB", width=155,
                callback=on_param_changed, user_data="gamut"
            )
            dpg.add_slider_float(
                label="Read Noise", tag="sld_noise", default_value=1.8,
                min_value=0.2, max_value=6.0, format="%.2f", width=155,
                callback=on_param_changed, user_data="read_noise"
            )
        dpg.add_separator()

        # ----------------------------------------------------------------------
        # 3. LENS & APERTURE (Shader-baked preview + aperture/psf toggle)
        # ----------------------------------------------------------------------
        dpg.add_text("Lens & aperture")
        dpg.add_combo(
            items=list(LENS_PRESETS.keys()),
            default_value="Custom",
            width=-1,
            tag="combo_lens",
            callback=on_lens_changed,
        )

        # Centered 140x140 aperture / PSF preview + bottom mode dropdown
        indent_px = (PANEL_W - 20 - TEX_SIZE) // 2
        with dpg.group(indent=indent_px):
            dpg.add_image("tex_aperture_preview", width=TEX_SIZE, height=TEX_SIZE)
            dpg.add_combo(
                items=["aperture", "psf"],
                default_value="aperture",
                width=TEX_SIZE,
                tag="combo_preview_mode",
                callback=on_preview_mode_changed,
            )
        dpg.add_text(
            "", tag="lbl_dds_lock", show=False,
            color=(230, 190, 95, 255)
        )

        with dpg.group(tag="grp_lens_custom", show=True):
            dpg.add_slider_float(
                label="Focal (mm)", tag="sld_focal", default_value=50.0,
                min_value=12.0, max_value=300.0, format="%.1f", width=155,
                callback=on_param_changed, user_data="focal"
            )
            dpg.add_slider_float(
                label="Aperture (f/)", tag="sld_fstop", default_value=2.0,
                min_value=0.95, max_value=22.0, format="%.2f", width=155,
                callback=on_param_changed, user_data="fstop"
            )
            dpg.add_slider_int(
                label="Blades", tag="sld_blades", default_value=7,
                min_value=3, max_value=16, width=155,
                callback=on_param_changed, user_data="blades"
            )
            dpg.add_slider_float(
                label="Curvature", tag="sld_curvature", default_value=0.0,
                min_value=-0.5, max_value=1.0, format="%.2f", width=155,
                callback=on_param_changed, user_data="curvature"
            )
            dpg.add_slider_float(
                label="Cat's Eye", tag="sld_catseye", default_value=0.15,
                min_value=0.0, max_value=1.0, format="%.2f", width=155,
                callback=on_param_changed, user_data="catseye"
            )
            dpg.add_slider_float(
                label="Distortion", tag="sld_distortion", default_value=-0.02,
                min_value=-0.25, max_value=0.25, format="%.3f", width=155,
                callback=on_param_changed, user_data="distortion"
            )
            dpg.add_slider_float(
                label="Chromatic Ab.", tag="sld_ca", default_value=0.25,
                min_value=0.0, max_value=1.0, format="%.2f", width=155,
                callback=on_param_changed, user_data="ca"
            )
            dpg.add_combo(
                label="Coating Era", tag="combo_coating",
                items=["Uncoated", "Single-Coated", "Multi-Coated"],
                default_value="Multi-Coated", width=155,
                callback=on_param_changed, user_data="coating"
            )
            dpg.add_checkbox(
                label="Use DDS Kernel Library (HC_FFTBloom)",
                tag="chk_uses_dds", default_value=False,
                callback=on_param_changed, user_data="uses_dds"
            )
        dpg.add_separator()

        # ----------------------------------------------------------------------
        # 4. SENSOR GATE (Vector DrawList Preview + Custom Dimensions)
        # ----------------------------------------------------------------------
        dpg.add_text("Sensor")
        dpg.add_combo(
            items=list(SENSOR_PRESETS.keys()),
            default_value="Custom",
            width=-1,
            tag="combo_sensor",
            callback=on_sensor_changed,
        )
        sensor_indent = (PANEL_W - 20 - 156) // 2
        with dpg.group(indent=sensor_indent):
            dpg.add_drawlist(width=156, height=108, tag="draw_sensor_gate")

        with dpg.group(tag="grp_sensor_custom", show=True):
            dpg.add_slider_float(
                label="Gate Width", tag="sld_sensor_w", default_value=35.0,
                min_value=6.0, max_value=65.0, format="%.1f mm", width=155,
                callback=on_param_changed, user_data="sensor_w"
            )
            dpg.add_slider_float(
                label="Gate Height", tag="sld_sensor_h", default_value=12.0,
                min_value=6.0, max_value=50.0, format="%.1f mm", width=155,
                callback=on_param_changed, user_data="sensor_h"
            )
        dpg.add_separator()

        # ----------------------------------------------------------------------
        # 5. MASTERING (Movie LUT selector + pre-balancing + amount only)
        # ----------------------------------------------------------------------
        dpg.add_text("Mastering")
        dpg.add_combo(
            items=MASTERING_LUTS,
            default_value="None",
            width=-1,
            tag="combo_lut",
            callback=on_param_changed,
            user_data="lut",
        )
        with dpg.group(horizontal=True):
            dpg.add_text("pre-balancing")
            dpg.add_slider_float(
                tag="sld_pre_bal", default_value=0.50,
                min_value=0.0, max_value=1.0, format="%.2f", width=155,
                callback=on_param_changed, user_data="pre_balancing"
            )
        with dpg.group(horizontal=True):
            dpg.add_text("amount       ")
            dpg.add_slider_float(
                tag="sld_amount", default_value=0.50,
                min_value=0.0, max_value=1.0, format="%.2f", width=155,
                callback=on_param_changed, user_data="amount"
            )

        # ----------------------------------------------------------------------
        # 6. COLLAPSIBLE EXTRAS & ADVANCED SETTINGS (Matches sketch bottom)
        # ----------------------------------------------------------------------
        # ----------------------------------------------------------------------
        # 6a. LENS FILTERS (the glass in front of the lens: HC_LensFilters)
        # ----------------------------------------------------------------------
        with dpg.collapsing_header(label="Lens Filters", default_open=False):
            dpg.add_combo(
                label="Front Filter", tag="combo_filter",
                items=["None", "Black Pro-Mist 1/4", "Black Pro-Mist 1/2", "Glimmerglass", "Blue Streak"],
                default_value="None", width=155,
                callback=on_param_changed, user_data="filter_type"
            )
            dpg.add_slider_float(
                label="Filter Strength", tag="sld_filter_strength", default_value=0.0,
                min_value=0.0, max_value=1.0, format="%.2f", width=155,
                callback=on_param_changed, user_data="filter_strength"
            )
            dpg.add_text("", tag="txt_filter_status", color=(165, 175, 190, 255), wrap=PANEL_W - 24)

        # ----------------------------------------------------------------------
        # 6b. LENS DIRT (generated in the panel, ported from _dev/tools/make_dust.py)
        # ----------------------------------------------------------------------
        with dpg.collapsing_header(label="Lens Dirt", default_open=False):
            dpg.add_slider_float(
                label="Dust Amount", tag="sld_dirt_amount", default_value=0.0,
                min_value=0.0, max_value=1.0, format="%.2f", width=155,
                callback=on_param_changed, user_data="dirt_amount"
            )
            dpg.add_combo(
                label="Dust Map", tag="combo_dirt_source",
                items=DUST_SOURCES, default_value=DUST_SOURCES[0], width=155,
                callback=on_param_changed, user_data="dirt_source"
            )

            # The map itself: bright is a clean lens, dark is dirt, and the edges tile - which is what the
            # shader's WRAP sampling depends on.
            dirt_indent = (PANEL_W - 20 - DUST_TEX) // 2
            with dpg.group(indent=dirt_indent):
                dpg.add_image("tex_dirt_preview", width=DUST_TEX, height=DUST_TEX)

            with dpg.group(horizontal=True):
                dpg.add_input_int(
                    label="Seed", tag="inp_dirt_seed", default_value=7, width=95, step=1,
                    callback=on_param_changed, user_data="dirt_seed"
                )
                dpg.add_button(label="Roll", width=46, callback=on_roll_dirt_seed)
            dpg.add_combo(
                label="Map Size", tag="combo_dirt_size", items=["128", "256", "512"],
                default_value="256", width=95, callback=on_dirt_size_changed
            )
            dpg.add_slider_float(
                label="Density", tag="sld_dirt_density", default_value=1.0,
                min_value=0.1, max_value=2.0, format="%.2f", width=155,
                callback=on_param_changed, user_data="dirt_density"
            )
            with dpg.group(horizontal=True):
                dpg.add_button(label="Generate", width=95, callback=on_generate_dirt)
                dpg.add_button(label="Export PNG", width=95, callback=on_export_dirt)
            dpg.add_text("", tag="txt_dirt_status", color=(130, 215, 150, 255), wrap=PANEL_W - 24)
            dpg.add_text("", tag="txt_dirt_note", color=(165, 175, 190, 255), wrap=PANEL_W - 24)

        with dpg.collapsing_header(label="User Preset Export (.ini)", default_open=False):
            dpg.add_input_text(
                tag="inp_preset_name", default_value="My_Vintage_Rig",
                hint="Preset name", width=-1
            )
            dpg.add_button(
                label="Save Standalone ReShade .ini Preset",
                width=-1, callback=on_export_ini_preset
            )
            dpg.add_text("", tag="txt_export_status", color=(130, 215, 150, 255), wrap=PANEL_W - 24)

        with dpg.collapsing_header(label="Advanced settings", default_open=False):
            dpg.add_checkbox(
                label="Enable ADDON=1 Preprocessor Macro",
                default_value=True,
                callback=on_param_changed, user_data="addon_macro"
            )
            dpg.add_button(
                label="Apply & Recompile Shaders",
                width=-1, callback=on_apply_preprocessor
            )
            dpg.add_text("", tag="txt_preproc_status", color=(130, 215, 150, 255), wrap=PANEL_W - 24)

            dpg.add_separator()
            dpg.add_checkbox(
                label="Auto-disable unused HC_* effects",
                default_value=True,
                callback=on_param_changed, user_data="auto_disable_unused"
            )
            dpg.add_text(
                "", tag="txt_auto_status",
                color=(165, 175, 190, 255), wrap=PANEL_W - 24
            )
            dpg.add_checkbox(
                label="Experimental: Screen-Space Volumetric Fog",
                default_value=False,
                callback=on_param_changed, user_data="experimental_volumetric"
            )

    # Initial draw of procedural aperture + sensor gate
    sync_ui_from_state()


def main():
    """Build the panel and run it. Construction is separate so it can be exercised without a display."""
    build_ui()

    dpg.create_viewport(
        title="ReShade Phototools Helper - DearPyGui Mockup",
        width=360,
        height=820,
        clear_color=(45, 52, 54, 255),
    )
    dpg.setup_dearpygui()
    dpg.show_viewport()
    dpg.start_dearpygui()
    dpg.destroy_context()


if __name__ == "__main__":
    main()
    build_ui()