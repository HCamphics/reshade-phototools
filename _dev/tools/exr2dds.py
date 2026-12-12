#!/usr/bin/env python3
"""
exr2dds.py — convert any image into a ReShade-loadable 8-bit BGRA DDS kernel
for the FFT convolution bloom.

ReShade FX cannot load .exr, and its DDS loader (stb_image_dds) has no float or
DX10 formats, so kernels are stored 8-bit BGRA with A8R8G8B8 masks: max-normalised
and gamma-encoded (1/2.2) here, decoded with pow(2.2) in the shader. The global
scale is irrelevant because the kernel is energy-normalised on the GPU.

The FFT kernel must be a power-of-two square, so non-square/odd images are padded
to square and resampled with LANCZOS.

Colour is preserved by default — chromatic PSFs (coloured diffraction) are data,
not noise. Use --luma only when you deliberately want an achromatic kernel.

    # single file, colour preserved, hotspot centred
    python3 exr2dds.py "pxlbloom3 copy.exr" -o UE_BloomKernel.dds --size 512 --recenter

    # whole folder -> <folder>/dds/*.dds
    python3 exr2dds.py ~/Desktop/Kernels --size 512 --recenter

    # deliberately achromatic
    python3 exr2dds.py in.exr --luma

Backends: .exr via OpenEXR v3 (fallback imageio), everything else via Pillow.
numpy + Pillow required; OpenEXR only for .exr inputs.
"""

import argparse
import struct
import sys
from pathlib import Path

import numpy as np
from PIL import Image

DDS_MAGIC = b"DDS "
DDSD_CAPS, DDSD_HEIGHT, DDSD_WIDTH, DDSD_PITCH, DDSD_PIXELFORMAT = 0x1, 0x2, 0x4, 0x8, 0x1000
DDPF_FOURCC = 0x4
DDPF_RGB = 0x40
DDPF_ALPHAPIXELS = 0x1
DDSCAPS_TEXTURE = 0x1000
DXGI_FORMAT_R16G16B16A16_FLOAT = 10
D3D10_RESOURCE_DIMENSION_TEXTURE2D = 3


def read_exr_imageio(path):
    import imageio.v2 as imageio
    arr = np.asarray(imageio.imread(str(path)))
    if arr.dtype != np.float32:
        raise RuntimeError("imageio returned non-float data")
    if arr.ndim == 2:
        arr = np.dstack([arr, arr, arr])
    return arr[..., :4].astype(np.float32)


def read_exr(path):
    """OpenEXR via the v3 API; handles one packed 'RGB' image or separate R/G/B channels."""
    import OpenEXR
    f = OpenEXR.File(str(path))
    part = f.parts[0] if hasattr(f, "parts") else f
    chans = part.channels
    if "RGB" in chans:
        arr = np.asarray(chans["RGB"].pixels).astype(np.float32)
    elif "RGBA" in chans:
        arr = np.asarray(chans["RGBA"].pixels).astype(np.float32)
    else:
        names = list(chans.keys())

        def get(*cands):
            for c in cands:
                if c in chans:
                    a = np.asarray(chans[c].pixels).astype(np.float32)
                    return a[..., 0] if a.ndim == 3 else a
            return None

        r, g, b = get("R", "r"), get("G", "g"), get("B", "b")
        y = get("Y", "y")
        if r is None:
            r = g = b = y if y is not None else np.asarray(chans[names[0]].pixels,
                                                            dtype=np.float32)
            if r.ndim == 3:
                r = g = b = r[..., 0]
        if g is None:
            g = r
        if b is None:
            b = r
        arr = np.dstack([r, g, b])
    if arr.ndim == 2:
        arr = np.dstack([arr, arr, arr])
    return arr


def read_bitmap(path):
    """PNG/JPG/TGA/BMP/... via Pillow. Returns float RGBA in 0..1 (alpha filled if absent)."""
    im = Image.open(str(path))
    if im.mode in ("P", "PA", "CMYK", "1"):
        im = im.convert("RGBA")
    im.load()
    a = np.asarray(im)
    if a.dtype == np.uint16:
        a = a.astype(np.float32) / 65535.0
    elif a.dtype == np.uint8:
        a = a.astype(np.float32) / 255.0
    elif np.issubdtype(a.dtype, np.floating):
        a = a.astype(np.float32)
    else:                                                    # 32-bit int or palette indices
        a = a.astype(np.float32)
        if a.max() > 1.5:
            a /= max(float(a.max()), 1.0)
    if a.ndim == 2:
        a = np.dstack([a, a, a])
    if a.shape[2] == 1:
        a = np.dstack([a[..., 0]] * 3)
    if a.shape[2] == 3:
        a = np.dstack([a, np.ones(a.shape[:2], dtype=a.dtype)])
    return a[..., :4]


