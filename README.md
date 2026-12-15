# ReShade phototools

Shaders for in-game photography that are mostly physically based. Artistic control matters to me as much as
realism does, but if you want to ignore the artistic options there is an entirely physically based camera-effect
emulation suite underneath them.

This is also pretty much a full digital camera emulation stack now.

**Updating?** Read [CHANGELOG.md](CHANGELOG.md) first - defaults move between versions, and a saved preset
will look different even when no control was renamed.

## Disclaimer

This is made with AI - vibecoded, slop, whatever you want to call it. I am not a graphics programmer. I have only experience programming in Python, and as such I don't have the expertise required to make this myself. AI is not a
replacement for that expertise, but it's the only crutch I have to make what I want to create.

I love photography and video games, I love knowing how to make pretty visuals, and I love knowing how real-life
physics works. I've done research, watched countless videos, and experimented with my own cameras. I make this
repo as truly an expression of my passion. I know it can be discouraging for shader developers to see this,
but they are the real heroes in my opinion. I would be nowhere if it weren't for their own passion for photography
and graphics.

I don't have a page for donations and don't plan to, I don't think I'm worthy of it. If you'd like to support
shader development, please do it through the donation pages of some amazing shader developers:

- <https://www.patreon.com/mcflypg/>
- <https://www.patreon.com/Zenteon>
- <https://www.patreon.com/TreyM/>
- <https://ko-fi.com/alucarddh>
- <https://buymeacoffee.com/blueskydefender>
- <https://buymeacoffee.com/papadanku>

Their work is truly amazing and a major inspiration for this repo. Although some of my shaders do the same things
theirs do, they are not replacements for what they have made: there is so much tuning and research gone into them,
and I couldn't replicate it if I tried. Marty's DoF is incredibly beautiful, TreyM's FILMDECK is super well made
and accurate, Zenteon has amazing optimization. They all deserve to be recognized. I mean all of this with the
kindest of regards to them.

## Planned

- **HDR.** The colour maths reads `BUFFER_COLOR_SPACE` everywhere, so an sRGB, scRGB, HDR10 or HLG buffer is each
  handled in its own encoding. One gap remains: Rec.2020 primaries are still fed through Rec.709 matrices under
  PQ. It wants tuning on an actual HDR display, which needs the hardware first.
- **A finished add-on helper.** `addon/` exists and drives a set of lens controls; user-made lens presets are still
  to do.

<!-- TODO: screenshots -->

## Effects

| shader | what it is | needs |
|---|---|---|
| `HC_CameraLink.fx` | the lens every other effect reads: focal length, aperture, blades, pupil shape, sensor gate, and the dust baked into it | compute shaders |
| `HC_LensFilters.fx` | ND filters that darken and cast, and diffusion filters that spread highlights into the shadows | compute shaders |
| `HC_FFTBloom_Aperture.fx` | glow and starbursts, generated from the actual iris shape | compute shaders |
| `HC_FFTBloom.fx` | the same glow, from a pre-made shape in `Textures/Kernels` | compute shaders, `Textures/Kernels` |
| `HC_DoF.fx` | blur by distance, with autofocus and the aperture's own bokeh | compute shaders, game depth buffer |
| `HC_LensVignette.fx` | corner falloff: the cosine law, the barrel cutting light wide open, and cat's-eye clipping | compute shaders |
| `HC_ChromaticAberration.fx` | fringing toward the corners, plus the purple-green split blur cannot make | game depth buffer for the longitudinal modes |
| `HC_LensFlare.fx` | anamorphic streaks and ghost reflections, shaped by the same aperture | compute shaders |
| `HC_DigitalSensor.fx` | a camera body: resolution, grain, fixed-pattern noise, clipping, color and tone | compute shaders |
| `HC_LensCoating.fx` | haze and color cast from the coatings on the glass | compute shaders |
| `HC_LensDistortion.fx` | barrel, pincushion and mustache distortion, plus anamorphic stretch | pixel shader only |
| `HC_Motion.fx` | the one-frame motion field for the shutter: a 5-level matcher (ternary Census at L4..L1 with log-depth relief, ZMSAD plus blue-noise-rotated 4x4 L0 Sophia solver at L0), checkerboard propagation, error-guided filters and a confidence-weighted soft median, then a depth/normal-guided full-res upsample published with the stamp; debug views compile with `HC_MOTION_DEBUG=1`; enable above HC Shutter | compute shaders + one full-res pixel pass, one frame of motion history, current+previous quarter-res log2 depth, scene-cut mean, full-res flow target |
| `HC_Shutter.fx` | shutter-angle motion blur and rolling-shutter skew from HC Motion's field, AC/PWM flicker banding and EFCS shading | pixel shader; needs HC Motion above it for blur and skew |
| `HC_Mastering.fx` | white balance, exposure, tone, color and dither, baked to a table | compute shaders |
| `HC_AutoExposure.fx` | exposure that follows the scene, meters like the chosen body, and protects highlights | compute shaders, `Textures/BlueNoiseHC512.png` |
| `HC_Scopes.fx` | display-referred scopes and assists: wave parade, vectorscope, RGB histogram, false color (ARRI IRE, EL Zone, V-Log IRE, HDR Nits), zebra and peaking; HDR Nits and Use HDR Zebra use BT.2408 nit anchors | compute shaders |

Everything is driven by `HC_CameraLink.fx`.

