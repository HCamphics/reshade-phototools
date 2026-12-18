# Changelog

## 2026-12-18 - HC DoF: near-halo coverage and bilinear-edge fixes

- **mirrorTap coverage:** removed the unmatched `nearWCovS` increment from both gather loops; mirror taps now only fill color/variance and cannot stack direct and mirrored near coverage.
- **Gather point sampling:** `GatherTapColor` uses `sColorSubPoint`, `sColor2Point`, and new `sColor3Point` so signed CoC alpha is never bilinearly mixed between sharp and blurred texels.
- **edgeAA:** bilinear per-corner edge accumulation, both `coc.y < 0.5` and `coc.x < 0.5` required, no flat 2x2 max override; mirror/harness expectations updated.
- **HaloSpread / bridge:** `PlanGatherTapCore` and median `nearDil0` use raw `HaloSpread` like `nearDilated`; the `bridgeColor` clamp is a smooth `clampGate` lerp instead of hard thresholds.
- **Verification:** `dof_model.py` PASS, `dof_check.py` PASS, `dof_ab.py` 102 checks PASS, harness 5893 checks passed, rescheck clean for all permutations (16 entries default, 15 with `DOF_MIP3=0`). Bench p0_default DoF 0.508 ms / TOTAL 0.545 ms; p0_aberrations DoF 1.591 ms / TOTAL 1.629 ms. No commit.
## 2026-12-17 - HC DoF: 1-px far-edge AA and open-item review

- **1-px silhouette AA:** `UpSampleLayers` now borrows far color from a blurred gathered corner for sharp pixels (`coc.y < 0.5`, max corner far CoC > 0.5) at up to 50% coverage, and normalizes far RGB for the edge band. Mirrored in `phase18_upsample_layers`; `dof_ab.py` 102 checks PASS.
- **Reviewed deliberate items:** ring ordering remains mean-CoC-sorted with occlusion-weighted counters; diffraction remains the continuous single-CoC ramp (symmetric dual-layer floor deferred); Medoid tie snapping is mitigated by edge AA; farSupport areaW is already bounded to 1. No extra bins or dual-CoC storage added.
- **Verification:** `dof_model.py` PASS, `dof_check.py` PASS, `dof_ab.py` 102 checks PASS, harness 5896 checks passed, rescheck clean for all DoF permutations (16 entries default, 15 with `DOF_MIP3=0`). Bench p0_default DoF 0.515 ms / TOTAL 0.553 ms. No commit.
## 2026-12-17 - HC DoF: far-edge continuity and audit follow-up

- **UpSampleLayers:** removed hard `coc.x > 0` and layer-alpha `step()` gates; smooth near/far agreement fade; symmetric CoC ratio `sqrt(min/max)`; normalized agreement-weighted far alpha, plain bilinear near alpha, un-premultiplied RGB reconstruction and smooth far visibility. `UpsampleScatter` uses the symmetric ratio.
- **Gather/coverage:** `farSupport` uses a fixed full-res pixel floor (`smoothstep(0.25, 1.25, tap.coc * GATHER_DIV)`), not the proportional background CoC. `ResolveDoFCoverage` drops the redundant center-far ramp; `farSide` starts at 1.5 px to match the 1.5 px gather/median/composite thresholds.
- **Scatter/other:** meter-based depth rejection in `ScatterTargetGate` (`TexScatterPos` RGBA32F stores source depth); mirror pre-bail reuses `PlanGatherTapCore`; DoFColor cross-group gradients use a distributed 10x10 groupshared log-luma pad; DebugView 4/5 unpremultiply; `farSupport`, alpha and ramp mirrors added.
- **Verification:** `dof_model.py` PASS; `dof_check.py` PASS; `dof_ab.py` 100 checks PASS; harness 5892 checks passed; rescheck clean for default (16 entry points), `DOF_MIP3=0` (15), and all surviving define pairs. Bench p0_default DoF 0.511 ms / TOTAL 0.549 ms; p0_aberrations DoF 1.627 ms / TOTAL 1.663 ms. No commit.
## 2026-12-17 - HC DoF: audit follow-up fixes

- **Scatter:** exact anamorphic/astigmatic/coma extents, exact 1D quadratic coma roots with both branches and Jacobian density, per-source joint pupil/EFCS/SA normalization in the scatter VS, saturating EFCS ramp, CoC-ratio target gate reading `sGatherCoC`, and additive near scatter without the extra `saturate(aNear)` factor. Empty scatter upsamples are skipped.
- **Dilation:** replaced the separable H/V sweep with one direct exact 2D Euclidean V pass (removed `DoFDilateH`, `TexDilateH`); cross-tile square bleed is gone. Default entry points 16 (15 with `DOF_MIP3=0`).
- **Gather/ring/mirror:** ring bins sort by mean CoC and carry occlusion-weighted counters, merged weights scale coverage/variance counters; off-zone aberrated taps refetch at the fetched sign; mirror taps fill only uncovered near coverage and add `nearWCovS`.
- **Denoise/composite/optics:** signed same-CoC gate with `abs(g0)`, raw per-layer CoC guides, split lum stops, `HaloSpread` in the median early-out, highlight guard scaled by `lumStop` (including variance). Composite 4-tile early-out, filled bridge, far-only `hmin`/`hmax`, aspect-correct DebugView 3, linear-space DebugView 4-6 and FocusHelper. Variance centers fixed; coverage math scalar; DoFColor deduped onto `MedoidCoc4`; dead `TexPupilArea`/`A_Vesica`/`A_Efcs` code removed.
- **Verification:** `dof_model.py` PASS, `dof_check.py` PASS, `dof_ab.py` 100 checks PASS, harness 5888 checks passed, rescheck clean for all DoF permutations, runtime p0_default bench 0.491 ms DoF / 0.527 ms total. No commit.
## 2026-12-17 - Shared surface geometry drives phase and weak absorption

- **One scratch set.** `HC_Surface.fxh` is now the only owner of scratch geometry: quadratic Bezier
  grooves with a bent midpoint (hull-culled, four segments, cached segment endpoints), power-law lengths,
  a 60% aligned / 40% stray angle mix whose swing is continuous in `spread`, per-groove widths, a squared
  smooth taper, one non-wrapping value-noise chatter sample per texel (skipped on clear texels), and soft
  coverage combining at crossings. The `-q` inversion mirror was dropped so the pattern is not cloned
  180 degrees in a bokeh disc; `Wipe Cross` adds an independent perpendicular family via its own salt
  (`1301u`) and `spread=0` keeps a small non-zero cluster instead of stacking on the origin.
- **Dirt map cleaned up.** `HC_LensDirt.fxh` now includes `HC_Surface.fxh` for the shared hash and no
  longer owns `DirtScratches`; the `Lens Dirt > Scratch Marks` control is removed. `HC_DirtField` still
  owns the periodic dust, smudges, water spots, fibres, wipe, grain and its `DirtSignature`.
- **Weak absorption in the shared pupil field.** `HC_CameraLink` evaluates the same shared groove height
  in the pupil-field bake (using the shared grid scale) and multiplies a weak depth-proportional
  transmission loss into `HC_PupilField.y`; `FieldSignature` follows the groove shape while depth is
  active. `HC_FFTBloom_Common` uses the same shared grid scale for phase, so the dark scratch in bokeh
  and the diffraction streak land on the same physical point. No new texture, pass or format.
- **Check this first.** Saved presets that set `Scratch Marks` lose that control; the default dirt map no
  longer draws independent scratch lines. A clean lens (`Groove Depth = 0`) is still exact identity.
  Raising `Groove Depth` now shows both phase diffraction and a weak bokeh-visible loss.
- **Verification.** `rescheck` clean for all 14 effects; the harness compile checks cover `FTB_QUALITY`
  0/1/2 and `FFT_SIZE` 256/512/1024; harness 5888 checks passed; `fft_bloom_model.py` and
  `fft_bloom_ab.py` pass; `dof_check.py` PASS; `git diff --check` clean. See `_dev/research/advanced.md`
  section 17.

## 2026-12-17 - HC DoF: strip unproven opt-in tiers

- **Removed.** Deleted `DOF_ATROUS` (variance-guided a-trous pass, measured +0.066 ms), `DOF_QUARTER_GATHER` (classifier/quarter gather, `TexFarQ`, `TexHomogFar`, +0.015 ms default, only -0.011 ms wide), `DOF_PROBE_STOP` (groupshared 16-tap vote, +0.016..+0.023 ms), `DOF_USE_FP16` (min16float tier, +0.010 ms, no fidelity change) and `HC_DENOISE_NONCONVEX` (dead clamp gate; `DenoiseResolve` no longer tracks lo/hi). Removed their passes, textures, samplers, defines and harness/doF_ab/model pins.
- **Kept.** `DOF_MIP3` (default 1; wide-blur fidelity/speed), Phase 12 split-sample variance + 3x3 smoothing and `TexGatherCoC` RGBA16F, opt-in `DOF_VESICA` (fidelity/density), and the pre-existing `DOF_FULLRES`, `DOF_HIGHLIGHT_QUALITY`, `DOF_WIDE_TAPS`, `DOF_POOLED`, `DOF_NEAR_SCATTER` controls.
- **Verification.** rescheck default/`DOF_VESICA=1/0`/`DOF_MIP3=0` and other surviving define combinations clean (17 entries default); harness 5903 checks passed; `dof_model.py` PASS; `dof_ab.py` 97 checks PASS; `dof_check.py` PASS; `git diff --check` clean.
## 2026-12-17 - HC DoF: Backlog 15 vesica warp and Backlog 16 opt-in FP16

- **Backlog 15 (opt-in, `DOF_VESICA=0` default).** Far-only cat-eye taps can be warped onto the analytic vesica bounding ellipse; `d0`, `t` and `rr` are recomputed from the warped coordinate before SA/EFCS/Coma/occlusion, with a conservative dual-circle early reject and hoisted `PupilPrecomp` constants. Mirror pins ellipse geometry, 1.61x hit density and 1.002 energy ratio. Bench `p0_aberrations` was +0.072 ms with it on, so it stays opt-in; mixed/near tiles keep the exact field path.
- **Backlog 16 (experimental, `DOF_USE_FP16=0` default).** `min16float` is limited to `rn`/`dirt` in `HC_Aperture.fxh`, `ap` in `GatherApertureWeight` and `occl` in `PlanGatherTap`; UVs, phases, depths, divisors, HDR accumulators and CoC classification remain FP32. FP16 mask fixture max abs 0.0042 / rel 0.0164; `p0_default` bench +0.010 ms, no gain, so default FP32 stays unchanged.
- **Verification.** rescheck clean for both gates and combinations; harness 5925 checks passed; `dof_model.py` PASS; `dof_ab.py` 104 checks PASS; `dof_check.py` PASS; `git diff --check` clean. Default path remains 17 entry points. See `_dev/research/dof-refinements.md` section 10.
## 2026-12-17 - HC DoF: Backlog 14 opt-in probe-stop gather

- **Probe stop.** Added compile-time-gated `DOF_PROBE_STOP` (default 0), a 4-byte groupshared `gsProbeNeed` atomicMax vote and a 16-tap probe for far-only, non-mixed, low-contrast, low-importance tiles. Weighted luma variance, relative max-luma outlier and tap CoC spread guard the stop; a passing group reuses the probe accumulators (including Phase 12 far/near variance sums) and skips the remaining spiral. Ineligible or flagged tiles keep the full budget. No new pass/texture/UI.
- **Verification.** rescheck clean for default/off, `DOF_PROBE_STOP=1` and combinations with `DOF_QUARTER_GATHER=1`, `DOF_HIGHLIGHT_QUALITY=0`, `DOF_FULLRES=1`; harness 5920 checks passed; `dof_model.py` PASS; `dof_ab.py` 100 checks PASS; `dof_check.py` PASS. Bench 1080p default off 0.485/0.489 vs on 0.501/0.505 ms; wide-blur off 1.542/1.551 vs on 1.565/1.576 ms. Not promoted; default remains off. See `_dev/research/dof-refinements.md` section 10.
## 2026-12-17 - HC DoF: Backlog 13 opt-in quarter-res homogeneous far gather

- **Quarter-res path.** Added compile-time-gated `DOF_QUARTER_GATHER` (default 0), `TexFarQ` (MIP-sized RGBA16F, 0.99 MiB at 1080p) and `TexHomogFar` (DIL-sized R8, 0.031 MiB): +1.02 MiB at 1080p / +4.08 MiB at 4K. `DoFClassify_CS` marks tiles with farOnly && !mixedTile && contrast < 0.65 && far spread < 1.5 && importance < 0.35 && tileMinFar >= 8.0; `DoFGatherQ_CS` gathers those tiles at quarter resolution. `DoFGather` skips them after one flag fetch, and `ResolveFarQ` resolves `sFarQ` with CoC-weighted 2x2 bilateral filtering into the fused median+denoise loader. Non-homogeneous tiles are untouched.
- **Compile/pins.** Default path remains 17 entry points; `DOF_QUARTER_GATHER=1` adds DoFClassify and DoFGatherQ (19 entries).
- **Verification.** rescheck clean for default/off (17), on (19) and on combined with `DOF_ATROUS=1`, `DOF_MIP3=0`, `DOF_HIGHLIGHT_QUALITY=0`, `DOF_FULLRES=1`; harness 5913 checks passed; `dof_model.py` PASS; `dof_ab.py` 98 checks PASS; `dof_check.py` PASS. Bench 1080p wide-blur: on 1.531/1.543 ms vs off 1.542/1.551 (-0.011 ms median); default-case opt-in 0.500/0.507 vs off 0.485/0.489 (+0.015 ms). Not promoted; default remains off. See `_dev/research/dof-refinements.md` section 10.
## 2026-12-17 - HC DoF: Phase 12 split-sample variance and optional a-trous

- **Zero-pass variance.** `DoFGather` accumulates even/odd tap luma separately for far and near (including mirror-tap near contributions) and writes `0.25*(muEven-muOdd)^2` to `TexGatherCoC`. The guide texture is upgraded R16F -> RGBA16F: r=signed CoC, g=far variance, b=near variance, a=spare. Two-layer storage costs +2.97 MiB at 1080p (+11.87 MiB at 4K), re-derived from the single-scalar RG16F estimate.
- **Spatial smoothing.** `DoFVariance` smooths the raw split variances with a 3x3 separable [1,2,1]/4 kernel into the existing `TexVariance` (r=far, g=near); it still exits when `DenoiseVariance=0`, so default behavior and dispatch are unchanged.
- **Optional a-trous.** `DOF_ATROUS` (default 0) adds one 5x5 sparse step-2 pass reusing `DenoiseAddTwoGuidesVariance`; it reads the denoised layers and writes the free raw layer pair, which the upsample reads through `HC_DOF_FINAL_*`. No extra VRAM. It copies through when `DenoiseVariance=0`/`Denoise=0`.
- **Denoise cleanup.** `HC_Denoise.fxh` adds `HC_DENOISE_NONCONVEX` (default 0) to compile out lo/hi tracking and the overshoot clamp for positive-convex weights; the composite finite guard uses `all(isfinite(color))` on ReShade 6.9+ with the old fallback below.
- **Verification.** rescheck clean for default (17 entries), `DOF_ATROUS=1` (18), `DOF_MIP3=0`, `DOF_HIGHLIGHT_QUALITY=0`, `DOF_FULLRES=1`, `DOF_WIDE_TAPS=1`, `DOF_POOLED=1`, `DOF_NEAR_SCATTER=1` and combinations; harness 5893 checks passed; `dof_model.py` PASS; `dof_ab.py` 92 checks PASS; `dof_check.py` PASS. Bench 1080p default 0.485/0.489 ms (TOTAL 0.522/0.527); opt-in a-trous+variance measurement 0.551/0.556 ms (DoFAtrous 0.062, DoFVariance 0.011; ~+0.066 ms). See `_dev/research/dof-refinements.md` section 10.
## 2026-12-17 - HC DoF: Phase 11 perceptual HDR-safe importance