IMAGE_EXTS = {".exr", ".png", ".jpg", ".jpeg", ".tga", ".bmp", ".tif", ".tiff", ".hdr", ".dds"}


def read_image(path):
    """Any supported image -> float32 HxWx4 (RGBA), linear-ish 0..1 (HDR can exceed 1)."""
    p = Path(path)
    errors = []
    if p.suffix.lower() == ".exr":
        for fn in (read_exr, read_exr_imageio):
            try:
                arr = fn(p)
                if arr.shape[2] == 3:
                    arr = np.dstack([arr, np.ones(arr.shape[:2], dtype=np.float32)])
                print(f"backend: {fn.__name__}  size={arr.shape[1]}x{arr.shape[0]}")
                return arr.astype(np.float32)
            except Exception as e:                           # noqa: BLE001
                errors.append(f"  {fn.__name__}: {e}")
        raise SystemExit(f"could not read EXR {p}:\n" + "\n".join(errors))
    try:
        arr = read_bitmap(p)
        print(f"backend: Pillow  mode={Image.open(str(p)).mode}  size={arr.shape[1]}x{arr.shape[0]}")
        return arr
    except Exception as e:                                   # noqa: BLE001
        raise SystemExit(f"could not read image {p}: {e}")


def recenter(rgb, alpha=None):
    """Roll the image so the bright core's centroid sits at the centre (WRAP-safe).

    Uses the centroid of the pixels above half the peak rather than argmax: aperture
    kernels have a flat-topped core, where a single brightest pixel is arbitrary.
    """
    lum = 0.2126 * rgb[..., 0] + 0.7152 * rgb[..., 1] + 0.0722 * rgb[..., 2]
    h, w = lum.shape
    peak = float(lum.max())
    mask = lum >= 0.5 * peak
    if mask.sum() >= 4:
        ys, xs = np.nonzero(mask)
        cy, cx = float(ys.mean()), float(xs.mean())
    else:
        cy, cx = np.unravel_index(int(np.argmax(lum)), lum.shape)
        cy, cx = float(cy), float(cx)
    dy = int(round(h * 0.5 - cy))
    dx = int(round(w * 0.5 - cx))
    if dy == 0 and dx == 0:
        return rgb, alpha, (0, 0)
    rgb = np.roll(np.roll(rgb, dy, axis=0), dx, axis=1)
    if alpha is not None:
        alpha = np.roll(np.roll(alpha, dy, axis=0), dx, axis=1)
    return rgb, alpha, (dx, dy)



def resize_area(img, size):
    """Resample to size x size with LANCZOS on float32, clamp negative ringing."""
    out = np.empty((size, size, 3), dtype=np.float32)
    for c in range(3):
        ch = Image.fromarray(img[..., c].astype(np.float32), mode="F")
        out[..., c] = np.asarray(ch.resize((size, size), Image.LANCZOS), dtype=np.float32)
    return np.clip(out, 0.0, None)


def to_square(img):
    h, w = img.shape[:2]
    if h == w:
        return img
    s = max(h, w)
    pad = np.zeros((s, s, 3), dtype=np.float32)
    y0, x0 = (s - h) // 2, (s - w) // 2
    pad[y0:y0 + h, x0:x0 + w] = img
    return pad

def write_dds_bgra8(path, rgb):
    """Legacy 32-bit DDS (A8R8G8B8 masks). ReShade's stb_image_dds byte-swaps, so store BGRA.

    Values are max-normalised and gamma-encoded (1/2.2) so 8 bits keep highlight detail;
    the shader decodes with pow(2.2) and the kernel is energy-normalised anyway, so the
    global scale is irrelevant.
    """
    h, w = rgb.shape[:2]
    peak = float(rgb.max())
    norm = rgb / peak if peak > 1e-9 else rgb
    enc = np.clip(np.power(np.clip(norm, 0.0, 1.0), 1.0 / 2.2) * 255.0 + 0.5, 0, 255).astype(np.uint8)

    bgra = np.empty((h, w, 4), dtype=np.uint8)
    bgra[..., 0] = enc[..., 2]
    bgra[..., 1] = enc[..., 1]
    bgra[..., 2] = enc[..., 0]
    bgra[..., 3] = 255
    data = np.ascontiguousarray(bgra).tobytes()
    pitch = w * 4

    header = bytearray()
    header += struct.pack("<I", 124)
    header += struct.pack("<I", DDSD_CAPS | DDSD_HEIGHT | DDSD_WIDTH | DDSD_PITCH | DDSD_PIXELFORMAT)
    header += struct.pack("<I", h)
    header += struct.pack("<I", w)
    header += struct.pack("<I", pitch)
    header += struct.pack("<I", 0)                                   # depth
    header += struct.pack("<I", 1)                                   # mip count
    header += b"\x00" * (4 * 11)                                     # reserved
    header += struct.pack("<I", 32)                                  # pf size
    header += struct.pack("<I", DDPF_RGB | DDPF_ALPHAPIXELS)
    header += struct.pack("<I", 0)                                   # fourCC
    header += struct.pack("<I", 32)                                  # bit count
    header += struct.pack("<I", 0x00FF0000)                          # R mask
    header += struct.pack("<I", 0x0000FF00)                          # G mask
    header += struct.pack("<I", 0x000000FF)                          # B mask
    header += struct.pack("<I", 0xFF000000)                          # A mask
    header += struct.pack("<I", DDSCAPS_TEXTURE)
    header += struct.pack("<I", 0) * 4

    Path(path).write_bytes(DDS_MAGIC + bytes(header) + data)
    return len(data) + 128, peak


