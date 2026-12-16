# Credits and references

What this project was built with, read, or measured against, and what each thing contributed. **Nothing here is copied
code unless it says so.** Paths under `_dev/` are the author's working notes and tooling, which are not published - they
are provenance for the claims below, not files you can open in a clone.

## Credits and thanks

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

## Depth of field

| reference | what it gave |
|---|---|
| Potmesil & Chakravarty, *Synthetic Image Generation with a Lens and Aperture Camera Model* (1981) | the layered near/far model this follows |
| Sheng et al., *Dr.Bokeh* (arXiv 2308.08843) | colour bleeding and partial occlusion at boundaries |
| AMD FidelityFX DoF 1.1 | half-res gather, CoC dilation, bilateral down/upsampling |
| Blender EEVEE, `dof_gather_lib.glsl` (GPL - read, never copied) | near/far accumulators and the bokeh lookup |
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
| the diffusion families (Pro-Mist, Black Pro-Mist, Glimmerglass, Black Diffusion FX) as their makers and the cinematography literature describe them | four modes, ordered as working cinematographers describe them. Follows the descriptions, not a measurement of any one filter |
| near-infrared contamination in ND glass | IR leaks past ~700 nm and dominates once the visible signal is cut by 64x - which is why the IRND flag belongs to the preset, not the scene |
| Malus's law and the variable-ND cross | the azimuth term behind the four-lobed X. Not a full polarization renderer |

The absorption coefficients are illustrative values chosen to reproduce the described behaviour; a real filter is a
measured spectral curve, and two samples of one model differ.

## Coating and vignetting

| reference | what it gave |
|---|---|
| Fresnel reflectance per air-glass surface, quarter-wave coating | ~4% reflected uncoated, ~1.5% single MgF2, ~0.2% modern - the basis of `HC_LensCoating`, and why a single coat reflects amber-magenta |
| the cos^4 chief-ray law | the corner of a 50 mm loses 0.5 EV, an 85 mm 0.18 EV - correct, and invisible, hence the second term |
| optical (barrel) vignetting | an oblique bundle is cut by barrel length, so a fast prime loses 1.5-2.5 EV wide open and clears as it stops down. Modelled on the aperture; the focal-length dependence is held constant, which is the simplification |
| - | **not modelled:** sensor micro-lens / chief-ray-angle falloff. No published curve per sensor to drive it |

## Camera and sensor emulation

| reference | what it gave |
|---|---|
| manufacturer colour-science documentation | published primaries for ARRI Wide Gamut 3, Canon Cinema Gamut, Sony S-Gamut3.Cine, Panasonic V-Gamut, RED Wide Gamut RGB, Blackmagic Wide Gamut Gen 5, Fujifilm F-Gamut. Matrices are derived from them, not dialled by taste; tone and saturation are class-typical, not measured |
| published lens specifications | focal length, maximum aperture and iris blade count for every lens row: Google's
  Pixel 9 camera page (f/1.68, 82 degrees on a 1/1.31 inch sensor - 7.05 mm, and 25 mm equivalent confirms it),
  Sony's DCR-VX1000 sheet (10x 5.9-59 mm f/1.6; the 4.1 in that document is zoom speed in seconds, not focal
  length), ARRI's Ultra Prime technical data (32 mm T1.9, Distagon, T22) and FD Times' ZEISS book (nine iris
  blades on the Ultra Primes, rounded), Canon's RF lens pages (10 circular blades on the 50/1.2L, 9 on the
  85/1.2L). The Helios 44-2's eight blades are why it is nicknamed the eight-blade monster. Values that no source
  states - distortion, exit pupil, apodisation, the aberration weights - remain [EMPIRICAL] |
| SMPTE 170M / Rec.601 | SMPTE-C, the 525-line broadcast gamut the VX1000 recorded in. Smaller than Rec.709 and more orange in the red, so its matrix has sub-unit diagonals - which is the point: an SD camcorder clips in a different place from an HD one |
| HasselbladRGB.icc, as decoded from Phocus and measured | Hasselblad's own space, which it does not publish as primaries. D50 XYZ columns, Bradford-adapted to D65; it encloses Adobe RGB (1998) on every primary. Before this the row was a second copy of the Fuji one |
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

