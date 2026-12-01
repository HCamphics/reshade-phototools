# Credits and references

Everything this project was built with, read, or measured against, grouped by the part of the code it
touched. Licenses are noted where they impose something: nothing here is copied code unless said so.

## Optics and depth of field

- **Potmesil & Chakravarty, "Synthetic Image Generation with a Lens and Aperture Camera Model"** (1981) -
  the layered model this depth of field still follows: near and far layers, composited with complementary
  masks. <https://www.semanticscholar.org/paper/Synthetic-Image-Generation-with-a-Lens-and-Aperture-Potmesil-Chakravarty/c6994e503c563af565022157b358357e6ddf6246>
- **Dr.Bokeh - Sheng et al., "DiffeRentiable Occlusion-aware Bokeh Rendering"** (arXiv 2308.08843) -
  color bleeding and partial occlusion at object boundaries, and the case for a layered RGBD
  representation over a single gather. <https://arxiv.org/abs/2308.08843>
- **AMD FidelityFX Depth of Field 1.1** - half-resolution gather, CoC dilation, bilateral downsampling
  and validity-aware upsampling.
- **Unreal Engine, Cinematic Depth of Field** - near/far split, dilated CoC, the `Occlusion` control that
  `Halo Spread` descends from, and Adaptive DOF.
  <https://dev.epicgames.com/documentation/unreal-engine/cinematic-depth-of-field-in-unreal-engine>
- **Guillaume Abadie, "A Life of a Bokeh"** (SIGGRAPH 2018) - UE4's DiaphragmDOF, and what a real
  aperture does at the edge of the frame.
- **Kleber Garcia, "Circular Separable Depth of Field"** (Frostbite/EA), with **Olli Niemitalo's** notes on
  circularly symmetric convolution - the separable family, and why a hard-edged disc does not suit it.
- **Erfan Ahmadi, BokehDepthOfField** - the three gather families implemented side by side, including the
  48-sample practical gather this one follows.
  <https://github.com/Erfan-Ahmadi/BokehDepthOfField>
- **GPU Zen, "Practical Gather-based Bokeh Depth of Field"** - the sampling pattern and weighting the
  gather is built on.
- **Dennis Gustafsson, "Bokeh depth of field in a single pass"** - the single-pass alternative, and the
  reasons it is not used here.
- **Bart Wronski** - separable bokeh analysis: why hard-edged discs need a high rank, and why a gather is
  the right family for a pre-made kernel.
- **OtisFX CinematicDOF** (BSD-3-Clause) - control set reference.
- **iMMERSE / MartysMods Depth of Field** by Pascal Gilcher - behavior and layout reference.
  <https://guides.martysmods.com/shaders/immersepro/depthoffield> 
- **Scratchapixel, "Bokeh effect"** - the thin-lens derivation behind `CoCPixels`.
  <https://www.scratchapixel.com/lessons/digital-imaging/simple-image-manipulations/bookeh-effect.html>
- **Wikipedia, Bokeh - Emulation**, and **Stanford EE367 (Revalla & Thotakura), bokeh emulation report** -
  a survey of real-time methods and their artifacts. <https://en.wikipedia.org/wiki/Bokeh#Emulation>,
  <https://web.stanford.edu/class/ee367/Winter2020/report/revalla_thotakura_report.pdf>
- **lenssimulator.photo/bokeh** - interactive reference for what a given lens and aperture actually
  produce, used to sanity-check the pupil model. <https://lenssimulator.photo/bokeh>


## Bloom and FFT

- **Unreal Engine, Bloom Convolution** - the effect this implements, and the reference for its controls.
  <https://dev.epicgames.com/documentation/en-us/unreal-engine/bloom-in-unreal-engine>
- **Francisco Letterio, "FFT Bloom Optimized to the Bone in Nabla"** (Graphics Programming Discord) -
  Hermitian packing, the single-element butterfly exchange, preloading every channel, the zero-padding and
  FFTShift discussion, and the axis-order analysis. The largest single influence on this implementation.
- **RealBloom** by bean-mhm - behavioral reference. <https://github.com/bean-mhm/realbloom>
- **StellarWarp, High-Performance Convolution Bloom on Unity** - behavioral reference.
  <https://github.com/StellarWarp/High-Performance-Convolution-Bloom-On-Unity>
- **iMMERSE FFT Bloom** by Pascal Gilcher - settings reference.
  <https://guides.martysmods.com/shaders/immerseultimate/convolutionbloom/>
- **crosire, ReShade and reshade-shaders** - the platform, `ReShade.fxh` and the FX compiler. The offline
  checker in `_dev/tools/fxcheck` is built from ReShade's own `reshadefx` sources at v6.8.0, so a shader
  can be validated without launching a game. <https://reshade.me/docs>,
  <https://github.com/crosire/reshade-shaders/blob/slim/REFERENCE.md>

## Lens dust

- **Willson, Maimone, Johnson, Scherr, "An optical model for image artifacts produced by dust particles on
  lenses"** (iSAIRAS 2005) - a speck scatters the light it blocks over the whole aperture rather than
  dimming locally, which is the wing in `BakePSFCS`.
  <https://www-robotics.jpl.nasa.gov/media/documents/3_willson_11b.pdf>

