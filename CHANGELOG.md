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

- **Digital Sensor: the optical low-pass was shifting the image a sub-pixel up and left.** A bilinear read at a
  texel corner returns the two-by-two box around that corner, so the one blur available sat a quarter of a pixel
  away from the pixel it was blended into: at the shipped -0.35 the whole frame was dragged an eighth of a pixel
  off the depth buffer and every other effect, and further the harder the slider was set. It reads a symmetric
  pair now, which has no phase shift at all. One extra fetch, only when the low-pass is on, and the blur radius
  moves by 0.02 px - the price of centring it.
- **Digital Sensor: only a pure white highlight produced any CCD smear.** The overflow test was the pixel's luma
  against 0.95, and a well overflows one photosite at a time: a fully saturated red reads 0.21 by luma and a blue
  0.07, so neither ever smeared. It tests the peak channel now.
- **Digital Sensor: a smear could appear between two highlights and on neither.** The reduction stored one
  vertical centroid per column, so two lights at a tenth and nine tenths of the height put the smear in the dark
  gap between them - 432 px from each, where the falloff is 0.004. It keeps the peak's own row, and adds the part
  that was always missing: the column's total overflow, spread over the whole column at a 2 % per-row transfer
  inefficiency, which is what the shift register actually does.
- **Digital Sensor: dark current and amp glow were a pedestal with no noise and no ceiling.** They were added after
  the noise draw and after the well clip, so they could neither carry shot noise nor saturate. Both are thermal
  charge in the well and go in as electrons before the noise now: at ISO 800 the deep-shadow sigma rises from 2.0
  to 3.4 electrons, and a pushed exposure clips the way it should. No change at base ISO, where the push term is
  zero.
- **Digital Sensor: the white balance costs a third of what it did.** One reciprocal and one multiply-add instead
  of two divisions - 100 to 57 quarter-VALU for the statement, measured by re-running the optimizer on the file.
  Same numbers out to the seventh digit, and the guards a hand-edited preset needs are still on it.
- **Digital Sensor: the white balance was spaced in kelvin.** A colour temperature difference is proportional to
  1/T, so 3000 to 2000 K - by far the larger colour change - took the same 0.154 of the slider as 11000 to 12000.
  It is spaced in mireds now, as every camera's kelvin slider is, which moves 0.48 of the range for the first and
  0.02 for the second. Two side effects worth knowing: the gain is normalised by its own luma, so a white balance
  can no longer change the exposure, and the warm end of the slider is much gentler than it was (12000 K used to
  add 25 % to red, now 6 %). 6500 K is still exactly inert.
- **Digital Sensor: the Zebra view only marked full white.** It reads the peak channel now, because the sensor
  clips per channel and a saturated blue is the case a photographer most needs to see; the dimmed frame behind it
  is also dimmed in linear light, so the two stops stay two stops on a PQ curve.
- **Depth of field: an anamorphic lens was clipping the top and bottom off every bokeh oval.** The pupil was read
  at the tap's screen offset, which is the ellipse the anamorphic squeezes the disc into - so the blades, the
  cat's-eye carve and the dust lean were stretched with it as well, and at Anamorphic 2.0 the outer two thirds of
  every vertical rim fell outside the pupil and went flat. At 0.5 the opposite: the mask never reached its rim, so
  the disc lost its shape instead of gaining one. The pupil is read at the direction the tap came from, unstretched,
  and the shape stretches with the ellipse the way an anamorphic actually does. Exactly unchanged at 1.0.
- **Depth of field: the autofocus rack moves at one rate instead of two.** Everything the plane does is in dioptres
  (1/m) now: the weighted mean, the lean toward the nearest sample and the easing. A lens's blur is linear in 1/z,
  so easing in metres made a pull cross the far half almost instantly and then slam through the near half - 40 m to
  2 m left 46 % of the blur after a tenth of a second, while the same pull starting at 6 m left 25 %. In dioptres
  a tenth of a second of any pull leaves 19 % of the blur whatever the distance. No control changed, but a rack
  feels different: it leads with the blur instead of with the distance.
- **Depth of field: the autofocus deadband measures the error, and has hysteresis.** It asked whether the window
  averaged under 0.6 px of defocus, which answers "is the window sharp here", not "is the plane right" - so it froze
  a pull a whole threshold short of its own measurement and flipped on and off at the boundary. It asks how far the
  target's CoC is from the plane now, engaging at 1 px and holding until within 0.25. The residual is the hold
  threshold whatever the engage threshold is, so the wider band costs no accuracy and removes the chatter.
