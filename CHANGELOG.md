# Changelog

## 2026-12-15 - HC Scopes

`HC_Scopes.fx` joins the pack: display-referred monitoring and assists after the final grade. It includes a wave parade, vectorscope, RGB histogram, false color (`ARRI IRE`, `EL Zone`, `V-Log IRE`, `HDR Nits`), zebra stripes, focus peaking and anamorphic desqueeze. `HDR Nits` and `Use HDR Zebra` read absolute BT.2408 anchors at 26, 203 and 1000 nits through `HCColor_BufferToLinear`.

`HC Auto Exposure` gains the 256x144 `HC_SceneTap` pass that publishes exposed linear light before the sensor tone, so EL Zone and V-Log IRE read the scene rather than the finished look. `HC Digital Sensor` no longer duplicates the scope views: False Color and Zebra leave its Debug View and Fixed Pattern becomes index 4. The scope technique is skipped while a screenshot is saved and recommended last in the ordering list. The histogram, trace sampling and vectorscope span remain the computed versions from the scope work, including temporal sub-cell jitter for strided sampling and bilinear traces.

## 2026-12-15 - HC Motion and HC Shutter

`HC_Motion.fx` is the one-frame motion field for the shutter and publishes it as `HC_MotionFlow` (quarter-res flow, confidence and luma), `HC_MotionFlowFull` (depth/normal-guided full-res upsample) and the 36-bit `HC_MotionStamp`; `HC_Motion.fxh` declares the shared fields once. The estimator is a five-level pyramid (`L4` 7x7 Census search, `L3..L1` candidate tournaments, `L0` ZMSAD/Sophia), with clocked luma/log-depth pyramids, 8-tap Census descriptors, checkerboard propagation, error-guided filters, a confidence-weighted soft median, sky search caps and zero-motion floors, frame-rotated pass/phase order, and a blue-noise-rotated inverse-compositional Sophia solver with geometry-gated weights and a rotation-invariant aperture prior. A 10x10 cached normal tile and 12x12/16x16 groupshared tiles keep the neighbourhoods off the group edges. Debug views (motion vectors, flow field, confidence, warp check, split, coarse field) compile only with `HC_MOTION_DEBUG=1`.



`HC_Debug.fxh` gives `HCWarn` a pass-through when `HC_NO_LINK_WARNING` is defined globally, and the motion/shutter effects guard their own definitions, so the `HC_MOTION_DEBUG` tiers still compile with a preset-level `HC_NO_LINK_WARNING=1`.

`HC_Shutter.fx` is now the single-pass composite: shutter-angle motion blur and rolling-shutter skew sample HC Motion's field, and the effect keeps its AC/PWM lamp flicker banding and EFCS shading. Enable `HC Motion` above `HC Shutter`; with Motion off or listed later, the shutter sees zero flow and still applies flicker and EFCS. The recommended ordering is now fifteen stages: Motion (10), Shutter (11), Auto Exposure (12), Digital Sensor (13), Mastering (14), Scopes (15).

The `[shutter]` harness covers the shared field contract, the pass layout and compile tiers, the estimator structure and mirrors, the sky/halo/Sophia fixes, and the 2x2 depth/normal regression; `HC_Motion.fx` compiles to 19 entry points (20 with debug), `HC_Shutter.fx` to 2. On SponzaUnity at 1080p, the latest short bench reads HC Motion 0.591 ms median (min 0.567, p95 0.958); the first ReShade compile is 39.6 s with no warnings.

## 2026-12-13 - the longitudinal fringes are longitudinal

`HC_ChromaticAberration.fx` moved red and blue *apart* in both `Longitudinal CA` modes, which is a lateral split:
red on one side of a contrast edge and yellow on the other, and no magenta anywhere. The pair now moves together
against green, the channel grouping the depth of field's per-channel discs use, so a hard edge reads as a magenta
band across it and `Depth aware` swaps that band for green across the focus plane. `Lateral CA` also puts blue at
half the red displacement now, because measured fast glass does (0.4-0.6 of red), and the slider is red's share of
the corner. Separately, the edge test now decodes the buffer through `HCColor_BufferToLinear`, so an HDR10 or HLG
buffer is read as the light it holds instead of as sRGB codes.

### Check this first

**Every preset with `Longitudinal CA` above 0 now fringes in a different color, and a preset that shows any lateral
fringing has slightly less blue in it.** The default (`Longitudinal CA 0.20`, `Lateral CA 0.25`) is affected: an
edge that used to read red on its dark side and yellow on its bright side reads a magenta band across the edge, and
the lateral blue fringe is half as strong as it was, so the corner separation is 0.75x the old one at the same
slider value. Nothing was renamed and no default moved, so saved presets still apply; the look is what changed.
`Longitudinal Tint` keeps its yellow palette.

## 2026-12-13 - audit round: the fixes that change a look

The thirteen-effect audit fixed several things that were mathematically wrong rather than merely untidy. Read this
before comparing screenshots.

### Check this first

- **Lens corner falloff changed.** HC Camera Link's exit-pupil column had its sign inverted against the vignette:
  retrofocus lenses were darkening the corners more than the lens table said. Wide lenses are now flatter (Wide Zoom
  18 at the 3:2 corner: -3.08 EV -> -1.37 EV; the phone preset no longer goes black), while a Cooke, a Helios and a
  Summilux are slightly darker because their exit pupils really are further out. The same link row now also drives
  the cat-eye through `Max Aperture`, so stopping down removes the cat eye instead of leaving it keyed to size; at
  the default f/2.8 on an f/1.4 lens the corner cat eye drops to about a quarter of its old strength.
- **Lens filters: 85B and 80A were swapped.** The item labelled "85B warms" rendered blue. The rows are swapped and
  the labels now say `85B (warms)` / `80A (cools)`.
- **Graduated ND orientation.** Rotation 0 now puts the dense half at the top, as the control and its comment always
  said; previously it darkened the bottom, so a sky needed a 180 degree rotation to be held back.