def verify_dds(path):
    raw = Path(path).read_bytes()
    assert raw[:4] == DDS_MAGIC, "bad magic"
    (hdr_size,) = struct.unpack_from("<I", raw, 4)
    (flags,) = struct.unpack_from("<I", raw, 8)
    (height, width, pitch) = struct.unpack_from("<III", raw, 12)
    (pf_size,) = struct.unpack_from("<I", raw, 76)
    (pf_flags,) = struct.unpack_from("<I", raw, 80)
    (bitcount,) = struct.unpack_from("<I", raw, 88)
    masks = struct.unpack_from("<IIII", raw, 92)
    (caps,) = struct.unpack_from("<I", raw, 108)
    expected = 128 + width * height * 4
    ok = (hdr_size == 124 and pf_size == 32 and bitcount == 32
          and (pf_flags & DDPF_RGB) and (pf_flags & DDPF_ALPHAPIXELS)
          and masks == (0x00FF0000, 0x0000FF00, 0x000000FF, 0xFF000000)
          and (caps & DDSCAPS_TEXTURE) and len(raw) == expected)
    print(f"verify: {width}x{height} pitch={pitch} bits={bitcount} masks={[hex(m) for m in masks]} "
          f"bytes={len(raw)} (expected {expected}) -> {'OK' if ok else 'MISMATCH'}")
    if not ok:
        raise SystemExit("DDS self-check failed")


def prepare(arr, args):
    """RGBA float -> (RGB float, notes list). Applies alpha/invert/gamma/luma/recenter."""
    rgb = np.array(arr[..., :3], dtype=np.float32, copy=True)
    alpha = np.array(arr[..., 3], dtype=np.float32, copy=True)
    notes = []

    if args.alpha == "mask" and alpha.min() < 0.999:
        rgb *= alpha[..., None]
        notes.append(f"alpha-masked (mean {alpha.mean():.3f})")

    if args.invert:
        rgb = np.clip(1.0 - rgb / max(float(rgb.max()), 1e-6), 0.0, None)
        notes.append("inverted")

    if args.gamma != 1.0:
        rgb = np.power(np.clip(rgb, 0.0, None), args.gamma)
        notes.append(f"gamma {args.gamma}")

    if args.luma:
        y = 0.2126 * rgb[..., 0] + 0.7152 * rgb[..., 1] + 0.0722 * rgb[..., 2]
        rgb = np.dstack([y, y, y])
        notes.append("luma")

    if args.recenter:
        rgb, _, (dx, dy) = recenter(rgb)
        if dx or dy:
            notes.append(f"recentred dx={dx} dy={dy}")

    return rgb, notes