- **Metric.** Replaced linear contrast/excess with `L_p = log2(1 + max(L,0))`; tile importance is now `1.2*max|grad L_p| + 1.5*saturate((Lp_max-Lp_mean)/1.5) + 0.5*saturate((farMax-minFar)/8)*[farMax>1.5]`. Smooth ramps score 0.577, a mid-contrast silhouette 0.643, an isolated HDR 64 spot 5.096 and dark noise 0.071 in the mirror.
- **Occlusion and reach.** `DoFGather` suppresses `hiScale` when `tileNearSolid && bounds.b < 0.5`; importance dilation remains bounded by each tile's `sourceReach = max(tileFar, tileNear*HaloSpread)`. `TexTileStats.a` packs minFar and the nearSolid bit to avoid a new texture; HQ=0 compiles out the gradient/Lp path. No new UI controls.
- **Verification.** rescheck clean for default/`DOF_MIP3=1` (17 entries), `DOF_MIP3=0` (16), `DOF_FULLRES=1`, `DOF_HIGHLIGHT_QUALITY=0`, `DOF_WIDE_TAPS=1`, `DOF_POOLED=1`, `DOF_NEAR_SCATTER=1`; harness 5897 checks passed; `dof_model.py` PASS; `dof_ab.py` 86 checks PASS; `dof_check.py` PASS. Bench 1080p default 0.474/0.479 ms (TOTAL 0.511/0.517), dense-highlight 2.253/2.269 ms; no speedup claimed. See `_dev/research/dof-refinements.md` section 10.
## 2026-12-17 - HC DoF: Phase 10 eighth-res TexColor3 and minor-axis mip rule

- **TexColor3.** Added compile-time-gated eighth-res RGBA16F `TexColor3` (`DOF_MIP3=1` default, `-D DOF_MIP3=0` removes it and leaves 16 entry points) and `DoFMip3_CS`, built bilaterally from `TexColor2` for far-only tiles at >= 24 gather px. VRAM +0.25 MiB at 1080p / +0.99 MiB at 4K.
- **Selection.** `DoFGather` now chooses mip 0/1/2 with a minor-axis gate `min(1, anam) * exp(-abs(0.6931*qFieldTile*Astig))`; mip2 is only for `farOnly && !mixedTile && tileMinFar >= 24*GATHER_DIV`. `PlanGatherTap` branches to `sColor3`/`sColor2`/`sColorSub`; mip2 tapers taps 0.60->0.42 over radius 24..40; the anamorphic tap factor is `sqrt(max(anam,1))`. `DOF_WIDE_TAPS` default stays 0.
- **Tile stats.** `DoFColor` reduces `tileMinFar`, stores it in `TexDilate.a` staging and `TexTileStats.a` final; HQ importance is written directly by `DoFColor` (4th UAV when HQ=1). H/V/gather read the new fields.
- **Verification.** rescheck clean for default, `DOF_MIP3=1/0`, `DOF_FULLRES=1`, `DOF_HIGHLIGHT_QUALITY=0`, `DOF_WIDE_TAPS=1`, `DOF_POOLED=1`, `DOF_NEAR_SCATTER=1` (16/17 entry points); harness 5892 checks passed; `dof_model.py` PASS; `dof_ab.py` 81 checks PASS; `dof_check.py` PASS. Bench 1080p wide-blur case: 1.922/1.977 ms vs 1.977/2.037 baseline (-0.055 ms median); default case 0.433/0.437 ms. See `_dev/research/dof-refinements.md` section 10.
## 2026-12-17 - HC DoF: Phase 9 fused median+denoise via groupshared halo

- **Fusion and VRAM.** Replaced `DoFMedian` and `DoFDenoise` with one `DoFMedianDenoise_CS` pass writing `stFarS`/`stNearS`. Deleted `TexFarM`/`TexNearM` and their samplers/storages, reclaiming 7.91 MiB at 1080p (31.64 MiB at 4K). Pass order is now DoFGather -> DoFVariance -> DoFMedianDenoise; technique has 12 passes / 16 entry points.
- **Groupshared halo.** An 8x8 output tile loads a clamped 12x12 raw `Far`/`Near`/`GatherCoC` halo, computes the 10x10 tile+/-1 Hampel median outputs, and feeds the 3x3 `DenoiseTap` from shared memory. Two barriers; far and near medians stay separate. `Denoise <= 0` copies raw layers; `tileMaxM < 3` keeps the raw centre. Median outputs stay FP32 in shared memory instead of the old RGBA16F intermediate round-trip.
- **Variance guide.** `DoFVariance` now reads raw `TexFar`/`TexNear` (the median textures are gone). Default `DenoiseVariance=0` is unchanged; a non-zero guide now follows raw gather variance.
- **Verification.** rescheck clean for default, `DOF_NEAR_SCATTER=1`, `DOF_FULLRES=1` and combinations (16 entry points); harness 5881 checks passed; `dof_model.py` PASS; `dof_ab.py` 75 checks PASS; `dof_check.py` PASS. Bench 1080p SponzaUnity default: 0.463/0.471 ms median/p95 (TOTAL 0.499/0.508), vs Phase 8 0.460/0.472; DoFMedianDenoise 0.048 ms, DoFVariance 0.007 ms. VRAM saving measured; the source speed estimate was not reached at 1080p. See `_dev/research/dof-refinements.md` section 10.
## 2026-12-17 - HC DoF: Phase 8 fused color/CoC/tile stats

- **Fused DoFColor.** `DoFColor_CS` now runs as an 8x8 group with three UAVs (`stColor`, `stCoCHalf`, `stDilate` initial tile stats): color downsample, 2x2 CoC reduction and initial per-tile near/far/contrast/importance are produced together. The group spans 2x2 eighth-res tiles at half-res and 1x1 at `DOF_FULLRES=1`; a 64-entry groupshared reduction preserves the old clamped edge handling.
- **Single tile-stats merge.** `DoFDilatePrep` adds the `sCoCSmall` 5x5 fade to the initial near bound once per tile and writes final near/far/contrast to the new RGBA16F `TexTileStats`; `DoFDilateH` and `DoFDilateV` read it. The old `ComputeTileStats` recompute in V and the sColor/luma work in Prep are deleted. `DoFColor` still does not read `sCoCSmall`.
- **Cost/VRAM.** `TexTileStats` adds 0.25 MiB at 1080p (0.99 MiB at 4K); pass count and all defaults are unchanged. Output matches the Phase 7 reference arithmetic within FP16 rounding.
- **Verification.** rescheck clean for default, `DOF_NEAR_SCATTER=1`, `DOF_FULLRES=1` and combinations (17 entry points); harness 5876 checks passed; `dof_model.py` PASS; `dof_ab.py` 71 checks PASS; `dof_check.py` PASS. Bench 1080p SponzaUnity default: 0.460/0.472 ms median/p95 (TOTAL 0.497/0.510), vs Phase 7 0.465/0.472; Prep 0.006, H/V each 0.004 ms. See `_dev/research/dof-refinements.md` section 10.
## 2026-12-17 - HC DoF: Phase 7 scatter optical alignment and pupil-area conservation

- **Per-frame pupil area.** Added 1x1 R16F `TexPupilArea`, computed on thread (0,0) of `DoFCoC_CS` by a 16x16 analytic unit-disc integral (blades, ring, apodization, SA). Added analytic `A_Vesica(u)` and `A_Efcs(s)` helpers. DoFCoC writes three UAVs, below D3D11's limit.
- **Scatter optical alignment.** `DoFScatterVS` expands the quad for astigmatism (`max(sag,tan)`) and Coma (`abs(Coma)*sqrt(qField)`), passes the field basis/aberration state to PS and uses `pixSoft = clamp(1/max(rs,1), 0.02, 0.25)`. `DoFScatterPS` inverts the area-preserving astigmatism scale, applies two fixed-point iterations for the forward Coma radial warp, evaluates the same pupil/EFCS/SA shape as gather, and divides radiance by `max(pi*rs^2*A_pupil*A_vesica*A_efcs, 1)`.
- **Energy correction.** Bright bokeh from non-circular pupils, cat-eye, EFCS and aberrated scatter is now energy-normalised; preset controls and defaults are unchanged. Optional `DOF_NEAR_SCATTER` continues to route near scatter separately.
- **Verification.** rescheck clean for default, `DOF_NEAR_SCATTER=1`, `DOF_FULLRES=1` and combinations (17 entry points); harness 5869 checks passed; `dof_model.py` PASS; `dof_ab.py` 66 checks PASS; `dof_check.py` PASS. Fixture 6 corrected scatter E_out/E_in is 1.0000 at f/2.8 and f/1.4; astig inverse / Coma fixed point converge. Bench 1080p SponzaUnity default: 0.465/0.472 ms median/p95 (TOTAL 0.502/0.510), DoFCoC 0.048 ms; no speedup claimed. A runtime D3D X3511 on an initially unrolled 16x16 grid was fixed by using `[loop]`. See `_dev/research/dof-refinements.md` section 10.
## 2026-12-17 - HC Camera Link: surface and protector controls stay live under lens presets

- **No profile override.** `PublishPS` now publishes `Groove Depth`, `Groove Angle`, `Wipe Cross`, `Micro Roughness`, `Oil Thickness`, `Oil Fill`, `Groove Count`, `Groove Seed`, `Groove Width`, `Groove Length`, `Groove Spread`, `Protector`, `Glass Index`, `Protector Tilt`, `Protector Angle`, `Glass Thickness` and `Protector Tint` directly from the live sliders. Lens presets no longer zero or replace them; dust already behaved this way.
- **Cleanup.** Removed `HC_PROFILE_F/G/H/I/J` and the unused `f`, `g`, `h`, `j`, `k` fetches from `PublishPS`, and dropped the corresponding per-lens surface/protector fields from `_dev/camera-db.json`. `camera_db.py --check-lenses` now validates the optical tables A-E and the bundle mapping; `--sync-lens-tables` is a no-op that confirms the F-J tables are gone. All downstream surface, oil, groove, protector and debug consumers keep reading the same texels and accessors.
- **Verification.** `rescheck HC_CameraLink.fx` clean; harness 5862 checks passed; `camera_db.py --check-lenses` and `--check-provenance` pass.
## 2026-12-17 - HC DoF: Phase 6 compacted scatter, chroma-safe peaks and near/far handling

- **Compacted list.** `MAX_SCATTERS=4096`; `TexScatterCount` is a 1x1 R32U counter cleared by thread (0,0) of `DoFCoC_CS` above the `DofActive` guard so blur-caps-off still clears stale quads. `TexScatterList` is RGBA16F 4096x1 with signed CoC in alpha and `TexScatterPos` is RG32F 4096x1 (32 KiB), replacing the old tile-grid list/pos (about 0.06 MiB fixed vs 0.37/1.48 MiB).
- **Detection and peaks.** `DoFScatterPrep_CS` now uses consistent half-res maxRGB on both sides and `smoothstep(1.5, 3.0, l)`, emits each 3x3 local-maximum peak individually via `atomicAdd`, and on overflow leaves the excess in `TexColorSub` with `scatMask=0` (lossless fallback). Flat pure blue/red false fires drop from 13.85x/4.70x to zero; the 1.5 threshold no longer pops.
- **Bounded vertices and near/far.** `DoFScatter` submits a fixed `MAX_SCATTERS * 6 = 24,576` vertices (was 194,400 at 1080p / 777,600 at 4K) and reads the compacted list/counter. Default remains far-only; `DOF_NEAR_SCATTER=1` (default 0) adds `TexScatterNear` and dual PS outputs. `DoFCompositeInner` uses a depth-aware 2x2 CoC-weighted `UpsampleScatter`; optional near scatter is gated by `saturate(aNear)`. No mask bits are packed into filtered `TexColorSub.a`.
- **Verification.** rescheck clean across default, `DOF_NEAR_SCATTER=1`, `DOF_FULLRES=1` and combinations (17 entry points); harness 5866 checks passed; `dof_model.py` PASS; `dof_ab.py` 64 checks PASS; `dof_check.py` PASS. Bench 1080p SponzaUnity: default 0.448/0.459 ms median/p95 (TOTAL 0.486/0.498; high short-pass drift recorded); dense-highlight 2.575/2.588 ms at 1080p and 9.276/9.300 ms at 4K, DoFScatter 0.009 ms. Mirror overflow: 4096 accepted, 12288 overflow at 4K-equivalent density, E_out/E_in 1.000000. No literal 4,096-peak bench scene; GPU overflow counts not claimed. See `_dev/research/dof-refinements.md` section 10.
## 2026-12-17 - HC DoF: Phase 5 separable dilation and source-reach importance

- **Separable H/V reachability.** Replaced the O(r^2) DoFDilate/DoFImportance disc loops with DoFDilatePrep, DoFDilateH and DoFDilateV. The H/V sweep carries unattenuated S and squared reach margin V with `R_pad = R*max(HaloSpread,1)+16`; `nearDilated = (V >= 0) ? S : 0` rejects square corners exactly. The rad cap is lifted from 9 to 17 (136 px), so MaxBlurNear 64 with HaloSpread 2 reaches its full halo.
- **Importance folded with per-tile source reach.** DoFDilateV folds importance into the same sweep using `sourceReachPx = max(tileFar, tileNear*max(HaloSpread,1))`; a 10 px source no longer boosts a tile 64 px away. `DOF_HIGHLIGHT_QUALITY=0` compiles out importance and dispatches no importance pass.
- **Resource/pass accounting.** The prepass reduces the TILE_STEP x TILE_STEP block of sCoCSmall once per tile (nothing added to DoFColor/tile stats). One private RGBA16F intermediate `TexDilateH` is added: +0.247 MiB at 1080p and +0.989 MiB at 4K. The old DoFDilate and DoFImportance passes are replaced by DoFDilatePrep/H/V; the entry-point count is 17 in both HQ tiers and at full resolution.
- **Verification.** rescheck clean for all Phase 5 permutations; harness 5847 checks passed; dof_model.py PASS; dof_ab.py 62 checks PASS; dof_check.py PASS. Mirror pins cover brute-force reachability, circular (non-square) margin, 128/136 px halo reach and importance source reach. Bench 1080p SponzaUnity (warmup 6000, 10 s): default 0.507/0.518 ms median/p95 (TOTAL 0.545/0.556); p0_wide_blur 1.982/2.001 ms (TOTAL 2.019/2.040); no speedup claimed. See `_dev/research/dof-refinements.md` section 10.
## 2026-12-17 - HC DoF: Phase 4 hot-path, register pressure and composite bypass