## Color

- **Lumenite, `LUMENITE_ColorManagement.fxh`** - a worked example of `BUFFER_COLOR_SPACE` handling for
  sRGB, scRGB and HDR buffers, which shaped `Blend In Linear Light`.

## Lens distortion

- **Brown-Conrady radial model** - r' = r (1 + k1 rn^2 + k2 rn^4), the standard two-term radial form every lens
  review quotes and every DNG profile carries. Measured on the sensor gate in millimetres, so the same
  coefficients behave differently on a cropped body, which is what cropping the image circle does.
- **Mustache distortion on retrofocus wide-angles** - barrel through the mid-field reversing to pincushion at the
  corner (k1 < 0, k2 > 0), and **anamorphic mumps** - a cylindrical front element adding its own vertical
  curvature. Both are documented lens behaviours, not invented corrections.

## Lens coating

- **Fresnel reflectance per air-to-glass surface and quarter-wave coating behaviour** - the optical basis for
  `HC_LensCoating.fx`: roughly 4 % of incident light reflected per uncoated surface, about 1.5 % with a
  single MgF2 layer, and 0.2 % with a modern multi-coating. Six to ten elements turn that into the 35-55 %
  transmission loss that gives uncoated glass its low micro-contrast.
- **Coating colour as the complement of transmission** - a quarter-wave layer tuned near 550 nm passes green and
  reflects amber-magenta, which is why the veiling veil of a single-coated lens is warm and that of a
  multi-coated one is faintly green-cyan.

## Halation

- **Film halation, as described in cinematography literature** - light passing the emulsion, reflecting off the
  base or the anti-halation backing and re-exposing the image from behind. The wide radius and the red-orange
  colour both come from that path, not from the lens, which is why `HC_Halation.fx` is a separate effect from
  the bloom and shares none of its code.
- **Digital halation from the sensor stack** - the same signature at a smaller radius, off the IR-cut filter and
  the cover glass. Same model, `Radius` turned down.

## Lens filters

- **Beer-Lambert absorption, `T = exp2(-density * eps)` per channel** - the optical basis for the neutral
  density half of `HC_LensFilters.fx`. Absorption differs between the dyes, so a filter's cast grows
  exponentially with density: the same glass is neutral at 2 stops and pink at 10.
- **The diffusion filter families** - Pro-Mist, Black Pro-Mist, Glimmerglass and Black Diffusion FX as their
  makers and the cinematography literature describe them: clear particles scatter into the shadows as well,
  black carbon specks in the same resin absorb the light that travelled furthest, so the halo ring arrives
  without the fog, and finer reflective particles give less halation for the same number on the ring. The four
  modes follow those descriptions - including the ordering working cinematographers give for halation, Black
  Pro-Mist then Glimmerglass then Black Diffusion FX - rather than a measurement of any one filter.
- **Near-infrared contamination in ND filters** - documented in cinematography for decades: most ND dyes pass
  700-1000 nm freely, and once the visible signal has been cut by 64x or more the leaked IR outweighs it and
  turns the shadows muddy red. IRND coatings exist for exactly that reason, which is why the flag belongs to
  the preset - it is a property of the glass, not of the scene.
- **Malus's law and the variable-ND cross** - two crossed polarizers give `cos^2(theta)` on axis. Off axis the
  effective angle changes with the azimuth relative to the polarizer's own axis, and the result is the
  four-lobed dark X that wide lenses show at high density. This models that azimuth term, not a full
  polarization renderer.

The absorption coefficients in the preset table are illustrative values chosen to reproduce the described
behaviour. A real filter is a measured spectral curve, and two samples of the same model differ.

## Camera emulation

- **Manufacturer color-science documentation** - the published primary chromaticities of ARRI Wide Gamut 3,
  Canon Cinema Gamut, Sony S-Gamut3.Cine, Panasonic V-Gamut, RED Wide Gamut RGB and Fujifilm F-Gamut. The 3x3 matrices in
  `HC_SensorProfiles.fxh` are derived from them by `_dev/tools/gen_camera_profiles.py`, so the hue twist is
  the documented one rather than a taste dial. The tone and saturation figures alongside them are class-typical
  values, not per-body measurements.
- **EMVA 1288 / photon transfer curve** - the separation of sensor noise into signal-dependent shot noise and a
  signal-independent read floor, which is the model in `HC_DigitalSensor.fx`.