def convert_one(src, dst, args):
    print(f"== {Path(src).name}")
    arr = read_image(src)
    rgb, notes = prepare(arr, args)

    img = to_square(rgb)
    img = resize_area(img, args.size)
    if args.flip_y:
        img = img[::-1, :, :]

    if args.recenter:
        # A second, lossless roll at output resolution kills the sub-pixel error that
        # LANCZOS leaves behind after the first (pre-resize) recentre.
        img, _, (dx2, dy2) = recenter(img)
        if dx2 or dy2:
            notes.append(f"refined dx={dx2} dy={dy2}")

    if args.normalize:
        s = float(img.sum())
        if s > 1e-9:
            img = img / s
            notes.append(f"normalised (sum {s:.4g})")
        else:
            notes.append("normalise skipped (sum~0)")

    rgb = np.clip(img, 0.0, 65504.0)
    size, peak = write_dds_bgra8(dst, rgb)
    verify_dds(dst)

    lum = 0.2126 * rgb[..., 0] + 0.7152 * rgb[..., 1] + 0.0722 * rgb[..., 2]
    h, w = lum.shape
    mask = lum >= 0.5 * float(lum.max())
    if mask.sum() >= 4:
        ys, xs = np.nonzero(mask)
        cxn, cyn = float(xs.mean()) / (w - 1), float(ys.mean()) / (h - 1)
    else:
        cxn = cyn = float("nan")
    py, px = np.unravel_index(int(np.argmax(lum)), lum.shape)
    print(f"   -> {dst}  {size} B  peak {peak:.4f}  mean {rgb.mean():.6f}"
          f"  core-centroid ({cxn:.3f},{cyn:.3f})  peak@({px / (w - 1):.3f},{py / (h - 1):.3f})"
          + ("  [" + ", ".join(notes) + "]" if notes else ""))
    if cxn == cxn and (abs(cxn - 0.5) > 0.01 or abs(cyn - 0.5) > 0.01):
        print(f"      !! core is {abs(cxn - 0.5) * 100:.1f}%/{abs(cyn - 0.5) * 100:.1f}% off-centre "
              f"— try --recenter or adjust Kernel Center UV in-game")


def main():
    ap = argparse.ArgumentParser(
        description="Any image (EXR/PNG/JPG/TGA/BMP) -> 8-bit BGRA DDS for the ReShade FFT bloom kernel")
    ap.add_argument("input", nargs="+", help="image file(s) or directory(ies)")
    ap.add_argument("-o", "--output", default=None,
                    help="output .dds (single input) — default next to the input")
    ap.add_argument("--outdir", default=None, help="output directory (batch mode)")
    ap.add_argument("--size", type=int, default=512, help="output size (power of two)")
    ap.add_argument("--normalize", action="store_true", help="scale so the RGB sum is 1")
    ap.add_argument("--flip-y", action="store_true", help="flip vertically before writing")
    ap.add_argument("--gamma", type=float, default=1.0, help="pow(rgb, gamma) before resampling")
    ap.add_argument("--luma", action="store_true",
                    help="collapse RGB to Rec.709 luminance (achromatic kernel; removes the "
                         "warm cast of chromatic PSFs such as pxlbloom3)")
    ap.add_argument("--invert", action="store_true",
                    help="invert the image (for masks stored as white-background/black-shape)")
    ap.add_argument("--recenter", action="store_true",
                    help="roll the image so its brightest pixel sits exactly at the centre")
    ap.add_argument("--alpha", choices=("ignore", "mask"), default="ignore",
                    help="how to treat the alpha channel of RGBA images (default: ignore)")
    args = ap.parse_args()

    if args.size & (args.size - 1) or args.size < 64:
        raise SystemExit("--size must be a power of two >= 64")

    # Expand inputs: directories walk their images, files are taken as-is.
    jobs = []
    dir_input = None
    for item in args.input:
        p = Path(item)
        if p.is_dir():
            dir_input = p
            found = sorted(q for q in p.iterdir()
                           if q.suffix.lower() in IMAGE_EXTS and q.suffix.lower() != ".dds")
            if not found:
                print(f"(no images in {p})")
            jobs.extend(found)
        elif p.is_file():
            jobs.append(p)
        else:
            raise SystemExit(f"not found: {item}")

    if not jobs:
        raise SystemExit("nothing to convert")

    if args.outdir is not None:
        outdir = Path(args.outdir)
        outdir.mkdir(parents=True, exist_ok=True)
    elif dir_input is not None:
        outdir = dir_input / "dds"
        outdir.mkdir(parents=True, exist_ok=True)
    else:
        outdir = None

    ok = 0
    used = set()
    for src in jobs:
        if args.output and len(jobs) == 1:
            dst = Path(args.output)
        elif outdir is not None:
            dst = outdir / (src.stem + ".dds")
        else:
            dst = src.with_suffix(".dds")
        # kernel.exr + kernel.png must not silently overwrite each other
        if dst in used:
            dst = dst.with_name(f"{src.stem}_{src.suffix.lstrip('.').lower()}.dds")
        used.add(dst)
        try:
            convert_one(src, dst, args)
            ok += 1
        except SystemExit as e:
            print(f"   !! {src}: {e}")
        except Exception as e:                               # noqa: BLE001
            print(f"   !! {src}: {type(e).__name__}: {e}")

    print(f"\nconverted {ok}/{len(jobs)}"
          + (f" -> {outdir}" if outdir is not None else ""))
    return 0 if ok == len(jobs) else 1


if __name__ == "__main__":
    sys.exit(main())