## Shutter and motion

| reference | what it gave |
|---|---|
| McGuire et al., *A reconstruction filter for plausible motion blur* (I3D 2012) | the temporal reconstruction model for shutter blur |
| Guertin et al., *A Fast and Stable Feature-Aware Motion Blur Filter* (2014) | feature-aware filtering; the reason the design favours outlier rejection and smoothing |
| Baker & Matthews, *Lucas-Kanade 20 years on* (IJCV 2004) | the inverse-compositional Lucas-Kanade formulation and eigenvalue prior behind the LKStep refinement; a full optical-flow solve over the field was still rejected as too costly for shutter blur |
| GPUOpen, variance-guided motion blur | motion-vector confidence and outlier handling reference |
| Stoatworks Labs, `readout` (FFGL/OpenFX) | the row-scan timing convention for rolling shutter and flicker |
| *Rolling-Shutter-Aware Differential SfM and Image Rectification* (ICCV 2017) | rolling-shutter geometry background |
| *Rolling Shutter Inversion* (TPAMI 2022), *Context-Aware Video Reconstruction for Rolling Shutter Cameras* (CVPR 2022) | the rolling-shutter removal and reconstruction literature reviewed |
| *Calibration-free rolling shutter removal* (ICCP 2012) | the calibration-free row-timing baseline |
| *Real-Time Motion Blur Using Multi-Layer Motion Vectors* (Applied Sciences 2024) | multi-layer motion-vector practice |
| Imatest EI2020, IEEE P2020 (EI2022), Zenodo 2026 PWM banding, ISET-LFM EI2026 | flicker metrics, duty harmonics and the exposure-window integral |
| Lumenite, `lumenite_Kernel.fx` (read; parameters adapted) | the LKStep inverse-compositional Lucas-Kanade step (8x8 block, 6x6 Gaussian window sigma 2, 2 iterations, eigenvalue prior 0.02 + 7e-7 floor), ZMSAD 3x3 patch cost, `BilateralMedian9` (read as the comparison for the vector-median choice), and the SDF arrow-grid debug view shape (`MotionToColor` colour field, confidence heat ramp) |
| iMMERSE / MartysMods `LAUNCHPAD` (read; layout reference) | the debug-menu pattern (All / Optical Flow / Optical Flow Vectors quadrants) and flow-vector visualisation; its compile-time `LAUNCHPAD_DEBUG_OUTPUT` gate is mirrored by `HC_MOTION_DEBUG` |
| ZenteonFX, `Zenteon_Motion.fx` (read; the 8-tap filter is adapted) | the DUSample 8-tap anti-aliasing downsample (its uninitialised accumulator is fixed here) |
| Bart Wronski, *Fast GPU-friendly anti-aliasing downsampling filter* (2022) | the tap positions, weights and ringing clamp of the downsample |
| *A reconstruction filter for plausible motion blur* etc. above | the motion-blur consumer; the matcher itself now follows the feature-aware reject/smooth reading |

## Monitoring scopes

| reference | what it gave |
|---|---|
| filmcraft-scopes (storytold) | the waveform/parade/histogram/vectorscope conventions, the 123-degree skin-tone line and the 75% / 100% target-box idea; a behaviour reference only, no code shared |
| Panasonic VariCam 35 manual, False Color and EL Zone sections | the scene-referred, stop-based false-color semantics that keep EL Zone out of `HC_Scopes` until a pre-look tap exists (not implemented) |
| ReShade runtime, `enabled_in_screenshot` technique annotation | skipping the scope technique while a screenshot is saved |
| the R32U + `storage2D<uint>` + `atomicAdd` histogram construction proved by El-Greco1541's FlexAgX (credited above) | the compute histogram pattern the scopes reuse |

## Debanding and dither