Every camera figure in the pack - colour primaries, photosite counts, gate sizes and pixel pitches, read noise and
full well, fixed-pattern magnitudes, the delivered format - lives in one database, and a script renders that into the
sensor's shader header; nothing about a body is typed into a shader by hand. That database, the script and the checks
run on it are on the **`dev` branch**, so this branch is only what you install. It records which figures are measured,
which are derived from published data and which are class priors.

Two controls are worth knowing about because they are off until you ask: `Dust Scatter` in the bloom turns the
light that lens dirt blocks into a halo (and `Dust Size` says how coarse the dust is), and `Stack Frames` in
the sensor averages exposures the way a phone's night mode does.

The sensor also renders at its own resolution rather than the frame's. Each body carries its photosite count, so
1080p behind a VX1000 holds 854 x 480 of detail rebuilt to the frame - coarse grain and edge halos one photosite
wide - while 1080p behind a Hasselblad throws nothing away. `Sensor Megapixels` overrides the count if you want to
try a sensor the list does not have.

Colour resolution is the format's, separately. A DV camcorder keeps one colour sample per four luma samples (4:1:1),
so colour bleeds sideways while brightness stays as sharp as its detail circuit left it - the reason DV footage reads
soft in colour and crisp in edges rather than noisy. The C300's 8-bit MPEG-2 is 4:2:2; every other body keeps full
colour, and raw formats change nothing at all.

## HC Camera Link - read this first

**`HC_CameraLink.fx` is not optional.** It is the only shader that holds the camera and lens information. The
other effects no longer have those controls.

- **Put `HC Camera Link` above the other HC effects.**
- **`Camera Model` carries the whole camera.** Pick a body and it brings its colour, its tone, its sensor figures
  and the glass that body is sold with - one control, not a body combo in one shader and a lens combo in another.
  Manual leaves everything to the sliders below it, and naming a body in HC Digital Sensor's own combo overrides it
  for that shader.
- **`Lens Preset` overrides the glass.** *From Camera* is the bundled lens; pick one of the named lenses and that
  glass goes on this body, which is what an interchangeable-lens camera is. Manual gives you the lens sliders.
  The twelve lenses include the fixed ones the bodies are bolted to: `Phone 7.1` for the Pixel (its real 7.1 mm
  f/1.68 optic, with no iris), `Camcorder 5.9` for the VX1000's 10x zoom, and `Cine 32` for the cinema bodies, so
  a phone is not wearing a full-frame prime.
- **`Camera Preset` in HC Digital Sensor overrides the camera model.** It defaults to *From Camera Link*, so a
  suite that never touches it still has one control owning the whole camera - and if you do pick a body there, that
  body wins over the link. *Manual* is the sliders, with no body at all.
- **`Sensor Gate` in the link is the size of the sensor**, and by default it is *From Sensor Body*: the gate comes
  from the body the camera model selects, so a Super35 camera crops and falls off like one without you matching two
  controls by hand. Pick one of the fixed sizes to override it. The sensor itself takes nothing from that rectangle -
  it counts photosites from the body's own `HC_CAM_MP` row - so the lens geometry and the pixel grid cannot disagree.
- **The panel carries the recommended order.**

Three things keep a slider alive next to a preset, because a preset is a camera and a slider is a decision about
the shot: `Follow Lens Preset` in the chromatic aberration, `Coating Era` in the lens coating (*From Lens Preset*),
and `Anamorphic` and `Longitudinal CA` in the depth of field. With the lens preset on Manual - which is what
Neutral bundles - or with no link at all, the three sliders fall back to their values and Coating Era falls back
to Modern Nano, the reference coating.

## Requirements

- ReShade 6.8 or newer (6.9.0 tested).
- Any API with compute shader support: D3D11, D3D12, Vulkan, OpenGL 4.3+.
- D3D9 and D3D10 are not supported - they have no compute shaders.

## Install

1. Merge `reshade-shaders/` into `<game>/reshade-shaders/`.
2. Coming from an older version: the lens controls moved into `HC Camera Link`. Set the lens there once and
   re-save your preset - the old per-effect focus, aperture and cat's-eye keys are ignored now, so a preset
   that relied on them will look like it reset.

## Performance while editing

Several effects bake rather than compute: the aperture point spread function, the FFT kernel and its
statistics, the vignette signature, the dust map and its normalisation. A bake runs when a parameter it depends on
changes, which means **a slider drag can hitch for a frame or two** - the FFT aperture bake alone transforms a 2x
oversampled grid. It settles as soon as the values stop moving, and it costs nothing when nothing changes: every
bake pass is gated on a signature comparison, so a still camera at still settings re-bakes zero times.

Rotating a kernel, moving the aperture rotation or changing a radius only invalidates what depends on them, which
is why some controls re-bake and others do not. If a hitch is a problem on slower hardware, lower `FTB_QUALITY`
(a preset preprocessor definition) or set the bloom's kernel mode to the DDS path, which reads a pre-transformed
kernel from `Textures/Kernels` and needs no bake at all.

## License

[CC BY-NC 4.0](https://creativecommons.org/licenses/by-nc/4.0/) - free to use, modify and share for
non-commercial purposes, with credit and a link back. See `LICENSE`. Developed with AI assistance.
Human-authored contributions: the design, control set, kernel set, tuning, testing, and all modifications to
generated code.

## Credits

Every reference this project used is listed in [CREDITS.md](CREDITS.md).