- **Hoisted pupil invariants.** `HC_Aperture.fxh` adds `PupilPrecomp`/`PupilPrecompute` and `PupilMaskCorePre`/`PupilShapeGatherPre`; `DoFGather_CS` computes the cat's-eye offset, trig, apScale/u, rim softness, edgeFade and inverse size once per pixel, and `DoFScatterVS` computes the same precomp once per vertex. Existing `PupilShape`/`PupilShapeGather` callers keep their behaviour.
- **Early-outs and scatter mask.** `PlanGatherTap` rejects zero-occlusion taps before pupil/EFCS/SA/mask work while preserving the sharp-background branch. The scatter mask is fetched only when `HighlightBoost > 0` and `srad * GATHER_DIV > 5.0`; the `lvl > 0.85` shortcut is gone, so a bilinearly averaged `.5/.5` highlight fringe cannot skip the mask fetch and get pumped by HighlightBoost.
- **Mirror and ring register pressure.** Mirror taps pre-fetch `sColorSub` and bail unless `mtC.a < 0`; the 3x3 tile loop reuses `bounds` for its center. The gather loop is split behind `if (mixedTile)`, with `farRingCW[4]`/`farRingCoc`/`farRingN` scoped to the mixed branch and written through explicit bins (no dynamic indexing). `RB` is now 4.
- **Composite.** `DoFCompositeInner` fetches raw BackBuffer before the bypass and returns `rawSharp` bit-exactly; `UpSampleLayers` exports `hminRgb`/`hmaxRgb`/`hminA` so the bridge no longer repeats the 2x2 `sFarS`/`sNearS` reads.
- **Migration/contract.** No new passes, textures or uniforms; signed CoC stays in `TexColorSub.a` and the scatter mask stays a separate texture. No intentional look change beyond the scatter-mask fringe fix; mixed-tile ring binning is compacted from 6 to 4 bins as the plan specifies.
- **Verification.** `rescheck` clean across all Phase 4 permutations (16 entry points default, 15 at HQ=0); harness 5842 checks passed; `dof_model.py` PASS; `dof_ab.py` 57 checks PASS; `dof_check.py` PASS. Bench 1080p SponzaUnity (warmup 6000, 10 s): HC_DoF 0.503/0.507 ms median/p95 (TOTAL 0.539/0.545), versus Phase 3 0.496/0.500 ms; no speedup is claimed. HLSL scopes the ring arrays to the mixedTile branch; no VGPR counter is installed for a hardware register claim. See `_dev/research/dof-refinements.md` section 10.
## 2026-12-17 - HC DoF: Phase 3 corner-preserving Hampel median

- **Hampel firefly gate.** `DoFMedian_CS` now uses a 19-comparator median-of-9 selection network with precomputed luma and a MAD/Hampel outlier detector (`sigma = madSum * 1.2533 / 9`, smoothstep 2.5..4.5), replacing the insertion-sort median and its unconditional `saturate(Denoise * 2)` blend. Confirmed outliers use `isOutlier * saturate(Denoise * 2.0)`; `Denoise = 0` still bypasses the pass.
- **CoC-gated neighbors.** Neighbors must match both layer coverage (`abs(a - aCenter) < 0.25`) and gather CoC (`abs(gS - g0) < max(2.0, g0 * 0.25)`) before entering the median, so a far sample cannot borrow a near blur radius.
- **Quality evidence.** Mirror Fixture 2 keeps 6-/7-blade corner gradient sharpness at 1.0000 for Denoise 0.7 and 1.0; single firefly blend 1.0 at Denoise 0.7, adjacent pair ratio 3.59 with blend 0.568, clean gradients/edges untouched, and the exact median network is checked over all 512 binary and 1000 random inputs.
- **Verification.** `rescheck` clean for `HC_DoF.fx` across the Phase 3 define permutations; harness 5843 checks passed; `dof_model.py` PASS; `dof_ab.py` 53 checks PASS; `dof_check.py` PASS; bench 1080p SponzaUnity (warmup 6000, 10 s) measured HC_DoF 0.496/0.500 ms median/p95 (TOTAL 0.531/0.538), versus Phase 2 0.540/0.544 ms. No new passes, textures, uniforms or defaults. See `_dev/research/dof-refinements.md` section 10.
## 2026-12-17 - HC DoF: Phase 2 incremental Fibonacci sampling

- **Gather sampling.** `DoFGather_CS` now advances an incremental golden-angle Fibonacci rotor (`HC_FIB_GA_C`/`HC_FIB_GA_S`, one initial `sincos` and four FMAs per tap) through both near and far zones instead of recomputing R2/Shirley-Chiu directions with per-tap trig. The rotor keeps advancing across the zone boundary so azimuths do not repeat.
- **12-tap bridge.** The sub-pixel bridge uses the same incremental Fibonacci rotor, removing the R2/Shirley-Chiu pattern. Tap budgets and `DOF_WIDE_TAPS` are unchanged; no passes, textures or uniforms were added.
- **Quality evidence.** `dof_model.py`/`dof_ab.py` pins: dMin/d_hex 0.8117 at N=12/48/96/192; 12-tap bridge HexE 0.0498 -> 0.0483 and EdgE 0.0993 -> 0.0606; flat ramp PSNR vs the N=4096 reference improved to 55.51 dB. These are mirror measurements; the bench did not show a speedup.
- **Verification.** `rescheck` clean for `HC_DoF.fx` across all Phase 2 define permutations; harness 5836 checks passed; `dof_check.py` PASS; `dof_model.py` PASS; `dof_ab.py` 49 checks PASS. Bench 1080p SponzaUnity (warmup 6000, 10 s): 0.540/0.544 ms median/p95, within Phase 1 variation. See `_dev/research/dof-refinements.md` section 10.
## 2026-12-17 - HC Digital Sensor: UI layout and control polish

- **Categories.** The panel is reorganised into open `Camera`, `Color & Tone`, `Noise`, and `Sensor` groups plus a closed `Sensor - Advanced` group for `PRNU`, `Column FPN`, `Row FPN`, `Amp Glow`, `Vertical Smear` and `Bit Depth`; `Debug` stays closed at the bottom. Spacing breaks separate exposure from white balance, color from tone, noise from demosaic, and fixed-pattern from readout controls.
- **Controls and widgets.** `Exposure` and `Tint` are sliders; bounded color/tone, noise and fixed-pattern controls use sliders; `Read Noise`, `Full Well`, `Stack Frames` and `Bit Depth` stay drag boxes; `ISO` and `White Balance` stay drag boxes; `Megapixels` stays a drag box. `Color Crosstalk`, `Clip Knee`, `Black Pedestal` and `Micro Contrast` moved into their requested groups.
- **Labels and units.** `Photo-Response` is now `PRNU` (photo-response non-uniformity), `Enable Spatial CFA` / `Enable Four-Spot OLPF` lost their prefixes to `Spatial CFA` / `Four-Spot OLPF`, `Color Matrix`'s tooltip states that it is a blend strength, and `Megapixels` / `Bit Depth` tooltips call out 0 as off/native. Added `ui_units` for EV, K, MP, e-, ke- and bit where the shader's math uses them.
- **Verification.** No shader math or defaults changed; `rescheck` clean for `HC_DigitalSensor.fx` (4 entry points) and harness 5833 checks passed.
## 2026-12-17 - HC DoF: Phase 1 correctness fixes (mip/scatter contract and optical audit)

- **Mip/scatter energy.** `DoFMip_CS` now reads the scatter-subtracted `TexColorSub` through the new `sColorSubPoint` sampler, falls back to `TexColorSub`, and no longer applies a second highlight clamp or the dead empty-read fallback in the gather mip branch. Specular excess is no longer double-counted.
- **Optical corrections.** Spherical Aberration uses `clamp(SA) * min((2.8/fN)^2, 1)` with the radial `max(0, ...)` guard (so the default 0.15 gives the intended ~1.35x rim/core instead of ~1.05x); `HIGHLIGHT_CLAMP` is a linked knee shoulder (`knee=32`, `H=64`: linear 64 -> 48) applied once in `DoFColor_CS`; `farRingN/expectedRing` uses `totalTaps/RB`; the mirror tap no longer inflates `nearWCovS`; gather Coma tails point outward; Astigmatism uses the area-preserving exponential Jacobian (det = 1); and `farValid` normalises geometric `farHitS` (`zoneScale*tapOccl`) by `wAllFarRef`.
- **Migration.** Slider defaults are unchanged (Spherical Aberration 0.15, Astigmatism/Coma 0). Existing presets that use those non-default optical controls or HDR values above the knee will look different because the old formulas were wrong; no slider default was silently changed. No new passes, textures or uniforms.
- **Verification.** `rescheck` clean for `HC_DoF.fx` at defaults, `DOF_FULLRES=1`, `DOF_HIGHLIGHT_QUALITY=0`, `DOF_WIDE_TAPS=1`, `DOF_POOLED=1` and targeted pairs; harness 5833 checks passed; `dof_check.py` PASS; Phase 1 Python mirror `dof_model.py` PASS and `dof_ab.py` 46 checks PASS (SA, knee, farRing, mirrorTap, Coma, Astig, farValid, DoFMip, HDR energy). 1080p SponzaUnity bench: two 10 s runs at warmup 6000 measured 0.565/0.571 and 0.537/0.545 ms median/p95 for HC_DoF (Phase 0 baseline 0.520/0.526 ms; recorded as bench variance, no pass/resource added). See `_dev/research/dof-refinements.md` section 10.
## 2026-12-17 - HC Camera Link: multi-groove surface controls and debug maps

- **More groove control.** The shared `Surface` category in `HC Camera Link` gains `Groove Count` (1-16, default 4), `Groove Width` (0.5-2.0 scale), `Groove Length` (0.25-2.0 scale), `Groove Spread` (0-2) and `Groove Seed` (1-999, default 7). The new shared `HC_Surface.fxh` hashes these into a population of finite Gaussian scratches, paired with their inversion and optional four-fold `Wipe Cross`; `Groove Depth` still clamps total height and depth/count 0 remain clean.
- **Camera Link debug views.** The closed `Debug` category adds `Debug View` (`Off` / `Baked Aperture` / `Dust Map` / `Groove Map`). `Baked Aperture` shows the baked pupil mask, `Dust Map` shows `HC_PupilField` dust transmission, and `Groove Map` uses the same shared groove function as the bloom bake. `Off` is the default and discards the debug pass.
- **Expanded shared state.** `HC_CameraState` is 13 texels / version 2.1: groove count and seed share texel 9 with oil, and groove width/length/spread are texel 12. `HC_PROFILE_G` and new `HC_PROFILE_J` are generated from `_dev/camera-db.json`; the camera DB lens rows carry the five new fields (`grooveCount`, `grooveWidth`, `grooveLength`, `grooveSpread`, `grooveSeed`), all at clean/artistic defaults.
- **Verification.** `rescheck` clean for Camera Link (8 entry points), both bloom wrappers, Lens Coating and Lens Flare; harness 5813 checks passed; camera-db lens/provenance checks pass; Python mirror and A/B pass. See `_dev/research/advanced.md` §16.

## 2026-12-17 - Shared surface and protector camera settings in HC Camera Link

- **Camera settings now live in one place.** `Groove Depth`, `Groove Angle`, `Wipe Cross`, `Micro Roughness`, `Oil Thickness`, `Oil Fill`, `Protector`, `Glass Index`, `Protector Tilt`, `Protector Angle`, `Glass Thickness` and `Protector Tint` moved out of the FFT bloom, lens coating and lens flare into `HC_CameraLink.fx` under the closed `Surface` and `Protector` categories. The effects keep their own artistic/look controls; the shared glass condition and protector values are published through `HC_CameraState` (12 texels / version 2.0 at migration; 13 / 2.1 after the multi-groove extension) and read through `HCCam_*` accessors.
- **Per-lens defaults.** `_dev/camera-db.json` now carries these fields on every lens row, `HC_CameraLink.fx` publishes `HC_PROFILE_F/G/H/I/J` for surface, protector and multi-groove settings, and `camera_db.py --sync-lens-tables` regenerates those five tables from the database. Clean glass remains the default for interchangeable lenses; per-row values and provenance are recorded in `_dev/camera-db.json` and `_dev/research/defaults-protector.md`.
- **No duplicate controls.** `HC_FFTBloom_Common.fxh`, `HC_LensCoating.fx` and `HC_LensFlare.fx` no longer expose local copies of these settings; they read the shared accessors and keep working with the fallback defaults when HC Camera Link is absent. Old presets that saved the removed per-effect keys are ignored; the shared values are now set in HC Camera Link.
- **Verification.** `rescheck` clean for Camera Link, both bloom wrappers, Lens Coating and Lens Flare; harness 5690 checks passed at the migration (5813 after the multi-groove/debug extension); Camera Link state/tables/defaults pinned; Python mirror and protector A/B remain green.

## 2026-12-17 - HC Lens Coating / Flare: optional uncoated protector glass and flat ghost

- **New Protector controls.** `HC_LensCoating.fx` gained closed-category `Protector` (0-1, default 0) and `Glass Index` (1.30-1.90, default 1.52). `HC_LensFlare.fx` gained closed-category `Protector` (0-1, default 0), `Protector Tilt` (0-5 degrees, default 0), `Protector Angle` (0-360 degrees, default 0), `Glass Thickness` (0.2-1.5 mm, default 0.5) and `Protector Tint` (default white). These controls were subsequently moved into HC Camera Link; see the shared camera settings entry above. Existing looks are unchanged at defaults.
- **Transmission and reflection split.** The shared `HC_Protector.fxh` helper computes the uncoated slab prior `R1 = ((n-1)/(n+1))^2` (4.258 % at n=1.52), incoherent slab transmission `(1-R1)/(1+R1)` (91.83 %) and two-bounce intensity `R1^2 (1-R1)^2` (0.1662 %). `HC_LensCoating` applies only the separate transmission loss to the direct scene; it does not feed the protector into `Internal Reflectance`, the existing coating veil or the scatter pass. `HC_LensFlare` weights the flat ghost by the two-bounce intensity and draws it separately from the curved `Ghosts` chain.
- **Flat ghost mapping.** Protector Tilt creates a uniform reflected-angle shift in the frame; `Glass Thickness` adds only the small field-dependent lateral back-surface offset of a tilted plate in converging light. The flat protector does not reuse `FlareGhostCS`'s `1 - uv` curved-element mirror. A new `DebugView` entry `Protector` (index 4) shows the flat ghost alone; existing debug indices are unchanged. No pass, texture or entry-point count changed.
- **Deferred.** CMOS-to-IR-cut periodic diffraction is not implemented: it is not a shift-invariant pupil/PSF term and needs a scene-space/geometry model; recorded in `_dev/research/advanced.md`.
- **Verification.** `rescheck` clean for `HC_LensCoating.fx` (4 entry points) and `HC_LensFlare.fx` (6); shader harness 5675 checks passed; Python mirror and `protector_ab.py` pass (see `_dev/research/advanced.md` §13).

## 2026-12-17 - HC FFT Bloom: opt-in 3-band spectral tier (`FTB_QUALITY=2`)

- **Spectral tier.** `FTB_QUALITY=2` evaluates the procedural aperture as three complex RGB bands (610/540/465 nm) with N-BK7 glass and Cauchy oil indices, per-band geometric resampling and the existing per-channel kernel energy normalisation. The pass list is unchanged; `HC_FFTBloom.fx` (DDS kernel) and the default procedural tiers are untouched.
- **Oil film controls.** The spectral tier adds `Oil Thickness` (0-2500 nm, default 0) and `Oil Fill` (0-1, default 0) in the closed `Kernel - Advanced` category. The film has a deterministic low-frequency ripple whose peak equals `Oil Thickness`; `Oil Fill` replaces the glass-air groove contrast with glass-oil and is inert when thickness is 0.
- **Storage and cost.** The spectral bake uses three full-float RG32F `BAKE_SIZE` intermediates (sequential FFT rows share one groupshared row, so LDS stays one padded row even at `BAKE_SIZE=2048`). Extra VRAM over the default tier at `SPECTRUM_16F=0` is about 16 MiB at `FFT_SIZE=512` and 64 MiB at `FFT_SIZE=1024`; with `SPECTRUM_16F=1` the default tier's RG16F scratch makes the delta +20 MiB / +80 MiB. It remains opt-in.
- **Approximation note.** The three wavelengths and the oil ripple are artistic priors, not a measured surface or a full spectral render. At zero phase controls the spectral tier still applies the physical per-band geometric scale, so its clean-lens PSF differs slightly from the default tier's radial-dispersion shortcut.
- **Verification.** `rescheck` clean for both effects at `FTB_QUALITY=0/1/2` and `FFT_SIZE=256/512/1024`, including `SPECTRUM_16F=1`/`IMAGE_16F=1`; shader harness 5545 checks passed; Python mirror and A/B simulations pass (see `_dev/research/advanced.md` §12).

