# Credits and references

What this project was built with, read, or measured against, and what each thing contributed. **Nothing here is copied
code unless it says so.** Paths under `_dev/` are the author's working notes and tooling, which are not published - they
are provenance for the claims below, not files you can open in a clone.

## Depth of field

| reference | what it gave |
|---|---|
| Potmesil & Chakravarty, *Synthetic Image Generation with a Lens and Aperture Camera Model* (1981) | the layered near/far model this follows |
| Sheng et al., *Dr.Bokeh* (arXiv 2308.08843) | colour bleeding and partial occlusion at boundaries |
| AMD FidelityFX DoF 1.1 | half-res gather, CoC dilation, bilateral down/upsampling |
| Unreal, Cinematic Depth of Field | near/far split, dilated CoC, the `Occlusion` idea behind `Halo Spread` |
| Abadie, *A Life of a Bokeh* (SIGGRAPH 2018) | UE4 DiaphragmDOF, and what a real aperture does at the frame edge |
| Kleber Garcia, *Circular Separable DoF*, with Niemitalo's notes | the separable family and why a hard disc does not suit it |
| Ahmadi, BokehDepthOfField | the three gather families side by side; the 48-sample gather |
| *GPU Zen*, Practical Gather-based Bokeh DoF | the sampling pattern and weighting |
| Gustafsson, *Bokeh depth of field in a single pass* | the alternative, and why it is not used |
| Wronski | why hard-edged discs need a high rank, and why a gather suits a pre-made kernel |
| OtisFX CinematicDOF (BSD-3-Clause) | control-set reference |
| iMMERSE / MartysMods DoF (Pascal Gilcher) | behaviour and layout reference |
| Scratchapixel, *Bokeh effect* | the thin-lens derivation behind `CoCPixels` |
| Wikipedia *Bokeh - Emulation*, Stanford EE367 report | survey of real-time methods and their artifacts |
| lenssimulator.photo/bokeh | interactive reference for sanity-checking the pupil model |

## Bloom and convolution

| reference | what it gave |
|---|---|
| Unreal, Bloom Convolution | the effect implemented, and its control set |
| Francisco Letterio, *FFT Bloom Optimized to the Bone* | Hermitian packing, butterfly exchange, channel preload, FFTShift. The largest single influence on the bloom |
| RealBloom (bean-mhm), StellarWarp's convolution bloom | behavioural references |
| iMMERSE FFT Bloom (Pascal Gilcher) | settings reference |
| crosire, ReShade and reshade-shaders | the platform and FX compiler; the offline checker is built from ReShade's own `reshadefx` at v6.8.0 |

## Lens dust

| reference | what it gave |
|---|---|
| Willson, Maimone, Johnson, Scherr, *An optical model for image artifacts produced by dust particles on lenses* (iSAIRAS 2005) | a speck scatters the light it blocks over the whole aperture rather than dimming locally - the wing in `BakePSFCS` |
| - | the dirt map itself is **synthesised**, not photographed: `HC_LensDirt.fxh` builds specks, clusters, smudges, water-spot rings, fibres, scratches, wipe and grain from a stateless hash. A plausible surface, not a scan of one |

## Lens filters

| reference | what it gave |
|---|---|
| Beer-Lambert absorption, `T = exp2(-density * eps)` per channel | the ND half: dyes differ, so a filter's cast grows with density |
| the diffusion families (Pro-Mist, Black Pro-Mist, Glimmerglass, Black Diffusion FX) as their makers and the cinematography literature describe them | four modes, including the halation ordering working cinematographers give. Follows the descriptions, not a measurement of any one filter |
| near-infrared contamination in ND glass | IR leaks past ~700 nm and dominates once the visible signal is cut by 64x - which is why the IRND flag belongs to the preset, not the scene |
| Malus's law and the variable-ND cross | the azimuth term behind the four-lobed X. Not a full polarization renderer |

The absorption coefficients are illustrative values chosen to reproduce the described behaviour; a real filter is a
measured spectral curve, and two samples of one model differ.

## Coating, halation, vignetting

| reference | what it gave |
|---|---|
| Fresnel reflectance per air-glass surface, quarter-wave coating | ~4% reflected uncoated, ~1.5% single MgF2, ~0.2% modern - the basis of `HC_LensCoating`, and why a single coat reflects amber-magenta |
| film halation as described in cinematography literature | light past the emulsion reflecting off the base; wide, red-orange, a separate effect from the bloom. Sensor-stack halation is the same shape at a smaller radius |
| the cos^4 chief-ray law | the corner of a 50 mm loses 0.5 EV, an 85 mm 0.18 EV - correct, and invisible, hence the second term |
| optical (barrel) vignetting | an oblique bundle is cut by barrel length, so a fast prime loses 1.5-2.5 EV wide open and clears as it stops down. Modelled on the aperture; the focal-length dependence is held constant, which is the simplification |
| - | **not modelled:** sensor micro-lens / chief-ray-angle falloff. No published curve per sensor to drive it |

## Camera and sensor emulation