- **Coating Era** defaults to *From Lens Preset*. A linked vintage lens now renders its own era instead of Modern
  Nano; an unlinked or Manual frame still resolves to Modern Nano.
- **Auto Exposure and Digital Sensor on Manual.** The body index was truncated before the "-1 means Manual" test, so
  a manual sensor body silently metered and rendered the Neutral row. Both now use the Manual sliders. If you rely
  on the old fallback, set the body explicitly.
- **AgX** was fed linear sRGB through Blender's Rec.2020 inset matrix; it now crosses primaries first, so saturated
  colour matches Blender's AgX. The Tint control no longer adds or removes about 0.2 EV.
- **FFT bloom's dust halo** was 1.67x too wide (a frame-fraction radius applied as a PSF-grid radius); it is now
  gate- and focal-scaled, and a focal-length or mask-control change re-bakes instead of leaving a stale PSF.

### The rest

- HC Auto Exposure: HLG reads its real ceiling (3.77, not 3.92), PQ/HLG weights and dither; the highlight presets
  keep their 0.163 EV meter bias at the cap.
- HC Digital Sensor: buffer decode goes through `HCColor_BufferToLinear`, so HDR10 and HLG are decoded once.
- HC Mastering: HDR10/HLG cross Rec.2020 at the grade edges (no more ICtCp double-cross); Show Clipping paints in
  buffer units; the link banner is gone.
- HC Lens Distortion: Auto-Zoom may crop below 1, so an anamorphic desqueeze of 0.5 no longer paints bars; the
  corner takes the cylinder scale; Bypass also requires `Zoom Trim 1.0`; a negative radial scale is floored.
- HC Lens Flare: disabled Streak/Ghosts debug views read black instead of a stale frame; Streak Direction is now
  genuinely one-sided.
- HC Lens Coating: the Contrast Loss view leaves through the buffer transfer (HDR10 reads nits, not codes).
- HC Lens Vignette: channel debug views are encoded the same way as the final view.
- HC Depth of Field: HLG buffers blend linearly; a Halo Spread above 1 reaches its value; half-resolution CoC taps
  read the block's true four texels; the gather samples one colour level, so the quarter-res path that went black
  under DXVK is gone.
- HC FFT Bloom: the pupil bake is RG16F (saves 12.6 MB at 1024^2) with the mask and dust stored separately.
- Removed the unused `Denoise3x3` helper and the unusable `HC_Denoise.fxh` convenience path.

## 2026-12-13 - The bloom scatters like light

`Blend Mode` now defaults to **Scatter (conserving)**, and the hidden lerp at mode 3 is gone. Scatter adds the glow
and takes back the light that produced it, so a flat frame is unchanged at any `Threshold`; with `Threshold -1` it is
exactly the physical mix of the scene with its point-spread function. The old default, `Additive`, put the glow on top
without attenuating the core, which brightened every frame by the intensity.

### Check this first

**A frame with the bloom at its default now has a different glow.** The highlights lose the fraction of their light
that moved into the glow instead of gaining it, so midtones and flat surfaces no longer lift, and a scene with a bright
lamp shows the glow around it rather than on top of it. `Additive` and `Screen` are still selectable if you want the
old look. A preset that stored `Blend Mode 3` (the removed lerp) now renders with Scatter.

## 2026-12-13 - Halation is removed

**`HC_Halation.fx` is gone.** It modelled light bouncing inside the film base (and, at a smaller radius, the sensor
stack), which is a film-emulation effect rather than part of a digital camera. Nothing replaces it; a saved preset
that enables the technique simply ignores the missing effect, and the recommended order is now twelve stages.

## 2026-12-12 - the glass

The lens filters were rebuilt against measurement instead of intuition. Six changes alter how an existing preset
renders, so read the first list before loading an old one. Every number below is either arithmetic from the code, a
sourced figure, or explicitly tagged `[ESTIMATE]`.

### Check these first

- **Neutral diffusion carries no tint any more.** Pro-Mist, Black Pro-Mist and Black Diffusion FX were scattering
  through an amber veil; multi-wavelength bench data (468 / 550 / 650 nm) shows Black Pro-Mist scatter independent of
  wavelength, because clear beads and carbon specks are macroscopic against the visible spectrum. A warm halo is now a
  *mode* (`Warm Pro-Mist`), not a bias every neutral preset carried unseen. If your preset looked slightly golden, it
  will look neutral now.
- **The far field of the halo is back.** Four octaves reached 40 px, which at 1080p is only one degree - and the one
  measured law for these filters (a `theta^-2.12` straylight fit over 4-30 degrees) says the tail keeps going. Eight taps on
  the 1/40 level now put back the share the pyramid was truncating, weighted 1.06 by integration rather than by taste.
  Highlights will look softer *around* the source and less like a hard-edged disc.
- **The variable ND is a polariser projection now.** It was a symmetric quadrupole, which cannot produce the measured
  behaviour: a crossed pair is a two-arm dark bowtie whose arm sits on the rotation axis below the zero crossing and
  splits past it, reaching zero transmission near 24 degrees of angle of incidence at OD3. The model reproduces that
  (22.0-23.4 degrees across substrate indices) and no longer caps out for lenses wider than 22.8 mm. `Cross Intensity`
  means "how far the pair is crossed", so a wide-angle preset will show a stronger X than before at the same number.
- **A variable-density leak no longer eats the frame.** The compensated infrared term was linear in stops and reached
  roughly 100x scene luma at 10 stops; it is now a hot-mirror floor scaled by the compensation (`1/T.g`), which puts a
  10-stop uncoated filter at a 0.15x red shadow floor instead of a saturated frame.