## 2026-12-17 - HC FFT Bloom - Procedural Aperture: phase scratches and roughness haze

- **New advanced controls.** The closed `Kernel - Advanced` category gains `Groove Depth` (0-400 nm, default 0), `Groove Angle` (0-180 degrees, default 35), `Wipe Cross` (0-1, default 0) and `Micro Roughness` (0-150 nm, default 0). Existing `Lens Dirt` controls and defaults are unchanged.
- **Phase scratches.** `Groove Depth` above zero switches the aperture bake to a complex pupil: four finite Gaussian scratches plus their inversion, with an optional perpendicular four-fold `Wipe Cross`, evaluated as a 540 nm one-band artistic approximation. All four sub-texel taps are averaged as complex values; `Groove Depth = 0` takes the original real-mask path. No extra pass or texture is added.
- **Roughness veil.** `Micro Roughness` drives an exact per-channel transmission TIS at 610/540/465 nm in the composite, partitioning the coherent bloom `(1 - TIS)` and an incoherent glare-pyramid veil `TIS`, blended against `HCFilterVeil`. It works with `Veiling Glare` at zero and does not scale the normalised kernel.
- **Check this first.** New controls default to 0 and leave prior presets unchanged. The phase-relief scratches are an artistic one-band approximation, not measured surface topography; oil-film colour and the spectral bake remain future work.
- **Verification.** `rescheck` clean for `HC_FFTBloom_Aperture.fx` (18 entry points) and `HC_FFTBloom.fx` (13), plus `FFT_SIZE` 256/512/1024 variants; shader harness 5477 checks passed; Python mirror and A/B simulations pass (see `_dev/research/advanced.md` §8-§11).

## 2026-12-16 - HC Camera Link: Manual is the default, Neutral removed

- **Removed Neutral.** `Camera Model` in HC Camera Link, `Camera Preset` in HC Digital Sensor and `Meter Preset` in HC Auto Exposure no longer list Neutral. Manual is now the HC Camera Link default and its slider defaults reproduce the reference full-frame body; HC Digital Sensor still defaults to From Camera Link and HC Auto Exposure still follows the sensor, so the fresh-install look is unchanged.
- **Manual mapping.** Manual publishes no body (-1), uses the manual lens row and full-frame gate, and HC Digital Sensor's manual path uses identity colour matrices and the reference sensor figures (ISO 400/3200, 2 e- read noise, 45k full well, Chroma Noise 1.0, Demosaic 1.0, Black Pedestal 0.18, Photo Response 0.30, Toe 0.08). HC Auto Exposure's manual defaults use the reference 94% high trim and 3 EV limit.
- **Include guards.** The shared `.fxh` include guards now start with an underscore so ReShade's used-macro list does not show them; the header generator emits the same convention.
- **Check this first.** Saved presets that stored an explicit camera body index in any of the three combos shift by one because Neutral was an item in each list; re-pick the camera/meter preset. Defaults (Manual / From Camera Link / Follow Sensor) are unaffected.
- **Verification.** rescheck clean for all 14 shipped effects; harness 5394 checks passed.

## 2026-12-16 - HC Scopes: streamlined UI, combined scope mode, readout and telemetry polish

- **UI.** Rebuilt the panel into five contiguous groups: `Scope`, `Exposure & Focus`, `Meters`, `Overlay`, and closed `Advanced`. `Show Scope` now defaults to Wave Parade so enabling the effect does something immediately. `Only When Menu Open` moved under `Show Scope`; `Desqueeze` moved to `Advanced`. `Target Space` gained `Auto` (Rec.2020 on HDR10/HLG, Rec.709 otherwise).
- **Merged controls.** `Zebra Mode` replaces Show Zebra / Use HDR Zebra with Off, SDR Clip (98%), Skin (70%), HDR 1000 Nits and Custom; `Zebra Threshold` is read only in Custom. `Pixel Readout` replaces the checkbox and mode combo. `Show EBU Flags` moved to `Exposure & Focus`.
- **HUD.** Added the `Parade + Vector` Show Scope mode (6) using a 750 px combined panel with a 540/210 split. Readout shows a 5 px crosshair at the pinned pixel; EL Zone readout tightens to 41 px; telemetry offsets below a Top Left scope, adds `PK` / `AV` / `AP` labels, and labels rows as per-frame peak, average and APL rather than running MaxCLL/MaxFALL.
- **Verification.** `rescheck HC_Scopes.fx` clean (15 entry points); harness 5917 checks passed.

## 2026-12-16 - HC Mastering: linear-light amount, HDR safety, and color-picker split toning

- **Math fixes.** `GradeHslToRgb` no longer clips HDR/wide-gamut upper values; Color Mixer no longer shifts neutral grays (removed the 0.05 lightness floor); `GradeDomainDecode` fades the lowest LUT interval to true black; Bleach Bypass is normalized to keep SDR white at 1.0; `Amount` blends in linear light; Tone Stage is SDR-only; Show Bake compresses scRGB; Show Clipping flags single-channel ceiling clipping; LUT dispatch rounds the grid size up.
- **Split toning and hue.** Replaced `ShadowHue` / `ShadowSaturation` / `HighlightHue` / `HighlightSaturation` with two color-picker swatches, `Shadow Tint`, `Midtone Tint` and `Highlight Tint`, under the `Highlights / Shadows` category; hue and chroma are extracted from the picked color and the three zones crossfade around mid-gray. Neutral gray is the default and leaves the image unchanged. The global `Hue Shift` control was removed; the Color Mixer owns per-range hue. Existing presets using the old controls will need their split-tone and global hue settings re-picked.
- **ACR LUT tools.** Added `Whites` / `Blacks`, Camera Calibration color-picker swatches (`Red Primary`, `Green Primary`, `Blue Primary`), `Curve Shadows` / `Darks` / `Lights` / `Highlights`, and `Black Lift`. All bake into the 3D LUT at no per-pixel cost and remain inert at their defaults.
- **Pipeline fixes.** Camera calibration primaries are decoded from sRGB, luminance-normalized and white-balanced; parametric curve weights are smooth and pin black/white; tint strength uses chroma; the Color Mixer runs before Bleach Bypass.
- **UI grouping.** Split the oversized `Grade - Advanced` category into `Calibration`, `Curves`, `Output` and `Debug`; kept `Grade` to the basic tone controls plus Amount and moved `Bleach Bypass` into `Curves`. Every category is declared as one contiguous run so ReShade creates one group per category. The Presence experiment was removed.
- **UI.** `Balance` / `Blending` steer the split-tone crossover and overlap; `Whites`/`Blacks` sit after Shadows in Grade; `Midtone Tint` sits between the shadow and highlight swatches. The category remains `Highlights / Shadows`. `Dither` defaults to Auto; Compare Wipe shows a 1 px mid-gray split hairline; Tone Stage tooltip states its SDR-only scope.
- **Verification.** `rescheck HC_Mastering.fx` clean (1 technique, 4 entry points); harness 6086 checks passed; no GPU capture or commit.

## 2026-12-16 - HC Chromatic Aberration: channel-defocus LoCA, shared DoF state, linear-light Coma

- **CA has its own autofocus fallback.** `HC_ChromaticAberration.fx` adds `CAAutoFocus` (16x16 window, depth/distance rejection, dioptre easing and Schmitt trigger matching `HC_AutoFocus.fxh`) with ping-pong `TexCAFocusA/B` R32F state. `Longitudinal Mode = Auto` follows live `HC_DoFState` focus when DoF is active and falls back to CA autofocus when DoF is off/stale; `Full Depth (Standalone)` always uses CA autofocus; `Focus Mode = Manual` uses `Focus Distance`. New advanced controls: `Focus Mode`, `Auto Focus Center`, `Auto Focus Radius`, `Auto Focus Speed`, `Auto Focus Near Limit`.
- **DoF now publishes its live optics to CA.** `HC_DoF.fx` writes a 1x1 RGBA32F `HC_DoFState` from `DoFCoC_CS` even when DoF is inactive: x focus plane, y 0 while driving blur (negative when off; LoCA now belongs to CA), z Petzval, w masked frame stamp. `HC_ChromaticAberration` reads it through `HCDoFStateFetch/Active`, so `Longitudinal Mode = Auto (DoF-Aware)` follows the real DoF focus and Petzval; CA owns LoCA itself. When DoF is off CA falls back to its standalone `FocusDistance`.
- **LoCA is an isotropic channel-defocus kernel.** The old gradient/radial shift is replaced by a 5-tap front/behind channel split (`R/B` against `G`, with `LoCATint` yellow moving green with red), so it works at the frame centre and no longer draws magenta on both sides. `Sharp Edges Only` uses log-luminance contrast. DoF no longer carries LoCA or its tint; CA is the single owner of longitudinal fringing.
- **CA optics and sampling.** `Amount` now scales lateral, LoCA and Coma offsets before sampling (no ghosting below 1); Coma mixes in linear light, uses a field-linear `sqrt(q)` profile with aperture fade and anamorphic anisotropy, and is gated; spectral dispersion adds an adaptive 5-tap path above 0.75 px lateral shift with a 3-tap option. `Blue / Red Ratio` and `Dispersion Sampling` are new controls; `Follow Lens Preset` is renamed `Follow Camera Link Lens`; `Longitudinal Mode` item order is `Auto (DoF-Aware)` / `Sharp Edges Only` / `Full Depth (Standalone)`.
- **Cropped-sensor scale fix.** `HC_Lens.fxh` now divides by the active sensor width instead of the full gate, so 4:3, 1:1 and 9:16 frames keep correct corner CA, DoF and vignette scaling. This changes corner math on non-3:2 frames.
- **Check this first.** Saved presets that used `Longitudinal Mode` index 1/2 now select different modes because the combo order changed; re-save those presets. The LoCA look is a deliberate channel-defocus change (magenta/green rather than a lateral split), and the default 5-tap spectral path changes lateral fringing slightly. Existing lateral/Coma/Amount defaults are unchanged.
- **Verification.** `rescheck` clean for `HC_DoF.fx` (1 technique, 12 entry points) and `HC_ChromaticAberration.fx` (1 technique, 3 entry points); harness 5791 checks; `dof_check.py` PASS; `ca_check.py` PASS.


## 2026-12-16 - HC DoF: split modules and priority edge pass

- **Module split reverted.** The prep/gather/composite `.fxh` split made day-to-day iteration harder, so all code is back in `HC_DoF.fx`; the pure `ResolveDoFCoverage` helper and single gather loop remain.
- **Scatter/bridge fixes.** Scatter quads carry `qUv` and apply a circular aperture mask, normalize by `absCoc/GATHER_DIV`, and are gated by `uncovered+aFar`; bridge uses the full Shirley-Chiu disk radius and un-premultiplies each of the 2x2 neighbors before min/max; `HaloSpread` scales near tap CoC again; Median9 skips sharp tiles and copies layers; importance early-out writes zero.
- **Audit fixes.** Added the missing `DoFScatter` `TRIANGLELIST` pass (additive ONE/ONE into `TexScatter`); scatter detection/subtract now runs on every gather texel at full gather grid; Median9 sorts by RGB luma; bridge clamp unpremultiplies the 2x2 layer bounds; CA `Auto` hand-off now respects `Focus Mode = Manual` (`AutoFocus == 1`); ring opacity uses far-tap area; mirror fill rejects zero-weight hits.
- **Ring bucketing + Median9.** Gather applies selective descending 6-ring bucketing only on mixed tiles (outer-to-inner ring opacity/CoC occlusion); a new `DoFMedian_CS` pass writes 3x3 luma-median `TexFarM`/`TexNearM`, consumed by upsampling and bridge clamping.
- **Hybrid scatter + mirror fill.** Bright HDR excess (`luma > 1`, `|CoC| >= 6`) is removed from gather input into `TexScatterList`; a new `TRIANGLELIST` additive pass renders R2/Shirley-Chiu quads to `TexScatter`, which composite adds. Foreground penumbras also mirror opposite taps onto foreground hits (Stage 4 mirror fill). Remaining: selective descending ring bucketing and Median9 postfilter.
- **R2 sampling and Recombine bridge.** Gather directions use Roberts R2 + Shirley-Chiu disk mapping; the 0.5-3.5 px full-res bridge uses 12 R2 taps and clamps its color against the 2x2 half-res layer RGBA neighborhood. Python mirror `_dev/tools/dof_upgrades_model.py` verifies R2 distribution, half-plane coverage (interior 1.0, edge 0.5, outside 0), and SA unit energy.
- **SA energy normalization.** Spherical aberration now uses the antisymmetric radial profile `1 + k(2r^2 - 1)` with `k = clamp(SA, -1, 1) * saStrength * sign(sgn)`, whose disk integral is exactly 1; removes the old 0.35..1.45 unnormalized weighting. R2 disk sampling, Recombine-clamp refinement, hybrid scatter sprites and median postfilter remain proposed follow-ups.
- **Priority edge fixes.** Dilate reach padded by 16 px; foreground CoC scaled by `HaloSpread`; `occl` restored to the symmetric `+0.5` disc-edge ramp and `wAllNearS` integrated with matching `refOccl`; `nearGate`/`nearSide`/`farSide` ramps now 1.0-2.5 px; `nearEff` accepts the 3x3 foreground max; `nearDil0` denoise guide relaxed to 0.06; bridge no longer spills sharp foreground taps onto background (`tapSigned < 0 && ownSigned >= 0` => `wt = 0`).
- **Verification.** Harness 5790 checks; `rescheck` clean; `dof_check.py`/`ca_check.py` PASS; no GPU A/B or timing; no commit.


## 2026-12-16 - HC DoF: single gather loop, coverage resolver, CA ownership

- **Longitudinal CA moved entirely to HC Chromatic Aberration.** Removed DoF's `LoCA`, `LoCATint`, `HCLensLoCA()`, per-tap chromatic branch and widened LoCA radius. `HC_DoFState.y` is now `0` while DoF drives blur and negative when inactive, keeping `HCDoFStateActive` and CA's legacy hand-off safe; CA's `Longitudinal CA` / `Longitudinal Tint` are the only controls. CA Auto follows DoF focus/Petzval, and runs its own LoCA kernel at every defocus radius.
- **Gather simplified.** With the LoCA branch gone the gather has one scalar-weight loop; `PlanGatherTap` still owns prompt/aperture/EFCS/SA/highlight planning. Extracted pure `ResolveDoFCoverage` (`DoFCoverage`) for direct numeric testing; updated harness pins to the new CA ownership and helper parameters. `rescheck` clean for DoF (12 entry points) and CA (4 entry points).
- **Sharp pass-through accuracy.** In-focus background taps behind a foreground penumbra now evaluate pupil/EFCS/SA and highlight weight, use area-weighted `wAllFar`, and `rests` recovers thin-foreground coverage when no background sits behind it.
- **Verification.** Harness 5775 checks; `dof_check.py` and `ca_check.py` PASS; no GPU A/B or timing; no commit.


## 2026-12-16 - HC DoF: silhouette/coverage audit pass