- **Lens preset lineage** - `US5161060A` (Watz, Summilux-M 35/1.4 ASPH), `DE485798` (Merte, Biotar, the
  Helios 44-2's ancestor), the Nikon 58/1.2 lineage behind the Noct-Nikkor, `JP 2020-38295` (RF 50/1.2L) and
  the Cooke Triplet patents behind the Rollei 35 and Olympus Trip 35. These fix the focal length, wide-open
  f-number and element count only; blade counts and coatings come from mechanical datasheets, and the cat-eye
  amounts from this project's own traced corners.
- **TreyM, SHADERDECK/FILMDECK and Pascal Gilcher, METEOR** - behavior references for how a profile-based
  emulation is organized in ReShade. No code was copied: both are proprietary.

## Color science

- **Bjorn Ottosson, Oklab (2020)** - the matrix pair and the cube-root form behind `HC_Color.fxh`'s default working
  space, and the reason it is the default: hue-linear across most of the wheel for about 80 ALU, with no PQ or XYZ
  round trip. The constants are transcribed, and the harness checks them against a NumPy-free reference.
- **ITU-R BT.2100** - the BT.2020 primaries, the ST.2084 PQ transfer, and the two integer `/4096` matrices that
  derive ICtCp. Read from a secondary restatement of the derivation: the ITU document itself is paywalled and was
  not read, so `run_tests.py` pins the properties a wrong matrix would break (the row sums, and `c1 = c3 - c2 + 1`)
  rather than claiming more provenance than there is.
- **Ebner and Fairchild, IPT (1998)** - the XYZ-to-LMS and LMS-to-IPT matrices and the 0.43 exponent, exposed as the
  hue-linear working-space option because its `I` is not luminance.
- **CIE 1976 L\*a\*b\*** - the 0.008856 / 7.787 piecewise fit used by the legacy CIELAB option, normalized to 1.0 at
  white so one set of operators drives all five spaces.
- **Kim et al. (2002), cubic spline fit of the Planckian locus** - the CCT-to-chromaticity fit behind the
  `Temperature` slider, valid 1667 K to 25000 K, which is the fit most camera firmware uses.
- **Adobe's published tone-control ordering (Camera Raw / Lightroom)** - the statement that Exposure, Highlights,
  Shadows and Contrast must run in that order because the recovery stages are image-adaptive. `HC_Mastering`'s chain
  follows it, and the UI order follows the panel the audience already knows.
- **Marty McFly, iMMERSE Pro: ReGrade** - the architectural reference for a baked-LUT grade in ReShade, and the
  source of the measurable claim this one improves on: ReGrade rebuilds its table every frame, `HC_Mastering`
  rebuilds only when a hashed control moves. No code was copied; ReGrade is proprietary.
- **Troy Sobotka, AgX** and **Liam Collod, AgXc** - the display-render-transform design, and its README statement of
  the scene-referred limitation that makes an AgX stage here a look rather than a correction. The tonescale in
  `HC_Mastering.fx` uses the config parameters from Sobotka's own notebook: -10..+6.5 EV around an 0.18 middle grey,
  power 1.5, slope 2.4, with the sigmoid in its exact form and an odd extension for negative inputs (the reference
  leaves those undefined). The gamut inset is derived from the documented 20% global compression rather than lifted
  from Blender's per-channel matrices, so this is AgX's shape, not its bit-exact numbers - stated in the header and
  in the control's tooltip too.

- **El-Greco1541, FlexAgX (MIT)** - the proof that a compute-shader luminance histogram is even possible in ReShade:
  an `R32U` texture with `storage2D<uint>` and `atomicAdd`, which is what makes `HC_AutoExposure`'s meter possible
  at all. Its adaptation also contributed the ideas the meter borrows - a clip guard that backs off when too much of
  the frame is already white, and snapping rather than ramping across a hard cut. `HC_AutoExposure` is written from
  scratch and shares no code with it, but the construction and several of the control ideas are its, under MIT.
- **ISO 2720 (reflected-light metering)** - EV100 = log2(L * 100 / K), with K around 12.5 for camera meters and 14
  for separate meters. `HC_AutoExposure`'s `Calibration` control applies exactly that difference and no more,
  because a display-referred buffer cannot support the rest of the standard's absolute chain.
- **Unreal Engine eye adaptation** - the `LowPercent` percentile trimming, the asymmetric `SpeedUp` 3.0 against
  `SpeedDown` 1.0, the brightness clamps and the EV clamp that exist to stop a cutscene pumping the exposure.
- **Unity HDRP** - the two-sided percentile exclusion (low and high trims together), the 128-bin histogram, and the
  rule to fall back to a fixed exposure when post-process history is lost.
- **RED camera documentation** - the metering read areas the modes imitate: spot around 5% of the sensor, center
  around 25%, average the whole frame.

## Tooling

- **CeeJayDK, SweetOpt (sopt)** - the rewrite search that produced `pow(s, 1.5)` to `s * sqrt(s)` and the
  `mad` constant folds, and surveyed 141 regions of the depth of field for cheaper equivalents. It was run over
  `HC_Mastering.fx` and `HC_Color.fxh` too (184 regions, report in `sopt-out/`): 3215 -> 2863 cost just from folding
  four constant `pow` chains in the AgX sigmoid into literals, which is the kind of win the tool cannot see because
  its regions are single statements. Its own remaining suggestions took it to 2634, all of them on bake-only paths,
  and two were declined for reasons recorded in `_dev/MASTERING-PLAN.md`.
- **ReShade 6.8, DXVK/Proton and Mesa RADV** - the environment every measurement in these notes was taken
  in.

## Textures

- The kernels in `Textures/Kernels`, the dust map in `Textures/LensDirt` and the sensor fixed-pattern maps in
  `Textures/Sensor` were made for this project.