- **Depth of field: no ownership shelf beside a silhouette.** Ownership was reading the same wide max that sets a
  halo's reach - five gather texels, ten screen pixels - so a background pixel a few pixels outside a foreground
  edge claimed foreground ownership, had its coverage filled to 1, and held it until that box ended. Ownership
  reads a one-texel-out max now: enough to survive the half-resolution reduction on a one-pixel silhouette, not
  enough to reach across the background behind it. The wide max still sets the reach, which is what it is for.
- **Depth of field: a near-sharp pixel no longer takes a far layer at full strength.** The upsample normalises by
  its own weights, so a weight that is merely small divides back out to a full layer: at a hundredth of a pixel of
  defocus the weight is 0.024 and the normalised result 1.000, so a nearly sharp pixel took an eighteen-pixel
  neighbour at full alpha. The far layer is scaled by its own CoC after the normalise now, 1.000 to 0.02.
- **Depth of field: the far layer is keyed on the far CoC.** That scale was reading the larger of the two CoCs,
  which on a foreground pixel is all near blur: it stood at 1.0 there, so the bilinear tap still pulled background
  blur onto the foreground's rim. Both the ratio weight and the scale use the far CoC now.
- **Depth of field: the near-sharp bridge is a ring, not a square.** The bridge under four pixels sampled an
  axis-aligned three by three, and an axis-aligned box has four-fold symmetry - beside a circular gather that reads
  as faint square ghosting in the last pixel or two before the handover. The outer taps sit on a golden-angle ring
  now, rotated per pixel off the interleaved gradient noise so the ring cannot be seen either. Same nine fetches.
- **Depth of field: sharp pixels are handed back untouched.** The composite converts to linear light and back, a
  pair that is an exact inverse, so a pixel with no defocus and no blurred neighbour in its block spends two
  transfer evaluations to come out bit-identical. It returns the buffer directly instead. The guard is the
  pixel's own CoC, not the empty-tile test on its own: a surface at 0.6 to 1.4 px of defocus has an empty tile
  and still needs the sub-pixel bridge, so the tile test alone would drop the blur on exactly the gentle
  transitions the bridge exists for. Below 0.5 px the bridge's own ramp is already at zero.
- **Depth of field: the 0.5-4 px band is continuous.** Three things met in that band and each one drew an edge. The
  half-resolution gather took ownership at a 2 px CoC, where its radius is under two half-resolution texels -
  too little to render a disc - while the full-resolution bridge had already shut off, so the blur was handed to
  something that could not deliver it. The bridge also spread its taps by half the CoC, and the small-CoC dilation
  ran a 5x5 max over every pixel, which lifts a continuous foreground's CoC into a plateau with a step at the
  window edge. Ownership now changes at 4 px, the bridge's taps spread by the CoC itself so both paths deliver
  the same reach (dof_coverage.py prints the curve - it is flat against the CoC from 0.5 to 8 px), the 5x5 max
  only applies where there is background behind the pixel, and the focus helper's contour fades over a pixel
  instead of switching at it.
- **Depth of field: foreground blur now reaches as far as its own radius.** A defocused foreground's halo faded out
  a few pixels past its edge instead of spreading over its whole blur radius, and its own interior was only about
  3 % covered - so a foreground object looked cut out rather than blurred. Measured with
  `_dev/tools/dof_coverage.py`, which ports the coverage maths and prints it against distance from a half-plane
  edge: the shipped form gives 0.028 inside the foreground and 0.000 by 6 px out, the corrected form 0.785 and
  0.000 at 12 px, which is its blur radius. The cause was the area weight: a sharp tap carries `areaW = 1` whatever
  its radius, so background taps that cannot reach anywhere outvoted the foreground taps that did. Coverage is
  counted against the foreground's own disc and without that weight now, numerator and denominator over the same
  taps.
- **Depth of field: one fetch per tap.** The colour carries its own defocus in alpha as a signed CoC, so a gather
  tap reads colour and defocus in one load instead of two, and a separate CoC texture is gone. On a fetch-bound
  gather this is the largest single win available: 1.896 ms to 1.652 ms of the 2.828 ms effect at 1080p.
- **Depth of field: the pupil read is downsampled.** The gather evaluates the lens pupil once per tap, and 48-96
  taps across an iris of ~360 of the baked field's texels look at 4-8 texels each - a full-resolution fetch for a
  value it then averages itself, and a point sample that makes a thin scratch appear and vanish as the spiral
  turns. A 128-square box copy is baked with the field and read instead; the bloom and every per-pixel caller keep
  the full-resolution field.
- **Depth of field: in-focus tiles cost nothing.** The dilate pass already visited every 8x8 screen cell for the
  foreground halo, so it records that cell's defocus bounds too. A tile with nothing out of focus skips the sample
  spiral, and the composite skips its twelve-fetch upsample there - the layers are empty, so it was fetching
  twelve zeros.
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
