# Credits and references

What this project was built with, read, or measured against, and what each source contributed.

Nothing here is copied code unless stated. "Read" means consulted for behaviour, math or layout only. Paths under
`_dev/` are the author's unpublished working notes and tooling, cited only as provenance. `[EMPIRICAL]` marks values
chosen by visual or harness comparison, or estimated by the author, rather than taken from a published measurement.

## Depth of field

| Reference | Contribution |
|---|---|
| Potmesil & Chakravarty, *Synthetic Image Generation with a Lens and Aperture Camera Model* (1981) | The layered near/far model this effect follows. |
| Sheng et al., *Dr.Bokeh* ([arXiv 2308.08843](https://arxiv.org/abs/2308.08843)) | Colour bleeding and partial occlusion at boundaries. |
| AMD FidelityFX DoF 1.1 | Half-resolution gather, CoC dilation, bilateral down/upsampling. |
| Blender EEVEE, `dof_gather_lib.glsl` (GPL; read only) | Near/far accumulators and the bokeh lookup. |
| Unreal, Cinematic Depth of Field | Near/far split, dilated CoC, and the `Occlusion` idea behind `Halo Spread`; UE5 DiaphragmDOF's ring-bucket occlusion, full-res recombine and 3x3 median postfilter informed the gather audit. |
| Unity HDRP DoF | Per-tile layer-border membership/overlap and full-res CoC combine reference. |
| Call of Duty: Advanced Warfare scatter-as-gather DoF (Jimenez, 2014) | The scatter/gather framing and tile-bounded reference. |
| Abadie, *A Life of a Bokeh* (SIGGRAPH 2018) | UE4 DiaphragmDOF, and what a real aperture does at the frame edge. |
| Kleber Garcia, *Circular Separable DoF* (with Niemitalo's notes) | The separable family and why a hard disc does not suit it. |
| Ahmadi, BokehDepthOfField | The three gather families side by side; the 48-sample gather. |
| *GPU Zen*, Practical Gather-based Bokeh DoF | The sampling pattern and weighting. |
| Gustafsson, *Bokeh depth of field in a single pass* | The alternative, and why it is not used. |
| Bart Wronski (bokeh/DoF write-ups) | Why hard-edged discs need a high rank, and why a gather suits a pre-made kernel. |
| OtisFX CinematicDOF (BSD-3-Clause) | Control-set reference. |
| iMMERSE / MartysMods DoF (Pascal Gilcher) | Behaviour and layout reference. |
| Scratchapixel, *Bokeh effect* | The thin-lens derivation behind `CoCPixels`. |
| Wikipedia, [*Bokeh*](https://en.wikipedia.org/wiki/Bokeh) (Emulation section); Stanford EE367 report | Survey of real-time methods and their artifacts. |
| lenssimulator.photo/bokeh | Interactive reference for sanity-checking the pupil model. |

## Bloom and convolution

| Reference | Contribution |
|---|---|
| Unreal, Bloom Convolution | The effect implemented and its control set. |
| Francisco Letterio, *FFT Bloom Optimized to the Bone* | Hermitian packing, butterfly exchange, channel preload and FFTShift. The largest single influence on the bloom. |
| RealBloom (bean-mhm); StellarWarp's convolution bloom | Behavioural references. |
| iMMERSE FFT Bloom (Pascal Gilcher) | Settings reference. |

## Lens dust

| Reference | Contribution |
|---|---|
| Willson, Maimone, Johnson, Scherr, *An optical model for image artifacts produced by dust particles on lenses* (iSAIRAS 2005) | A speck scatters the light it blocks over the whole aperture rather than dimming locally; this is the wing in `BakePSFCS`. |
| This project, `HC_LensDirt.fxh` | The dirt map is synthesised, not photographed: specks, clusters, smudges, water-spot rings, fibres, scratches, wipe and grain from a stateless hash. A plausible surface, not a scan of one. |

## Lens filters

| Reference | Contribution |
|---|---|
| Beer-Lambert absorption, `T = exp2(-density * eps)` per channel | The ND half: dyes differ, so a filter's cast grows with density. The coefficients are illustrative `[EMPIRICAL]` values. |
| Diffusion families (Pro-Mist, Black Pro-Mist, Glimmerglass, Black Diffusion FX), as makers and cinematography literature describe them | Four modes, ordered as working cinematographers describe them. Follows descriptions, not a measurement of any one filter. |
| Near-infrared contamination in ND glass | IR leaks past ~700 nm and dominates once the visible signal is cut by 64x; this is why the IRND flag belongs to the preset, not the scene. |
| Malus's law and the variable-ND cross | The azimuth term behind the four-lobed X. Not a full polarisation renderer. |

The absorption coefficients are illustrative values chosen to reproduce the described behaviour; a real filter is a
measured spectral curve, and two samples of one model differ.

## Coating and vignetting

| Reference | Contribution |
|---|---|
| Fresnel reflectance per air-glass surface; quarter-wave coating | ~4% reflected uncoated, ~1.3-1.5% single MgF2, 0.2-0.5% modern multilayer. Basis of `HC_LensCoating`, and why a single coat reflects amber-magenta. Ranges depend on coating design and wavelength. |
| Cos^4 chief-ray law | The corner of a 50 mm loses 0.5 EV, an 85 mm 0.18 EV: correct, and invisible, hence the second term. |
| Optical (barrel) vignetting | An oblique bundle is cut by barrel length, so a fast prime loses 1.5-2.5 EV wide open and clears as it stops down. The range is `[EMPIRICAL]`; focal-length dependence is held constant. |

## Monitoring scopes

| Reference | Contribution |
|---|---|
| filmcraft-scopes (storytold; MIT/Apache-2.0) | Waveform/parade/histogram/vectorscope conventions, the 123-degree skin-tone line and the 75% / 100% target-box idea. Behaviour reference only; no code shared. |
| Panasonic VariCam 35 manual, False Color and EL Zone sections | Scene-referred, stop-based false-colour semantics that keep EL Zone out of `HC_Scopes` until a pre-look tap exists (not implemented). |
| ReShade runtime, `enabled_in_screenshot` annotation | Skipping the scope technique while a screenshot is saved. |
| El-Greco1541, FlexAgX ([GitHub](https://github.com/El-Greco1541/FlexAgX); MIT) | The R32U + `storage2D<uint>` + `atomicAdd` histogram construction, clip guard and snap-across-a-cut idea. `HC_AutoExposure` is written from scratch and shares no code, but the construction and several control ideas are its. |

## Debanding and dither

| Reference | Contribution |
|---|---|
| haasn's deband, as JPulowski ported it to ReShade (`Deband.fx`; GPL-2.0-or-later, read only) | The sub-LSB dither amplitude and the "fraction of one output code" convention, which the harness pins. The gradient-aware variant was dropped (see development notes). |
| Ulichney, *The void-and-cluster method for dither array generation* (1993); FFmpeg's `vf_latticepal` | The rank-ordered void-and-cluster construction behind `Textures/BlueNoiseHC512.png`: sigma 1.5 over a radius of 7 on a torus, then the three ranking phases that make the histogram exactly uniform. The mask is generated rather than taken from another pack; the generator stays in the development tree. |

## Camera and sensor emulation

| Reference | Contribution |
|---|---|
| Manufacturer colour-science documentation | Published primaries for ARRI Wide Gamut 3, Canon Cinema Gamut, Sony S-Gamut3.Cine, Panasonic V-Gamut, RED Wide Gamut RGB, Blackmagic Wide Gamut Gen 5 and Fujifilm F-Gamut. Matrices are derived from them, not dialled by taste; tone and saturation are class-typical, not measured. |
| Published lens specifications | Focal length, maximum aperture and iris blade count for every lens row. Details under [Lens-row sources](#lens-row-sources). |
| SMPTE 170M / Rec.601 | SMPTE-C, the 525-line broadcast gamut the VX1000 recorded in. Smaller than Rec.709 and more orange in the red, so its matrix has sub-unit diagonals. That is the point: an SD camcorder clips in a different place from an HD one. |
| HasselbladRGB.icc, decoded from Phocus and measured | Hasselblad's own space, which it does not publish as primaries. D50 XYZ columns, Bradford-adapted to D65; encloses Adobe RGB (1998) on every primary. |
| Display P3 and the Samsung ISOCELL GNK | The phone body: DCI-P3 primaries against D65, 1/1.31", 1.20 um, Smart-ISO Pro. Read noise and full well are `[EMPIRICAL]` estimates. |
| ARRI's published LogC3 matrix | The cross-check that caught a sign error: Wide Gamut 3's blue sits outside the spectral locus (y = -0.1020); deriving with the wrong sign gives a matrix 0.46 wrong in the red row. |
| EMVA 1288 / photon transfer curve | The split into shot noise and a signal-independent read floor. |
| `US5161060A`; `DE485798`; `JP 2020-38295`; Nikon 58/1.2; Cooke Triplet patents | Lens prescriptions: focal length, wide-open f-number and element count. Blade counts and coatings come from datasheets; cat-eye amounts from this project's traced corners. |

#### Lens-row sources

- Google's Pixel 9 camera page: f/1.68, 82 degrees on a 1/1.31 inch sensor = 7.05 mm; the 25 mm equivalent confirms it.
- Sony's DCR-VX1000 sheet: 10x 5.9-59 mm f/1.6. The "4.1" in that document is zoom speed in seconds, not focal length.
- ARRI's Ultra Prime technical data: 32 mm T1.9, Distagon, T22; FD Times' ZEISS book gives nine iris blades on the Ultra Primes (rounded).
- Canon's RF lens pages: 10 circular blades on the 50/1.2L, 9 on the 85/1.2L.
- Helios 44-2: the eight-blade claim still needs its datasheet source recorded.
- Values no source states (distortion, exit pupil, apodisation, aberration weights) remain `[EMPIRICAL]`.

## Colour science and metering

| Reference | Contribution |
|---|---|
| [Bjorn Ottosson, Oklab](https://bottosson.github.io/posts/oklab/) (2020; MIT) | The default working space: hue-linear for ~80 ALU, no PQ or XYZ round trip. Constants transcribed; harness-checked. |
| [ITU-R BT.2100](https://www.itu.int/rec/R-REC-BT.2100) | BT.2020 primaries, the ST.2084 curve and the ICtCp matrices. Read via a secondary restatement; the harness pins the properties instead of claiming more provenance than there is. |
| Ebner & Fairchild, IPT (1998) | The second hue-linear working space, because its `I` is not luminance. |
| CIE 1976 L\*a\*b\* | The legacy CIELAB option. |
| Kim et al. (2002) | The Planckian-locus spline behind the temperature control. |
| Adobe's published tone-control ordering | Why Exposure, Highlights, Shadows and Contrast run in that order. |
| Marty McFly, iMMERSE ReGrade (proprietary) | The baked-LUT architecture, and the measurable claim this improves on: ReGrade rebuilds every frame, `HC_Mastering` only when a hash changes. No code copied. |
| Troy Sobotka (AgX), Liam Collod (AgXc) | The display-render-transform design and its stated scene-referred limitation. Tone parameters from Sobotka's notebook; the gamut inset is derived from the documented 20% compression, so this is AgX's shape, not its bit-exact numbers. |
| El-Greco1541, FlexAgX (MIT) | The proof that a compute-shader histogram works in ReShade, plus the clip guard and cut-snap idea. See [Monitoring scopes](#monitoring-scopes). |
| ISO 2720 (reflected-light metering) | `Calibration`'s K 12.5 / 14 difference, and no more; a display-referred buffer cannot support the rest. |
| Unreal eye adaptation; Unity HDRP | Percentile trimming, the asymmetric two-rate chase, the clamps, and the fallback when history is lost. |
| RED camera documentation | The metering read areas the modes imitate. |

## Shipped defaults

Where each shipped default's number comes from. Two independent literature passes were used to cross-check these;
where they disagreed it is recorded in the development notes rather than averaged.

| Reference | Contribution |
|---|---|
| ISO 9358:1994, *Veiling glare of image forming systems* | Definition of veiling glare and its index, and the 1-10% band a real lens spans. `Veiling Glare` sits at the low end. |
| Imatest's VG19 / ISO 18844 flare charts | Measured figure for a modern multicoated zoom: 0.39-0.45% of the scene, 0.56% with a single-coated UV filter. That range is the default. |
| [Hullin et al., *Physically-Based Real-Time Lens Flare Rendering*](https://doi.org/10.1145/1964921.1965003) (SIGGRAPH 2011) | Ghost irradiance as `R1 R2 * (A_img / A_ghost)`: why the aperture average supplies the defocus term and the control carries `R^2`. |
| Fresnel reflectance per air-glass surface | 0.2-0.5% per surface modern multilayer, ~1.3-1.5% single MgF2, ~4% bare glass: the ghost amplitudes the `Ghosts` tooltip compares against. Ranges depend on coating design and wavelength. |
| Babinet's principle and Mie extinction, after Bohren & Huffman | `Q_ext = 2` for particles far larger than the wavelength: half absorbed, half diffracted forward, first zero at `1.22 lambda / D`. The whole dust wing follows. |
| Lensrentals' contaminated-lens tests (Roger Cicala) | Ordinary front-element dust costs no measurable transmission or contrast; why the lens is clean by default. |
| ISO 12232 (SOS) and the Sony IMX410 datasheet | The exposure headroom and the 24.63 MP / 5.94 um figures the grain calibration is computed against. |
| EMVA 1288 | The dark-current convention, and the only primary sensor measurement found (0.13 e-/s at 20 C on a machine-vision part). |
| Jim Kasson's OLPF measurements | A 24 MP stack splits the beam 0.5-0.71 px, i.e. 29-57% of the contrast at Nyquist. The `Anti-alias` default is 0.35. |
| Dr Hubert Nasse (Zeiss) on bokeh and spherical aberration | The sign convention and edge-to-centre behaviour of a bokeh disc, and that the shape factor falls as `1/N^2` with aperture. |
| ITU-R BT.2408 | Graphics white at 203 cd/m2; not adopted because the suite's white stays at 100. |
| Panavision C-Series and Cooke Anamorphic /i SF notes | The horizontal streak is a front-anamorphot signature; why `Streak` defaults to zero on a prime. |
| Malus's law through crossed polarisers | The signed quadrupole a variable ND shows, and its growth with the angle of incidence. The -0.63 / +0.51 EV corner figures are `[EMPIRICAL]` measurements for a 50 mm at 6 stops. |