- **Coverage and validity.** Hit-weight validity no longer uses `1/srad^2` area weights; `farValid` includes `farGate` on far-owned pixels; near coverage is the true `nearWCov / wAllNear` fraction with `nearGate` 1.5-4 px, `fgSolid` anchoring, and a full-disc `wAllNear`; composite renormalizes near+far premultiplied layers above coverage 1.
- **Gather.** `farSupport` excludes only sub-1 px far taps; stratified near/far tap budget (35%, clamped to `[1, total-1]`); resolution-scaled `occl`/ring occlusion; 5x5 `sCoCSmall.x` in dilate; 3x3 mixed-tile mip guard; signed-CoC surface storage and sign-exclusive `DoFColor`/`DoFMip`; LoCA ring merge keeps per-channel ring weights.
- **Bridge and upsample.** 8-tap 0.5-3.5 px bridge with CoC band-pass, closer-tap spill only when actually in front and wider than `ownCoc`; background `wNear` pure bilinear; foreground `nearOut` renormalization; denoise uses `sDilate.r` with relaxed coverage guides.
- **Penumbra feathering.** `occl` now reaches 0 at `rr == srad` (no +0.5 offset); `nearGate` starts at the 1.5 px gather cutoff (`(nearReach - 1.5)/2.5`); `rests` only raises `aNear` when `wAllNear` is empty; dilate reach multiplies `near` by `max(HaloSpread, 1.0)`.
- **Foreground penumbra far taps.** Background taps inside `nearRMax` on a foreground penumbra (`nearReach > 0.5`) bypass the `srad - rr` disc rejection (`tapOccl = 1`), retain full weight (`farSupport = 1`), and are accumulated into `TexFar`, so `1 - aNear` reveals the blurred wall behind the defocused edge instead of sharp foreground.
- **Continuous 2x2 silhouette fixes.** `PlanGatherTap` uses `nearReach > 0.5` for sharp far pass-through and both calls pass `nearReach`; `bgValid` uses `nearReach` with `farSide*farValid` and farW fallback; denoise now runs when `max(coc0, nearDil0) >= 1.5`; `UpSampleLayers` uses unmasked bilinear `wFar` (`coc.x > 0.0 ? 1 : sqrt(coc.y/tcFar)`) and `farScale = max(saturate(coc.x*2), saturate(coc.y*2)*saturate(wsF*2))`.
- **Foreground-edge pass-through.** `PlanGatherTap` now returns in-focus background taps from foreground pixels; `wAllNear` counts every near-region tap before validity; `nearWCov` uses geometric zone coverage; foreground edges use `farW` presence as `bgValid` so `1-aNear` reveals the defocused wall; `UpSampleLayers` uses all near corners and foreground far corners with `farScale=1` on foreground; composite `farPresent` includes `nearPresent`.
- **Flat gather restored after ring-Acc regression.** Removed `RingAcc`/radial ring accumulation from the active path, applied `zoneScale` to tap weights with a 25% near budget, restored the depth-compatible `farSupport` (`0.35 * centerFarCoc` reference), changed coverage to `1.85 * nearWCov / wAllNear` with `nearGate` 0.75-2.5 px and `fgCore`, added continuous `nearAgree` upsampling, scaled `farOut` by `saturate(wsF * 2)`, and made `DoFDilate_CS` sample all four tile quadrants.
- **Ring bucket status.** The active gather uses the streaming UE5 `RingAcc` path: per-tap `BorderingRadius` current/previous split, translucency/count ring opacity, resolution-scaled CoC occlusion, per-channel ring weights, center sample as its own final ring, and CoC-square accumulation. The older radial arrays remain only as write-only diagnostics and are not read by the active output.
- **Verification.** `rescheck HC_DoF.fx` OK (1 technique, 12 entry points); harness 5808 checks; `dof_check.py` and `ca_check.py` PASS. No GPU A/B or timing after these edits; no commit.

## 2026-12-15 - HC DoF: highlight-priority tap allocation

- **Dilated highlight-priority quality is default on (`DOF_HIGHLIGHT_QUALITY=1`).** `DoFDilate` now also records a tile importance from relative contrast and highlight excess (`lumMax - lumMean`). A new `DoFImportance` compute pass max-dilates that map over the gather footprint (`max(MaxBlurFar, MaxBlurNear * max(HaloSpread, 1))`, 8 px cells, clamped to radius 1..9, about 72 px) into `TexImportance` (R16F); extreme near caps above that window are under-covered, not mis-trimmed. `DoFGather` bilinearly samples priority `saturate((imp - 0.60) / 1.20)`; bright/high-contrast tiles get up to 2x taps, far-only low-contrast tiles trim their existing 0.75 budget toward 0.30, and the whole path is inert below 8 full-res px CoC so small blur and bridge2 keep the old budget. `MAX_TAPS` becomes 192 under this path (`DOF_WIDE_TAPS=1` still takes precedence at 384). The extra pass and resources only exist when the define is 1; `DOF_HIGHLIGHT_QUALITY=0` restores the old 11-entry-point path.
- **Why.** Output-tile contrast was the wrong proxy: the mirror found 98% of highlight-affected output pixels sit on dark low-own-contrast tiles. A footprint-dilated importance map at equal mean tap cost (64.8) cuts highlight error 0.01786 -> 0.01301 (-27%) and weighted error 0.01441 -> 0.01215 (-16%), with smooth absolute error 0.00340 -> 0.00444. Warm 1080p SponzaUnity bokeh: HC_DoF 1.134 -> 0.928 ms median (Gather 0.547 -> 0.307 + DoFImportance 0.032; total 1.158 -> 0.953); bridge2 0.669 -> 0.673 ms (neutral); screenshot mean abs 1.83/255, p99 12, visually cleaner highlight/wall bokeh without losing shapes. The default case remains unstable (baseline runs 0.298-0.587 ms) and is not used as A/B evidence.
- **Verification.** `rescheck` clean at default (12 entry points), `DOF_HIGHLIGHT_QUALITY=0` (11), `DOF_FULLRES=1`, `DOF_FULLRES=1 + BUFFER_COLOR_SPACE=3`, and `DOF_HIGHLIGHT_QUALITY=1 + DOF_WIDE_TAPS=1`; `dof_check.py` PASS; harness 5630 checks; packcheck 16/16; mirror and A/B artefacts in `_dev/artefacts/dof-highlight-AB/` and `_dev/tools/dof_highlight_priority.py`. A first run immediately after a shader source edit can show a repeatable cold/clock outlier (~1.36 ms bokeh, Gather ~0.74); the second run reads 0.928 ms (Gather 0.307 + DoFImportance 0.032).

## 2026-12-15 - FFT Bloom: Dehaze clipping, HDR precision, debug views, SDR defaults

- **Kernel Dehaze no longer clips the PSF core.** `DehazeKernel` runs on unnormalized aperture values and called `saturate()` first, so enabling `Kernel Dehaze` flattened the center. `SampleKernel` now normalizes by the PSF peak before the curve and restores the scale; `KernelDehaze <= 0` returns the raw sample unchanged. Mirror: old raw path plateau 0.001 vs normalized 0.000, peak/mean contrast rises 11183.66 -> 24036.67 across Dehaze 0 -> 1.
- **HDR/scRGB image spectra use full precision.** `IMAGE_16F` now defaults to `0` when `BUFFER_COLOR_SPACE >= 2`, since HDR10/scRGB peak white can overflow the DC bin at `FFT_SIZE = 1024`; SDR still defaults to RGBA16F. Both FFT bloom effects compile at `BUFFER_COLOR_SPACE=1/2/3/4` and `FFT_SIZE=1024`.
- **Debug views tell the truth.** Debug View 3 and 5 are now sampled through `SampleKernel` with the correct `CENTER_GRID` pivot (the old `CENTER_BAKE` value was half a bake texel off and could mis-normalize the peak), the kernel view keeps 2x zoom parity across both modes, and the double display gamma is removed. The DDS path labels view 3 `Kernel + Core`; only the procedural mode says `Pupil + Kernel` and mentions the bake.
- **SDR-facing Bloom defaults and copy.** `Threshold` default drops from `0.85` to `0.5`: 0.85 in linear light on a tonemapped SDR frame sat near 0.93 display white and left ordinary scenes almost inert. The tooltip now names linear light on the tonemapped frame; `Highlight Boost` is scoped to clipped lamps. Existing presets keep their saved `Threshold`.
- **Smaller UI corrections.** `Cat Eye Angle` states degrees; `Beam Emphasis` carries the compulsory `Artistic.` tag. DoF tooltips clarify when a named Camera Link lens overrides the DoF sliders, `Halo Spread` explains below-1 values, and the four Auto Focus window controls state `Auto mode only`. README gains a Preprocessor settings table covering `FTB_QUALITY`, `FFT_SIZE`, `SPECTRUM_16F`, `IMAGE_16F`, `PUPIL_BAKE_SCALE`, `APERTURE_PSF_SCALE`, `EDGE_PADDING`, `DOF_WIDE_TAPS`, `DOF_FULLRES`, `DOF_TAPS` and `DOF_POOLED`.
- **Experiments rejected on evidence.** DoF fixed-budget sample sets: golden-angle stays the default; R2/Halton/rings/hex/CVT lose streak or edge quality at some counts (`_dev/tools/dof_sample_sets.py`). Tile-adaptive far-only quality tier: 1.193 vs 1.196 ms bokeh, 1.220 vs 1.223 ms total at 1080p SponzaUnity, so it was not kept. FFT 4x4 image prefilter: 0.184 -> 0.237 ms effect cost with no demonstrated visual win; 2x2 stays.
- **Verification.** `rescheck` clean for both FFT effects at default, `FTB_QUALITY=1`, `BUFFER_COLOR_SPACE=1/2/3/4`, `FFT_SIZE=1024`; `packcheck` 16/16; harness 5630 checks; `fft_bloom_model.py` and `dof_check.py` pass. Real 1080p SponzaUnity Debug View 3 capture checked after the pivot fix. A full runtime HDR capture was not available in the offscreen lab; the HDR precision branch is compile-verified only.

## 2026-12-15 - HC DoF: quarter-res colour level, autofocus module, UI pass

- **Quarter-res colour level restored (`DoFMip`).** The bilateral quarter-resolution colour/CoC level returns as a tenth pass, selected per 8x8 dilate tile once its bound reaches 12 gather texels; the tap-radius product tapers by 40% from 12 to 24 gather px, so tap count falls up to 22.5% (about 10% at large radii). It is only a branch inside the tap loop, never a per-pixel level; signed CoC still rides in alpha and the reduction uses a 0.977-energy-preserving CoC weight. On SponzaUnity 1080p bokeh (MaxBlurFar 64, MaxBlurNear 24, Quality 48), HC_DoF drops from 2.038 to 1.357 ms median (Gather 1.450 to 0.780, DoFMip 0.012); default 18/10 stays at 0.285 ms. `DOF_MIP_MIN_PX` is 12, so low-radius presets pay no source-level branch work; DoFMip early-outs when both caps are below the threshold. The DXVK zero-read that removed the older implementation was not reproduced in the current graph across the 1080p lab capture used for validation; this remains a runtime risk to verify on a native DXVK build. Adds 1.04 MB of RGBA16F at 1080p.
- **Fetch and gather cleanup.** DoFColor and DoFCoCSmall no longer fetch their reference tap twice. The explicit `HC_Camera.fxh` include now names the link dependency instead of relying on a transitive include.
- **Autofocus extracted.** `HC_AutoFocus.fxh` now owns the focus state pair, uniforms, depth/focus helpers, 16x16 workgroup and dioptres/Schmitt loop; `HC_DoF.fx` keeps only the pass dispatch and calls `AutoFocusCarryForward()` from the CoC pass. Manual mode now returns before the 256-sample measurement and barrier (uniform branch), and the file falls by about 200 lines into a dedicated module.
- **UI hierarchy and copy.** `AutoFocus` is labelled `Focus Mode` and placed before `Focus Distance`; the autofocus window labels and `Auto Focus Near Limit` state their scope and units. Secondary pipeline/optics controls move into a closed `Depth of Field - Advanced` category (four categories total), matching `_dev/UI-STYLE.md`. `Anamorphic` becomes `Anamorphic Stretch` (matching FFT Bloom), and the Taps, Denoise, EFCS, Halo Spread, Diffraction, Spherical Aberration, technique and debug-view copy are corrected to match behavior.
- **Verification.** `rescheck` clean at default, `DOF_FULLRES=1` and `BUFFER_COLOR_SPACE=3` (1 technique, 11 entry points); `packcheck` 16/16; `dof_check.py` PASS; harness 5636 checks. A/B against the pre-change 1080p bokeh run (2.038 ms) and default (0.288 ms) is included above.

## 2026-12-15 - HC Motion: full-res geometric upsample, blue-noise L0 solver, coherence and dark-patch stabilisation

The follow-up audit and the Sponza/sky diagnoses are implemented in `HC_MotionEstimate.fxh` and `HC_Motion.fx`. HC Motion now runs 17 compute passes plus one full-res pixel upsample pass (19 entry points default, 20 with `HC_MOTION_DEBUG=1`). `HC_Motion.fxh` now also declares the shared full-res `HC_MotionFlowFull` target (BGRA/RGBA16F, full frame), and its `HCMotionSampleFlow` is a stale-gate plus one full-res fetch; `HC_Shutter.fx` is untouched. The shared quarter-res `HC_MotionFlow` remains the estimator's final field and the upsample pass input.

