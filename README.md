# ReShade phototools

Shaders for in-game photography that are mostly physically based. Artistic control is also important to me as much as realism is, but you can ignore artistic options have a (hopefully) entirely physically based camera effect emulation suite. 

planned/future ideas of mine: Lens and camera presets are in now, published by `HC_CameraLink.fx` (an addon is still the only way to *author* presets without editing shader source, and the only way to move another effect's sliders). Ways of finding which specific camera settings games use (not sure how i would even go about doing this, will research?). HDR pipeline (not sure if this will even work due to hdr kinda having weird stuff when it comes to image effects and has to wait for me to get an hdr monitor). Volumetric fog shader, i think this is a big one which will take alot of work to do, but i have ideas on implementation. Possible film/digital camera color and grain emulation, not sure if ill do this since there's existing shaders that do this pretty well, probably only if i want to model specific hardware outside the bounds of those. Possible image mastering/grading shader, not exactly fitting with the camera emulation theme, but its the next logical step.

<!-- TODO: screenshots -->

## Effects

| shader | what it is | needs |
|---|---|---|
| `HC_CameraLink.fx` | the camera and the lens for the other effects | compute shaders |
| `HC_FFTBloom_Aperture.fx` | Physically based FFT bloom  | compute shaders |
| `HC_FFTBloom.fx` | the same bloom with its PSF read from a DDS kernel | compute shaders, `Textures/Kernels` |
| `HC_DoF.fx` | scatter-as-gather physically based depth of field | compute shaders, game depth buffer |
| `HC_LensVignette.fx` | physically accurate vignette | compute shaders |
| `HC_ChromaticAberration.fx` | physically accurate chromatic aberration | compute shaders, game depth buffer for the LoCA modes |
| `HC_LensFlare.fx` | physically accurate lens flare | compute shaders|
| `HC_DigitalSensor.fx` | a digital sensor: its CFA and noise, plus the body's gamut matrix and tone | compute shaders |
| `HC_Halation.fx` | light reflecting off the backing: a wide red-orange halo around highlights | compute shaders |

Everything is driven by `HC_CameraLink.fx`

## HC Camera Link — read this first

**`HC_CameraLink.fx` is not optional.** It is the only shader that holds the camera and lens information. The other effects no
longer have those controls. If its technique is off, or the file is not installed,
every effect falls back to a fixed 50 mm f/2.8 with six straight blades, and every HC effect paints
`Textures/RequirementWarning.png` over the frame at 75% opacity, stretched to fill it, until the link reports
in.

- **Put `HC Camera Link` above the other HC effects.** 
- **`Lens Preset` overrides the sliders.** 
- Eight lens presets ride on top of that: Helios 44-2, Summilux-M 35, Noct-Nikkor 58, Planar 50,
  RF 50/1.2L, RF 85/1.2, a Cooke Triplet and a wide zoom, each with its own exit pupil, blade count,
  apodization and cat's eye.
- **Lens Dirt lives there too.** Dust is part of the pupil, so the same specks dim the bloom's glow, the bokeh and the flare's ghosts together. `Dust Scatter` stays in the bloom, because it re-scatters the blocked light rather than shaping the pupil.
- `HC_DigitalSensor.fx` carries twelve bodies: ARRI, Canon C300 III, Sony Venice, Panasonic S1H, RED,
  BMD URSA 12K (RGBW array), Hasselblad X2D, Fujifilm X-H2S (X-Trans), Sigma Foveon, Digital Bolex D16
  and a Sony VX1000 (3-CCD), plus a neutral control.

## Requirements

- ReShade 6.8 or newer.
- Any API with compute shader support: D3D11, D3D12, Vulkan, OpenGL 4.3+.

## Install

1. Merge `reshade-shaders/` into `<game>/reshade-shaders/`.
2. Enable `HC Camera Link` before the other HC effects. Its technique writes the camera state every frame,
   so a reader above it in the list sees the previous frame's lens - correct, but one frame late.

## Changes worth knowing

- `HC_CameraEmulation.fx` became `HC_DigitalSensor.fx` (technique `HC Digital Sensor`), and its profile header
  became `HC_SensorProfiles.fxh`. If a preset references the old technique, reselect the effect.
- Two defaults changed, both to match their own tooltips: the chromatic aberration's `Lateral CA` went 0.6 to
  0.5 px, and the depth of field's `Taps` went 48 to 64. Existing presets keep whatever they stored.
- `HC_LensFlare.fx`'s streak length and ghost spacing now follow the aperture from `HC Camera Link`, referenced to
  f/2.8 so an unlinked or stock lens renders as before.

## License

[CC BY-NC 4.0](https://creativecommons.org/licenses/by-nc/4.0/) - free to use, modify and share
for non-commercial purposes, with credit and a link back. See `LICENSE`. Developed with AI
assistance. Human-authored contributions: the design, control set, kernel set, tuning, testing,
and all modifications to generated code.

## Credits

Every reference this project used is listed in [CREDITS.md](CREDITS.md).