- **New glass.** Graduated ND (soft / medium / hard, ramped in gate millimetres), a conversion-glass combo (85B, 80A,
  #8 yellow, #11 green, #25 red, didymium) and a centre filter for ultra-wides. All three are zero-cost: they are
  attenuations inside the tap the effect already made.
- **Four new diffusion families.** Warm Pro-Mist, Soft/FX, Ultra Con and Black Glimmerglass, appended so no existing
  preset's mode index moves.

### Every value that moved

| Where | Was | Now | Why |
|---|---|---|---|
| `DIFF_TINT_NEAR` / `DIFF_TINT_FAR`, neutral modes | `(1.018, 0.998, 0.968)` / `(1.053, 0.993, 0.914)` | **`(1,1,1)`** | 468-650 nm says the scatter is achromatic; the warm tail was an unverified fiction |
| `DIFF_TINT_*`, Glimmerglass | warm pair | faint cool, `[ESTIMATE]` | surface-relief sparkle is the least evidenced family; its users describe a cool cast |
| `DIFF_TRAIT`, Black Pro-Mist | `0.10 / 0.95 / 1.00` | **`0.15 / 0.45 / 0.90`** | the specks take half the tail, not seventeen times it; BPM itself follows the measured law |
| Far tail | absent | eight taps, weight **1.06** | `0.5581 x 1.90`, from integrating `r^-2.12` over [40..400] against [2..40] px |
| `ScatterField` normalisation | scalar denominator | **vector**, per channel | a tinted numerator over a scalar denominator pulled flat white 1.5 % yellow |
| `IrLeak` | `(stops - IrStart) * 0.02`, `/max(T.g, 1e-3)` | **`saturate(stops - IrStart) * 1.5e-4`**, `/max(T.g, 1e-4)` | a hot-mirror floor is a property of the camera, not a ramp; bracket 5e-5 to 1e-3 `[ESTIMATE]` |
| `CrossFactor` | `exp2(gate * 1.9 * (q^2 - 0.55) * off * widen)` | **`(sin delta - 1/2 sin^2 theta_mat * q)² / sin^2 delta`**, floored `2.5e-4` | `q` inside a shifted sinusoid is the projection; `q^2` is a symmetric cross |
| `CrossFactor` onset | one stop | **two stops** | the tooltip promised two, and a crossed pair has no threshold |
| `CrossFactor` cap | `widen <= 3` (bound at 22.8 mm) | gone | the projection approaches `1/(2n^2)` as the field widens and needs no clamp |
| Soft/FX weights | `(0.80, 0.20, 0, 0)` | **`(0.55, 0.45, 0, 0)`** | a Softar is a 50/50 blend with a small blur, and the first pair was indistinguishable from Black Diffusion FX |
| `DIFF_MODES` | 4 | **8** | four new families, appended |

### New controls

`Graduated ND`: density, edge (soft/medium/hard), rotation, position. `Conversion Glass`: one combo of six dyed
filters. `Center ND`: density. The diffusion combo grows from four modes to eight.

### Fixed

- **The ND-cast preview duplicated the infrared law.** Sharing one helper now, so
  the preview and the pass could drift; there is one `IrLeak()` now and both call it.
- **`ChildUV` assumed the first octave was exactly half** while the divisor is a define. It derives from `SCR_DIV0`
  now, behind an `#error`, so changing the divisor fails the build instead of misaligning the level.
- **The cell integration's documentation described a shader that no longer existed** - a quarter/eighth/1/16 chain with
  2x2 boxes and a 9-tap tent, where the code is 2/6/16/40 with a 5-tap binomial. Six comment blocks corrected, and the
  grade ladder tagged `[ESTIMATE]` because no manufacturer publishes one.
- **A dead test in the scatter gate**: `ScatterAmount() > 0.0` could never be false.

## 2026-12-09 - the optics audit


A pass over every physical default, cross-checked against published lens tests and two independent literature
reviews, plus a set of correctness fixes that came out of the same work. The short version: **several defaults
moved, so a saved preset will look different even though no control was renamed.** The list below says which.

### Check these first

Six things change how a frame looks. Each is a correction with a source behind it rather than a taste change, and each
is worth one look at before reading the table below.

- **Grain, everywhere above base ISO.** Read noise is now two terms - the pixel's own, which steps once at the
  dual-gain point, and the converter's, which shrinks as the gain rises and stops shrinking when the gain runs out at
  ISO 6400. Every ISO above base therefore has cleaner shadows than it did, and the difference grows with ISO. The
  column and row streaks went the other way: they used to fade as ISO rose and now grow, which is what a fixed electron
  offset does against a signal that shrinks.
- **Bodies render at their own resolution.** A body with fewer photosites than the frame is sampled on the photosite
  grid and rebuilt, so 1080p behind the VX1000 holds 854 x 480 of detail and 1080p behind the D16 holds 2.36 MP of it.
  Bodies at or above the frame's own count are untouched by this.
- **The VX1000 is a different camera.** No column stripes (a CCD has one output amplifier, so it cannot make them), grain
  at photosite pitch instead of a 4 px rainbow mosaic, DV 4:1:1 colour bleeding sideways while brightness stays sharp,
  and smear re-specified in dB - at the same dial setting it is now far weaker, and past 0.9 it is weaker than any
  published part. Amp glow is gone from it entirely.
- **Cleaner glass everywhere.** The optics audit pulled every physical default back to its measured magnitude: veiling
  glare 0.035 -> 0.012, lens dirt 0.25 -> 0.10, diffusion grades about 2.4x weaker, ghosts halved, and the anamorphic
  streak off by default because a 50 mm does not have one.
- **The Fuji is noisier, by measurement.** X-Trans green repeats every 3 px and red/blue every 6, against Bayer's 2 for
  every channel, so its colour noise went up (1 px quantum -> 3, chroma 0.85 -> 2.1) and its dual-gain switch moved
  from 1250 - which is an F-Log2 exposure index, not a gain step - to 500.
- **AgX treats neon and skies differently.** The inset is now Blender's measured matrix rather than a symmetric
  compression, so a saturated blue desaturates toward cyan-white instead of pulling toward magenta.

Swapping a camera also changes more than its colour now: the shadow pedestal, the anti-aliasing filter, the delivered
bit depth, the fixed-pattern magnitudes, the photosite count and the delivered chroma are all per body.

### Every value that moved

Looking one up, not checking it: this is the same set of changes as a table, with the old value beside the new one so
that a favourite preset can be put back.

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
| HC Digital Sensor | Sony Venice gamut | S-Gamut3.Cine with the blue primary's sign flipped | **the real S-Gamut3.Cine** | the blue primary sits outside the spectral locus, so its y is negative. Positive, the derivation still summed to 1.0 and still looked plausible, but the green row carried a +0.1543 blue off-diagonal - a different gamut, not a rounding; so a Venice preset's colour twist changes |
| HC Digital Sensor | Sony FX3 gamut | same | **the real S-Gamut3.Cine** | same table row |
| HC Digital Sensor | Hasselblad gamut | a second copy of the Rec.2020 stand-in | **its own measured space** | the row was byte-identical to the Fuji one, so choosing Hasselblad changed the tone and nothing else. Now the Phocus-measured gamut, which encloses Adobe RGB (1998) |
| HC Digital Sensor | Sony VX1000 gamut | identity (no twist, clips in Rec.709) | **SMPTE-C, the 525-line gamut it recorded in** | a 1995 NTSC camcorder does not clip where an HD one does: SMPTE-C is smaller and more orange in the red |
| HC Digital Sensor | `Micro Contrast` above zero | unbounded bright halos, dark side crushed to black | **bounded at half the pixel either way** | a high-contrast edge clipped its dark side to 0.0 while the bright side had no ceiling. The correction keeps both sides inside half a stop and leaves ordinary edges exactly as they were |
| HC Digital Sensor | dark pedestal, amp glow, clip knee, PRNU | one global value each | **per body, all estimates** | no manufacturer publishes these, so the table is inferred from the sensor class and says `[ESTIMATE]` on every row: a BSI phone gets a tenth of the pedestal a 1995 CCD gets, cinema Log keeps 5.5-6.5 stops above grey while a linear clip keeps 3.5-4.2. Swapping a body now changes how the shadows behave, not only how they are coloured |
| HC Digital Sensor | `Micro Contrast` on a real body | -0.35 everywhere | **per body**: none on the bodies known to have no anti-aliasing filter | the Hasselblad 33x44 sensors and every X-Trans sensor have none, so the pack now stops softening its two sharpest bodies like a 24 MP DSLR. Presence is sourced; strength is not, so a body known to have a filter keeps -0.35 |
| HC Digital Sensor | `Bit Depth` on a real body | 0 (off) | **per body: 8 to 16** | the depth you *see*, i.e. the delivered format: 8 for DV and for the C300's internal MPEG-2 (the 8-bit Canon Log complaint), 12 for CinemaDNG and ARRIRAW and BRAW, 14 for X-H2S readout, 16 for X-OCN and REDCODE and 3FR |
| HC Digital Sensor | `Column FPN` on a real body | 0.2 for every body | **per body, 0 to 0.35** | the slider was global, so a Pixel 9 wore a 1995 camcorder's streaks. Column fixed pattern is cancelled by correlated double sampling on any CMOS sensor and removed by a phone's ISP; it is real on a CCD. The slider is now the Manual body's figure |
| HC Camera Link | `Camera Model` / `Lens Preset` -> *From Camera* | item 1 | **item 1, right after Manual** - both follow items moved from the end of their lists to the top, which is where a user looks. Nothing had been saved against either while they sat at the end |
| HC Camera Link | `Lens Preset` | Manual (the sliders) | **From Camera** | the old default was Manual, so a preset saved before this keeps the sliders and the camera model will not change its glass. Set it once to *From Camera* to get the bundled lens |
| HC Digital Sensor | VX1000 and D16 sensor figures | 0.35 and 0.10 column fixed pattern, a 4 px colour noise quantum on the camcorder, 1500 e- well | **0, 0, 1 px, 20000 e-** | the two CCD bodies carried the one artifact their readout cannot make: an offset per column needs an amplifier per column, which is CMOS. A 3CCD has no colour filter array either, so its grain is per photosite rather than a 4 px rainbow blotch, and a 1/3-inch CCD holds tens of thousands of electrons at 0 dB rather than a phone's 1500 |
| HC Digital Sensor | VX1000 colour separation | 4 % inter-channel crosstalk | **0** | a 3CCD puts each colour on its own die through a dichroic prism, so there is no carrier diffusion between channels - the 0.04 was borrowed from a Bayer sensor. Colour is very slightly more separated |
| HC Digital Sensor | Pixel 9 column pattern | 0 | **0.01** | a phone's raw column FPN is not zero: column-parallel readout mismatch is real, and Samsung ships an on-chip "column FPN reduction" block because there is something to reduce. The ISP lowers it, it does not remove it |
| HC Digital Sensor | BMD 12K colour noise | 0.6 chroma scale (a Bayer's green advantage) | **1.0** | RGBW gives R, G and B the same 16.7 % density plus 50 % panchromatic, so no channel is quieter than another - the Bayer reasoning does not transfer |
| HC Digital Sensor | Sigma Foveon photosite count | 14.7 MP | **15.36 MP** | SD1 Merrill's raster is 4800 x 3200: 15.36 M *spatial* sites, never the 46.08 M stacked junctions |
| HC Digital Sensor | Fuji X-H2S photosite count | 26.1 MP | **26.16 MP** | 6264 x 4176 = 26,158,464 exactly; the raster check flagged the stored rounding on its first run |
| HC Digital Sensor | `Vertical Smear` on a CMOS body | the dial smeared any body | **nothing at all** | smear is charge shifted out of one amplifier; a CMOS sensor reads a row into its own amplifier and cannot produce it. Gated on the body's readout, in the pass and in the composite |
| HC Digital Sensor | column and row streaks vs ISO | faded as ISO rose | **grow with ISO** | DSNU is a fixed offset in electrons, so its visible streak grows with gain - measured on IMX265 from 1.4 LSB at 2 dB to 60 LSB at 24 dB. The strips were scaled by a read-noise figure that now falls with ISO, which made them fade |
| HC Digital Sensor | `Vertical Smear` | a plain multiplier whose whole range sat 40-46 dB above anything published | **the dial is the datasheet figure: 0.5 = -90 dB, 0.9 = -66 dB, 1.0 = -60 dB** | interline smear is specified in dB, with a tenth of the frame lit, and the parts in the literature run -66 dB (an antiblooming interline pixel), -88 dB (punchthrough readout) and -100 dB (a FIT shield). The old constant of 1.0 was -20 dB: two hundred times the worst of them, which is why a streak read as a painted bar. The old strength is deliberately unreachable now - it was not a CCD |
| HC Digital Sensor | amp glow geometry | the same glow in all four corners - a symmetric ramp out of the frame centre | **anchored to the output amplifier, one corner, tight falloff** | glow is the amplifier's own emission, so it sits where the amplifier sits and falls off from it; the old form was a vignette, and it is the one artifact on this list that could not exist on any sensor |
| HC Digital Sensor | read noise above base ISO | one constant per body, stepped once at the dual-gain switch | **two terms: pixel + ADC/gain, frozen at ISO 6400** | input-referred read noise falls with ISO because the converter's contribution shrinks as the analog gain rises - measured over darktable's 440 profiled bodies, the shape is flat, a step, then a decline to about a third of base and no further. Holding it constant over-noised every ISO above base; multiplying it per stop would have collapsed toward zero above 25600 |
| HC Digital Sensor | Fuji X-H2S `Dual Gain` | 1250 | **500** | 1250 is the F-Log2 *exposure index*, which is the same analog state with 1.33 stops of headroom reserved on top. The gain step itself is at 500, where both Photons to Photos and the measured profile put it |
| HC Digital Sensor | Fuji X-H2S colour noise | 1 px quantum, 0.85 chroma scale | **3 px, 2.1** | from Adobe's own 6x6 X-Trans tile: green repeats every 3 px and red and blue every 6, against Bayer's 2 for every channel. It had the *finest* colour quantum in the table, which is the one thing X-Trans is not - it colour-mottles at high ISO for exactly the opposite reason |
| HC Mastering | `AgX` inset | a near-symmetric 20 % compression toward D65 | **Blender's measured inset** | its blue column weights green (0.10144) above red (0.04825), which is what takes a saturated blue toward cyan-white instead of letting the Abney shift pull it to magenta. Neon and sky highlights are the visible difference |
| HC Digital Sensor | column streaks | offset only, so they showed in the shadows and nowhere else | **plus a per-column gain term** | a column-parallel readout leaves both: a fixed offset in electrons, which only matters against a small signal, and a gain error, which only matters against a large one. Subtle on preset bodies because the CMOS residuals are 0.01-0.03; visible on a Manual body at 0.2 |
| HC Digital Sensor | Sony FX3, Panasonic, Pixel 9 colour | full colour resolution | **4:2:2 - a 2 px horizontal chroma average** | their delivered 10-bit video is 4:2:2, so colour bleeds sideways while brightness stays sharp. The exception was argued for 4K camera footage, where lens MTF hides it; a game frame is the sharp-synthetic-edge case where it shows. The rule is now pinned: chroma sampling and bit depth describe one pipeline, so every row at 10 bits or fewer is subsampled and every row at 12 or more is not |
| HC Digital Sensor | VX1000 and C300 colour | full colour resolution | **4:1:1 on the camcorder, 4:2:2 on the C300** | the format's own colour resolution, which is the artifact a DV camcorder actually shows in daylight: one Cb and one Cr per four luma samples, so colour bleeds sideways while brightness stays as sharp as the detail circuit left it. It is the difference between DV footage reading as soft in colour and crisp in edges, and reading as a noisy sensor |
| HC Digital Sensor | resolution on a low-megapixel body | every body rendered at the frame's resolution | **the body's own photosite count** | a 0.41 MP camcorder was exactly as sharp as a 102 MP medium-format back, which no amount of correct colour and noise could hide. A body coarser than the frame now integrates each photosite over its footprint, draws its grain, photo-response and column offsets at that pitch, and runs its ISP sharpening at it, so 1080p behind a VX1000 is 854 x 480 of detail rebuilt to the frame - the VX1000, and the D16 from 1440p up. Nothing at or above the frame's own count moves at all |

If you liked the old look, the values in the "was" column are what to type back in.

### New controls - inert at their defaults

| effect | control | default | what it does |
|---|---|---|---|
| HC FFT Bloom | `Dust Size` | 30 um | how coarse the dust is, which sets how tight the scattered halo is. Only used when `Dust Scatter` is above 0 |
| HC Digital Sensor | `Stack Frames` | 1 | averages N exposures the way a phone's night mode does, cutting noise by the square root. 1 is a single shot |
| HC Camera Link | `Camera Model` | Neutral | emulates a whole camera: colour, tone, sensor figures and the glass that body is sold with. One control, and HC Digital Sensor follows it |
| HC Camera Link | `Lens Preset` -> *From Camera* | From Camera | the bundled lens. Pick any other lens to put that glass on this body, which is what an interchangeable-lens camera is |
| HC Digital Sensor | `Camera Preset` | From Camera Link | **From Camera Link by default, an override when you pick a body.** Previously every item past Manual followed the hub instead, which made the combo dead code |
| HC Camera Link | `Lens Preset` -> *Phone 7.1*, *Camcorder 5.9*, *Cine 32* | - | three lenses the fixed-lens bodies needed, and two are measured rather than chosen: the Pixel's own 7.1 mm f/1.68 (no iris, so a round pupil at every stop) and the VX1000's 10x 5.9-59 mm f/1.6. Plus an Ultra Prime-class cine prime for the cinema bodies |
| HC Digital Sensor | `Clip Knee` on five bodies | ARRI, C300, Venice, RED and FX3 all at 0.55, the softest setting in the table | **derived from each body's headroom** | the knee is now `0.15 + 0.05 x stops of highlight above metered grey`, anchored on ARRI's +4/-8 (8 stops) and the VX1000's verified harsh clip (2). The C300 moves furthest, 0.55 to 0.275: it shared the knee of a body that keeps eight stops above grey while being documented as clipping faster than any other here. Venice and FX3 go to 0.35, RED 0.40, Panasonic 0.35. The other nine do not move |
| HC Digital Sensor | `Camera Preset` | ignored whenever `HC Camera Link` had a body, so thirteen of its fourteen items did nothing | **an explicit body overrides the link** | From Camera Link is still the default, so a suite that never touches the combo is unchanged - but picking a body there now wins, which is the only reading that makes the other items do anything |
| HC Digital Sensor | `Matrix Calibration` | 0 | blends the body's matrix from the manufacturer's published gamut toward Adobe's measured sensor response. The two are different objects - three idealised primaries against a fit to broadband spectral sensitivity - and over the four bodies both sources cover they sit 0.16 to 0.31 rms apart. Off by default: it is for judging which one a body should be, not a look |
| HC Digital Sensor | `Sensor Megapixels` | 0 (the body's own) | the photosite count the frame's pixel grid is built from. Lower it to see what a smaller sensor does to the same lens: 0.4 MP leaves 480 lines of detail in a 1080p frame. 0 reads the body's own count, which is what every preset uses |

At their defaults a frame is byte-identical to before, except for the look changes above.

### Fixed

- **The preset combo was dead code whenever a link was running.** `ProfileIndex()` returned the link's body for
  *every* item past Manual, before it ever compared against From Camera Link, so `Camera Preset` could not override
  anything - which is every preset, since the link is not optional. Manual, From Camera Link and an explicit body now
  each do what they say, in that order.
- **A disabled sensor kept publishing a body.** `HC Digital Sensor` is the only writer of the shared `HC_SensorBody`
  texel, and ReShade does not clear a shared texture when a technique is switched off. The texel therefore held either
  an uninitialised `(0, 0, 0, 0)` - which readers took as **Neutral row 0**, not as "no body" - or the last body that
  was live, for the rest of the session. Both consumers then used Neutral's metering headroom or a dead body's gate
  size without knowing. The row is published plus one, so 0 now means "no sensor", and the shared reader returns -1
  unless the row is present *and* its frame stamp is at most one frame old - one being the normal case, because
  Camera Link and Auto Exposure run before the sensor and read what it wrote on the previous frame.

- **The colour matrices have a measured counterpart now, and getting there took two corrections.** Adobe's DNG
  `ColorMatrix` is D50-relative and scaled by the as-shot neutral, neither of which ours is; and the neutral is
  recoverable from the matrix itself (`k = M * XYZ_white`), because DNG normalises the matrix to map white to `1/k`.
  Without that step the inverted matrix maps white to a colour and every comparison is meaningless - the first version
  of this reported a 0.46 disagreement that was entirely its own bug. A development script does the three
  conversions and the harness runs it every time; the honest gap is 0.16 rms (Sony FX3, whose S-Gamut3.Cine primaries happen to
  sit near the measured response) to 0.31 (Fuji). That is what a gamut and a sensor response do, not an error in
  either, which is why the figures in the table did not change.

- **The two CCD bodies carried an artifact their readout cannot produce.** Column and row fixed pattern come from
  column-parallel readout - one amplifier and one converter per column, each with its own bias - which is a CMOS
  arrangement. A CCD shifts every charge packet through a single output amplifier, so it has no per-column
  electronics to leave an offset, and its uniformity is excellent; what a CCD does produce vertically is smear,
  blooming and transfer-inefficiency trailing. The camcorder had 0.35 of the thing it cannot do and the D16 0.10.
  Both are 0, and the database now records each body's readout architecture (`CCD` / `CMOS`) so the harness refuses
  the contradiction instead of a comment being trusted.
- **A 3CCD was given a demosaic blotch.** Three sensors behind a dichroic prism have no colour filter array, so
  there is no interpolation step and no correlated colour noise - their residual error is registration and channel
  balance. The VX1000's 4 px noise quantum was drawing a rainbow mosaic on the one camera in the table that cannot
  make one; the quantum is a photosite now, and the shader forces that for any 3CCD body as it already did for
  Foveon.
- **No body's photo-response was ever applied.** The PRNU term was gated on the *Manual slider* rather than on the
  body's own figure, and that slider is 0 by default - so the per-body PRNU that the last batch added was dead code
  for all fourteen preset bodies. It reads `b.prnu` now, which is what makes a CCD's ±1.6 % gain unevenness visible
  and a BSI phone's nearly invisible, and it is the one line of that batch that changed nothing at all while looking
  as though it had.
- **A low-megapixel body could not be coarser than the frame.** Every body rendered at the frame's resolution, so a
  0.41 MP camcorder and a 102 MP medium-format back produced the same amount of detail - the count only ever lowered
  the *noise*. It is now in `HC_CAM_MP` per body, and it decides both directions: above the frame's own count the
  photosites average into a pixel as before, below it the frame is sampled on the photosite grid. `Sensor Megapixels`
  overrides it for a Manual body, 0 meaning the body's own.

- **Six more figures are per body, and the four that no manufacturer publishes are labelled estimates.** The black
  pedestal, amp glow, clip knee, PRNU, optical low-pass and bit depth were global sliders, so all fourteen bodies
  shared one number that was usually chosen for one camera. Two of the six are sourced (the no-AA bodies, and the
  delivered bit depths); the other four are collected under `HC_CAM_DARK` with `[ESTIMATE]` on every row, an
  anchor where one exists - the only measured PRNU in the set is Hasselblad's 0.4 % - and the reasoning in the
  generator next to the values. The sliders remain what a Manual body uses. What is measured, what is a prior and
  what the values were checked against is documented in `_dev/CAMERA-DB.md` on the `dev` branch.
- **Every body was using the wrong gate when `Sensor Gate` was on From Sensor Body.** The sensor publishes an index
  for the meter to follow, and it published its *combo item* while both readers treat that value as a table *row* -
  so a Neutral body read ARRI's 28.25 x 18.17 open gate, and every millimetre figure in the lens maths was computed
  for the wrong sensor. It publishes the resolved row now, `ProfileIndex()`, which is what the name always said.
- **Column and row fixed pattern are per body.** They were two global sliders, so all fourteen bodies carried the
  same 0.2 of column streaks - including a 2024 phone. A CCD reads its column charge through one amplifier per
  column with no cancellation; every CMOS sensor since the late 1990s subtracts a per-column reset level, and the
  second capacitor in that circuit exists to cancel exactly that offset (US6248991), while a phone's ISP removes the
  residual. The table carries the figure per body now: 0.00 for the Pixel, 0.01-0.03 for the modern CMOS bodies,
  0.06 for the Foveon, 0.10 for the D16's CCD and 0.35 for the VX1000's three. The sliders are the Manual body's.
- **Changing `Camera Model` now always changes the camera.** The first cut only followed the link when HC Digital
  Sensor's own combo happened to be on *From Camera Link*, so a preset saved with an explicit body kept rendering
  that body and the control appeared to do nothing. The link is authoritative now: the sensor asks it first, Manual
  still means no body at all, and the combo is the fallback for a suite with no link.
- **One camera, one selector, and one gate.** The body and the glass were two independent combos - a body in HC
  Digital Sensor, a lens in HC Camera Link - so a preset could describe a camera that never existed, and nothing kept
  the two in step. `Camera Model` owns both now: it publishes the body as a table row and the sensor resolves its
  matrix, tone and sensor figures from it, and each body brings the glass it is sold with. All three new items are
  appended, so every saved preset keeps the body or lens it selected.
- **The sensor and the lens maths measure the same sensor.** The lens maths, the CoC and the falloff read the gate
  HC Camera Link publishes, while the sensor's photosite maths read its own body row - so a fixed `Sensor Gate` moved
  half the millimetre figures and not the other half, silently. Both read the published gate; the body row is only
  the fallback with no link.
- **The depth of field takes anamorphic and longitudinal CA from the lens.** Both are properties of the glass, so
  with a lens selected the link publishes them and the sliders are the Manual path - the same rule the chromatic
  aberration and the coating already followed. Neutral bundles the manual lens, so a fresh install is unchanged.
- **HC Digital Sensor: HDR10 HLG buffers were being read as linear light.** ReShade reports an HLG swapchain as
  colour space 4 and the pack had no branch for it, so it fell through to "already linear" - every effect then
  treated a compressed signal as light. The BT.2100 OETF is inverted on the way in and applied on the way out,
  normalised so the code value HLG puts diffuse white at (0.75) is 1.0 in the pack's unit, and the pair is an
  exact inverse (2e-15 over the range). All fourteen effects now compile at every buffer colour space.
- **HC Digital Sensor: the smear streak is the colour of the light that made it.** It was tinted by a constant,
  which put a blue streak down the column of a red neon. The reduction carries the colour at the peak out in a
  second row of the column texture, normalised to its own peak so the streak's brightness still comes from the
  overflow. The reduction also fetches by integer coordinate now - that loop is a hundred and thirty iterations
  deep per column.
- **Digital Sensor: CCD Smear drew only its local halo, never the column streak.** The column texture was declared
  two channels while the pass wrote three and the draw read the third, so the full-column charge streak was dropped
  on write and read back as zero. It is four channels now.
- **Digital Sensor: CCD Smear could not fire on an SDR frame at all.** The overflow test was a fixed 0.95 against
  the mapped well, and the soft clip puts a full well at 0.916 - so the threshold asked for 0.16 EV above white at
  the shipped clip knee, 1.01 EV at 1.0, and no SDR pixel could reach it. The threshold is 95 % of where white
  lands, computed from the clip knee, so a clipped photosite smears at any setting.
- **Digital Sensor: CCD Smear was twice as strong at 4K.** The column total summed raw rows, so the same scene
  covered twice as many of them on a taller frame: measured, 9.94 at 1080p against 19.87 at 2160p for one scene.
  It is a fraction of the frame height now, which is 0.0092 at all three resolutions.
- **Digital Sensor: HDR10 frames were treated as Rec.709.** A PQ buffer carries Rec.2020 primaries, and the body's
  matrices and every luminance here are derived against Rec.709 - so a saturated colour clipped in the wrong
  photosite and a body's colour twist landed on the wrong hue. The primaries are crossed around the matrices and
  the luminance weights follow the buffer. Rec.2020 luma is (0.2627, 0.6780, 0.0593) against Rec.709's
  (0.2126, 0.7152, 0.0722), which is a several-percent error in every luminance this file computes.
- **Digital Sensor: the optical low-pass was a six-neighbour kernel with a blind diagonal.** The previous fix made
  it symmetric about the pixel but sampled two opposite corners, which leaves zeros on one anti-diagonal: 1/8 at the
  four edges and two corners, 1/4 at the centre, nothing on the other two corners. It smoothed along one diagonal
  and not the other, so a fence at 45 degrees kept its aliasing in one direction. All four corners give the
  binomial in both axes, for two more fetches and the same strength.
- **Digital Sensor: Tone Only kept the body's saturation.** The view drops the matrix and the colour twist with it,
  but the preset's saturation was still applied afterwards, so the view was not the tone curve alone.
- **Digital Sensor: two tooltips were wrong.** Micro Contrast described only its softening direction while negative
  values soften and positive ones sharpen, and Amp Glow claimed to grow with the black level when it grows with the
  ISO.
- **Auto Exposure: highlight-weighted metering no longer underexposes the scene by two stops.** It measured the
  brightest part of the frame on purpose and then aimed *that* at 18 % grey, so a window or a sky covering a
  quarter of the frame was pulled down to middle grey: on the Sony Venice row, whose window is 75-98 %, a frame
  whose 98th percentile sat at +1 EV went to -3.47 EV and then into the 3 EV clamp. It aims the highlights at the
  ceiling less the headroom instead - which is what Sony's and Nikon's highlight meters do, and the same
  expression the over-brightening cap already used - so the same frame now takes -1.50 EV, 1.97 stops brighter at
  every brightness. Average, centre and spot still aim at 18 % grey.
- **Auto Exposure: the headroom is measured per channel.** The cap that stops the meter over-brightening read the
  luminance histogram, and a saturated colour defeats it: a red neon at (0.85, 0.05, 0.05) is -2.5 EV of luminance
  with its red photosite already at the ceiling, so the meter believed in two stops of headroom that did not
  exist and spent them. A second histogram over the peak channel decides it now.
- **Auto Exposure: the metering pattern is a circle on screen.** One unit of uv x is the frame's width and one of y
  its height, so every pattern was an oval 1.78:1 wide on a widescreen display - and a different oval at every
  aspect, so the same scene metered differently at 16:9 and at 21:9. Spot is a disc holding 6 % of the frame at
  any aspect now. Consequence worth knowing: centre weighting no longer gives the left and right edges the 0.4
  weight it did, because a circular pattern puts them outside it, so a frame whose edges are much brighter or
  darker than its middle will meter a little differently on a wide display.
- **Auto Exposure: the shadow chroma roll preserves luminance.** It desaturated in YCoCg, whose Y is
  0.25R + 0.5G + 0.25B - so taking the colour out of a deep blue multiplied it by 3.46 and a deep green by 0.70,
  and the shadows changed brightness as they went grey. Toward dot(colour, luma) the luma is exact, the weights
  follow the buffer's gamut under HDR10, and it is a quarter of the instructions.
- **Auto Exposure: the chase settles onto its target instead of short of it.** One threshold stopped the meter the
  moment it was within 0.05 EV, which left every converged frame up to a twentieth of a stop off its own target
  and stepped a slow pan through that band. It wakes at 0.06 and settles to 0.015 now.
- **Auto Exposure: fractional metering weights are counted, not coin-tossed.** A tap below full weight was
  included or rejected against a hash, which left sampling noise on every weight the centre-weighted pattern
  carries. They are counted in 1/256ths instead - 9,216 taps is 2,359,296, inside both the counter and float's
  exact-integer range, and a uniform scale cancels out of every percentile and ratio.
- **Auto Exposure: a zero-EV frame is passed through.** The pass decoded, applied nothing, and encoded again; the
  pair is an exact inverse, so that was six transfer evaluations and a blue-noise fetch to arrive at the same bits.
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
  a development script that ports the coverage maths and prints it against distance from a half-plane edge: the
  shipped form gives 0.028 inside the foreground and 0.000 by 6 px out, the corrected form 0.785 and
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
- **The smear measured its threshold against the wrong knee.** The wells clip at the body's own `clipKnee`, but the
  smear pass computed its white point from the Manual `ClipKnee` slider, which is 0.35 for every body. On a CCD whose
  dark row sets a different knee - the D16 at 0.20, the VX1000 at 0.25 - the threshold was therefore somebody else's
  sensor: the streak either triggered against a well top the pixels never reached, or arrived only after they had
  already rolled off. It reads the body it already resolves for the gate now, which is the same figure the pixel clip
  uses.
- **DV colour bleed lifted luma on dark edges.** The 4:1:1 stage averages colour difference across four pixels and
  rebuilds the third channel from the luma identity; beside a saturated edge that average is large enough to push green
  or blue negative, and clamping the negative to zero kept the positive red lobe - a coloured fringe brighter than the
  dark pixel it sat on. A subsampling stage may not move luma at all, so the reconstruction is rescaled to the luma the
  pixel arrived with. The factor is exactly 1 when nothing was clamped, so 1:1 bodies and every pixel away from an edge
  come out bit-identical.
- **FFT bloom would not compile on a compiler that enforces barrier uniformity.** The horizontal FFT pass returned
  early for the rows the frame does not cover - a test on `SV_DispatchThreadID` - and the group barrier came after
  it, so a `GroupMemoryBarrierWithGroupSync()` sat inside thread-varying flow. Microsoft's `D3DCompile` rejects that
  outright (`error X3663: thread sync operation found in varying flow control`) and Wine's `vkd3d-shader` rejects the
  same shader a different way (`E5017: Store to indexed TGSM`), so the effect failed to load on those runtimes while
  working on drivers that tolerate it. The early-out is gone: an empty row transforms to an empty row anyway, since
  the per-sample screen test already yields zero outside the band. That also makes the pass symmetric with the
  vertical one, which never had the shortcut. Recovering the 61% of rows it used to skip needs the dispatch narrowed
  to the content band from uniforms, not a branch inside the shader.
- **Smaller correctness fixes:** the autofocus window is square on a widescreen frame; longitudinal CA defocuses red
  and blue together instead of splitting them sideways; ISO push and the ADC level count follow their formulas; the
  tone toe is safe on HDR; the SDR headroom pair round-trips instead of costing white a tenth of its brightness;
  halation's blur uses its own tap-count units; the exposure ceiling is applied before compensation; auto-crop
  desqueezes; `HC Camera Link` no longer allocates a 3.7 MB banner it can never draw; the sensor's sharpening taps
  interpolate rather than snapping, because a fractional cell puts them between texels; a 2.1 MP body in a 1080p frame
  integrates its photosite in four taps instead of sixteen, and a 3 px photosite - a DV grid in a 1440p frame - in nine
  that are exact there where sixteen were approximate; the noise pass resolves the body once, for both its publish
  and its pixels; and the delivered-chroma read rounds before it casts instead of truncating.

### Presets

No control was renamed, so an existing preset loads and applies. Because the defaults moved, re-check the controls
in the first table above after updating - especially `Diffusion Mode`, `Lens Dirt` and `Streak` if you never touched
them yourself.