| reference | what it gave |
|---|---|
| haasn's deband, as JPulowski ported it to ReShade (`Deband.fx`) | the sub-LSB dither amplitude and the "fraction of one output code" convention, which the harness pins. The gradient-aware half was implemented and removed - a 16 px mean ghosted the frame; that history is in the development notes |
| lilium, `lilium__blue_noise_dithering.fx` | the case for blue noise, and that dither strength should vary with code value. Its mask was the missing piece for a while; the pack now generates its own (below) rather than shipping someone else's |
| Ulichney, *The void-and-cluster method for dither array generation* (1993); FFmpeg's `vf_latticepal` | the rank-ordered void-and-cluster construction behind `Textures/BlueNoiseHC512.png` - sigma 1.5 over a radius of 7 on a torus, then the three ranking phases that make the histogram exactly uniform. The mask is generated rather than taken from another pack; the generator stays in the development tree, and what ships is the mask, whose statistics the harness measures |

## Optics calibration - the defaults

Where each shipped default's number comes from. Two independent literature passes over the same questions were used to
cross-check these; where they agreed the number is treated as settled, and where they disagreed it is recorded in the
development notes rather than averaged.

| reference | what it gave |
|---|---|
| ISO 9358:1994, *Veiling glare of image forming systems* | the definition of veiling glare and its index, and the 1-10 % band a real lens spans. `Veiling Glare` sits at the low end of it |
| Imatest's VG19 / ISO 18844 flare charts | the measured figure for a modern multicoated zoom: 0.39-0.45 % of the scene, 0.56 % with a single-coated UV filter. That range is the default |
| Hullin et al., *A Framework for the Analysis of Multiple Scattering in Participating Media* / ghost transport, SIGGRAPH 2011 | ghost irradiance as `R1 R2 * (A_img / A_ghost)`: why the aperture average supplies the defocus term and the control has to carry `R^2` |
| Fresnel reflectance per air-glass surface | 0.2-0.5 % per surface modern, ~1.3 % single MgF2, ~4 % bare glass - the ghost amplitudes the `Ghosts` tooltip compares against |
| Babinet's principle and Mie extinction, after Bohren & Huffman | `Q_ext = 2` for particles far larger than the wavelength: half absorbed, half diffracted forward, with the first zero at `1.22 lambda / D`. The whole dust wing follows from it |
| Lensrentals' contaminated-lens tests (Roger Cicala) | that ordinary front-element dust costs no measurable transmission or contrast, which is why the lens is clean by default |
| ISO 12232 (SOS) and the Sony IMX410 datasheet | the exposure headroom and the 24.63 MP / 5.94 um figures the grain calibration is computed against |
| EMVA 1288 | the dark-current convention, and the only primary sensor measurement found (0.13 e-/s at 20 C on a machine-vision part) |
| Jim Kasson's OLPF measurements | a 24 MP stack splits the beam 0.5-0.71 px, i.e. 29-57 % of the contrast at Nyquist. The `Anti-alias` default is 0.35 |
| Dr Hubert Nasse (Zeiss) on bokeh and spherical aberration | the sign convention and the edge-to-centre behaviour of a bokeh disc, and that the shape factor falls as `1/N^2` with aperture |
| ITU-R BT.2408 | graphics white at 203 cd/m2 - considered and declined, because seven of the effect's eight call sites already meant 100 and moving them would shift every preset |
| Panavision C-Series and Cooke Anamorphic /i SF notes | that the horizontal streak is a front-anamorphot signature, which is why `Streak` defaults to zero on a prime |
| Malus's law through crossed polarisers | the signed quadrupole a variable ND shows, and its growth with the angle of incidence - corners measured at -0.63 / +0.51 EV for a 50 mm at 6 stops |

## Tooling and environment

| reference | what it gave |
|---|---|
| CeeJayDK, SweetOpt (sopt) | the rewrite search behind several constant folds; a later pass over the whole pack (1217 regions) found nothing left that the driver's own compiler does not already do, and its declined suggestions are recorded in the development notes |
| ReShade 6.8, DXVK/Proton, Mesa RADV | the environment every measurement was taken in |

## Textures

The kernels in `Textures/Kernels` and the sensor fixed-pattern maps in `Textures/Sensor` were made for this project. The
lens dust is no longer a texture - it is synthesised on the GPU by `HC_LensDirt.fxh`, so the repo ships no dust map;
`Textures/LensDirt/dust.png` is retired.
