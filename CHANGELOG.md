# Changelog

## 2026-12-09 - the optics audit

A pass over every physical default, cross-checked against published lens tests and two independent literature
reviews, plus a set of correctness fixes that came out of the same work. The short version: **several defaults
moved, so a saved preset will look different even though no control was renamed.** The list below says which.

### Look changes - check these first

| effect | control | was | now | why |
|---|---|---|---|---|
| HC FFT Bloom | `Veiling Glare` | 0.035 | **0.012** | a modern multicoated prime loses 0.4-0.5 % of the scene to flare, not 3.5 %; 0.035 was a vintage zoom |
| HC FFT Bloom | `Beam Emphasis` | flat 2.0 | **scaled by aperture** | diffraction rays barely exist at f/2.8 and are obvious by f/16. Nothing wide open, full by f/16 |
| HC FFT Bloom | `Dust Scatter` | 0 | 0 | unchanged, but the halo it makes is now physical (see below) |
| HC Lens Flare | `Streak` | 0.30 | **0** | a horizontal blue streak is an anamorphic lens, so a 50 mm does not show one. Raise it to put the lens on an anamorphic body |
| HC Lens Flare | `Ghosts` | 0.30 | **0.15** | ghosts are real but faint; the tooltip explains the scale |
| HC Lens Filters | `Diffusion Mode` | Pro-Mist | **Off** | a diffusion filter is a choice, not a camera default, and the bloom already carries the lens's own glare |
| HC Lens Filters | diffusion grades | 0.06-0.48 | **0.03-0.35** | the old ladder was 2.4x too strong, so asking for 1/4 gave you a 1/2 |
| HC Lens Filters | `Cross Intensity` | 0.35 | **0.60** | with the onset now a threshold, 0.6 reproduces a real variable ND's corners |
| HC Digital Sensor | `Demosaic Blotch` | 0.7 | **0.35** | 0.7 is an ISO 3200 frame; the default is ISO 400 |
| HC Digital Sensor | `Colour Noise` | 1.15 | **1.80** | red and blue carry twice green's noise in a raw file |
| HC Digital Sensor | `Anti-alias` | -0.25 | **-0.35** | a typical 24 MP stack removes 29-57 % of the contrast at the resolution limit |
| HC Camera Link | `Lens Dirt` | 0.25 | **0.10** | 0.25 blocked 8.5 % of the pupil; a clean lens with visible specks blocks about 0.5 % |
| HC DoF | `Spherical Aberration` | flat | **fades as you stop down** | a lens keeps its wide-open bokeh rim at no aperture. Unchanged at f/2.8 |

If you liked the old look, the values in the "was" column are what to type back in.

### New controls - both inert at their defaults

| effect | control | default | what it does |
|---|---|---|---|
| HC FFT Bloom | `Dust Size` | 30 um | how coarse the dust is, which sets how tight the scattered halo is. Only used when `Dust Scatter` is above 0 |
| HC Digital Sensor | `Stack Frames` | 1 | averages N exposures the way a phone's night mode does, cutting noise by the square root. 1 is a single shot |

At their defaults a frame is byte-identical to before, except for the look changes above.

### Fixed

- **Depth of field: prefiltered taps.** The outer taps of a large disc now read a quarter-resolution colour and
  CoC pair instead of one gather texel, so thin bright detail (fences, railings, specular edges) stops breaking
  into grain where the blur is widest. It is one extra pass at a sixteenth of the frame, switched by how far the
  sample spiral has outgrown a tap's footprint, with a dithered threshold so there is no visible ring where it
  changes over.
- **Depth of field aliasing.** The gather read half-resolution colour but classified every tap with the
  full-resolution CoC, so on a silhouette a tap could pull background colour and call it foreground - which is the
  staircase along defocused edges. Colour and defocus now come from one matched pair sampled at the same
  resolution with the same bilinear footprint; the sample spiral rotates on interleaved-gradient noise in pixel
  space instead of a sine hash on normalised uv; the tap count rounds per pixel rather than per radius, so a smooth
  CoC gradient does not step on a whole ring at once; layer coverage fades in over the first quarter of a weight
  unit instead of switching at 1e-6; and the sub-pixel bridge weights its neighbours by luminance agreement, so it
  can no longer average a foreground edge with the background behind it.
- **HDR.** The buffer transfer was nine copies under five names, with two different sRGB decodes and two white
  points; `HC Mastering` treated SDR white as 80 cd/m2 where everything else used 100, so its HDR10 output sat 0.32
  stops under the rest. There is one implementation now, and `HC Lens Flare` - which had the encoding macros and
  never used them - finally decodes an HDR10 frame correctly.
- **Grain scales with the sensor, not the screen.** Noise was drawn once per output pixel, which is a 2-megapixel
  sensor at 1080p. It now comes from the body's real photosite count (24 MP, 50 MP for the phone, 102 for the
  medium-format back), so a 24 MP frame at 1080p is 3.4x cleaner - and a 1440p capture keeps 1.33x more grain than
  a 1080p one, as a real sensor does.
- **Dust is physical in both directions.** The pupil dirt was ~100x too opaque (8.5 % of the aperture blocked) and
  the scattered halo it should have thrown was 1.3e-4 of that light instead of half. Both are fixed together: a
  clean lens now, and a halo that carries exactly half of what the dust blocks, spread over the diffraction angle
  its particle size implies.
- **The bloom's inverse transform** packs red and green into one complex pass, a third less work, with the spectrum
  debug view no longer overwritten by it.
- **The lens flare's streak** now samples the whole kernel: a 0.5-length streak was reaching 0.8 sigma, so it read
  as a stub at every setting.
- **The variable ND** is a real crossed-polariser pattern: the corners on the diagonals go denser than the filter's
  rating and the other two go lighter, which is why a real one shows bright lobes beside the dark X.
- **Smaller correctness fixes:** the autofocus window is square on a widescreen frame; longitudinal CA defocuses red
  and blue together instead of splitting them sideways; ISO push and the ADC level count follow their formulas; the
  tone toe is safe on HDR; the SDR headroom pair round-trips instead of costing white a tenth of its brightness;
  halation's blur uses its own tap-count units; the exposure ceiling is applied before compensation; auto-crop
  desqueezes; `HC Camera Link` no longer allocates a 3.7 MB banner it can never draw.

### Presets

No control was renamed, so an existing preset loads and applies. Because the defaults moved, re-check the controls
in the first table above after updating - especially `Diffusion Mode`, `Lens Dirt` and `Streak` if you never touched
them yourself.