- **Capture, local search and cached normals.** `HCMotionCoarse` fills and reads the 16x16 previous luma/depth Census tiles from groupshared memory (only a temporal seed beyond the window falls back to the global helper). L3..L1 and L0 score zero/parent-centre/4 cardinals/temporal in one deduplicated `[loop]`, then run a local 3x3 child-texel search around the winner. The checkerboard pass is cardinals on one iteration and diagonals on the other, with the pass/phase order rotated by `HC_FRAMECOUNT & 1u`; the old diagonal pass had a q=0 mistake that repeated a cardinal offset, now fixed by `HCMotionPropOffset`. Hysteresis margins are `HC_PROP_MARGIN_CENSUS = 1/288` and `HC_PROP_MARGIN_ZMSAD = 0.0005`. A 10x10 groupshared normal tile (`gMotionNormTile`, 1,200 B) is filled once per group in RefineCensus/RefineL0/Filter; all neighbour, filter, anchor and solver weights look up cached normals. The 12x12 and 16x16 tiles already provide a 2-texel apron, so RefineCensus/RefineL0/Filter never clamp neighbourhood lookups to the 8x8 group. The 128-px L2 waffle grid in the sky was the frozen outer 10x10 workgroup halo (the tiles also had the 8x8 full-res footprint of the old quarter-res upsample): the halo ring now picks the lower of the parent flow and zero (with the cell's zero bonus) instead of locking raw `sParent`, and the L0 parent-neighbour average now includes `(0, 0)` (`cohCount = 1`) so `cohWeight` is not biased toward non-zero parent vectors.
- **8-tap Census, zero shield and flat-patch coherence.** The luma and log-depth descriptors share one fetch pass (`HCMotionCensusPair`), use the 8 immediate 3x3 neighbours (`(lt << 8) | gt`), and are normalised by `9 * 16 = 144`; `HC_ZERO_BONUS_CENSUS = 1/144` is one bit across the patch. `HC_ZERO_BONUS_ZMSAD = 0.0035` and `HC_ZERO_BONUS_MAD = 0.025` widen the noise-floor shield to cover 8-bit sky banding. In L0, when the 3x3 luma MAD is below 0.015, candidate comparison adds `HC_COHERENCE_WEIGHT * length((cand - parentAvg) / texel)` (0.002) and propagation compares against the average of its four currently tested neighbours; this breaks flat-patch ties without an acceptance margin.
- **L0 solver and dark arches.** The L0 step keeps the 3-iteration diagonal-curvature inverse-compositional solver but raises the curvature floor to 3.5e-5, adds an aperture term of 0.20 (`prior += aperture * (maxCurv - curv)` so a low-curvature axis of a 1D edge stays anchored to `anchorFlow`), and bypasses multi-step descent when the 4x4 patch MAD is below `1/255` (one trust-clipped step instead of three). The 6x6 template and 4x4 window are rotated per L0 pixel by `BlueNoiseHC512.png` (`sincos(randphi * TAU / 6)`), and the gradients are mapped back into image axes; this removes the axis-aligned 1D drift. `meanE`/`meanEd` subtraction is unchanged, and the uniqueness probe uses the dominant diagonal curvature axis.
- **Dark-patch luma and loss weights.** `HCMotionLuma` (shared by packing, the full-res upsample and the debug warp check) now adds `HC_MOTION_LUMA_PEDESTAL = 0.05`. The audit's Weber-L1 cost is not in this pipeline (the Census has a fixed 0.005 deadband floor, which is the equivalent guard; ZMSAD is mean-subtracted), so the Weber-denominator floor is not a separate term. The low-contrast loss penalty is applied as the equivalent confidence-weight factor: `lowFactor = lerp(1.0, 0.25, saturate(1 - MAD * 255))`, which is `exp2(-4 * 0.5)` at full low contrast. It multiplies each L0 tap's confidence in the full-res upsample weights rather than being added literally to a 0.5 cost that uses different units.
- **Sky search and frozen halos.** The sky is distinguished from missing depth (`depthC >= HC_SKY_DEPTH` vs `depthC <= HC_NO_DEPTH_LIMIT`). On sky texels `HCMotionCoarse` caps the 7x7 search to +-1 L4 texel (skyboxes move by camera rotation, not parallax) and keeps a 0.35x zero-bonus floor; RefineCensus and RefineL0 keep the same 0.35x floor so bright cloud gradients do not lose tie-breaking, and the halo-ring cells use that floor too. The sky depth key still lets the temporal seed carry a camera rotation beyond the search cap.
- **Rotation-invariant 1D aperture.** The solver accumulates the off-diagonal curvature `curvXY` (luma and the shadow-depth branch) and replaces the axis-specific `maxCurv - curv` term with Shi-Tomasi cornerness: `aperture = 0.20 * (1 - cornerness) * trace`, where `cornerness = 4*det / trace^2`. Diagonal 45-degree cloud edges are now damped as strongly as horizontal/vertical edges.
- **Full-res depth/normal-guided upsample.** The final pixel pass is `HCMotionUpsampleFlow` (pass `MotionUpsample`, target `HC_MotionFlowFull`, after `MotionCommit`). It uses the current-frame depth key and a 2x2 L0 footprint (HMOTION_W0/H0 is 1/4 res, not 1/8; the footprint is 8x8 full-res pixels), full-res depth and a reconstructed full-res normal from `ReShade::GetLinearizedDepth`, quarter-res flow/confidence/luma, L0 log2 depth and the cached L0 normal texture (`TexHMotionNormalL0`). Per-tap weights are bilinear x luma x depth (with the `exp(-|zFull-zL0|/(0.01*zFull+1e-4))` relative test) x normal (`dot^4`) x `max(conf*lowFactor, 0.05)`, with no-depth/one-sided fallbacks. Flow is fitted by a regularised 2x2 local linear regression on the linear depth guide and clamped to the footprint min/max flow; confidence is the weighted average; thin silhouettes fall back to a 3x3 nearest-depth pick. `HCMotionSampleFlow` now samples the full-res target, so HC Shutter and the debug field/arrows/confidence are full-res. The full-res target costs about 16.6 MB at 1080p (about 66 MB at 4K).
- **Debug overlay.** The static 16-px dotted lattice is removed; arrows draw only when `magPx >= 0.35`, using the full-res field, so stationary geometry draws nothing. The confidence view reads the full-res confidence. No other debug views changed.
- **Explicit remaining deviations.** The `tex2DgatherR` analytical-gradient variant and the vertex-shader optional-pass bitmask were not adopted: HC_Motion's estimator is compute-only (a vertex-shader cull cannot drop its dispatches), and its L0 gradients come from the 16x16 groupshared luma/depth tile rather than a texture, so `tex2DgatherR` would require abandoning that tile for global fetches. The geometric L4 per-level guided filter is still not added.
- **Verification.** The `[shutter]` harness has 5,512 checks with the rest of the pack: the mirrors now cover the pedestal, the 8-tap Census, the widened zero shield, the cascade capture, the coherence weight, the rotated/floor/aperture L0 solver (inside the 0.15 L0-texel mirror bound across rotation angles), the exposure-invariance case, the depth/normal upsample weights, the 2x2 local linear regression and its clamp, and the full-res debug gate. `rescheck` passes all 16 remaining effects; assets are 13/13 (the new blue-noise reference resolves); ASCII is clean. On the ReShade runtime, the first HC_Motion.fx compile is 39.6 s with no warnings (the earlier 30.7 s was before the full-res pass, blue-noise rotation and sky/halo fixes; the previous audit's 152 s/305 s runs were before the 8-tap/shared-tile/de-unroll fixes). The headless `fxcheck` compile remains ~0.06 s, so the 0.5 s target belongs to that tool, not the d3dcompiler stage. A short SponzaUnity bench with the final build reads HC Motion 0.591 ms median (min 0.567, p95 0.958; 45.1 s wall including the 39.6 s first compile). The 0.47 ms figure with no full-res pass and the earlier 900-warmup 0.539 ms run (12.6% drift) are the pre-full-res comparison; the full-res pass adds about 0.10 ms at 1080p.

## 2026-12-15 - HC Viewfinder archived; HC Scopes/Mastering review fixes

- **HC Viewfinder archived.** `HC_Viewfinder.fx` moved to `_dev/notes/archive/HC_Viewfinder.fx` (with an archive README row) and left the shipped pack; `HC_FocusState` / `HCCam_FocusPlane` and the DoF focus-state publication were removed; README, CREDITS, UI-STYLE, SHADER-ORDER, HOUSE-RULES, the add-on control table and the harness were cleaned up. The stage order is back to 15 stages with HC Scopes last; 16 effects ship.
- **HC Scopes.** Deterministic temporal sub-cell jitter in `AccumCS` (`HC_FRAMECOUNT % stride^2`) makes 2x2/4x4 scope sampling catch 1-pixel highlights over frames. The `False Color` palette gains `HDR Nits`, and `Use HDR Zebra` switches the zebra overlays to BT.2408 nit anchors (26 / 203 / 1000 nits) using the buffer-to-linear path. Existing display modes and defaults are unchanged. The HC_Scopes False Color tooltip was trimmed to the 200-character UI limit.
- **HC Mastering.** `GradeLinear` uses `sqrt((1.0 - L)^2 + 0.04)` so positive Highlights no longer notch at SDR white; `HC_GAMUT_STEPS` goes from 8 to 10 for the gamut bisection. The new Scope labels were added to the `_dev/UI-STYLE.md` vocabulary.

## 2026-12-15 - HC Motion: audit fixes (L0 depth/normals, tiled forward L2, PKRN probe)

The motion audit (`_dev/audits/motionaudit.txt`) fixes are implemented. `HC_Motion.fxh` and `HC_Shutter.fx` are untouched (the shared flow/stamp contract did not change); all new resources stay private to `HC_MotionEstimate.fxh`, and `HC_Motion.fx` gets only the `gtid` forward for the tiled ForwardL2 entry.

- **LRC at the final L0 flow and a tiled ForwardL2.** `MotionForwardL2` is now a 7x7 exhaustive Census search at L2 staged in groupshared memory (+-3 L2 texels = +-48 full-res px), plus a seed from the previous frame's flow in the history texture at that previous-frame position (negated, confidence-gated at 0.35) for motion beyond the window. The audit's original seed read the current-frame backward flow at the same screen cell; at a cell a fast object has vacated that is the background, so the seed was 0 and the claimed fix missed exactly the disocclusion it targeted. The old +-1 seed pool also missed fast foreground objects, so LRC read 1 across large disocclusions. The filter no longer compares the L2 backward flow against the L2 forward flow: it samples the forward flow at the final L0 landing position (`uv + flow`) and tests `flow + u_fwd` in L2 texels. The entry point forwards `gtid` and no longer early-outs before the barrier; out-of-range threads still load and hit the barrier before returning.
- **PKRN blind spot and periodic patterns.** The far-candidate radius drops from 1.5 to 0.9 L0 texels (a 1-texel jump against zero now counts as a far competitor); when every candidate agrees on one offset the L0 refine probes +-2 L0 texels along the LKStep's dominant gradient axis (two extra ZMSAD samples) to flag periodic stripes/blinds. The LK step exports that axis and strength. The reference cost is now evaluated at the final post-LK flow (`finalRefCost`, one extra ZMSAD per L0 texel) instead of the pre-LK tournament residual; comparing pre-LK reference costs against post-LK candidate distances could force `uniq = 0` whenever the LK moved a zero-based flow across the 0.9-texel radius.
- **Silhouette-aware anchor.** The parent consensus anchor keeps a fixed 0.4 weight for `centerFlow` and now weights each of the four cardinal parent flows by luma similarity and depth similarity (`HCMotionDepthWeight`) instead of averaging them unconditionally, so a background neighbour no longer pulls a foreground 1D edge's tangential LK component toward the background velocity.
- **L0 depth and normals.** Quarter-resolution linearized depth is captured in `Prep` with `ReShade::GetLinearizedDepth` (`TexHMotionDepthCurrL0`, R32F) and persisted in `Commit` (`TexHMotionDepthPrevL0`, R32F). New helpers: scale-invariant log-depth similarity (`HC_DEPTH_REL_SIGMA = 0.08`), relative screen-space pseudo-normals (per-frame-width/-height depth slopes against a unit z term, roughly a 53-degree vertical FOV, resolution-independent; not a physical camera normal) and a `HC_DEPTH_DISOCC_TOL = 0.05` jump gate. Depth gates the temporal seed (2x2 previous cells weighted by depth similarity), the LK window (depth weight in `sampleWeight`), the filter's 3x3 bilateral/median weights (luma x depth), flat diffusion (neighbour normals `pow(saturate(dot(Nc, Nn)), 8)`; with the calibrated normal a realistic 45-degree wall/floor crease gives a dot^8 below 1e-3) and an L0 depth-ordered disocclusion gate: if `depthC` is valid and the previous depth at `uv + flow` is closer by >5% of `depthC`, confidence and reliability fade over the next 12%; valid foreground pixels (`depthC < depthP`) are unpenalized. Current sky uncovered behind a closer previous surface is also treated as a disocclusion (`depthDisocc = 0`); both-sky, both-missing and one-sided missing depth stay neutral. When the game gives no usable depth the weight is 1.0 and the estimator behaves as before; a one-sided invalid/sky comparison in the depth weight is gated at 0.001. The audit's HUD `z == 0` pinning is not separately implemented (both-invalid is treated as neutral, not as a HUD mask).
- **Cold compile time (partial).** The outer 3x3 refine loops in `RefineCensus`/`RefineL0` and the filter's `wTex` and median candidate loops are now `[loop]` (inner 3x3/9-tap loops remain unrolled), and the median loop uses `oy/ox` counters instead of `% 3`/`/ 3`. Measured cold fxc compile of `HC_Motion.fx` in ReShade (its compiled-shader cache cleared so the final source is built): 9.7 s -> 7.3 s, with no warnings; a warm ReShade shader-cache reload is ~0.02 s. The audit's "under a second" target is not reached; the remaining cost is in the fully unrolled Census descriptor/cost and the hot L0 LK/refine bodies, where de-unrolling would move local arrays to scratch and risk the L0 path. ReShade caches the compiled effect after the first load.
- **Memory and passes.** Depth adds two quarter-res R32F textures: 2 x 480x270x4 B = 1,036,800 B (~0.99 MiB / 1.04 MB) at 1080p (~3.95 MiB at 4K). Both live for the effect's lifetime; one is the frame-to-frame previous-depth copy. (The audit's "~253 KiB" is one R16F texture; the R32F pair is ~0.99 MiB.) No new passes: HC Motion stays 17 compute passes / 17 entry points (19 debug), HC Shutter 1 pass / 2 entry points.
- **Cost.** On SponzaUnity at 1080p, 30 s record, 900-frame warmup: post-audit runs gave HC Motion alone 0.188 / 0.186 ms median (p95 0.267 / 0.271; drift +5.6% / -3.2%) and the combined motion case 0.247 / 0.308 / 0.318 ms total (drift -3.0% / +10.7% / +8.4%; HC Motion 0.169-0.220 + HC Shutter 0.050-0.063). Pre-audit 900-warmup runs gave 0.149 / 0.196 ms alone and 0.215 / 0.244 ms combined. The run-to-run spread is the same order as the added depth reads and 7x7 forward search, so the bench does not isolate a cost change.
- **Tests.** The `[shutter]` harness is now 5675 checks: new pins for the depth textures/samplers/capture/persistence, the depth gates and constants, the tiled ForwardL2 (7x7 + previous-history fast seed + gtid entry with no early return), the 0.9 PKRN radius, the post-LK reference cost and gradient-axis probe, and the L0-flow LRC; new mirrors for `HCMotionDepthWeight` (1.0 neutral, exp(-0.5) at one sigma, 0.001 one-sided), `HCMotionDepthNormal` (flat/invalid normal and a realistic 45-degree wall/floor crease below 1e-3), the depth-ordered disocclusion gate (foreground kept, newly uncovered background and sky fade, missing depth neutral), the depth-matched temporal seed, the luma/depth-weighted anchor, normal-gated flat diffusion, the PKRN 1-texel jump/probe/post-LK-reference cases, the ForwardL2 7x7 search (+-2 L2 texels) with the history-derived +5-texel seed, and an end-to-end LRC landing-cell/sign test. The LK mirror now returns the exported gradient axis/strength. Existing Census/LK/filter/upsample mirrors and structure pins were updated for the new signatures. rescheck passes all 17 effects and all compile tiers; the SponzaUnity runtime log shows HC_Motion.fx compiling without warnings.

## 2026-12-15 - HC Motion: research upgrades (Census, L0 LKStep, soft filter, reverse consistency)

The motion research drop's four priorities are implemented in the estimator; deferred items are listed at the end.

- **Exposure/shadow/gamma-robust matching at L4..L1: Weber-adaptive ternary MCT Census.** Sixteen taps (3x3 ring plus the outer 5x5 axial/diagonal taps) compare against the 3x3 neighbourhood mean, with a deadband `max(0.005, 0.03 * reference)` and gt/lt packed as `(lt << 16) | gt` in R32U. Matching scores a 3x3 descriptor patch with `countbits` (average bits per descriptor) and requires a 1-bit margin (`HC_CENSUS_MARGIN`). Current and previous descriptors at L1..L4 are eight R32U textures written by four Census passes; L0 keeps ZMSAD on continuous luma so subpixel candidates stay exact. The old additive-only ZMSAD at coarse/middle levels misread exposure and shadow changes as motion; the mirror gives 0 descriptor bits for an additive lift, +1 EV and -2 EV, 1 bit for a gamma change, 10 bits for a wrong 1-texel offset and 0 bits on a flat noisy patch.
- **Zero-motion first, true minimum cost, margins and dedup; flat freezes removed.** Zero motion is the reference at every level (L4 coarse, L3..L1 Census refine, L0 ZMSAD refine). Non-zero candidates are compared by their true minimum cost (`cost < minCost`, plain comparison, so row-major scan order can no longer accept a mediocre early offset and then lock out an exact match behind the margin); the level's margin is applied once at the decision (`minCost < zeroCost - margin`), and the 3x3 +-1 refine compares its own true minimum against the base cost. Integer Census ties break toward the smaller displacement (`dot(cand,cand) < dot(minFlow,minFlow)`), and duplicate candidates in the refine tournaments (zero, the parent centre, earlier cardinals and the temporal seed) are skipped before fetching. The coarse `mx-mn < 0.02` flat branch and the refine `mx-mn < 0.015` early-out are gone: a flat patch has zero residual at every offset, so it resolves to zero (the margin keeps a temporal seed from self-sustaining a motion wake across featureless background) and only the filter's 3x3 luma-gated diffusion can lend it motion from a textured neighbour. The previous seed is now a confidence-weighted 2x2 average of the previous L0 cells (`HCMotionPrevFlowSmooth`), gated at confidence 0.35, rounded to the level's texel grid at Census levels; this removes the single-L0-cell aliasing that promoted one noisy texel into a 16x16 L0-cell coarse seed.
- **L0 Lucas-Kanade moved from L1.** The LK step now runs at L0 with a 4x4 Gaussian window in a 6x6 template (was 6x6/8x8 at L1), current luma from a 16x16 groupshared tile loaded cooperatively (4 tex2Dfetch/thread; no global current fetches), a bilateral luma-range weight (sigma 0.05) that keeps the window from bleeding across silhouettes, and a neighbor-consensus tangential anchor (`0.4*center + 0.15*sum of four cardinal parent flows`) instead of the pixel's own guess. The L1 stage is now integer Census refine only. The mean-covariance structure tensor stays mean-subtracted and normalized by the weight sum: the research's uncentered-tensor + zero-mean-residual form was prototyped in the mirror and under-converged (worst ~0.30-0.40 L0 texel vs 0.015 for the mean-covariance form) because the shift signal is the gradient covariance; the offset-invariant form was kept deliberately. This fixes the 4-px L0 integer quantization (mirror worst < 0.03 L0 texel = 0.12 full-res px at 4 px/L0 texel, including warm starts and a zero shift). The structure tensor and gradient mean include the initial position's border mask (matching the slope normalization), and an update whose weight sum or gradient strength vanishes returns the current flow unchanged instead of letting `dataShare = 0` snap a border/corner or flat texel onto `anchorFlow`.
- **Peak-ratio uniqueness (PKRN).** The L0 tournament records the best cost among candidates at least 1.5 L0 texels from the winner and stores `uniq = saturate((farCost - refCost)/(farCost + 0.001))` (1 when no far candidate exists) in `TexHMotionFlow0Raw.z` (the raw flow texture is now RGBA16F). Repetitive patterns whose distant match is nearly as good fall in confidence and, for textured flow, in reliability too.
- **Filter: soft bilateral median, flat diffusion and L2 reverse consistency.** The hard `|lumaC - lumaN| <= 0.05` gate is replaced by continuous weights `exp(-dl^2/(2*0.03^2)) * max(neighbor 3x3 MAD/0.01, 0.05) * max(neighbor uniqueness, 0.05)` for the 3x3 vector median, so dark silhouette steps below the old threshold are smoothly suppressed and there is no count<3 fallback. On flat patches (luma range < 0.015) the filter diffuses from luma-matched textured neighbours (8 neighbours, weights `bilateral * saturate(MAD/0.01)`, denominator `0.1 + sum`, centre excluded) and decays to zero when none matches. A new L2 forward pass (`MotionForwardL2`, seeded from the negated backward flow at the pixel and its four neighbours) feeds `u_bwd + u_fwd` reverse consistency: `lrc = saturate(1 - |(ub + uf)*L2size|/1.5)`. Confidence is `saturate(rConf * lerp(0.5,1,spatial) * uniq * lrc)`; flow reliability is `flat ? saturate(residualConf * lrc) : saturate(residualConf * spatial * lrc) * uniq`, then `flow *= smoothstep(0.30, 0.65, reliability)`. `HCMotionSampleFlow` floors the confidence weight at 0.005 so low-confidence cells interpolate smoothly instead of snapping to a block.
- **Passes, memory and cost.** HC Motion is now 17 compute passes (17 entry points; 19 with debug) versus 12; HC Shutter stays 1 pass / 2 entry points. Transient memory grows by ~0.85 MiB at 1080p (8 Census textures 0.33 MiB, FlowFwd2 0.03 MiB, Flow0Raw RGBA16F +0.49 MiB; ~3.4 MiB at 4K). Groupshared additions are the L0 LK tile (1,024 B) and the 12x12 filter tiles (2,304 B; +1,104 B over the old 10x10). On SponzaUnity at 1080p, 30 s record with 900-frame warmup, two runs: HC Motion alone 0.149 ms median (min 0.118, p95 0.230, drift -7.1%) and 0.196 ms (min 0.124, p95 0.305, drift +5.7%); with both effects enabled HC Motion 0.155 + HC Shutter 0.057 = 0.244 ms (drift -3.9%) and 0.138 + 0.049 = 0.215 ms (drift -2.7%). The earlier 12-pass figure was 0.137 ms alone / 0.249 ms combined with 300-frame warmup; the 300-frame runs of the new build drifted 58-65% and read 0.187-0.218 ms. The scene's run-to-run spread is larger than the added work; the combined total is in the same range as the 12-pass build. The first fxc compile of HC_Motion.fx in ReShade now takes ~9-10 s (was ~0.03 s) because the unrolled Census/refine/LK/filter code is much larger; it compiles without warnings and is a one-time cost cached by ReShade.
- **Not implemented from the research drop (explicitly deferred).** Checkerboard red-black propagation inside groupshared tiles (flat motion is recovered only by the filter's 3x3 L0 diffusion; flat L0 patches have low stored confidence, so the confidence-gated temporal seed does not carry them either, and featureless regions wider than the 3x3 L0 footprint settle to zero), histogram scene-cut detection (the 36-bit stamp and confidence-gated seed remain), a separate pre-downsampled L4 temporal-flow buffer (the confidence-weighted 2x2 average is used instead), and per-candidate confidence inside the soft median (neighbour texture MAD and L0 uniqueness stand in; raw candidate confidence is not stored). The L2-only reverse check catches large occlusions; thin disocclusions still rely on the L0 residual and reliability path.
- **Verification.** The `[shutter]` harness section is rewritten: 5665 checks pass, including the new structure pins (17 passes / 17 entry points, 19 debug, 8 typed R32U Census textures and storages, Flow0Raw RGBA16F, FlowFwd2, 4x4/6x6 L0 LKStep, 12x12 filter tiles) and mirrors for Census descriptor invariance (0/0/0/1 bits for additive/+1 EV/-2 EV/gamma, 10 bits for a wrong texel, 0 on flat noise), the L4 Census 7x7 search with the 1-bit margin, the L0 LKStep (worst < 0.03 L0 texel), soft bilateral weights, flat diffusion decay, peak-ratio uniqueness, LRC, reliability/confidence and the confidence-floored upsample. The tournament-selection mirror covers the true-minimum/single-margin logic on `[zero=5.0, 0.9, 0.0]` in both orders, and the mirrors read the Census/LK/filter constants and LRC tolerance from the estimator source so the Python copies cannot silently diverge from the shader tuning; the LK mirror also covers the border zero-weight guard. rescheck passes all 17 effects; the SponzaUnity runtime log shows HC_Motion.fx compiling without warnings.

## 2026-12-15 - HC Motion: separate effect and flow stability fixes

- **Motion is its own effect.** The estimator moved out of HC Shutter into a new `HC_Motion.fx` (technique `HC_Motion`, disabled on load); it publishes the shared textures `HC_MotionFlow` (quarter-res RGBA16F: flow.xy, confidence, quarter luma) and `HC_MotionStamp` (1x1 R32F frame stamp), declared once in `HC_Motion.fxh` and shared by name across effects (the `HC_CameraState` mechanism). Enable HC Motion above HC Shutter; a preset with HC Shutter on but HC Motion off, absent or listed later now gets zero motion (a stale stamp fails `HCMotionFlowFresh()`), while flicker and EFCS still work. Existing presets that enabled HC Shutter need HC Motion enabled above it for blur and skew. HC Shutter is now a single-pass composite (2 entry points) that samples the shared field through `HCMotionSampleFlow`; the 12 compute passes (plus the debug composite when `HC_MOTION_DEBUG=1`) live in `HC_Motion.fx`, and the estimator itself is in `HC_MotionEstimate.fxh`. The motion debug views moved to HC Motion (still compiled in only with `HC_MOTION_DEBUG=1`; the debug pass passes the frame through when Off). The ordering reference gains stage 10 HC Motion (HC Shutter becomes 11, Scopes 15), and the README, SHADER-ORDER, UI-STYLE and the add-on's recommended order follow.
- **Stuck vectors and blocky flow fixed.** The reported symptoms were false/stuck vectors on a static frame and 64-px colour blocks in the flow/arrow views, mainly in low-contrast areas. Causes and fixes:
  - The shared stamp is now 1x1 RG32F with a 36-bit frame value (X = framecount low 20 bits + 1, Y = framecount >> 20); the old 20-bit R32F stamp could falsely look fresh for one frame after HC Motion was off for exactly 2^20 frames.
  - The coarsest 1/64 flat branch reused `PrevFlow` unconditionally, so a spurious 64 px block re-seeded itself every frame. Flat coarse patches now use the previous flow only when the previous frame's confidence is at least 0.35 (`HC_MOTION_SEED_CONF`), otherwise zero; the flat texture floor at 1/64 is raised from 0.015 to 0.02 (`HC_MOTION_COARSE_FLOOR`).
  - Every non-zero coarse offset and the temporal seed had to only beat the current cost, so a tiny noise dip moved a 64 px block. Coarse candidates now need a margin of `0.004 + 10%` of the current cost (`HCMotionCoarseMargin`), and the temporal candidate is only evaluated when the previous confidence is at least 0.35. The refine tournament and the 3x3 +-1 refine use a smaller `0.0015 + 5%` margin (`HCMotionRefineMargin`), and the refine temporal candidate is confidence-gated the same way.
  - The filter now attenuates flow whose reliability is poor: `reliability = saturate(residualConf * spatial)` and `flow *= smoothstep(0.30, 0.65, reliability)`. Reliability deliberately excludes the contrast factor, so a flat patch carrying a consistent inherited parent flow (the old flat-hole case) survives, while an unmatched vector fades even inside a coherent block and isolated noise/block-edge disagreement fades too. The stored confidence is still the contrast-gated residual * 4-neighbour agreement.
- **Cost.** The estimator is 12 compute passes in HC Motion; HC Shutter is 1 pass. On SponzaUnity at 1080p, a full 30 s bench with 300-frame warmup gives HC Motion alone 0.137 ms median (p95 0.189, drift 0.3%), and with both effects enabled HC Motion 0.152 ms + HC Shutter 0.061 ms (total median 0.249; the HC Shutter half drifts -67% in the 30 s window, so read that split as noisy). HC Shutter in the flicker-only case (HC Motion off) is 0.082 ms median (p95 0.192), down from 0.133 ms before the split because the composite no longer dispatches the idle motion passes. Runtime logs show both effects compiling cleanly.
- **Tests.** The rewritten `[shutter]` harness section pins the shared contract, the split (HC Motion 12 compute passes / 12 entry points, 14 with debug; HC Shutter 1 pass / 2 entry points), the estimator structure and stability constants, the debug-view ownership and compile gating (including HC Shutter with `HC_MOTION_DEBUG=1` and `HC_NO_LINK_WARNING=1`), the 16-stage ordering and the add-on order (HC Motion before HC Shutter). The shared-texture guard (`run_tests.py` §7) now covers `HC_MotionFlow`/`HC_MotionStamp` as declared only in `HC_Motion.fxh` and written only by `HC_MotionEstimate.fxh`. New mirrors cover the coarse/refine cost margins, the confidence-gated temporal seed, the reliability attenuation and the 36-bit stamp alongside the existing ZMSAD, vector-median, flat, subpixel LKStep, range and joint-bilateral checks.

## 2026-12-15 - Preset-level preprocessor definitions

`PreprocessorDefinitions` in a ReShade preset or the global ReShade.ini applies to every effect, but `HC_NO_LINK_WARNING` was an internal per-effect opt-out: setting it to 1 made most effects fail with `undeclared identifier HCWarn` and the four effects that define it themselves fail with `redefinition of HC_NO_LINK_WARNING`. `HC_Debug.fxh` now provides a pass-through `HCWarn` when the banner is compiled out, and HC AutoExposure, Camera Link, Mastering and Scopes guard their own `#define HC_NO_LINK_WARNING`. Setting the define globally now compiles every effect and simply suppresses the requirement banner everywhere. `HC_MOTION_DEBUG`, `FTB_QUALITY`, `DOF_FULLRES` and `DOF_POOLED` were compiled across the whole pack as global definitions too and are safe; internal macros that the shaders compute themselves (`HC_BUFFER_PQ`, `HC_BUFFER_ENCODED`, `HC_DOMAIN_LOG`, `KERNEL_MODE`, the include guards) are not user switches and must not be placed in `PreprocessorDefinitions`. The harness compiles every effect with `HC_NO_LINK_WARNING=1` and checks the entry points and warnings, plus HC Motion (the debug-view owner) and HC Shutter with `HC_MOTION_DEBUG=1` and `HC_NO_LINK_WARNING=1` together.

## 2026-12-15 - HC Motion: subpixel matcher, wider range, debug views

HC Shutter's motion estimator is rewritten; the technique stays disabled on load, its defaults stay inert on a static frame, and the persistent footprint stays one quarter-resolution RGBA16F texture (~1 MiB at 1080p) plus a 4-byte stamp. Look changes only when HC Shutter is enabled and motion is active.

- **Wider capture range.** Five luma levels now run from 1/4 down to 1/64, with a 7x7 zero-seeded search at 1/64 that reaches +/-192 px (6x the old +/-32 px) and is seeded by the previous frame's flow. The old 1/16 coarse level capped motion at +/-32 px and the 5x5 exact search sat on 8x8 groups. The L1..L4 current-luma pyramid and the whole previous-luma pyramid are downsampled with an 8-tap anti-aliasing filter (four +-0.75777 corner taps at +0.37487566, four +-2.907 axial taps at -0.12487566) instead of bilinear; L0 comes from four bilinear backbuffer taps. The downsample reads explicit stride-locked block centres (2p + 1) / srcSize so odd resolutions no longer carry a half-cell shift per level.
- **Flat patches inherit motion.** The old early-out at the two finest levels stored (0, 0) on any patch without contrast, which punched stationary holes through moving walls and sky. The refine levels now inherit the parent flow on a flat patch; the coarsest level reuses the previous frame's flow on a flat patch when history is valid and settles at zero only without that seed, so a region that is flat at the 1/64 scale and has no temporal seed still holds still. The refine runs a six-candidate tournament (parent flow, four cardinal parent texels, previous flow) judged by Zero-Mean SAD on 3x3 patches, so an additive brightness shift (an exposure or fog lift) does not read as motion; multiplicative gain is not compensated. The 3x3 refine is then read from one 5x5 previous-luma window.
- **POINT flow reads.** Every intermediate flow sampler is POINT and the tournament copies parent vectors texel-exact; the old LINEAR flow samplers averaged opposing velocities across silhouettes and invented phantom vectors at edges. Luma samplers stay LINEAR for the downsample and the LKStep window.
- **Subpixel motion.** The 1/8 level runs an inverse-compositional LKStep (8x8 block, 6x6 Gaussian window with sigma 2, 2 iterations, eigenvalue prior 0.02 of the strongest eigenvalue with a 7e-7 floor, 2 border texels) after its integer refine; the subpixel base survives the POINT tournament and the 1/4 refine. The 0.3 px deadzone is replaced by a 0.05 px noise floor because subpixel flow now exists, and the deadzone would otherwise erase the motion it was built to find.
- **Filtering, confidence and upsample.** A luma-gated 3x3 vector median replaces the component-wise 5-tap cross median (which could mix x from one neighbour with y from another); it keeps neighbours within 0.05 luma and falls back to the centre below three. The filter stores (flow, confidence, quarter luma) in a new RGBA16F flow texture: confidence is a contrast-gated ZMSAD residual combined with the patch contrast and 4-neighbour flow agreement (a zero-contrast patch with a zero residual no longer scores maximum confidence). The persistent RGBA16F history texture now holds the current luma plus last frame's flow (GB) and confidence (A); a separate 1x1 R32F texture holds a 20-bit frame stamp ((framecount & 0xFFFFF) + 1), so a resume after a pause still invalidates history. On a reset frame the filter still stores the current luma, and the commit pass always writes the current L0 luma to history, so the next frame never matches against an all-zero previous luma.
- **Consumer.** `HCMotionSampleFlow(uv, luma)` is now a 2x2 joint-bilateral upsample (bilinear x confidence x exp2(-16 * |luma difference|)), fed the full-resolution luma already sampled for the composite; foreground motion no longer bleeds onto background pixels at silhouettes. Confidence weights the upsample only: the blur strength in the composite is unchanged.
- **Cost and passes.** The separate current and previous downsamples are merged into one pass per level; the pipeline is 13 passes / 14 entry points (12 compute, 1 pixel, PostProcessVS), two more than before. Search and filter passes stage padded current/flow tiles in 1D groupshared arrays; the coarsest level also stages its previous search tile. On SponzaUnity at 1080p, a full 30 s bench with 300-frame warmup takes the `motion` case from 0.097 ms to 0.169 ms median (p95 0.144 -> 0.231; final-run drift 0.7%) and the `flicker` case from 0.112 ms to 0.133 ms (p95 0.276 -> 0.342); the flicker drift is high in both runs (about -67%), so read the flicker delta as noise-level. The motion result is the matcher's extra work (LKStep, confidence, vector median, joint-bilateral upsample), not a regression to a prior feature.
- **Debug views (compile-time).** HC Shutter's `Debug View` combo and its drawing code are compiled out unless `HC_MOTION_DEBUG=1` is defined (a compile-time debug-output gate), so the normal path and benchmarks pay zero. When enabled it offers Motion Vectors (anti-aliased 16 px arrow lattice over the scene), Flow Field (hue = direction, brightness = compressed speed), Motion Confidence (red/yellow/green heat), Warp Check (backward-warped previous luma with residual tint), Motion Split (2x2: arrows, warp, field, confidence) and Coarse Field (the 1/64 field). All views except Coarse Field use the filtered flow; Coarse Field reads the 1/64 search result. Arrow direction is forward (-backward flow).
- **UI.** Flicker controls move into their own open `Lamp Flicker` category, leaving `Shutter` for the motion controls and the existing collapsed `Shutter - Advanced` and `Debug`; four categories total, no new runtime controls. No preset uniform values change.
- **Verification.** A new `[shutter]` harness section pins the structure (levels, POINT/LINEAR samplers, 1x1 stamp, RGBA16F flow, 13 passes, 12 compute entry points, UI categories, debug-define compile, SDR/HDR10/HLG compiles) and mirrors the numeric pieces in Python: ZMSAD additive invariance, the vector median's no-axis-mixing property and center fallback, flat pass-through (refine and the coarse temporal seed), the stamp's next-frame/pause/2^20-wrap arithmetic, the LKStep inverse-compositional step on a pixel-center grid with the hardware texel mapping, correct half-phase shift sign and a warm start (worst 0.014 L1 texel = 0.11 full-resolution px from zero flow, 0.007 texel = 0.05 px warm; the old integer stage was 4 px), the 7x7 L4 search recovering +192/-128 px, contrast-gated confidence bounds, the joint-bilateral upsample following the matching luma side (equal-luma bilinear, edge clamp and no-weight fallback), and odd-size downsample block centering. Runtime compile verified in the SponzaUnity ReShade log. `tex2DgatherR` was considered for the LKStep window but left as plain `tex2Dlod`: its 2x2 quad order could not be verified without GPU readback and it saves instructions, not fetch bandwidth.

## 2026-12-14 - HC Shutter

A new optional effect separates shutter and lamp exposure from HC Digital Sensor. The technique is disabled on load; place it after the lens effects and before HC Auto Exposure and HC Digital Sensor.

- **Motion blur and rolling-shutter skew.** A three-level block matcher in the new `HC_Motion.fxh` (1/16 coarse 5x5 search, 1/8 and 1/4 refinement, 5-tap median, quarter-res flow) estimates one-frame screen motion from the previous frame's luma. `Shutter Angle` (default 180 degrees) sets the exposure fraction for motion blur; `Readout Time` (default 16.7 ms) sets the top-down row scan for rolling-shutter skew, so the same flow supplies both. History uses one RGBA16F quarter-res texture (~1 MiB at 1080p) with a 16-bit frame stamp; the vector field feeds spatial sampling of the current frame, not temporal accumulation, and debug view 1 draws it. `Max Blur` caps the combined offset in percent of frame height and `Motion Taps` controls samples along the path (default 8). The motion compute passes early-out when motion is inactive.
- **AC/PWM flicker banding.** `Flicker Depth` (default 0, inert), `Flicker Mode` (Mains/PWM), `Flicker Frequency`, `Exposure Time`, `Readout Time` and `PWM Duty` now live here rather than in HC Digital Sensor. The lamp modulation is integrated in scene-linear light per floored sensor row: mains uses one rectified term with exact whole-period cancellation (8.33 ms cancels 120 Hz), and PWM uses the exact mean-normalised pulse overlap (no harmonic truncation, duty clamped away from 0, 100% on-time leaves gain at 1).
- Presets that used the old HC Digital Sensor flicker controls should enable HC Shutter and set `Flicker Depth` there; the Digital Sensor's debug views and sensor path are unchanged.
- **EFCS shading.** `EFCS Shading` (default 0) adds an optional top-to-bottom exposure ramp from an electronic front curtain at short exposures and wide apertures, using HC Camera Link's f-number.
- `Amount` (default 1) is the master mix and returns the untouched frame at 0. The effect is 11 passes / 12 entry points (10 compute, 1 pixel, PostProcessVS), adds no textures from disk, and compiles on the SDR, HDR10 and HLG tiers.

## 2026-12-14 - HC Mastering: grade fixes

Corrections to the grade, from a review of the effect. Defaults are unchanged and the identity stays byte-identical; presets that used the affected controls render differently, which is the point of the fixes:

- The Color Mixer now runs before the tone stage and gamut compression, and above-1.0 highlights are peak-normalised so the hue is shifted as one colour and compensation is not undone; the redundant outer clamp is gone.
- HDR Highlights: the positive lift uses `abs(1 - L)`, so an Oklab lightness above 1.0 (over 100 nits) lifts instead of darkening.
- Show Bake samples the middle-gray slice of the cube (domain-encoded 0.18) instead of z = 0.5.
- ICtCp: the grade scales linear light to the absolute BT.2100 PQ range (100/10000) around HC_Color's PQ transform and uses local absolute anchors (18% gray I = 0.347967, white = 0.508078, cmax 0.277863), with working lightness rescaled by the white anchor so the highlight mask reaches white; 18% gray now sits at I = 0.348, not 0.816.
- Split toning zones taper to zero at mid gray, so grey gets neither tint.
- Gamut compression tests the display gamut - sRGB on SDR/scRGB, Rec.2020 on HDR10/HLG - so legal wide-gamut colour is no longer pulled in; the Oklab chroma bisection stays.
- Tint is a CIE 1960 UCS duv shift perpendicular to the Planckian locus (span 0.021); Tint = 0 is still exact.
- Bleach bypass is a log-space S-curve about 0.18 used as a luminance ratio, hue-preserving (replaces the flat x1.25).
- Dither is masked per channel (`step(1e-9, graded)`) so true black stays black on PQ/HLG.
- The Color Mixer tooltips are condensed to two sentences and the Show Bake tooltip says middle-gray slice.

## 2026-12-14 - HC Scopes: accuracy and cost fixes

The Scopes effect lost its per-pixel sample counter: the sample count is now computed from the frame size and stride, removing the serialized `1x1` atomic every sample used to hit. Threads map to the strided grid with `tid * stride` (ReShade FX pass dispatch must be literal, so it cannot shrink with a uniform stride), the stride is clamped to keep at least 256 wave columns on narrow windows, and the histogram accumulates in 3 KB of groupshared memory and flushes only non-empty bins once per group. On an scRGB buffer the linear values are sRGB-encoded before binning and the vectorscope transform, so the parade rows and chroma angles are correct in HDR. The vectorscope now maps Cb/Cr at +/-0.6 (filmcraft-scopes' span) so the 100% target boxes, blue included, sit inside the panel instead of on its edges; traces are 4-tap bilinear instead of nearest-neighbour fetches; every graticule line and target box is one pixel wide via `fwidth`; the wave parade normalises by the fraction of a column's samples so ultrawide frames do not brighten; and the histogram draws a dim fill with a bright one-pixel top edge per channel so overlapping bars stay readable. V-Log IRE below 7.3 stays purple, the zebra phase scrolls with the timer, and the unused `ReShadeUI.fxh` include and the add-on's `HC Scopes` window plus its 512x256 display texture are gone (the add-on is on the backburner).

## 2026-12-14 - HC Mastering: Color Mixer

The grade gains a Color Mixer in its own collapsed `Color Mixer` category: eight clickable color boxes (Reds, Oranges, Yellows, Greens, Aquas, Blues, Purples, Magentas). Each box sets the target color for its hue range: the picked hue moves that range there, its saturation scales the range (0.5 is neutral, 2x at 1) and its lightness brightens or darkens it (0.5 is neutral). The target is interpolated between the two neighboring boxes by the pixel's hue, so colors blend between ranges, and gray is untouched. Each default is the band's own hue at half saturation, so the defaults are neutral and the grade stays byte-identical. It runs on the display-encoded sRGB the vectorscope and histogram measure, inside the grading table, so HC Scopes placed after Mastering shows the mixed result. On an HDR buffer only the SDR-white base is shifted and the excess above 1.0 is kept.

## 2026-12-14 - HC Scopes

A new monitoring overlay: display-referred RGB wave parade, Cb/Cr vectorscope with Rec.709/Rec.2020 75%/100% target boxes and the 123-degree skin-tone line, a 3x256 RGB histogram, and optional Sobel focus peaking. It reads the final display frame for the parade, vectorscope and histogram. EL Zone and V-Log IRE false color read a scene tap that HC Auto Exposure publishes (place Auto Exposure before the scopes; if the tap is stale the two modes fall back to ARRI IRE). Place it last, after HC Mastering. Controls: `Show Scope` (Off/Wave Parade/Vectorscope/Histogram), `Target Space`, `Trace Intensity`, `Show Peaking` plus its threshold and color, `Scope Corner`, `Scope Scale`, `Background Opacity`, and (Advanced) `Sample Quality` and `Show Graticule`. The technique is disabled by default and annotated `enabled_in_screenshot = 0`, so screenshots stay clean. It costs about 1.0 MiB of R32U storage at any resolution, plus a 0.28 MiB scene tap written by HC Auto Exposure.

False color offers ARRI IRE (display luma bands, the monitor palette - not ARRI's LogC-code spec), EL Zone (the 15 stop colours relative to 18% gray, read from the scene tap) and V-Log IRE (a simulated V-Log scale on the scene tap, not a decode of V-Log footage). `Show Zebra` with `Zebra Threshold` paints diagonal strips on the peak display channel, and `Desqueeze` widens the scope HUD for an anamorphically squeezed source (the picture is not desqueezed). HC Digital Sensor's Debug View no longer carries its own False Color and Zebra entries: those now live in HC Scopes on the final frame, and Fixed Pattern moved to Debug View index 4 (a preset that stored 4, 5 or 6 now shows Fixed Pattern). The histogram bars now normalise to the largest bin (with 3 percent headroom) from a 1x1 HistPeak compute pass, instead of a fixed fraction of the sample count that flattened every peak above about a thirty-second of the frame; the pass list is now six entry points.

## 2026-12-14 - opt-in lens and sensor physics

Seven effects gained opt-in physical models from the improvement notes. Every new control defaults to 0 / off, so
nothing already saved changes unless you enable one.

### Check this first

**All new controls are off at their defaults.** The tooltips carry the anchors the formulas came from and mark
where a curve is an estimate because the research found no measured data.

### New controls

- HC Depth of Field: `Petzval Curvature` (field curvature in diopters per focal length), `Astigmatism`
  (sagittal/tangential disc warp), `Coma` (radial marginal-ring shift), `Diffraction Floor` (Airy floor from
  f-number and sensor pitch; 1 is physical and also softens in-focus detail), `EFCS Truncation` (d_s/(2 v_c t_exp);
  the anchored 7 mm, 6 m/s, 1/4000 s gives 2.33, cutting one side of out-of-focus highlights).
- HC Lens Filters: `VND Field` + `Glass Index` (off-axis extended-Jones transmittance of the variable ND),
  `Aperture Projection` for the graduated ND (the edge sharpens as you stop down), and the Edge list gains
  `Very Hard` and `Reverse`.
- HC Digital Sensor: `Enable Spatial CFA` (spatial RGGB photosite mosaic and Malvar-He-Cutler 5x5 demosaic) and
  `Enable Four-Spot OLPF` (4-tap birefringent split at half a photosite). The spatial path uses a 20x20
  groupshared tile; X-Trans and Quad-Bayer are deferred.
- HC Lens Coating: `Thin Film` (Airy MgF2 reflectance with the off-axis shift; on-axis minimum 550 nm, about
  472 nm at 45 degrees).
- HC Lens Vignette: `Microlens CRA` and `CRA Mismatch` (chief-ray-angle corner shading; the mismatch curve is an
  estimate).
- HC Lens Distortion: `Decenter X` and `Decenter Y` (Brown-Conrady P1/P2 tangential decentering).
- HC Chromatic Aberration: `Coma` (in-focus corner coma, five radially biased taps).

### Not in this round

Focus breathing, cylindrical axial astigmatism, the complex pupil phase/caustic path, thin-film bounce tinting and
dirty-pupil ghosts (all need the shared pupil/state contract and are the next step), the EL Zone scopes and
pre-look taps (those wait on the new monitoring shaders), and the remaining sensor items (PDAF striping, RTS,
thermal dark current, X-Trans/Quad-Bayer). The per-shader notes keep them with their formulas.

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
- **AgX** was fed linear sRGB through the AgX Rec.2020 inset matrix; it now crosses primaries first, so saturated
  colour matches the reference AgX. The Tint control no longer adds or removes about 0.2 EV.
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
- **AgX treats neon and skies differently.** The inset is now the measured AgX matrix rather than a symmetric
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
| HC Mastering | `AgX` inset | a near-symmetric 20 % compression toward D65 | **the measured AgX inset** | its blue column weights green (0.10144) above red (0.04825), which is what takes a saturated blue toward cyan-white instead of letting the Abney shift pull it to magenta. Neon and sky highlights are the visible difference |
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
| HC Digital Sensor | `Clip Knee` on five bodies | ARRI, C300, Venice, RED and FX3 all at 0.55, the softest setting in the table | **derived from each body's headroom** | the knee is now `0.15 + 0.05 x stops of highlight above metered grey`, anchored on ARRI's +8/-4 (8 stops) and the VX1000's verified harsh clip (2). The C300 moves furthest, 0.55 to 0.275: it shared the knee of a body that keeps eight stops above grey while being documented as clipping faster than any other here. Venice and FX3 go to 0.35, RED 0.40, Panasonic 0.35. The other nine do not move |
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