| reference | what it gave |
|---|---|
| manufacturer colour-science documentation | published primaries for ARRI Wide Gamut 3, Canon Cinema Gamut, Sony S-Gamut3.Cine, Panasonic V-Gamut, RED Wide Gamut RGB, Blackmagic Wide Gamut Gen 5, Fujifilm F-Gamut. Matrices are derived from them, not dialled by taste; tone and saturation are class-typical, not measured |
| Display P3 and the Samsung ISOCELL GNK | the phone body: DCI-P3 primaries against D65, 1/1.31", 1.20 um, Smart-ISO Pro. Read noise and full well are estimated |
| ARRI's published LogC3 matrix | the cross-check that caught a sign error: Wide Gamut 3's blue sits outside the spectral locus (y = -0.1020), and deriving with the wrong sign reproduces a well-formed matrix that is 0.46 wrong in the red row |
| EMVA 1288 / photon transfer curve | the split into shot noise and a signal-independent read floor |
| lens preset lineage: `US5161060A`, `DE485798`, Nikon 58/1.2, `JP 2020-38295`, Cooke Triplet patents | focal length, wide-open f-number and element count. Blade counts and coatings come from datasheets; cat-eye amounts from this project's own traced corners |
| TreyM (SHADERDECK/FILMDECK), Pascal Gilcher (METEOR) | how a profile-based emulation is organised in ReShade. Proprietary; no code copied |

## Colour science and metering

| reference | what it gave |
|---|---|
| Bjorn Ottosson, Oklab (2020) | the default working space: hue-linear for ~80 ALU, no PQ or XYZ round trip. Constants transcribed; harness-checked |
| ITU-R BT.2100 | BT.2020 primaries, the ST.2084 curve and the ICtCp matrices. Read from a secondary restatement - the harness pins the properties instead of claiming more provenance than there is |
| Ebner & Fairchild, IPT (1998) | the second hue-linear working space, because its `I` is not luminance |
| CIE 1976 L\*a\*b\* | the legacy CIELAB option |
| Kim et al. (2002) | the Planckian-locus spline behind the temperature control |
| Adobe's published tone-control ordering | why Exposure, Highlights, Shadows and Contrast run in that order |
| Marty McFly, iMMERSE ReGrade | the baked-LUT architecture, and the measurable claim this improves on: ReGrade rebuilds every frame, `HC_Mastering` only when a hash changes. Proprietary; no code copied |
| Troy Sobotka (AgX), Liam Collod (AgXc) | the display-render-transform design and its stated scene-referred limitation. Tone parameters from Sobotka's notebook; the gamut inset is derived from the documented 20% compression, so this is AgX's shape, not its bit-exact numbers |
| El-Greco1541, FlexAgX (MIT) | the proof that a compute-shader histogram works in ReShade at all (`R32U` + `storage2D<uint>` + `atomicAdd`), plus the clip guard and the snap-across-a-cut idea. `HC_AutoExposure` is written from scratch and shares no code, but the construction and several control ideas are its |
| ISO 2720 (reflected-light metering) | `Calibration`'s K 12.5 / 14 difference, and no more - a display-referred buffer cannot support the rest |
| Unreal eye adaptation, Unity HDRP | percentile trimming, the asymmetric two-rate chase, the clamps, and the fallback when history is lost |
| RED camera documentation | the metering read areas the modes imitate |

## Debanding and dither

| reference | what it gave |
|---|---|
| haasn's deband, as JPulowski ported it to ReShade (`Deband.fx`) | the sub-LSB dither amplitude and the "fraction of one output code" convention, which the harness pins. The gradient-aware half was implemented and removed - a 16 px mean ghosted the frame; that history is in the development notes |
| lilium, `lilium__blue_noise_dithering.fx` | the case for blue noise, and that dither strength should vary with code value. Its mask was the missing piece for a while; the pack now generates its own (below) rather than shipping someone else's |
| Ulichney, *The void-and-cluster method for dither array generation* (1993); FFmpeg's `vf_latticepal` | the rank-ordered void-and-cluster construction behind `Textures/BlueNoiseHC512.png` - sigma 1.5 over a radius of 7 on a torus, then the three ranking phases that make the histogram exactly uniform. The mask is generated rather than taken from another pack; the generator stays in the development tree, and what ships is the mask, whose statistics the harness measures |

## Tooling and environment

| reference | what it gave |
|---|---|
| CeeJayDK, SweetOpt (sopt) | the rewrite search behind several constant folds; a later pass over the whole pack (1217 regions) found nothing left that the driver's own compiler does not already do, and its declined suggestions are recorded in the development notes |
| ReShade 6.8, DXVK/Proton, Mesa RADV | the environment every measurement was taken in |

## Textures

The kernels in `Textures/Kernels` and the sensor fixed-pattern maps in `Textures/Sensor` were made for this project. The
lens dust is no longer a texture - it is synthesised on the GPU by `HC_LensDirt.fxh`, so the repo ships no dust map;
`Textures/LensDirt/dust.png` is retired.
