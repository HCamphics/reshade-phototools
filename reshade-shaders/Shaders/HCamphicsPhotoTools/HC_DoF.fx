/*==============================================================================

    HC Depth of Field
    Scatter-as-gather depth of field through the aperture shared with the bloom.

    Author:  HCamphics
    Repo:    https://github.com/HCamphics/reshade-phototools
    License: CC BY-NC 4.0 - see LICENSE in the repository root.

    Every pixel gathers over a disc whose radius is its own circle of confusion, so there are no holes
    to fill and each tap can apply its own depth test. The pupil shape, its apodization and the
    cat's-eye clip come from HC_Aperture.fxh and are evaluated per tap, so the clip can rotate with the
    pixel's field angle - which a single baked kernel cannot do.

    Pipeline, 14 passes with DOF_MIP3=1 (13 without), half resolution unless DOF_FULLRES=1

        DoFFocus      one      autofocus: measures a window, smooths and holds the plane
        DoFCoC        full     depth -> signed near and far CoC, in pixels
        DoFColor     half     fuses 2x2 CoC downsampling, tile stats and optional importance
        DoFScatterPrep half    compacts HDR highlight scatter sources and strips them from the gather
        DoFMip       quarter   bilateral second colour level for wide discs, signed CoC in alpha
        DoFMip3      eighth    far-only third colour level for very wide discs (DOF_MIP3=0 removes it)
        DoFCoCSmall   half     small max on the CoC, which stabilizes thin geometry
        DoFDilatePrep eighth   per-tile near max from the 5x5 small CoC
        DoFDilateV    eighth   exact Euclidean tile near reach / importance and final bounds
        DoFGather     half     the gather, into separate far and near layers with coverage
        DoFVariance   quarter  per-layer luma variance, for the variance-aware denoise tolerance
        DoFMedianDenoise half  fused 9-tap median/Hampel and edge-aware 3x3 denoise
        DoFScatter    half     additive HDR scatter quads (far, optional near)
        DoFComposite  full     upsample, sub-pixel bridge, additive composite, focus helper

    Depth is ReShade::GetLinearizedDepth divided by RESHADE_DEPTH_LINEARIZATION_FAR_PLANE, so set that
    define to the scene's far plane or the focus distance is off by that factor.
==============================================================================*/

#include "ReShade.fxh"
#include "HC_Aperture.fxh"
#include "HC_Denoise.fxh"
#include "HC_Lens.fxh"
#include "HC_Camera.fxh"
#include "HC_Color.fxh"

// Half resolution by default: the gather is the whole cost of this effect. Define DOF_FULLRES=1 in
// the effect's preprocessor definitions for a full-resolution gather at roughly four times the work.
// Like FTB_QUALITY this has to be a define, because it changes buffer sizes and dispatch counts.
#ifndef DOF_FULLRES
    #define DOF_FULLRES 0
#endif

#if DOF_FULLRES
    #define GATHER_DIV 1
#else
    #define GATHER_DIV 2
#endif

#define GATHER_W  ((BUFFER_WIDTH  + GATHER_DIV - 1) / GATHER_DIV)
#define GATHER_H  ((BUFFER_HEIGHT + GATHER_DIV - 1) / GATHER_DIV)
#define RCP_GATHER_W (1.0 / (float)GATHER_W)
#define RCP_GATHER_H (1.0 / (float)GATHER_H)

// Variance grid: a quarter of the frame whatever the gather division is, so one texel covers 2x2 gather
// texels at half resolution and 4x4 at full. It only ever carries a tolerance scale, which is smooth.
#define VAR_W ((BUFFER_WIDTH  + 3) / 4)
#define VAR_H ((BUFFER_HEIGHT + 3) / 4)

// Dilated-CoC grid. The near CoC is reduced to gather resolution, max-filtered, and stored at one eighth
// of the frame: a cell is 8 px, the window is sized from the blur cap below, and reading the result
// bilinearly gives a continuous ramp rather than a stepped one.
#define TILE_STEP (8 / GATHER_DIV)          // gather texels in one DIL cell
#define DIL_W     ((BUFFER_WIDTH  + 7) / 8)
#define DIL_H     ((BUFFER_HEIGHT + 7) / 8)
// The sensor size and the mm-to-pixel scale live in HC_Lens.fxh.
// Wide-blur dense sampling is opt-in: at extreme CoC the 96-tap base curve leaves visible angular
// gaps, while the 4x wide-radius path removes them at a large performance cost. Off by default so
// normal presets keep the cheaper budget; define DOF_WIDE_TAPS=1 in the effect's preprocessor
// definitions to enable the high-quality wide path (MAX_TAPS 384).
#ifndef DOF_WIDE_TAPS
    #define DOF_WIDE_TAPS 0
#endif
// Highlight-priority quality: 1 (default) adds a dilated tile importance map so bright/high-contrast
// bokeh sources get up to 2x taps and smooth far tiles give taps up; 0 keeps the old fixed budget.
// Measured 1080p SponzaUnity bokeh 1.134 -> 0.928 ms with cleaner highlights; bridge2 is neutral.
#ifndef DOF_HIGHLIGHT_QUALITY
    #define DOF_HIGHLIGHT_QUALITY 1
#endif
#ifndef DOF_NEAR_SCATTER
    #define DOF_NEAR_SCATTER 0
#endif
#define MAX_SCATTERS 4096
#if DOF_WIDE_TAPS
    #define MAX_TAPS 384
#elif DOF_HIGHLIGHT_QUALITY
    #define MAX_TAPS 192
#else
    #define MAX_TAPS 96
#endif
// The second colour level: a quarter-res hierarchy is selected per 8x8 tile once its bound reaches this radius
// (gather texels). It is already an average of four, so the spiral can run a shorter budget there without the
// shimmer growing. Engage where the tap reduction starts (12 gather px); below that the level only costs a fetch
// and a branch, which regressed the default 18/10 px case.
#define DOF_MIP_MIN_PX  12.0
#define DOF_MIP3_MIN_PX 24.0
// Phase 10: eighth-res TexColor3 for very wide far discs. The path is compile-time gated so
// DOF_MIP3=0 keeps the Phase 9 half/quarter path fully operational (the default is set below).
#ifndef DOF_MIP3
    #define DOF_MIP3 1
#endif
// Backlog 15: farOnly analytic vesica bounding-ellipse warp + conservative early reject.
#ifndef DOF_VESICA
    #define DOF_VESICA 0
#endif
#define MIP_W           ((GATHER_W + 1) / 2)
#define MIP_H           ((GATHER_H + 1) / 2)
#define MIP3_W          ((MIP_W + 1) / 2)
#define MIP3_H          ((MIP_H + 1) / 2)

// Soft clamp on the prefiltered color, in linear luminance. Only matters for an HDR source: on a
// tonemapped LDR back buffer nothing exceeds 1.0 and this never fires.
#ifndef HIGHLIGHT_CLAMP
    #define HIGHLIGHT_CLAMP 64.0
#endif

// The Taps slider is the runtime control. Define DOF_TAPS to pin the base value at compile time instead;
// the gather loop still scales with radius and anamorphic stretch per pixel and stays [loop], so this
// adds a permutation without unrolling the gather.
#ifdef DOF_TAPS
    #define TAP_COUNT ((int)DOF_TAPS)
#else
    #define TAP_COUNT ((int)clamp((float)Quality, 4.0, (float)MAX_TAPS))
#endif

/*==============================================================================
    UI uniforms
==============================================================================*/



// Focus comes first: focus helper, then the mode and its measurement window.
uniform bool FocusHelper <
    ui_category = "Depth of Field";
    ui_label = "Focus Helper";
    ui_tooltip = "Whites out what is in focus so the focus distance can be set by eye. Final image only.";
> = false;

#include "HC_AutoFocus.fxh"








// The focal length, the aperture and the pupil shape are published by HC_CameraLink.fx and read through
// HC_Camera.fxh, so they are not declared here. The CoC law below asks the link for them.

uniform float MaxBlurFar <
    ui_type = "drag"; ui_min = 0.0; ui_max = 64.0; ui_step = 0.5;
    ui_category = "Depth of Field";
    ui_label = "Max Blur Far";
    ui_tooltip = "Largest background blur, in pixels. Keeps the background from smearing.";
> = 18.0;

uniform float MaxBlurNear <
    ui_type = "drag"; ui_min = 0.0; ui_max = 64.0; ui_step = 0.5;
    ui_category = "Depth of Field";
    ui_label = "Max Blur Near";
    ui_tooltip = "Largest foreground blur, in pixels. Usually kept lower than the background.";
> = 10.0;

uniform float HaloSpread <
    ui_type = "drag"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01;
    ui_category = "Depth of Field";
    ui_label = "Halo Spread";
    ui_tooltip = "How far a foreground highlight's halo reaches, as a multiple of its own blur. 0 removes it; 1 is physical; other values are artistic.";
> = 1.0;

uniform int Quality <
    ui_type = "drag"; ui_min = 8; ui_max = 96; ui_step = 8;
    ui_category = "Depth of Field";
    ui_label = "Taps";
    ui_tooltip = "Base taps per pixel; blur radius and stretch scale it, and bright bokeh can double it. Define DOF_WIDE_TAPS=1 for 4x density (384 max). Higher is smoother and slower.";
> = 48;

uniform float Denoise <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Depth of Field";
    ui_label = "Denoise";
    ui_tooltip = "Edge-aware clean-up of the gathered layers. 0 is the raw gather.";
> = 0.7;








uniform float HighlightBoost <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Bokeh";
    ui_label = "Highlight Boost";
    ui_tooltip = "Artistic. Pushes near-clipped highlights higher, so a lamp the game clipped still makes rays and blades. Invents light.";
> = 0.25;

uniform float Anamorphic <
    ui_type = "drag"; ui_min = 0.25; ui_max = 4.0; ui_step = 0.01;
    ui_category = "Bokeh";
    ui_label = "Anamorphic Stretch";
    ui_tooltip = "Stretches the blur vertically, like an anamorphic lens. 1 is off. Ignored with a named HC Camera Link lens; active on the manual lens row.";
> = 1.0;

// Anamorphic is a property of the glass, so with a lens selected HC Camera Link publishes it and the slider
// above is what a Manual lens uses instead. Manual bundles the manual lens, so a fresh install keeps the slider:
// this is a follow, not a takeover. Longitudinal CA is owned entirely by HC_ChromaticAberration.
#define HCLensAnamorphic() ((HCCam_Mode() == HC_CAM_MODE_PRESET) ? HCCam_Anamorphic() : Anamorphic)

uniform float SphericalAberration <
    ui_type = "drag"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Bokeh";
    ui_label = "Spherical Aberration";
    ui_tooltip = "Bright rim on a blurred background disc and a softer foreground, as an under-corrected lens does; negative reverses it. 0 is neutral.";
> = 0.15;

// Secondary controls stay out of the default panel until the photographer asks for the optics or pipeline.
uniform float DenoiseVariance <
    ui_type = "drag"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.01;
    ui_category = "Depth of Field - Advanced";
    ui_category_closed = true;
    ui_label = "Denoise Variance Guide";
    ui_tooltip = "Lets the cleanup follow local noise, so grain goes and detail stays. 0 uses a fixed tolerance.";
> = 0.0;
uniform int LinearBlend <
    ui_type = "combo";
    ui_items = "Off\0On (sRGB buffer)\0";
    ui_category = "Depth of Field - Advanced";
    ui_category_closed = true;
    ui_label = "Blend In Linear Light";
    ui_tooltip = "Averages in linear light rather than display values, which an sRGB frame needs. HDR buffers blend linearly whatever this says.";
> = 1;
uniform float Petzval <
    ui_type = "drag"; ui_min = -100.0; ui_max = 100.0; ui_step = 0.5;
    ui_category = "Depth of Field - Advanced";
    ui_category_closed = true;
    ui_label = "Petzval Curvature";
    ui_tooltip = "Adds field curvature in diopters per focal length, bending focus toward the corners; positive pulls corner focus closer. 0 is flat.";
> = 0.0;
uniform float Astigmatism <
    ui_type = "drag"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Depth of Field - Advanced";
    ui_category_closed = true;
    ui_label = "Astigmatism";
    ui_tooltip = "Warps corner bokeh into sagittal or tangential ovals; positive stretches tangential, negative radial. 0 is round.";
> = 0.0;
uniform float Coma <
    ui_type = "drag"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Depth of Field - Advanced";
    ui_category_closed = true;
    ui_label = "Coma";
    ui_tooltip = "Shifts outer rings of the blur disc radially in the field, trailing corner highlights into comet tails; positive outward. 0 is off.";
> = 0.0;
uniform float Diffraction <
    ui_type = "drag"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01;
    ui_category = "Depth of Field - Advanced";
    ui_category_closed = true;
    ui_label = "Diffraction Floor";
    ui_tooltip = "Airy blur floor in pixels from f-number and sensor pitch; 1 is physical and higher softens in-focus detail too. 0 is off.";
> = 0.0;
uniform float EFCS <
    ui_type = "drag"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.01;
    ui_category = "Depth of Field - Advanced";
    ui_category_closed = true;
    ui_label = "EFCS Truncation";
    ui_tooltip = "Electronic-first-curtain bokeh cut; value is d_s/(2 v_c t_exp): 7 mm, 6 m/s, 1/4000 s gives 2.33. 0 is off.";
> = 0.0;

uniform int DebugView <
    ui_type = "combo";
    ui_items = "Final\0Circle of Confusion\0Dilated CoC\0Aperture at Pixel\0Near Field\0Far Field\0Color Buffer\0Foreground Coverage\0";
    ui_category = "Debug";
    ui_category_closed = true;
    ui_label = "Debug View";
    ui_tooltip = "Leave at Final. Check Circle of Confusion first, after setting the depth buffer options.";
> = 0;

// Declared last so the Debug section sits at the bottom of the panel, not the top.
#include "HC_Debug.fxh"

/*==============================================================================
    Resources
==============================================================================*/


texture TexColor { Width = GATHER_W;     Height = GATHER_H;     Format = RGBA16F; };
texture TexColorSub { Width = GATHER_W; Height = GATHER_H; Format = RGBA16F; };
// Quarter-res colour for large defocus: built by DoFMip, read only by the gather on tiles whose CoC bound asks
// for it. The signed CoC stays in alpha, so one fetch still carries colour and classification together.
texture TexColor2 { Width = MIP_W; Height = MIP_H; Format = RGBA16F; };
#if DOF_MIP3
// Eighth-res bilateral colour level for far-only tiles at >= 24 gather px; RGBA16F, 0.25 MiB
// at 1080p (0.99 MiB at 4K). Built strictly from TexColor2, never directly from TexColorSub.
texture TexColor3 { Width = MIP3_W; Height = MIP3_H; Format = RGBA16F; };
#endif
texture TexCoC  { Width = BUFFER_WIDTH; Height = BUFFER_HEIGHT; Format = R16F; };
texture TexCoCHalf  { Width = GATHER_W; Height = GATHER_H; Format = RG16F; };   // max near, max far

// The color carries its own defocus in alpha, as a signed CoC: positive behind the focus plane, negative in front,
// magnitude the dominant one of the pair. A gather tap then costs one fetch instead of two, and because the alpha is
// averaged with the color it describes the same footprint the color came from - the half-resolution color and the
// full-resolution CoC used to disagree about that, which is the staircase along a silhouette.
// r = the 5x5 max that sets how far a halo reaches, g = a 3x3 max that decides ownership. The wide one is what
// keeps a one-pixel silhouette's own blur from being divided away; the narrow one is what stops a background
// pixel a few px outside an edge from claiming to be foreground.
texture TexCoCSmall { Width = GATHER_W; Height = GATHER_H; Format = RG16F; };
// DoFColor stages initial tile stats here (r initial near, g max far, b contrast, a packed minFar/nearSolid);
// DoFDilateV overwrites it with final r = dilated near CoC, g = max near, b = max far, a = contrast.
// Bilinear on r so a halo fades between cells; bounds and contrast are read with a POINT sampler, because
// interpolating a max (or the contrast gate) gives a number that belongs to neither tile.
// Reused layout: initial cells hold (tileNear, tileFar, contrast, packedMinFar); after
// DoFDilateV the final texel is (nearDilated, tileNear, tileFar, contrast).
texture TexDilate  { Width = DIL_W;    Height = DIL_H;    Format = RGBA16F; };
// Final per-tile stats after DoFDilatePrep adds the sCoCSmall 5x5 fade: r = max near, g = max far,
// b = luminance contrast, a = packed minFar/nearSolid (Phase 10 mip3 gate + Phase 11 occlusion).
// Read by H/V and the gather instead of recomputing from sColor/sCoCSmall.
texture TexTileStats { Width = DIL_W;  Height = DIL_H;    Format = RGBA16F; };
// Phase 5 H-pass intermediate: r = S_H near max, g = V_H reach margin, b = I_H importance,
// a = importance reach margin. RGBA16F at DIL size is +0.25 MiB at 1080p (0.99 MiB at 4K).
#if DOF_HIGHLIGHT_QUALITY
// Per-tile importance written by DoFColor, then its source-reached footprint max from DoFDilateV.
texture TexTileImportance { Width = DIL_W; Height = DIL_H; Format = R16F; };
texture TexImportance     { Width = DIL_W; Height = DIL_H; Format = R16F; };
#endif
// Per-gather-texel guides: r = signed CoC used by denoise/upsample, g = raw far split-sample luma
// variance, b = raw near split-sample luma variance, a = spare. RGBA16F adds +2.97 MiB at 1080p
// (+11.87 MiB at 4K) versus the Phase 11 R16F, the two-layer storage cost re-derived from the source.
texture TexGatherCoC { Width = GATHER_W; Height = GATHER_H; Format = RGBA16F; };
// Phase 6 compacted scatter: fixed 4096-slot list, full-precision positions and a 1x1 atomic
// counter. List alpha is signed CoC; positions are RG32F so quad centres never snap in FP16.
texture2D TexScatterCount { Width = 1; Height = 1; Format = R32U; };
texture TexScatterList { Width = MAX_SCATTERS; Height = 1; Format = RGBA16F; };
texture TexScatterPos { Width = MAX_SCATTERS; Height = 1; Format = RGBA32F; };
texture TexScatter { Width = GATHER_W; Height = GATHER_H; Format = RGBA16F; };
texture TexScatterMask { Width = GATHER_W; Height = GATHER_H; Format = R16F; };
#if DOF_NEAR_SCATTER
texture TexScatterNear { Width = GATHER_W; Height = GATHER_H; Format = RGBA16F; };
#endif
// Phase 9: the median-filtered intermediate pair is gone; DoFMedianDenoise writes the denoised
// layers directly through a 12x12 groupshared halo, saving 7.91 MiB at 1080p.
// Pooling lets ReShade alias the raw pair with another effect's identically-described transient. The saving is exact
// and small - 8.3 MB at 1080p, because 960x540 RGBA16F is 4.15 MB apiece - and the risk is silent aliasing if
// another pooled effect holds one live at the same moment. Off by default; turn it on with DOF_POOLED=1 and
// measure it with _dev/tools/probe_stats.py before and after, not the Statistics tab.
#ifndef DOF_POOLED
    #define DOF_POOLED 0
#endif

#if DOF_POOLED
texture TexFar  < pooled = true; > { Width = GATHER_W; Height = GATHER_H; Format = RGBA16F; };
texture TexNear < pooled = true; > { Width = GATHER_W; Height = GATHER_H; Format = RGBA16F; };
#else
texture TexFar  { Width = GATHER_W;     Height = GATHER_H;     Format = RGBA16F; };
texture TexNear { Width = GATHER_W;     Height = GATHER_H;     Format = RGBA16F; };
#endif

// Quarter frame: a texel covers 2x2 gather texels, so one value serves the whole 3x3 the denoise reads.
texture TexVariance { Width = VAR_W; Height = VAR_H; Format = RG16F; };


// Denoised layers, written by DoFMedianDenoise_CS. Pooled with the raw pair above for the same reason.
#if DOF_POOLED
texture TexFarS  < pooled = true; > { Width = GATHER_W; Height = GATHER_H; Format = RGBA16F; };
texture TexNearS < pooled = true; > { Width = GATHER_W; Height = GATHER_H; Format = RGBA16F; };
#else
texture TexFarS  { Width = GATHER_W;    Height = GATHER_H;     Format = RGBA16F; };
texture TexNearS { Width = GATHER_W;    Height = GATHER_H;     Format = RGBA16F; };
#endif

sampler sColorSub { Texture = TexColorSub; AddressU = CLAMP; AddressV = CLAMP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };
sampler sColorSubPoint { Texture = TexColorSub; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };
sampler sColor { Texture = TexColor; AddressU = CLAMP; AddressV = CLAMP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };
sampler sColor2 { Texture = TexColor2; AddressU = CLAMP; AddressV = CLAMP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };
sampler sColor2Point { Texture = TexColor2; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };
#if DOF_MIP3
sampler sColor3 { Texture = TexColor3; AddressU = CLAMP; AddressV = CLAMP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };
sampler sColor3Point { Texture = TexColor3; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };
#endif
// Bilinear on purpose: one fetch brings back the color and the signed CoC averaged over the same 2x2, so a tap's
// classification always describes the footprint its color came from. The full-resolution CoC below carries no
// color to stay paired with, so that one is point-sampled.
sampler sCoC  { Texture = TexCoC;  AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };
sampler sCoCHalf  { Texture = TexCoCHalf;  AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT;  MinFilter = POINT;  MipFilter = POINT; };
sampler sCoCSmall { Texture = TexCoCSmall; AddressU = CLAMP; AddressV = CLAMP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };
sampler sDilate  { Texture = TexDilate;  AddressU = CLAMP; AddressV = CLAMP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };
sampler sDilateTile { Texture = TexDilate; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };
sampler sTileStats { Texture = TexTileStats; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };
#if DOF_HIGHLIGHT_QUALITY
sampler sTileImportance { Texture = TexTileImportance; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT;  MinFilter = POINT;  MipFilter = POINT; };
sampler sImportance     { Texture = TexImportance;     AddressU = CLAMP; AddressV = CLAMP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };
#endif
sampler sGatherCoC { Texture = TexGatherCoC; AddressU = CLAMP; AddressV = CLAMP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };
sampler sScatterList { Texture = TexScatterList; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };
sampler sScatterPos { Texture = TexScatterPos; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };
sampler2D<uint> sScatterCount { Texture = TexScatterCount; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };
sampler sScatterMask { Texture = TexScatterMask; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };
sampler sScatter { Texture = TexScatter; AddressU = CLAMP; AddressV = CLAMP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };
#if DOF_NEAR_SCATTER
sampler sScatterNear { Texture = TexScatterNear; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };
#endif
sampler sFar  { Texture = TexFar;  AddressU = CLAMP; AddressV = CLAMP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };
sampler sNear { Texture = TexNear; AddressU = CLAMP; AddressV = CLAMP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };
sampler sVariance { Texture = TexVariance; AddressU = CLAMP; AddressV = CLAMP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };
sampler sFarS  { Texture = TexFarS;  AddressU = CLAMP; AddressV = CLAMP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };
sampler sNearS { Texture = TexNearS; AddressU = CLAMP; AddressV = CLAMP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };

storage2D stColor { Texture = TexColor; };
storage2D stColorSub { Texture = TexColorSub; };
storage2D stColor2 { Texture = TexColor2; };
#if DOF_MIP3
storage2D stColor3 { Texture = TexColor3; };
#endif
storage2D stCoC  { Texture = TexCoC; };
storage2D stCoCHalf  { Texture = TexCoCHalf; };
storage2D stCoCSmall { Texture = TexCoCSmall; };
storage2D stDilate  { Texture = TexDilate; };
storage2D stTileStats { Texture = TexTileStats; };
#if DOF_HIGHLIGHT_QUALITY
storage2D stTileImportance { Texture = TexTileImportance; };
storage2D stImportance     { Texture = TexImportance; };
#endif
storage2D stGatherCoC { Texture = TexGatherCoC; };
storage2D stScatterList { Texture = TexScatterList; };
storage2D stScatterPos { Texture = TexScatterPos; };
storage2D<uint> stScatterCount { Texture = TexScatterCount; };
storage2D stScatterMask { Texture = TexScatterMask; };
storage2D stHC_DoFState { Texture = HC_DoFState; };
storage2D stFar  { Texture = TexFar; };
storage2D stNear { Texture = TexNear; };
storage2D stVariance { Texture = TexVariance; };
storage2D stFarS  { Texture = TexFarS; };
storage2D stNearS { Texture = TexNearS; };

// Reads go through samplers, writes through the storage objects. Reading a texture back through its own UAV in a
// pass that also writes it is undefined behavior in D3D11 - the SRV is bound alongside the UAV - which is the
// same trap the bloom's state textures document.

/*==============================================================================
    Helpers
==============================================================================*/



// The CoC law is in HC_Lens.fxh; the lens it needs comes from the link.
// Returns (near radius, far radius) in pixels; only one is non-zero.
float2 CoCPixels(float2 uv)
{
    float S1 = FocusPlane();
    float k  = LensCoCSlopeK(S1, HCCam_FocalMm(), HCCam_FNumber());
    float signed_px = LensSignedCoCPixels(LinearDepth(uv), k, S1);

    // Field curvature: shift the focus plane's diopter by the corner-weighted term; the autofocus plane
    // itself is left untouched.
    if (Petzval != 0.0)
    {
        float2 field = FieldMm(uv);
        float  q     = dot(field, field) / max(CornerMm() * CornerMm(), 1e-6);
        float  dD    = Petzval * q / max(HCCam_FocalMm(), 1.0);
        signed_px -= k * S1 * dD;
    }

    // Diffraction floor: quadrature on the signed magnitude, with the sign ramped over the
    // diffraction width. A hard sign at zero jumped by 2*sigma across focus and woke the near
    // side on exact-focus pixels; this keeps the signed CoC continuous through zero.
    if (Diffraction != 0.0)
    {
        float pitch = max(HCCam_PitchUm(), 1e-3);
        float sigma = Diffraction * 0.42 * 0.55 * max(HCCam_FNumber(), 1.0) / pitch;
        float mag   = abs(signed_px);
        float fl    = sqrt(mag * mag + sigma * sigma);
        float side  = clamp(signed_px / max(sigma, 1e-4), -1.0, 1.0);
        signed_px = side * fl;
    }

    return float2(min(max( signed_px, 0.0), MaxBlurNear),
                  min(max(-signed_px, 0.0), MaxBlurFar));
}

float2 CoCFromSigned(float s)
{
    return float2(max(-s, 0.0), max(s, 0.0));
}

// Anchor a 2x2 reduction on the signed-CoC medoid so a bilinear cancellation across a near/far
// boundary cannot collapse the anchor to zero.
float2 MedoidCoc4(float2 c0, float2 c1, float2 c2, float2 c3)
{
    float s0 = c0.y - c0.x, s1 = c1.y - c1.x, s2 = c2.y - c2.x, s3 = c3.y - c3.x;
    float cost0 = abs(s1 - s0) + abs(s2 - s0) + abs(s3 - s0);
    float cost1 = abs(s1 - s0) + abs(s2 - s1) + abs(s3 - s1);
    float cost2 = abs(s2 - s0) + abs(s2 - s1) + abs(s3 - s2);
    float cost3 = abs(s3 - s0) + abs(s3 - s1) + abs(s3 - s2);
    float2 best = c0;
    float bc = cost0;
    if (cost1 < bc) { bc = cost1; best = c1; }
    if (cost2 < bc) { bc = cost2; best = c2; }
    if (cost3 < bc) { best = c3; }
    return best;
}

// EFCS exposure ramp across the pupil. Anchors: d_s 7 mm, v_c 6 m/s, 1/4000 s -> 2.33.
float EfcsPupilWeight(float pupilY, float defocusSign, float fNumber, float efcsStrength)
{
    return saturate(1.0 + defocusSign * pupilY * (efcsStrength / max(fNumber, 0.7)));
}

// The pupil as this pixel sees it now lives in HC_Aperture.fxh (CatEyeAtField), because the vignette
// needs the same clip and the two must not drift - in particular the angle's unit, which is degrees.

/*==============================================================================
    Passes
==============================================================================*/


// What the back buffer holds, per ReShade: 0 unknown, 1 sRGB-encoded, 2 scRGB (already linear), 3 HDR10 (PQ code
// values). The gather mixes light, so a PQ frame has to be decoded before it and re-encoded after, and an scRGB
// frame must not be touched at either end. LinearBlend is the users choice on an SDR buffer and mandatory on a PQ
// one - blending PQ code values would be averaging a logarithm of light. The transfer itself is in HC_Color.fxh.
bool BlendInLinear()
{
    return HC_BUFFER_PQ || HC_BUFFER_HLG || (BUFFER_COLOR_SPACE == 2) || LinearBlend != 0;
}

float3 ToBlendSpace(float3 c)
{
    return BlendInLinear() ? HCColor_BufferToLinear(c) : max(c, 0.0);
}

float3 FromBlendSpace(float3 c)
{
    return BlendInLinear() ? HCColor_LinearToBuffer(c) : max(c, 0.0);
}

// Every read of the back buffer goes through here, so the blend happens in the space the switch selects
// and nothing can quietly bypass it.
float3 SampleSharp(float2 uv)
{
    return ToBlendSpace(tex2Dlod(ReShade::BackBuffer, float4(uv, 0.0, 0.0)).rgb);
}

// Nothing to blur: both radius caps at zero is how a preset turns this off without disabling the technique. The
// focus pass still runs - it drives the autofocus, which the readouts and the AE handshake depend on.
bool DofActive()
{
    return MaxBlurFar > 0.0 || MaxBlurNear > 0.0;
}

// Linked highlight compression: linear below the knee, then a rational shoulder that approaches H.
// With the default H=64 and knee=32, linear 64 maps to 48; the old hard clamp mapped it to 64.
float DoFHighlightScale(float luma)
{
    const float H = max(HIGHLIGHT_CLAMP, 1.0);
    const float knee = 0.5 * H;
    if (luma <= knee)
        return 1.0;
    const float over = luma - knee;
    const float shoulder = knee + over / (1.0 + over / max(H - knee, 1e-6));
    return shoulder / max(luma, 1e-6);
}

// Cross-group log-luma lookup for tile gradients: only called for the 1-cell halo outside an
// 8x8 DoFColor group, where groupshared data does not exist. It uses the same blend-space color
// and highlight shoulder as the gather approximation, at a single fetch.
float DoFLpApproxGather(int2 g)
{
    const float2 guv = (float2(g) + 0.5) * float2(RCP_GATHER_W, RCP_GATHER_H);
    float3 sc = SampleSharp(guv);
    const float l = max(sc.r, max(sc.g, sc.b));
    sc *= DoFHighlightScale(l);
    return log2(1.0 + max(dot(sc, HC_LUMA), 0.0));
}

groupshared float4 gsDoFTile[64];
groupshared float  gsDoFMinFar[64];
groupshared float  gsDoFMinNear[64];
groupshared float  gsDoFLp[64];
#if DOF_HIGHLIGHT_QUALITY
groupshared float  gsDoFLpPad[100];
#endif

[shader("compute")]
void DoFColor_CS(uint3 tid : SV_DispatchThreadID)
{
    if (!DofActive())
        return;

    const int2 txy = int2(tid.xy);
    const bool valid = (tid.x < GATHER_W && tid.y < GATHER_H);
    float3 c = 0.0;
    float dom = 0.0;
    float nearCoc = 0.0;
    float maxNear = 0.0;
    float maxFar = 0.0;
    if (valid)
    {
        float2 uv  = (float2(txy) + 0.5) * float2(RCP_GATHER_W, RCP_GATHER_H);
#if DOF_FULLRES
        // At full resolution the gather texel is the screen pixel; four identical fetches are waste.
        const float2 coc0 = CoCFromSigned(tex2Dlod(sCoC, float4(uv, 0.0, 0.0)).r);
        c = SampleSharp(uv);
        maxNear = coc0.x;
        maxFar = coc0.y;
        dom = (coc0.y >= coc0.x) ? coc0.y : -coc0.x;
        nearCoc = coc0.x;
#else
        float2 tex = float2(BUFFER_RCP_WIDTH, BUFFER_RCP_HEIGHT) * (float)(GATHER_DIV - 1) * 0.5;
        // The four full-resolution texels under this gather texel are only averaged together when they
        // agree on defocus. A plain box that straddles a silhouette mixes two depths, which puts background
        // color inside a foreground edge and vice versa - one of the ways a rim of the wrong color appears
        // along every blurred boundary.
        const float2 t0 = uv - tex;
        const float2 t1 = uv + tex * float2( 1.0, -1.0);
        const float2 t2 = uv + tex * float2(-1.0,  1.0);
        const float2 t3 = uv + tex;
        float2 c0 = CoCFromSigned(tex2Dlod(sCoC, float4(t0, 0.0, 0.0)).r);
        float2 c1 = CoCFromSigned(tex2Dlod(sCoC, float4(t1, 0.0, 0.0)).r);
        float2 c2 = CoCFromSigned(tex2Dlod(sCoC, float4(t2, 0.0, 0.0)).r);
        float2 c3 = CoCFromSigned(tex2Dlod(sCoC, float4(t3, 0.0, 0.0)).r);

        // Anchor the 2x2 reduction on the CoC medoid so one outlier corner cannot reject the majority.
        const float2 coc0 = MedoidCoc4(c0, c1, c2, c3);

        float2 cocSum = 0.0;
        float  wsum   = 0.0;
        [unroll]
        for (int i = 0; i < 4; ++i)
        {
            float2 t   = (i == 0) ? t0 : ((i == 1) ? t1 : ((i == 2) ? t2 : t3));
            float2 coc = (i == 0) ? c0 : ((i == 1) ? c1 : ((i == 2) ? c2 : c3));
            bool   sameSign = ((coc.x > 0.0) == (coc0.x > 0.0)) && ((coc.y > 0.0) == (coc0.y > 0.0));
            float  d   = max(abs(coc.x - coc0.x), abs(coc.y - coc0.y));
            float  w   = sameSign ? exp2(-d * d * 0.45) : 0.0;
            c      += SampleSharp(t) * w;
            cocSum += coc * w;
            wsum   += w;
            maxNear = max(maxNear, coc.x);
            maxFar  = max(maxFar,  coc.y);
        }
        c      /= wsum;
        cocSum /= wsum;

        // Signed and dominant: the sign says which side of focus the texel is on and the magnitude how far,
        // which is all the gather needs from it.
        dom = (cocSum.y >= cocSum.x) ? cocSum.y : -cocSum.x;
        nearCoc = max(cocSum.x, 0.0);
#endif
        float luma = max(c.r, max(c.g, c.b));
        c *= DoFHighlightScale(luma);
        tex2Dstore(stColor,  txy, float4(c, dom));
        tex2Dstore(stCoCHalf,  txy, float4(maxNear, maxFar, 0.0, 0.0));
    }

    // Initial tile stats, fused into this pass with stColor and stCoCHalf (4 UAVs with HQ). The 8x8
    // threadgroup covers TILE_STEP x TILE_STEP eighth-res cells: 2x2 at TILE_STEP=4, 1x1 at 8.
    const int lx = txy.x & 7;
    const int ly = txy.y & 7;
    const float lum = dot(c.rgb, HC_LUMA);
    const float nearInit = max(maxNear, -dom);
    const float farInit  = max(dom, 0.0);
    gsDoFTile[ly * 8 + lx] = valid ? float4(nearInit, farInit, lum, 1.0)
                                   : float4(0.0, 0.0, 0.0, 0.0);
    gsDoFMinFar[ly * 8 + lx] = valid ? max(dom, 0.0) : 0.0;
    gsDoFMinNear[ly * 8 + lx] = valid ? nearCoc : 0.0;
#if DOF_HIGHLIGHT_QUALITY
    gsDoFLp[ly * 8 + lx] = valid ? log2(1.0 + max(lum, 0.0)) : 0.0;
#endif
    barrier();

#if DOF_HIGHLIGHT_QUALITY
    const int2 groupOrigin = txy - int2(lx, ly);
    const int lid = ly * 8 + lx;
    [loop]
    for (int i = lid; i < 100; i += 64)
    {
        const int pxx = i % 10;
        const int pyy = i / 10;
        const int2 gPad = groupOrigin + int2(pxx - 1, pyy - 1);
        float val = 0.0;
        if (gPad.x >= 0 && gPad.x < GATHER_W && gPad.y >= 0 && gPad.y < GATHER_H)
        {
            const int2 lgp = gPad - groupOrigin;
            val = (lgp.x >= 0 && lgp.x < 8 && lgp.y >= 0 && lgp.y < 8)
                ? gsDoFLp[lgp.y * 8 + lgp.x]
                : DoFLpApproxGather(gPad);
        }
        gsDoFLpPad[i] = val;
    }
    barrier();
#endif

    if (valid && (lx % TILE_STEP == 0) && (ly % TILE_STEP == 0))
    {
#if !DOF_HIGHLIGHT_QUALITY
        const int2 groupOrigin = txy - int2(lx, ly);
#endif
        const int2 tileBase = txy;
        const int2 tileCoord = tileBase / TILE_STEP;
        if (tileCoord.x < DIL_W && tileCoord.y < DIL_H)
        {
            float tileNear = 0.0;
            float tileFar  = 0.0;
            float tileMinFar = 1e9;
            float tileMinNear = 1e9;
            float lumMin   = 1e9;
            float lumMax   = 0.0;
            float lumSum   = 0.0;
#if DOF_HIGHLIGHT_QUALITY
            float lpMax    = 0.0;
            float lpSum    = 0.0;
            float maxGrad  = 0.0;
#endif
            [unroll]
            for (int ty = 0; ty < TILE_STEP; ++ty)
            {
                [unroll]
                for (int tx = 0; tx < TILE_STEP; ++tx)
                {
                    // Clamp like the old tile-stats block did, so partial edge tiles duplicate their edge
                    // texel instead of dropping it; the clamped texel is always in this group.
                    const int2 g = clamp(tileBase + int2(tx, ty), int2(0, 0), int2(GATHER_W - 1, GATHER_H - 1));
                    const int2 local = clamp(g - groupOrigin, int2(0, 0), int2(7, 7));
                    const float4 v = gsDoFTile[local.y * 8 + local.x];
                    tileNear = max(tileNear, v.x);
                    tileFar  = max(tileFar, v.y);
                    tileMinFar = min(tileMinFar, gsDoFMinFar[local.y * 8 + local.x]);
                    tileMinNear = min(tileMinNear, gsDoFMinNear[local.y * 8 + local.x]);
                    lumMin   = min(lumMin, v.z);
                    lumMax   = max(lumMax, v.z);
                    lumSum  += v.z;
#if DOF_HIGHLIGHT_QUALITY
                    const float lp = gsDoFLp[local.y * 8 + local.x];
                    lpMax = max(lpMax, lp);
                    lpSum += lp;

                    // Central log-luma gradient over the full gather neighbourhood. Neighbors in
                    // the 8x8 group use the fused groupshared values; the one-cell halo outside the
                    // group is approximated from the same blend-space + highlight-shoulder colour,
                    // so only frame borders fall back to a half-step one-sided difference.
                    const int2 gRawC = tileBase + int2(tx, ty);
                    const int2 lC = gRawC - groupOrigin;
                    const int pc = (lC.y + 1) * 10 + (lC.x + 1);
                    const float lpC = gsDoFLpPad[pc];
                    const bool hasL = gRawC.x > 0;
                    const bool hasR = gRawC.x < GATHER_W - 1;
                    const bool hasU = gRawC.y > 0;
                    const bool hasD = gRawC.y < GATHER_H - 1;
                    const float lpL = hasL ? gsDoFLpPad[pc - 1] : lpC;
                    const float lpR = hasR ? gsDoFLpPad[pc + 1] : lpC;
                    const float lpU = hasU ? gsDoFLpPad[pc - 10] : lpC;
                    const float lpD = hasD ? gsDoFLpPad[pc + 10] : lpC;
                    float gradX = 0.0;
                    float gradY = 0.0;
                    if (hasL && hasR)
                        gradX = (lpR - lpL) * 0.5;
                    else if (hasR)
                        gradX = (lpR - lpC) * 0.5;
                    else if (hasL)
                        gradX = (lpC - lpL) * 0.5;
                    if (hasU && hasD)
                        gradY = (lpD - lpU) * 0.5;
                    else if (hasD)
                        gradY = (lpD - lpC) * 0.5;
                    else if (hasU)
                        gradY = (lpC - lpU) * 0.5;
                    maxGrad = max(maxGrad, max(abs(gradX), abs(gradY)));
#endif
                }
            }
            const float lumMean = lumSum / (float)(TILE_STEP * TILE_STEP);
            const float contrast = (lumMax - lumMin) / max(lumMean, 0.02);
            const bool nearSolid = tileMinNear > 1.5;
            const float packedMinFar = nearSolid ? -(tileMinFar + 1.0) : (tileMinFar + 1.0);
#if DOF_HIGHLIGHT_QUALITY
            const float lpMean = lpSum / (float)(TILE_STEP * TILE_STEP);
            const float lpExcess = saturate((lpMax - lpMean) / 1.5);
            const float cocDisc = (tileFar > 1.5) ? saturate((tileFar - tileMinFar) / 8.0) : 0.0;
            const float importance = 1.2 * maxGrad + 1.5 * lpExcess + 0.5 * cocDisc;
            tex2Dstore(stTileImportance, tileCoord, float4(importance, 0.0, 0.0, 0.0));
#endif
            tex2Dstore(stDilate, tileCoord, float4(tileNear, tileFar, contrast, packedMinFar));
        }
    }
}

[shader("compute")]
void DoFScatterPrep_CS(uint3 tid : SV_DispatchThreadID)
{
    if (!DofActive())
        return;
    if (tid.x >= GATHER_W || tid.y >= GATHER_H)
        return;

    const int2 g = int2(tid.xy);
    const float2 rcp = float2(RCP_GATHER_W, RCP_GATHER_H);
    const float2 uv = (float2(g) + 0.5) * rcp;
    const float4 c = tex2Dlod(sColor, float4(uv, 0.0, 0.0));
    const float lm = max(c.r, max(c.g, c.b));
    const float dom = c.a;

    // One metric on both sides: half-res maxRGB, never maxRGB against full-res luma.
    // A flat pure-blue/red surface then has no contrast and can never false-fire.
    float nb4 = 0.0;
    float nb8 = 0.0;
    [unroll]
    for (int dy = -1; dy <= 1; ++dy)
    {
        [unroll]
        for (int dx = -1; dx <= 1; ++dx)
        {
            if (dx != 0 || dy != 0)
            {
                int2 q = clamp(g + int2(dx, dy), int2(0, 0), int2(GATHER_W - 1, GATHER_H - 1));
                float4 nc = tex2Dlod(sColor, float4((float2(q) + 0.5) * rcp, 0.0, 0.0));
                float nm = max(nc.r, max(nc.g, nc.b));
                nb8 = max(nb8, nm);
                if (dx == 0 || dy == 0)
                    nb4 = max(nb4, nm);
            }
        }
    }

    const float smoothHi = smoothstep(1.5, 3.0, lm);
    const bool localMax = lm >= nb8;
    const bool contrast = lm > max(nb4 * 1.75, 1.5);
#if DOF_NEAR_SCATTER
    const bool signOk = (dom > 6.0) || (dom < -6.0);
#else
    const bool signOk = dom > 6.0;
#endif

    float3 scatterC = 0.0;
    if (smoothHi > 0.0 && localMax && contrast && signOk)
    {
        const float excess = max(lm - 1.0, 0.0);
        const float3 cand = c.rgb * (excess / max(lm, 1e-4)) * smoothHi;
        if (max(cand.r, max(cand.g, cand.b)) > 1e-5)
        {
            uint slot = atomicAdd(stScatterCount, int2(0, 0), 1u);
            if (slot < (uint)MAX_SCATTERS)
            {
                tex2Dstore(stScatterList, int2((int)slot, 0), float4(cand, dom));
                tex2Dstore(stScatterPos, int2((int)slot, 0), float4(uv, LinearDepth(uv), 0.0));
                scatterC = cand;
            }
            // Overflow: scatterC stays 0, TexColorSub keeps the excess and scatMask stays 0.
        }
    }
    tex2Dstore(stColorSub, g, float4(c.rgb - scatterC, dom));
    tex2Dstore(stScatterMask, g, float4(max(scatterC.r, max(scatterC.g, scatterC.b)) > 1e-5 ? 1.0 : 0.0,
                                       0.0, 0.0, 0.0));
}

// Quarter-res colour level for wide discs. The 2x2 reduction uses the same CoC-agreement weight as DoFColor, so a
// bright texel beside a defocused neighbour keeps its energy (bilateral 0.977 vs box 0.600), and alpha remains the
// signed dominant CoC. The gather chooses this level per 8x8 tile from the dilate bounds, never per pixel, so the
// handover cannot draw a contour across a defocus ramp.
[shader("compute")]
void DoFMip_CS(uint3 tid : SV_DispatchThreadID)
{
    // No tile can ask for the level when both caps are below its threshold; skip the whole dispatch payload.
    if (!DofActive() || max(MaxBlurFar, MaxBlurNear) < DOF_MIP_MIN_PX * (float)GATHER_DIV)
        return;
    if (tid.x >= MIP_W || tid.y >= MIP_H)
        return;

    float2 rcp = float2(RCP_GATHER_W, RCP_GATHER_H);
    const int2 hi = int2(GATHER_W - 1, GATHER_H - 1);
    // The quarter-res texel centre in normalised UV maps back to this source coordinate; pick the 2x2 window
    // whose centre is nearest it. This is exact on odd gather dimensions too (the old tid*2 mapping drifted one
    // gather texel on interior texels when GATHER_W was odd).
    float2 uv = (float2(tid.xy) + 0.5) * float2(1.0 / (float)MIP_W, 1.0 / (float)MIP_H);
    const float2 src = uv * float2((float)GATHER_W, (float)GATHER_H);
    const int2 base = clamp(int2(floor(src - 0.5)), int2(0, 0), max(hi - 1, int2(0, 0)));
    const int2 p00 = clamp(base + int2(0, 0), int2(0, 0), hi);
    const int2 p10 = clamp(base + int2(1, 0), int2(0, 0), hi);
    const int2 p01 = clamp(base + int2(0, 1), int2(0, 0), hi);
    const int2 p11 = clamp(base + int2(1, 1), int2(0, 0), hi);
    const float4 t00 = tex2Dlod(sColorSubPoint, float4((float2(p00) + 0.5) * rcp, 0.0, 0.0));
    const float4 t10 = tex2Dlod(sColorSubPoint, float4((float2(p10) + 0.5) * rcp, 0.0, 0.0));
    const float4 t01 = tex2Dlod(sColorSubPoint, float4((float2(p01) + 0.5) * rcp, 0.0, 0.0));
    const float4 t11 = tex2Dlod(sColorSubPoint, float4((float2(p11) + 0.5) * rcp, 0.0, 0.0));
    const float2 c00 = CoCFromSigned(t00.a);
    const float2 c10 = CoCFromSigned(t10.a);
    const float2 c01 = CoCFromSigned(t01.a);
    const float2 c11 = CoCFromSigned(t11.a);
    const float2 coc0 = MedoidCoc4(c00, c10, c01, c11);

    float3 c = 0.0;
    float2 cocSum = 0.0;
    float  wsum = 0.0;
    [unroll]
    for (int i = 0; i < 4; ++i)
    {
        const float4 t = (i == 0) ? t00 : ((i == 1) ? t10 : ((i == 2) ? t01 : t11));
        const float2 coc = (i == 0) ? c00 : ((i == 1) ? c10 : ((i == 2) ? c01 : c11));
        const bool sameSign = ((coc.x > 0.0) == (coc0.x > 0.0)) && ((coc.y > 0.0) == (coc0.y > 0.0));
        const float d = max(abs(coc.x - coc0.x), abs(coc.y - coc0.y));
        const float w = sameSign ? exp2(-d * d * 0.45) : 0.0;
        c      += t.rgb * w;
        cocSum += coc * w;
        wsum   += w;
    }
    // The medoid is one of the four texels, so its own weight is always non-zero; keep the
    // guard only for degenerate NaN input.
    if (wsum > 1e-5)
    {
        c      /= wsum;
        cocSum /= wsum;
    }
    else
    {
        c      = t00.rgb;
        cocSum = c00;
    }
    const float dom = (cocSum.y >= cocSum.x) ? cocSum.y : -cocSum.x;
    tex2Dstore(stColor2, int2(tid.xy), float4(c, dom));
}

#if DOF_MIP3
// Eighth-res bilateral level, built strictly from the quarter-res TexColor2 so specular bokeh
// stays isolated in DoFScatter. Only needs to run when a cap can reach the 24-gather-px gate.
[shader("compute")]
void DoFMip3_CS(uint3 tid : SV_DispatchThreadID)
{
    if (!DofActive() || max(MaxBlurFar, MaxBlurNear) < DOF_MIP3_MIN_PX * (float)GATHER_DIV)
        return;
    if (tid.x >= MIP3_W || tid.y >= MIP3_H)
        return;

    const float2 rcp = float2(1.0 / (float)MIP_W, 1.0 / (float)MIP_H);
    const int2 hi = int2(MIP_W - 1, MIP_H - 1);
    const float2 uv = (float2(tid.xy) + 0.5) * float2(1.0 / (float)MIP3_W, 1.0 / (float)MIP3_H);
    const float2 src = uv * float2((float)MIP_W, (float)MIP_H);
    const int2 base = clamp(int2(floor(src - 0.5)), int2(0, 0), max(hi - 1, int2(0, 0)));
    const int2 p00 = clamp(base + int2(0, 0), int2(0, 0), hi);
    const int2 p10 = clamp(base + int2(1, 0), int2(0, 0), hi);
    const int2 p01 = clamp(base + int2(0, 1), int2(0, 0), hi);
    const int2 p11 = clamp(base + int2(1, 1), int2(0, 0), hi);
    const float4 t00 = tex2Dlod(sColor2Point, float4((float2(p00) + 0.5) * rcp, 0.0, 0.0));
    const float4 t10 = tex2Dlod(sColor2Point, float4((float2(p10) + 0.5) * rcp, 0.0, 0.0));
    const float4 t01 = tex2Dlod(sColor2Point, float4((float2(p01) + 0.5) * rcp, 0.0, 0.0));
    const float4 t11 = tex2Dlod(sColor2Point, float4((float2(p11) + 0.5) * rcp, 0.0, 0.0));
    const float2 c00 = CoCFromSigned(t00.a);
    const float2 c10 = CoCFromSigned(t10.a);
    const float2 c01 = CoCFromSigned(t01.a);
    const float2 c11 = CoCFromSigned(t11.a);
    const float2 coc0 = MedoidCoc4(c00, c10, c01, c11);

    float3 c = 0.0;
    float2 cocSum = 0.0;
    float  wsum = 0.0;
    [unroll]
    for (int i = 0; i < 4; ++i)
    {
        const float4 t = (i == 0) ? t00 : ((i == 1) ? t10 : ((i == 2) ? t01 : t11));
        const float2 coc = (i == 0) ? c00 : ((i == 1) ? c10 : ((i == 2) ? c01 : c11));
        const bool sameSign = ((coc.x > 0.0) == (coc0.x > 0.0)) && ((coc.y > 0.0) == (coc0.y > 0.0));
        const float d = max(abs(coc.x - coc0.x), abs(coc.y - coc0.y));
        const float w = sameSign ? exp2(-d * d * 0.45) : 0.0;
        c      += t.rgb * w;
        cocSum += coc * w;
        wsum   += w;
    }
    if (wsum > 1e-5)
    {
        c      /= wsum;
        cocSum /= wsum;
    }
    else
    {
        c      = t00.rgb;
        cocSum = c00;
    }
    const float dom = (cocSum.y >= cocSum.x) ? cocSum.y : -cocSum.x;
    tex2Dstore(stColor3, int2(tid.xy), float4(c, dom));
}
#endif

[shader("compute")]
void DoFCoC_CS(uint3 tid : SV_DispatchThreadID)
{
    // Carry the focus plane forward before DoFFocus_CS can read the texel it would otherwise write.
    const bool active = DofActive();
    if (tid.x == 0 && tid.y == 0)
    {
        AutoFocusCarryForward();
        // Clear the compacted-scatter counter even when the blur caps are off, so no stale quads draw.
        tex2Dstore(stScatterCount, int2(0, 0), 0u);
    }

    if (tid.x == 0 && tid.y == 0)
    {
        tex2Dstore(stHC_DoFState, int2(0, 0),
            float4(max(FocusPlane(), 1e-3),
                   active ? 0.0 : -1.0,
                   active ? Petzval : 0.0,
                   (float)(HC_FRAMECOUNT & HC_DOF_STAMP_MASK)));
    }

    if (!active)
        return;

    if (tid.x >= BUFFER_WIDTH || tid.y >= BUFFER_HEIGHT)
        return;

    float2 uv = (float2(tid.xy) + 0.5) * float2(BUFFER_RCP_WIDTH, BUFFER_RCP_HEIGHT);
    float2 coc = CoCPixels(uv);

    // One signed R16F channel carries near/far (positive behind focus, negative in front), saving half the
    // full-resolution CoC bandwidth and 3.96 MiB at 1080p.
    tex2Dstore(stCoC, int2(tid.xy), float4(coc.y - coc.x, 0.0, 0.0, 1.0));
}

// CoC at gather resolution: the max of the 2x2 full-resolution texels each covers, so a silhouette's
// defocus survives the reduction instead of being averaged away.

// A small max on the CoC, which is what the blend decision reads. Depth is one sample per pixel, so a
// thin feature - the edge of a leaf - alternates between its own depth and the background behind it,
// and its CoC alternates with it. The composite then decides sharp on one pixel and blurred on the next
// along the same silhouette, which is the jaggedness: it never shows in the near layer alone, because
// that layer has no sharp reference beside it. Taking the max over 4 px makes a thin feature inherit
// the blur around it, which is also what it physically does - its own blur spreads over its edge.
[shader("compute")]
void DoFCoCSmall_CS(uint3 tid : SV_DispatchThreadID)
{
    if (!DofActive())
        return;

    if (tid.x >= GATHER_W || tid.y >= GATHER_H)
        return;

    int2   p   = int2(tid.xy);
    int2   hi  = int2(GATHER_W - 1, GATHER_H - 1);
    float2 rcp = float2(RCP_GATHER_W, RCP_GATHER_H);

    float2 c0 = (float2(p) + 0.5) * rcp;
    float2 o0 = tex2Dlod(sCoCHalf, float4(c0, 0.0, 0.0)).rg;   // this texel: max near, max far

    float m   = o0.x;
    float own = o0.x;
    [unroll]
    for (int dy = -2; dy <= 2; ++dy)
    {
        [unroll]
        for (int dx = -2; dx <= 2; ++dx)
        {
            if (dx != 0 || dy != 0)
            {
                float2 t = (float2(clamp(p + int2(dx, dy), int2(0, 0), hi)) + 0.5) * rcp;
                float  v = tex2Dlod(sCoCHalf, float4(t, 0.0, 0.0)).r;
                m = max(m, v);
                if (abs(dx) <= 1 && abs(dy) <= 1)
                    own = max(own, v);
            }
        }
    }

    // Only where there is background behind the pixel. The max is what keeps a one-pixel silhouette's own blur from
    // being divided away, but on a continuous foreground it lifts the CoC into a plateau five texels wide with a
    // step at the edge of the window - a hard contour drawn through the middle of the near ramp. Testing the far
    // bound tells the two apart: a silhouette over background has one, a solid foreground does not. Faded, not
    // switched, because a receding surface crosses the threshold somewhere and the switch draws a line there.
    float nearOut = lerp(o0.x, m, saturate(o0.y * 2.0));

    tex2Dstore(stCoCSmall, p, float4(nearOut, own, 0.0, 0.0));
}

// Phase 8 fused colour/CoC/tile stats. DoFColor writes initial per-DIL-cell stats into
// TexDilate with four UAVs under HQ (stColor, stCoCHalf, stDilate, stTileImportance); the 8x8 threadgroup spans 2x2
// eighth-res cells at half-res (TILE_STEP=4) or 1x1 at full resolution (TILE_STEP=8).
// DoFDilatePrep then adds the 5x5 sCoCSmall fade to tileNearMax once per tile, and writes
// final bounds to TexTileStats so DoFDilateV no longer recomputes colour/luma statistics.
// Importance is written directly by DoFColor under DOF_HIGHLIGHT_QUALITY.
[shader("compute")]
void DoFDilatePrep_CS(uint3 tid : SV_DispatchThreadID)
{
    if (!DofActive())
        return;
    if (tid.x >= DIL_W || tid.y >= DIL_H)
        return;

    const int2 p = int2(tid.xy);
    const float4 init = tex2Dlod(sDilateTile, float4((float2(p) + 0.5) * float2(1.0 / (float)DIL_W,
                                                               1.0 / (float)DIL_H), 0.0, 0.0));
    const int2 baseG = p * TILE_STEP;
    float tileNear = init.r;
    [loop]
    for (int ty = 0; ty < TILE_STEP; ++ty)
    {
        [loop]
        for (int tx = 0; tx < TILE_STEP; ++tx)
        {
            const int2 g = clamp(baseG + int2(tx, ty), int2(0, 0), int2(GATHER_W - 1, GATHER_H - 1));
            const float2 guv = (float2(g) + 0.5) * float2(RCP_GATHER_W, RCP_GATHER_H);
            tileNear = max(tileNear, tex2Dlod(sCoCSmall, float4(guv, 0.0, 0.0)).r);
        }
    }
    tex2Dstore(stTileStats, p, float4(tileNear, init.g, init.b, init.a));
}

// Phase 5 V sweep and final tile publication. V >= 0 is the exact Euclidean reach test; S is the
// conservative square-window max (the row's reach is gated by the vertical margin before it
// contributes). Near dilation and importance are folded into this one sweep;
// DOF_HIGHLIGHT_QUALITY=0 compiles out the importance channels entirely.
[shader("compute")]
void DoFDilateV_CS(uint3 tid : SV_DispatchThreadID)
{
    if (!DofActive())
        return;
    if (tid.x >= DIL_W || tid.y >= DIL_H)
        return;

    const int2 p = int2(tid.xy);
    const int2 hi = int2(DIL_W - 1, DIL_H - 1);
    const float2 rcp = float2(1.0 / (float)DIL_W, 1.0 / (float)DIL_H);
    const float hs = max(HaloSpread, 1.0);
    const int radNear = clamp((int)ceil(MaxBlurNear * hs * 0.125) + 1, 1, 17);
    const int radImp  = clamp((int)ceil(max(MaxBlurFar, MaxBlurNear * hs) * 0.125) + 1, 1, 17);
    const int radMax  = max(radNear, radImp);

    float nearDil = 0.0;
#if DOF_HIGHLIGHT_QUALITY
    float impOut = 0.0;
#endif
    // Exact Euclidean per-source reach, evaluated directly in 2D. The separable S/V pair
    // maximized S and V across different source cells, so a large corner tile outside the disk
    // could poison nearDil/importance once a small nearby tile made the row's V valid.
    [loop]
    for (int dy = -radMax; dy <= radMax; ++dy)
    {
        [loop]
        for (int dx = -radMax; dx <= radMax; ++dx)
        {
            const int ax = abs(dx);
            const int ay = abs(dy);
            if ((ax <= radNear && ay <= radNear)
#if DOF_HIGHLIGHT_QUALITY
                || (ax <= radImp && ay <= radImp)
#endif
                )
            {
                const int2 q = clamp(p + int2(dx, dy), int2(0, 0), hi);
                const float2 quv = (float2(q) + 0.5) * rcp;
                const float4 st = tex2Dlod(sTileStats, float4(quv, 0.0, 0.0));
                const float d2 = 64.0 * (float)(ax * ax + ay * ay);
                if (ax <= radNear && ay <= radNear)
                {
                    const float r = max(st.r, 0.0);
                    if (r > 1e-6)
                    {
                        const float rpad = r * hs + 16.0;
                        if (rpad * rpad >= d2)
                            nearDil = max(nearDil, r);
                    }
                }
#if DOF_HIGHLIGHT_QUALITY
                if (ax <= radImp && ay <= radImp)
                {
                    const float imp = tex2Dlod(sTileImportance, float4(quv, 0.0, 0.0)).r;
                    if (imp > 1e-6)
                    {
                        const float reach = max(st.g, st.r * hs);
                        if (reach * reach >= d2)
                            impOut = max(impOut, imp);
                    }
                }
#endif
            }
        }
    }

    const float4 stats = tex2Dlod(sTileStats, float4((float2(p) + 0.5) * rcp, 0.0, 0.0));
    tex2Dstore(stDilate, p, float4(nearDil, stats.r, stats.g, stats.b));
#if DOF_HIGHLIGHT_QUALITY
    tex2Dstore(stImportance, p, float4(impOut, 0.0, 0.0, 0.0));
#endif
}

// One tap's planning and classification for the single channel-uniform gather loop.
// The fetch, pupil/aberration evaluation and occlusion test live here; the loop only accumulates layers.

struct GatherTapPlan
{
    float3 sc;
    float  weight;
    float  areaW;
    float  occl;
    float  sgn;
    float  inNear;
    float  coc;
    float  valid;
};

// One aperture weight for a tap, shared by the sharp-background early path and the normal path.
float GatherApertureWeight(float2 d0, float t, float rr, float rcpR, float sgn,
                           float pupilScale, float fNumRaw, float saStrength,
                           PupilPrecomp pupilPre, ApertureState pupil)
{
    float ap = PupilShapeGatherPre(d0 * sqrt(t) * pupilScale * sgn, pupilPre, pupil);
    if (EFCS != 0.0)
        ap *= EfcsPupilWeight(d0.y * sqrt(t), sgn, fNumRaw, EFCS);
    if (SphericalAberration != 0.0)
    {
        float rNorm2 = saturate(rr * rcpR);
        rNorm2 *= rNorm2;
        float k = clamp(SphericalAberration, -1.0, 1.0) * saStrength * ((sgn > 0.0) ? 1.0 : -1.0);
        ap *= max(0.0, 1.0 + k * (2.0 * rNorm2 - 1.0));
    }
    return ap;
}

float2 GatherTapUV(float2 uv, float2 d0, float t, float rr, float anam, float radiusPx,
                   float qField, float2 e_r, float2 e_t, float astig, float coma, float astigSgn)
{
    float2 off = d0 * float2(1.0, anam) * rr;
    if (astig != 0.0 && qField > 0.0)
    {
        float s = 0.6931 * qField * astig * astigSgn;
        off = e_r * (dot(off, e_r) * exp(-s)) + e_t * (dot(off, e_t) * exp(s));
    }
    if (coma != 0.0)
        off -= coma * sqrt(qField) * t * radiusPx * e_r;
    return saturate(uv + off * float2(RCP_GATHER_W, RCP_GATHER_H));
}

float4 GatherTapColor(float2 suv, int mipLevel)
{
    // Point sampling is deliberate: the alpha channel packs signed CoC, so a bilinear fetch
    // straddling a blurred and a sharp texel would shrink the CoC into an intermediate value,
    // inflate areaW and mix the two colors. Each tap must classify exactly one texel.
    [branch]
    if (mipLevel >= 1)
    {
#if DOF_MIP3
        if (mipLevel >= 2)
            return tex2Dlod(sColor3Point, float4(suv, 0.0, 0.0));
#endif
        return tex2Dlod(sColor2Point, float4(suv, 0.0, 0.0));
    }
    return tex2Dlod(sColorSubPoint, float4(suv, 0.0, 0.0));
}

GatherTapPlan PlanGatherTapCore(float2 uv, float2 d0, float t, float rr,
                                float anam, float radiusPx, float rcpR,
                                float nearRMax, float nearReach, float pupilScale,
                                float fNumRaw, float saStrength,
                                PupilPrecomp pupilPre, ApertureState pupil,
                                float qField, float2 e_r, float2 e_t,
                                float astig, float coma, float astigSgn, int mipLevel, bool farOnly,
                                float2 suv, float4 tapC)
{
    GatherTapPlan p;
    p.sc = 0.0;
    p.weight = 0.0;
    p.areaW = 0.0;
    p.occl = 0.0;
    p.sgn = 0.0;
    p.inNear = 0.0;
    p.coc = 0.0;
    p.valid = 0.0;

    // Analytic far-only vesica bounding ellipse: draw the tap uniformly over the ellipse
    // inscribed in the cat's-eye intersection, then recompute the pupil radial coordinate,
    // fraction and unit direction from the warped point. The constant Jacobian cancels between
    // all normalized weight ratios. Mixed/near tiles keep the exact shared pupil field path.
#if DOF_VESICA
    const float2 p0 = d0 * sqrt(t);
    float2 pWarp = p0 * astigSgn;
    if (farOnly && astigSgn > 0.0 && pupilPre.hasCat)
    {
        const float catU = length(pupilPre.catOff);
        if (catU > 1e-5)
        {
            const float2 catDir = pupilPre.catOff / catU;
            const float2 catPerp = float2(-catDir.y, catDir.x);
            pWarp = 0.5 * pupilPre.catOff
                  + catDir * (dot(p0, catDir) * (1.0 - 0.5 * catU))
                  + catPerp * (dot(p0, catPerp) * sqrt(max(1.0 - 0.25 * catU * catU, 0.0)));
            const float pLen = length(pWarp);
            d0 = (pLen > 1e-6) ? (pWarp / pLen) : d0;
            t = saturate(pLen * pLen);
            rr = pLen * radiusPx;
        }
    }
    // Conservative dual-circle / base-circle early reject before the color fetch. The softened
    // outer radii guarantee a zero pupil mask; only reject when both signs miss on mixed tiles.
    if (pupilPre.hasCat)
    {
        const float rBase = 1.0 + 0.5 * pupilPre.soft;
        const float rCat = 1.0 + 0.5 * pupilPre.rimSoft;
        const float2 cOff = pupilPre.catOff;
        if (farOnly && astigSgn > 0.0)
        {
            const float2 dCat = pWarp - cOff;
            if (dot(pWarp, pWarp) > rBase * rBase || dot(dCat, dCat) > rCat * rCat)
                return p;
        }
        else
        {
            const float2 dPlus = pWarp - cOff;
            const float2 dMinus = -pWarp - cOff;
            if (dot(pWarp, pWarp) > rBase * rBase
                || (dot(dPlus, dPlus) > rCat * rCat && dot(dMinus, dMinus) > rCat * rCat))
                return p;
        }
    }
#endif

    float2 scoc = float2(max(-tapC.a, 0.0) * HaloSpread, max(tapC.a, 0.0));
    float  srad = max(scoc.x, scoc.y) / (float)GATHER_DIV;

    // A tap with no CoC cannot own any of this pixel. Without this the inner spiral taps (rr < 1) still
    // got occl > 0 and sgn = +1, so zero-CoC taps accumulated farW and the far layer claimed coverage
    // it had no color for. The spiral direction is advanced in the loop before this call, so skipping
    // cannot desynchronize it.
    float sgn = (scoc.y >= scoc.x) ? 1.0 : -1.0;

    // A tap that landed on the opposite side of focus was sampled with the zone's astigmatism/coma
    // warp; refetch at the actual side's warp so the pupil and transport signs agree. Default
    // (no aberrations) pays no second fetch.
    if (!farOnly && (astig != 0.0 || coma != 0.0) && sgn != astigSgn)
    {
        suv = GatherTapUV(uv, d0, t, rr, anam, radiusPx, qField, e_r, e_t, astig, coma, sgn);
        tapC = GatherTapColor(suv, mipLevel);
        scoc = float2(max(-tapC.a, 0.0) * HaloSpread, max(tapC.a, 0.0));
        srad = max(scoc.x, scoc.y) / (float)GATHER_DIV;
        sgn = (scoc.y >= scoc.x) ? 1.0 : -1.0;
    }
    float occl = saturate((srad - rr) * (float)GATHER_DIV * 0.5 + 0.5);
    bool  forcedFarOccl = (sgn > 0.0 && nearReach > 0.5 && rr <= nearRMax);

    // Sharp background taps still need their aperture and highlight weight, but cannot have a
    // scatter mask: the radius gate below is false, so the mask fetch is skipped.
    if (srad <= 1e-4)
    {
        if (!farOnly && nearReach > 0.5 && rr <= nearRMax && tapC.a >= 0.0)
        {
            float ap = GatherApertureWeight(d0, t, rr, rcpR, sgn, pupilScale, fNumRaw,
                                            saStrength, pupilPre, pupil);
            float lvl = max(tapC.r, max(tapC.g, tapC.b));
            float hl  = 1.0 + HighlightBoost * (saturate(lvl) + 0.25 * max(lvl - 1.0, 0.0));
            p.sc     = tapC.rgb;
            p.weight = ap * hl;
            p.areaW  = 1.0;
            p.occl   = 1.0;
            p.sgn    = 1.0;
            p.coc    = 0.5 / (float)GATHER_DIV;
            p.valid  = 1.0;
        }
        return p;
    }

    // A tap that cannot reach this pixel is rejected before any pupil, EFCS, SA or mask work.
    // The forced-far halo case keeps its tap because the gather overrides its occlusion later.
    if (occl <= 0.0 && !forcedFarOccl)
        return p;

    // The pupil direction is unstretched; the anamorphic ellipse is only transport.
    float ap = GatherApertureWeight(d0, t, rr, rcpR, sgn, pupilScale, fNumRaw,
                                    saStrength, pupilPre, pupil);

    // Weighted by the tap's own brightness. saturate() capped an HDR specular at the same boost as a white
    // SDR pixel, so above 1.0 the term adds headroom instead - identical on an SDR frame, which tops out at 1.
    // The mask is fetched whenever a scatter could have emitted one; the old lvl > 0.85 test skipped
    // the fetch on a bilinear half-mask fringe and let HighlightBoost pump that edge.
    float lvl = max(tapC.r, max(tapC.g, tapC.b));
    float scatMask = 0.0;
    [branch]
    if (HighlightBoost > 0.0 && srad * (float)GATHER_DIV > 5.0)
        scatMask = tex2Dlod(sScatterMask, float4(suv, 0.0, 0.0)).r;
    float hl = 1.0 + HighlightBoost * (1.0 - saturate(scatMask)) *
               (saturate(lvl) + 0.25 * max(lvl - 1.0, 0.0));

    // Which side of focus this tap is on, and therefore which way the pupil is imaged. Light from a point in
    // front of the focus plane passes through the aperture and lands inverted, so the cat's-eye clip and the
    // dust lean the other way on a foreground disc - which is what `sgn` does to the pupil coordinate.
    // Area weighting. A wider disc spreads the same energy over more texels, so a tap from it stands for
    // less light than a tap from a tighter one; it cancels exactly in a region where every sample has the
    // same radius, which is why the layers cannot darken.
    p.sc     = tapC.rgb;
    p.weight = ap * hl;
    p.areaW  = rcp(max(srad * srad, 1.0));
    p.occl   = occl;
    p.sgn    = sgn;
    p.inNear = (rr <= nearRMax) ? 1.0 : 0.0;
    p.coc    = srad;
    p.valid  = 1.0;
    return p;
}

GatherTapPlan PlanGatherTap(float2 uv, float2 d0, float t, float rr,
                            float anam, float radiusPx, float rcpR,
                            float nearRMax, float nearReach, float pupilScale,
                            float fNumRaw, float saStrength,
                            PupilPrecomp pupilPre, ApertureState pupil,
                            float qField, float2 e_r, float2 e_t,
                            float astig, float coma, float astigSgn, int mipLevel, bool farOnly)
{
    // Clamped, not skipped. A dropped tap contributes no weight, so coverage falls away at the
    // frame border and a blurred object at the edge of the screen loses part of its halo; repeating
    // the border texel keeps the weight, which is what the coverage term below depends on.
    // Bilinear, not point: one gather at this level antialiases the 2x2 footprint.
    const float2 suv = GatherTapUV(uv, d0, t, rr, anam, radiusPx, qField, e_r, e_t, astig, coma, astigSgn);
    const float4 tapC = GatherTapColor(suv, mipLevel);
    return PlanGatherTapCore(uv, d0, t, rr, anam, radiusPx, rcpR, nearRMax, nearReach, pupilScale,
                             fNumRaw, saStrength, pupilPre, pupil, qField, e_r, e_t,
                             astig, coma, astigSgn, mipLevel, farOnly, suv, tapC);
}

struct DoFCoverage
{
    float aNear;
    float aFar;
};

// All channels share one coverage because DoF is channel-uniform; scalar arithmetic avoids
// float3 ops on replicated (.xxx) values.
DoFCoverage ResolveDoFCoverage(float nearWCov, float wAllNear, float farW, float wAllFar,
                               float farHitW, float wAllFarRef, float farSide, float nearSide, float own,
                               float nearShare, float nearReach, float centerNear, float centerFar)
{
    const float farDiscShare = saturate(farW / max(wAllFar, 1e-6));
    const float farGeom = saturate(farHitW / max(wAllFarRef, 1e-6));
    const float farGate = smoothstep(0.0, 0.05, farDiscShare);
    // A centered far pixel also has to clear the geometric disk fraction; otherwise one valid
    // far tap with occl = 1 reports farDiscShare = 1 and defeats the rim gate.
    const float farValid = (centerFar > 0.5)
                    ? step(1e-5, farW) * farGate * smoothstep(0.0, 0.05, farGeom)
                    : farGeom * farGate;

    // Both layers leave premultiplied by their own coverage, so the composite can simply add them.
    // Geometric, and in [0,1] by construction - but it still has to ramp in over the same 1.5-4 px the far side
    // does; the far ownership ramp (farSide) is continuous with the gather's 1.0 px early-out.
    // The gate reads the dilated reach, so a background pixel under a wide halo keeps its full
    // coverage while a surface receding through the band fades in.
    const float nearGate = saturate((nearReach - 1.0) / 1.5);
    float aNear = saturate(nearWCov / max(wAllNear, 1e-6)) * nearGate;
    const float bgValid = (centerNear > 0.5 && nearReach > 0.5)
                   ? max(farSide * farValid, step(1e-5, farW) * nearGate)
                   : (farSide * farValid);
    float aFar = saturate(1.0 - aNear) * bgValid;
    const float rests = saturate(1.0 - aNear - aFar) * own;
    if (wAllNear <= 1e-6)
        aNear += rests * nearShare * nearGate;
    aFar += rests * (1.0 - nearShare) * bgValid;
    DoFCoverage cov;
    cov.aNear = aNear;
    cov.aFar = aFar;
    return cov;
}


// Golden-angle rotor step for the incremental Fibonacci disk pattern: GA = pi*(3-sqrt(5)).
// Rotating a unit vector copies the same sample distribution as per-tap trig, with four FMAs.
static const float HC_FIB_GA_C = -0.7373688781;
static const float HC_FIB_GA_S =  0.6754902942;

struct DoFScatterVSOut
{
    float4 pos : SV_Position;
    float3 col : TEXCOORD0;
    float2 qUv : TEXCOORD1;
    float  signedCoc : TEXCOORD2;
    float2 uv : TEXCOORD3;
    float2 catOff : TEXCOORD4;
    float4 catParams : TEXCOORD5;
    float  hasCat : TEXCOORD6;
    float4 optA : TEXCOORD7;   // e_r.xy, sag, tan
    float4 optB : TEXCOORD8;   // anamorphic, coma, qField, spare
    float  sourceDepth : TEXCOORD9;
};

// Exact per-axis bound of the forward astigmatism * anamorphic pupil map plus the coma
// push-forward. The old single extentScale could not cover diagonal astigmatic corners at
// Anamorphic > 1 or the anamorphically scaled coma offset.
float2 ScatterExtent(float2 e_r, float2 e_t, float sag, float tan, float anam,
                     float coma, float qField)
{
    const float2 Mx = sag * e_r * e_r.x + tan * e_t * e_t.x;
    const float2 My = sag * e_r * e_r.y + tan * e_t * e_t.y;
    const float2 AMx = float2(Mx.x, anam * Mx.y);
    const float2 AMy = float2(My.x, anam * My.y);
    const float ckAbs = abs(coma) * sqrt(qField);
    return float2(length(AMx) + ckAbs * abs(e_r.x), length(AMy) + ckAbs * abs(e_r.y));
}

DoFScatterVSOut DoFScatterVS(uint vid : SV_VertexID)
{
    DoFScatterVSOut o;
    o.pos = float4(0.0, 0.0, -2.0, 1.0);
    o.col = 0.0;
    o.qUv = float2(0.0, 0.0);
    o.signedCoc = 0.0;
    o.uv = float2(0.0, 0.0);
    o.catOff = float2(0.0, 0.0);
    o.catParams = float4(0.0, 0.0, 0.0, 0.0);
    o.hasCat = 0.0;
    o.optA = float4(1.0, 0.0, 1.0, 1.0);
    o.optB = float4(1.0, 0.0, 0.0, 0.0);
    o.sourceDepth = 0.0;
    const uint slot = vid / 6u;
    const uint k = vid % 6u;
    if (slot >= (uint)MAX_SCATTERS)
        return o;
    const uint count = tex2Dfetch(sScatterCount, int2(0, 0)).x;
    if (slot >= min(count, (uint)MAX_SCATTERS))
        return o;
    const float suv = ((float)slot + 0.5) / (float)MAX_SCATTERS;
    const float4 d = tex2Dlod(sScatterList, float4(suv, 0.5, 0.0, 0.0));
    const float absCoc = abs(d.a);
    if (max(d.r, max(d.g, d.b)) <= 1e-5 || absCoc < 6.0)
        return o;
#if !DOF_NEAR_SCATTER
    if (d.a < 0.0)
        return o;
#endif
    static const float2 Q[6] = {
        float2(-1.0, -1.0), float2(1.0, -1.0), float2(-1.0, 1.0),
        float2(-1.0, 1.0), float2(1.0, -1.0), float2(1.0, 1.0)
    };
    const float2 corner = Q[k];
    const float4 sp = tex2Dlod(sScatterPos, float4(suv, 0.5, 0.0, 0.0));
    const float2 center = sp.rg;
    o.sourceDepth = sp.b;
    const float sgn = (d.a >= 0.0) ? 1.0 : -1.0;
    const float anam = HCLensAnamorphic();
    float2 e_r = float2(1.0, 0.0);
    float  qField = 0.0;
    if (Astigmatism != 0.0 || Coma != 0.0)
    {
        float2 fieldMm = FieldMm(center);
        float cornerMm = max(CornerMm(), 1e-4);
        qField = dot(fieldMm, fieldMm) / (cornerMm * cornerMm);
        float rLen = length(fieldMm);
        if (rLen > 1e-6)
            e_r = fieldMm / rLen;
    }
    const float2 e_t = float2(-e_r.y, e_r.x);
    float sag = 1.0;
    float tan = 1.0;
    if (Astigmatism != 0.0 && qField > 0.0)
    {
        const float sAstig = 0.6931 * qField * Astigmatism * sgn;
        sag = exp(-sAstig);
        tan = exp(sAstig);
    }
    const float rs = absCoc / (float)GATHER_DIV;
    const float pixSoft = clamp(1.0 / max(rs, 1.0), 0.02, 0.25);
    const float2 ext2 = ScatterExtent(e_r, e_t, sag, tan, anam, Coma, qField);
    const float2 extent = absCoc * float2(BUFFER_RCP_WIDTH * ext2.x, BUFFER_RCP_HEIGHT * ext2.y);
    const float2 p = center + corner * extent;
    o.pos = float4(p.x * 2.0 - 1.0, 1.0 - p.y * 2.0, 0.0, 1.0);
    o.col = d.rgb;
    o.qUv = corner * 0.5 + 0.5;
    o.signedCoc = d.a;
    o.uv = center;
    o.optA = float4(e_r.x, e_r.y, sag, tan);
    float2 cat = CatEyeAtField(center, HCCam_CatEye(), HCCam_CatEyeStart());
    ApertureState pupilVS = LoadAperture();
    PupilPrecomp pp = PupilPrecompute(cat.x, cat.y, pixSoft, pupilVS);
    o.catOff = pp.catOff;
    o.catParams = float4(pp.rimSoft, pp.edgeFade, pp.invSize2, pp.soft);
    o.hasCat = pp.hasCat ? 1.0 : 0.0;

    // Per-source joint pupil transmission: base pupil + cat's eye + EFCS + SA on the same
    // 16x16 grid, so overlapping masks are not approximated by a product of independent means.
    const float fNumVS = HCCam_FNumber();
    const float fNVS = max(fNumVS, 1.0);
    const float saVS = min((2.8 / fNVS) * (2.8 / fNVS), 1.0);
    float joint = 0.0;
    [loop]
    for (int jy = 0; jy < 16; ++jy)
    {
        [loop]
        for (int jx = 0; jx < 16; ++jx)
        {
            const float2 q = (float2((float)jx, (float)jy) + 0.5) * (2.0 / 16.0) - 1.0;
            if (dot(q, q) <= 1.0)
            {
                float sh = PupilShapeGatherPre(q * pupilVS.size * 0.5 * sgn, pp, pupilVS);
                if (EFCS != 0.0)
                    sh *= EfcsPupilWeight(q.y, sgn, fNumVS, EFCS);
                if (SphericalAberration != 0.0)
                {
                    const float saK = clamp(SphericalAberration, -1.0, 1.0) * saVS * sgn;
                    sh *= max(0.0, 1.0 + saK * (2.0 * saturate(dot(q, q)) - 1.0));
                }
                joint += sh;
            }
        }
    }
    joint *= 4.0 / (256.0 * 3.14159265);
    o.optB = float4(anam, Coma, qField, joint);
    return o;
}

float2 ScatterLInv(float2 v, float2 e_r, float2 e_t, float sag, float tan, float anam)
{
    float2 base = e_r * (dot(v, e_r) / max(sag, 1e-3)) + e_t * (dot(v, e_t) / max(tan, 1e-3));
    return base / float2(1.0, max(anam, 1e-3));
}

float ScatterPupilMask(float2 p, float sgn, float fNumRaw, PupilPrecomp pp, ApertureState pupil)
{
    float shape = PupilShapeGatherPre(p * pupil.size * 0.5 * sgn, pp, pupil);
    if (EFCS != 0.0)
        shape *= EfcsPupilWeight(p.y, sgn, fNumRaw, EFCS);
    if (SphericalAberration != 0.0)
    {
        const float fN = max(fNumRaw, 1.0);
        const float saStrength = min((2.8 / fN) * (2.8 / fN), 1.0);
        const float saK = clamp(SphericalAberration, -1.0, 1.0) * saStrength * sgn;
        shape *= max(0.0, 1.0 + saK * (2.0 * saturate(dot(p, p)) - 1.0));
    }
    return shape;
}

float4 DoFScatterColor(DoFScatterVSOut i)
{
    float2 q = i.qUv * 2.0 - 1.0;
    ApertureState pupil = LoadAperture();
    float sgn = (i.signedCoc >= 0.0) ? 1.0 : -1.0;
    float2 e_r = i.optA.xy;
    float2 e_t = float2(-e_r.y, e_r.x);
    float sag = i.optA.z;
    float tan = i.optA.w;
    float anam = i.optB.x;
    float coma = i.optB.y;
    float qField = i.optB.z;
    const float aJoint = i.optB.w;

    // Map the quad coordinate through the same exact extent rectangle the VS used, then invert
    // the linear anamorphic/astigmatic pupil map. The forward coma warp is folded, so solve its
    // 1D quadratic exactly: p = u + t*w with (ck|w|^2)t^2 + (2ck u.w - 1)t + ck|u|^2 = 0.
    const float2 ext = ScatterExtent(e_r, e_t, sag, tan, anam, coma, qField);
    const float2 img = q * ext;
    const float ck = coma * sqrt(qField);
    const float2 u = ScatterLInv(-img, e_r, e_t, sag, tan, anam);
    const float2 w = ScatterLInv(e_r, e_r, e_t, sag, tan, anam);
    const float fNumRaw = HCCam_FNumber();

    PupilPrecomp pp;
    pp.catOff = i.catOff;
    pp.rimSoft = i.catParams.x;
    pp.edgeFade = i.catParams.y;
    pp.invSize2 = i.catParams.z;
    pp.soft = i.catParams.w;
    pp.hasCat = i.hasCat > 0.5;

    float density = 0.0;
    const float qa = ck * dot(w, w);
    const float qb = 2.0 * ck * dot(u, w) - 1.0;
    const float qc = ck * dot(u, u);
    if (abs(qa) < 1e-9)
    {
        const float t = -qc / max(abs(qb), 1e-9) * ((qb < 0.0) ? -1.0 : 1.0);
        const float2 p = u + t * w;
        const float j = max(abs(1.0 - 2.0 * ck * dot(w, p)), 1e-3);
        density = ScatterPupilMask(p, sgn, fNumRaw, pp, pupil) / j;
    }
    else
    {
        const float disc = qb * qb - 4.0 * qa * qc;
        if (disc >= 0.0)
        {
            const float sq = sqrt(disc);
            const float t1 = (-qb + sq) / (2.0 * qa);
            const float2 p1 = u + t1 * w;
            const float j1 = max(abs(1.0 - 2.0 * ck * dot(w, p1)), 1e-3);
            density = ScatterPupilMask(p1, sgn, fNumRaw, pp, pupil) / j1;
            if (sq > 1e-4)
            {
                const float t2 = (-qb - sq) / (2.0 * qa);
                const float2 p2 = u + t2 * w;
                const float j2 = max(abs(1.0 - 2.0 * ck * dot(w, p2)), 1e-3);
                density += ScatterPupilMask(p2, sgn, fNumRaw, pp, pupil) / j2;
            }
        }
    }
    if (density <= 0.0 || aJoint <= 1e-6)
        return float4(0.0, 0.0, 0.0, 1.0);

    const float rs = abs(i.signedCoc) / (float)GATHER_DIV;
    const float denom = max(3.14159265 * rs * rs * aJoint * max(anam, 1e-3), 1.0);
    return float4(i.col * density / denom, 1.0);
}

// The scatter pass is additive and has no depth attachment, so gate a far splat by the
// destination's own CoC: a sharp/near foreground occludes it and a nearer far surface receives
// proportionally less than a background disc that is at least as defocused.
float ScatterTargetGate(DoFScatterVSOut i)
{
    // Read the gather-level CoC (already at the scatter target resolution) instead of full-res
    // sCoC, whose bilinear centre lands on a half-texel tie at every half-res splat.
    const float2 tuv = i.pos.xy * float2(RCP_GATHER_W, RCP_GATHER_H);
    // True depth rejection: a scatter source behind the destination surface cannot paint over it.
    // LinearDepth is in meters (GetLinearizedDepth * the far plane), so this is a 2 cm + 0.5%
    // tolerance rather than a percentage of the far plane.
    const float ownDepth = LinearDepth(tuv);
    const float depthTol = max(0.02, i.sourceDepth * 0.005);
    if (ownDepth < i.sourceDepth - depthTol)
        return 0.0;
    if (i.signedCoc < 0.0)
        return 1.0;
    const float ownSigned = tex2Dlod(sGatherCoC, float4(tuv, 0.0, 0.0)).r;
    if (ownSigned < 0.0)
        return 0.0;
    // A nearer far surface (smaller CoC) occludes a background disc; keep a short tolerance
    // ramp near equal CoC instead of letting a linear ramp pass a 2x-larger background at 50%.
    return smoothstep(0.75, 1.0, abs(ownSigned) / max(abs(i.signedCoc), 1e-4));
}

#if DOF_NEAR_SCATTER
void DoFScatterPS(DoFScatterVSOut i, out float4 oFar : SV_Target0, out float4 oNear : SV_Target1)
{
    float4 c = DoFScatterColor(i);
    c.rgb *= ScatterTargetGate(i);
    oFar  = (i.signedCoc >= 0.0) ? c : 0.0;
    oNear = (i.signedCoc < 0.0) ? c : 0.0;
}
#else
float4 DoFScatterPS(DoFScatterVSOut i) : SV_Target
{
    if (i.signedCoc < 0.0)
        return 0.0;
    float4 c = DoFScatterColor(i);
    c.rgb *= ScatterTargetGate(i);
    return c;
}
#endif

void SwapRing(inout float4 cA, inout float nA, inout float kA,
              inout float4 cB, inout float nB, inout float kB)
{
    const float4 tc = cA; cA = cB; cB = tc;
    const float tn = nA; nA = nB; nB = tn;
    const float tk = kA; kA = kB; kB = tk;
}

// Order ring bins by mean CoC descending (farther background first, closer far last) so a
// closer far object on an outer geometric ring still occludes a farther inner one.
void OrderRing(inout float4 cA, inout float nA, inout float kA,
               inout float4 cB, inout float nB, inout float kB)
{
    const float mA = (cA.w > 1e-6) ? (kA / cA.w) : -1e9;
    const float mB = (cB.w > 1e-6) ? (kB / cB.w) : -1e9;
    if (mA < mB)
        SwapRing(cA, nA, kA, cB, nB, kB);
}

void MergeRingBin(float4 cw, float cocW, float zoneN, float expectedRing,
                  inout float3 mC, inout float mW, inout float mCoc)
{
    if (cw.w > 1e-6)
    {
        float rc = cocW / cw.w;
        float ringOpacity = saturate(zoneN / expectedRing);
        float occ = (mW > 1e-6) ? saturate((mCoc / mW - rc) * (float)GATHER_DIV * 0.5) : 0.0;
        float prevFactor = (mW > 1e-6) ? saturate(1.0 - ringOpacity * occ) : 0.0;
        mC = mC * prevFactor + cw.rgb;
        mCoc = mCoc * prevFactor + cocW;
        mW = mW * prevFactor + cw.w;
    }
}

[shader("compute")]
void DoFGather_CS(uint3 tid : SV_DispatchThreadID)
{
    if (!DofActive())
        return;

    if (tid.x >= GATHER_W || tid.y >= GATHER_H)
        return;

    float2 uv = (float2(tid.xy) + 0.5) * float2(RCP_GATHER_W, RCP_GATHER_H);
    // Color and defocus arrive together, at one resolution: the alpha is the signed CoC the color pass averaged
    // with the color itself, so a tap cannot read one texel's color and another's CoC.
    float  signedCentre = tex2Dlod(sColorSub, float4(uv, 0.0, 0.0)).a;
    float2 cocCenter    = float2(max(-signedCentre, 0.0), max(signedCentre, 0.0));

    // The local near-field CoC as a *max* over a small neighbourhood, not as a bilinear average. The center fetch is
    // an average of four full-resolution texels, so on thin geometry - a fence, a rail, foliage - a one pixel
    // silhouette gets divided by four and its own blur is lost, which leaves a sharp stair-stepped line beside a
    // correctly dilated halo. This is what DoFColor already reduced into stCoCHalf, so it costs one fetch.
    float2 coCHalf   = tex2Dlod(sCoCSmall, float4(uv, 0.0, 0.0)).rg;
    float  nearSmall = coCHalf.r;

    // Dilated reach for the halo, bilinear and uncapped; HaloSpread scales it for taste.
    float nearDilated = tex2Dlod(sDilate, float4(uv, 0.0, 0.0)).r * HaloSpread;

    // Interleaved gradient noise in integer pixel coordinates. The usual sin-hash takes normalized uv, where a
    // pixel's step differs on each axis, and prints faint diagonal moire across a flat field.
    float ign = frac(52.9829189 * frac(dot(float2(tid.xy), float2(0.06711056, 0.00583715))));

    float gatherFull = max(max(max(cocCenter.x, cocCenter.y), nearSmall), nearDilated);
    float radiusPx   = gatherFull / (float)GATHER_DIV;

    // A tile whose every pixel is in focus costs nothing: the test is the tile's max of the same three values
    // the per-pixel test below uses, so this skips exactly the pixels that test would have skipped, and the
    // dilated term already includes any halo reaching in from a neighbour.
    int2   tile    = min(int2(tid.xy) / TILE_STEP, int2(DIL_W - 1, DIL_H - 1));
    float4 bounds  = tex2Dlod(sDilateTile, float4((float2(tile) + 0.5) * float2(1.0 / (float)DIL_W,
                                                1.0 / (float)DIL_H), 0.0, 0.0));
    float  tileMax = max(bounds.r, max(bounds.g, bounds.b));

    // Below this CoC the layers would contribute nothing, so skip the gather.
    if (gatherFull < 1.5 || tileMax < 1.5)
    {
        // Zero coverage: the composite falls through to the sharp frame.
        tex2Dstore(stFar,       int2(tid.xy), float4(0.0, 0.0, 0.0, 0.0));
        tex2Dstore(stNear,      int2(tid.xy), float4(0.0, 0.0, 0.0, 0.0));
        tex2Dstore(stGatherCoC, int2(tid.xy), float4(signedCentre, 0.0, 0.0, 0.0));
        return;
    }

    ApertureState pupil = LoadAperture();
    float2 cat        = CatEyeAtField(uv, HCCam_CatEye(), HCCam_CatEyeStart());
    float  pupilScale = pupil.size * 0.5;      // the module puts the pupil edge at |d| = size/2

    // Resolved once per pixel: each of these is a read of HC_CameraState - two, in fact, because the accessor
    // re-tests the link before returning - so reading them inside the tap loop would cost a fetch per tap for a
    // value that cannot change within a draw.
    float  anam = HCLensAnamorphic();

    // The quarter-res level is chosen per dilate tile, from the same bound the gather skip already reads.
    // A tile with both near and far blur must stay on mip 0: the quarter-res colour carries a blended
    // foreground/background footprint, so using it on a mixed tile bleeds one layer across the silhouette
    // (the same failure class as UE5 CL 58155652's mixed-tile mip-0 rule).
    float  mixedNear = max(bounds.g, bounds.r);
    float  mixedFar  = bounds.b;
    [unroll]
    for (int my = -1; my <= 1; ++my)
        [unroll]
        for (int mx = -1; mx <= 1; ++mx)
        {
            // The center tile's read is already in bounds; avoid fetching it again.
            float4 nb;
            if (mx == 0 && my == 0)
                nb = bounds;
            else
                nb = tex2Dlod(sDilateTile, float4((float2(clamp(tile + int2(mx, my), int2(0, 0),
                                int2(DIL_W - 1, DIL_H - 1))) + 0.5) * float2(1.0 / (float)DIL_W,
                                1.0 / (float)DIL_H), 0.0, 0.0));
            mixedNear = max(mixedNear, max(nb.g, nb.r));
            mixedFar  = max(mixedFar, nb.b);
        }
    const bool mixedTile = (mixedNear >= 0.5) && (mixedFar >= 0.5);

    // A tile with no near ownership can run the scalar far-only path: no near accumulators, no near
    // coverage, and the near layer is left empty for the composite. The flag is per dilate tile, so it
    // is uniform across every thread of a full-res workgroup and across a 2x2 tile group at half-res.
    const bool farOnly = (max(bounds.g, bounds.r) < 0.5);

    // Phase 10: the mip choice is gated on the conservative minor semi-axis so an anamorphic or
    // astigmatic ellipse does not prefilter its sharp axis into a wide mip. The tile field is
    // sampled at the tile center; exp(-|s|) is the smaller of the two astigmatic semi-axes.
    const float2 tileUv = (float2(tile) + 0.5) * float2(1.0 / (float)DIL_W, 1.0 / (float)DIL_H);
    float qFieldTile = 0.0;
    if (Astigmatism != 0.0)
    {
        const float2 tileField = FieldMm(tileUv);
        qFieldTile = dot(tileField, tileField) / max(CornerMm() * CornerMm(), 1e-6);
    }
    const float minorScale = min(1.0, anam) * exp(-abs(0.6931 * qFieldTile * Astigmatism));
    const bool mip1 = (tileMax * minorScale >= DOF_MIP_MIN_PX * (float)GATHER_DIV) && !mixedTile;

    // Tile-stats fetch: .a carries packed minFar + nearSolid (Phase 10/11). Fetch it only
    // when the mip2 candidate or the HQ occlusion test can use it; most defaults skip it.
#if DOF_MIP3
    const bool mip3Base = farOnly && !mixedTile
                       && (tileMax * minorScale >= DOF_MIP3_MIN_PX * (float)GATHER_DIV);
#else
    const bool mip3Base = false;
#endif
#if DOF_HIGHLIGHT_QUALITY
    const bool needNearSolid = (bounds.b < 0.5);
#else
    const bool needNearSolid = false;
#endif
    float tileMinFar = 0.0;
    bool tileNearSolid = false;
    if (mip3Base || needNearSolid)
    {
        const float4 tileStats = tex2Dlod(sTileStats, float4(tileUv, 0.0, 0.0));
        const float packedMinFar = tileStats.a;
        tileMinFar = max(abs(packedMinFar) - 1.0, 0.0);
        tileNearSolid = packedMinFar < 0.0;
    }
    const bool occludedBySolid = tileNearSolid && (bounds.b < 0.5);

#if DOF_MIP3
    // mip 2 is far-only, never mixed, and must clear both the tile minimum far CoC and the
    // minor-axis scale; TexColor3 is built from TexColor2 only.
    const bool mip3 = mip3Base && (tileMinFar * minorScale >= DOF_MIP3_MIN_PX * (float)GATHER_DIV);
#else
    const bool mip3 = false;
#endif
    const int mipLevel = mip3 ? 2 : (mip1 ? 1 : 0);

    // Low-contrast, far-only tiles can give up taps the smooth surface would hide. The tile bound's
    // alpha is the source-tile contrast; a specular in the same tile or any near blur keeps full taps. The
    // per-pixel fade removes a hard tap-density contour across a smooth far-defocus ramp. Log-1 merge:
    // half the taps on flat far areas; highlight priority still restores detail in mixed tiles.
    const bool lowContrastFar = (max(bounds.r, bounds.g) < 0.5)
                             && (bounds.a < 0.65)
                             && (bounds.b >= 12.0);
    const float farFade = saturate((cocCenter.y - 4.0) * 0.25);
#if DOF_WIDE_TAPS
    // Wide blur needs more angular samples: above 12 gather px the base curve's tap spacing grows past
    // the tap footprint and the gaps read as streaks along bright/dark edges. Raise density to 4x at
    // wide radii; with DOF_HIGHLIGHT_QUALITY the low-contrast trim and highlight hiScale also apply,
    // so the combined net boost is not a fixed 3x.
    const float wideFade = saturate((radiusPx - 12.0) / 12.0);
    const float contrastBoost = 1.0 + 3.0 * wideFade;
#else
    const float contrastBoost = 1.0;
#endif
#if DOF_HIGHLIGHT_QUALITY
    // Footprint highlight priority: bilinear sample of the dilated tile importance. Fades in only
    // for radii above 8 full-res px, so small-blur presets keep the shipped budget.
    const float active = saturate((radiusPx * (float)GATHER_DIV - 8.0) / 8.0);
    float importance = 0.0;
    if (active > 0.0)
        importance = tex2Dlod(sImportance, float4(uv, 0.0, 0.0)).r;
    const float priority = active * saturate((importance - 0.60) / (1.80 - 0.60));
    const float lowBase = lowContrastFar ? lerp(1.0, 0.50, farFade) : 1.0;
    const float lowTrim = lowContrastFar ? lerp(lerp(1.0, 0.30, farFade), 1.0, priority) : 1.0;
    const float lowScale = lerp(lowBase, lowTrim, active);
    // Solid foreground over a sharp background is fully occluded: do not spend extra taps on it.
    const float hiScale = occludedBySolid ? 1.0 : (1.0 + priority);
    const float tapScale = lowScale * hiScale * contrastBoost;
#else
    const float tapScale = (lowContrastFar ? lerp(1.0, 0.50, farFade) : 1.0) * contrastBoost;
#endif

    // Seidel field terms share one field radius and the radial/tangential basis, both outside the loop.
    // Kept behind the uniform test so the default path pays no camera-link fetches.
    float2 fieldMm = float2(0.0, 0.0);
    float  qField  = 0.0;
    float2 e_r     = float2(1.0, 0.0);
    float2 e_t     = float2(0.0, 1.0);
    if (Astigmatism != 0.0 || Coma != 0.0)
    {
        fieldMm = FieldMm(uv);
        float corner = max(CornerMm(), 1e-4);
        qField = dot(fieldMm, fieldMm) / (corner * corner);
        float rLen = length(fieldMm);
        if (rLen > 1e-6)
        {
            e_r = fieldMm / rLen;
            e_t = float2(-e_r.y, e_r.x);
        }
    }

    // Tap count follows the radius: a wide disc needs more samples to keep its rim smooth.
    // The stretch makes the disc an ellipse, whose area grows with it, so the tap budget grows too -
    // otherwise the long axis is sampled more coarsely than the short one.
    // A quarter-res tap is already an average of four, so the spiral can carry fewer taps there. Taper the
    // reduction from 12 to 24 px of radius so the handover has no profile step.
    const float  reduce     = saturate((radiusPx - 12.0) / 12.0);
    float  radiusTaps = radiusPx;
    if (mip3)
        radiusTaps *= lerp(0.60, 0.42, saturate((radiusPx - 24.0) / 16.0));
    else if (mip1)
        radiusTaps *= 1.0 - 0.4 * reduce;
    // Anamorphic < 1 must not shrink the tap count along the unsmeared horizontal axis; only > 1
    // gets the extra area budget from the stretch.
    float  tapsExact  = clamp((float)TAP_COUNT * sqrt(max(radiusTaps, 1.0) / 6.0)
                                    * sqrt(max(anam, 1.0)) * tapScale,
                              8.0, (float)MAX_TAPS);
    // Rounded per pixel rather than once, so a smooth CoC gradient does not cross a step on every pixel of a
    // ring at the same time, which is what shows as concentric rings across a defocus ramp.
    float  taps       = clamp(floor(tapsExact + ign), 8.0, (float)MAX_TAPS);
    float  rcpR       = 1.0 / max(radiusPx, 1e-4);

    // Per-tap pupil softness, about half the tap spacing (1/sqrt(N) of the radius): a rim sharper than
    // that cannot be resolved and aliases the disc edge.
    float  pixSoft    = 0.6 * rsqrt(tapsExact);
    // Third-order SA's wavefront error goes as NA^4 while defocus goes as NA^2, so the shape factor falls as 1/N^2:
    // the rim keeps its wide-open bite at f/2.8, is a quarter of it by f/5.6 and a sixteenth by f/11.
    // Hoisted out of the tap loop because it reads the camera-link field.
    float  fNumRaw    = HCCam_FNumber();
    float  fN         = max(fNumRaw, 1.0);
    float  saStrength = min((2.8 / fN) * (2.8 / fN), 1.0);
    PupilPrecomp pupilPre = PupilPrecompute(cat.x, cat.y, pixSoft, pupil);

    // How much of the foreground's own disc reached this pixel. It has to be measured against the taps inside
    // the near radius and *without* the area weight: a sharp tap carries areaW = 1 whatever its radius, so a
    // background tap that cannot reach anywhere outvoted the near taps that did, and the halo vanished a few
    // texels outside every foreground edge. Numerator and denominator are counted over the same taps, or the
    // ratio can exceed 1 and starve the far layer.
    float  nearReach = max(max(cocCenter.x, nearSmall), nearDilated);
    float  nearRMax  = nearReach / (float)GATHER_DIV;
    float3 wAllNear = 0.0;                    // the near disc's total
    float3 nearWCov = 0.0;                    // the share of it that landed here

    float3 farSum = 0.0, nearSum = 0.0;
    // Phase 12 split-sample accumulators: even/odd tap luma means per layer (4 floats each).
    float lFarEven = 0.0, lFarOdd = 0.0, wFarEven = 0.0, wFarOdd = 0.0;
    float lNearEven = 0.0, lNearOdd = 0.0, wNearEven = 0.0, wNearOdd = 0.0;
    float3 farW   = 0.0, nearW   = 0.0;
    float3 wAllFar = 0.0;
    float3 farHitW = 0.0;
    float3 wAllFarRef = 0.0;


    const float nearRatio    = saturate(nearRMax * rcpR);
    const float nearAreaFrac = nearRatio * nearRatio;
    const int   totalTaps    = (int)taps;
    const int   nearTaps     = (!farOnly && nearRMax > 0.75 && nearAreaFrac < 0.72)
                             ? clamp((int)round((float)totalTaps * 0.25), 1, max(totalTaps - 1, 1))
                             : 0;
    const int   farTaps      = max(totalTaps - nearTaps, 1);
        {
        // All channels share one weight: keep the four coverage/weight accumulators scalar instead of
        // float3. Longitudinal fringing now lives in HC_ChromaticAberration; DoF stays channel-uniform.
        float farWS = 0.0, nearWS = 0.0, wAllNearS = 0.0, nearWCovS = 0.0, wAllFarS = 0.0;
        float farHitS = 0.0, wAllFarRefS = 0.0;
        float fibS, fibC;
        sincos(ign * 6.2831853072, fibS, fibC);
        float2 fib = float2(fibC, fibS);
        // The ring accumulators only exist in the mixed-tile branch: the split keeps them out of
        // the register live range of homogeneous and far-only tiles. Bins are written explicitly so
        // no dynamic index can spill to local memory.
        if (mixedTile)
        {
            const int RB = 4;
            float4 farRingCW[4];
            farRingCW[0] = 0.0; farRingCW[1] = 0.0; farRingCW[2] = 0.0; farRingCW[3] = 0.0;
            float4 farRingCoc = 0.0, farRingN = 0.0;
            [loop]
            for (int i = 0; i < (int)taps; ++i)
            {
            float t, rr, zoneScale, zoneSgn;
            if (i < nearTaps)
            {
                float u = ((float)i + 0.5) / (float)nearTaps;
                rr = sqrt(u) * nearRMax;
                t = saturate((rr * rcpR) * (rr * rcpR));
                zoneScale = nearAreaFrac * ((float)totalTaps / (float)nearTaps);
                zoneSgn = -1.0;
            }
            else
            {
                float u = ((float)(i - nearTaps) + 0.5) / (float)farTaps;
                t = (nearTaps > 0) ? lerp(nearAreaFrac, 1.0, u) : u;
                rr = sqrt(t) * radiusPx;
                zoneScale = (nearTaps > 0) ? (1.0 - nearAreaFrac) * ((float)totalTaps / (float)farTaps) : 1.0;
                zoneSgn = 1.0;
            }
            // The rotor advances every tap, across both near and far zones, so azimuths never
            // repeat at a zone boundary and the loop pays no per-tap trig or normalization.
            fib = float2(fib.x * HC_FIB_GA_C - fib.y * HC_FIB_GA_S,
                         fib.x * HC_FIB_GA_S + fib.y * HC_FIB_GA_C);
            float2 d0 = fib;

            GatherTapPlan tap = PlanGatherTap(uv, d0, t, rr, anam, radiusPx, rcpR, nearRMax,
                                              nearReach, pupilScale, fNumRaw, saStrength,
                                              pupilPre, pupil, qField, e_r, e_t,
                                              Astigmatism, Coma, zoneSgn, mipLevel, farOnly);
            float refOccl = saturate((nearRMax - rr) * (float)GATHER_DIV * 0.5 + 0.5);
            if (!farOnly)
                wAllNearS += zoneScale * refOccl;
            // Reference the full far zone, including taps that missed, so farHitS/wAllFarRefS
            // is a disk fraction rather than the mean occlusion of taps that already hit.
            if (zoneSgn > 0.0)
                wAllFarRefS += zoneScale;
            if (tap.valid <= 0.0)
                continue;
            // Mirror hole-fill: keep the far tap intact and add a separate near contribution from the
            // opposite foreground hit; never overwrite/drop the background sample.
            GatherTapPlan mirrorTap;
            bool hasMirror = false;
            if (!farOnly && tap.sgn > 0.0 && nearReach > 0.5 && rr <= nearRMax)
            {
                float2 suvM = GatherTapUV(uv, -d0, t, rr, anam, radiusPx, qField, e_r, e_t,
                                           Astigmatism, Coma, -1.0);
                const float4 mtC = GatherTapColor(suvM, mipLevel);
                if (mtC.a < 0.0)
                {
                    GatherTapPlan mt = PlanGatherTapCore(uv, -d0, t, rr, anam, radiusPx, rcpR, nearRMax,
                                                         nearReach, pupilScale, fNumRaw, saStrength,
                                                         pupilPre, pupil, qField, e_r, e_t,
                                                         Astigmatism, Coma, -1.0, mipLevel, farOnly,
                                                         suvM, mtC);
                    if (mt.valid > 0.0 && mt.sgn < 0.0 && mt.weight > 1e-4)
                    {
                        mirrorTap = mt;
                        hasMirror = true;
                    }
                }
            }
            tap.weight *= zoneScale;
            float tapOccl = (tap.sgn > 0.0 && nearReach > 0.5 && rr <= nearRMax) ? 1.0 : tap.occl;
            float ringOccl = tapOccl * smoothstep(0.5, 1.5, tap.coc);
            // Fixed full-resolution pixel floor: the old proportional cutoff followed the
            // background CoC and suppressed low-CoC pillar taps at the silhouette.
            float farSupport = (tap.sgn > 0.0 && cocCenter.y > 0.5 && nearReach <= 0.5)
                             ? smoothstep(0.25, 1.25, tap.coc * (float)GATHER_DIV) : 1.0;
            tap.weight *= farSupport;
            float baseWeight = tap.weight;
            if (tap.sgn > 0.0)
            {
                wAllFarS += baseWeight * tap.areaW;
                // Geometric far coverage, independent of pupil/AP/EFCS weight. The denominator counts
                // the same zone weights so this is a coverage fraction, like nearWCovS / wAllNearS.
                if (zoneSgn > 0.0)
                    farHitS += zoneScale * tapOccl;
            }
            float wNoArea = baseWeight;

            float wc = wNoArea * tap.areaW * tapOccl;
            if (wc <= 0.0)
                continue;

            if (tap.sgn > 0.0)
            {
                farSum += tap.sc * wc;
                farWS  += wc;
                const float tl = dot(tap.sc, HC_LUMA);
                if ((i & 1) == 0) { lFarEven += tl * wc; wFarEven += wc; }
                else               { lFarOdd  += tl * wc; wFarOdd  += wc; }
                int rb = min((int)(t * (float)RB), RB - 1);
                float4 cw = float4(tap.sc * wc, wc);
                float cTerm = tap.coc * wc;
                if (rb == 0)
                {
                    farRingCW[0] += cw;
                    farRingCoc.x += cTerm;
                    farRingN.x += zoneScale * ringOccl;
                }
                else if (rb == 1)
                {
                    farRingCW[1] += cw;
                    farRingCoc.y += cTerm;
                    farRingN.y += zoneScale * ringOccl;
                }
                else if (rb == 2)
                {
                    farRingCW[2] += cw;
                    farRingCoc.z += cTerm;
                    farRingN.z += zoneScale * ringOccl;
                }
                else
                {
                    farRingCW[3] += cw;
                    farRingCoc.w += cTerm;
                    farRingN.w += zoneScale * ringOccl;
                }
            }
            else if (!farOnly)
            {
                nearSum += tap.sc * wc;
                nearWS  += wc;
                const float tl = dot(tap.sc, HC_LUMA);
                if ((i & 1) == 0) { lNearEven += tl * wc; wNearEven += wc; }
                else               { lNearOdd  += tl * wc; wNearOdd  += wc; }
                if (tap.inNear > 0.5)
                    nearWCovS += zoneScale * tap.occl;
            }
            if (hasMirror && !farOnly)
            {
                // Mirror taps are a color/variance fill only: they must not increment nearWCovS
                // without a matching near denominator entry, or direct and mirrored hits stack.
                const float nearHole = saturate(1.0 - nearWCovS / max(wAllNearS, 1e-6));
                const float mw = mirrorTap.weight * zoneScale * mirrorTap.areaW * mirrorTap.occl * nearHole;
                if (mw > 0.0)
                {
                    nearSum += mirrorTap.sc * mw;
                    nearWS  += mw;
                    const float ml = dot(mirrorTap.sc, HC_LUMA);
                    if ((i & 1) == 0) { lNearEven += ml * mw; wNearEven += mw; }
                    else               { lNearOdd  += ml * mw; wNearOdd  += mw; }
                }
            }
            }
            const float expectedRing = max((float)totalTaps / (float)RB, 1.0);
            float4 rc0 = farRingCW[3], rc1 = farRingCW[2], rc2 = farRingCW[1], rc3 = farRingCW[0];
            float rn0 = farRingN.w, rn1 = farRingN.z, rn2 = farRingN.y, rn3 = farRingN.x;
            float rk0 = farRingCoc.w, rk1 = farRingCoc.z, rk2 = farRingCoc.y, rk3 = farRingCoc.x;
            OrderRing(rc0, rn0, rk0, rc1, rn1, rk1);
            OrderRing(rc2, rn2, rk2, rc3, rn3, rk3);
            OrderRing(rc0, rn0, rk0, rc2, rn2, rk2);
            OrderRing(rc1, rn1, rk1, rc3, rn3, rk3);
            OrderRing(rc1, rn1, rk1, rc2, rn2, rk2);
            float3 mC = 0.0; float mW = 0.0, mCoc = 0.0;
            MergeRingBin(rc0, rk0, rn0, expectedRing, mC, mW, mCoc);
            MergeRingBin(rc1, rk1, rn1, expectedRing, mC, mW, mCoc);
            MergeRingBin(rc2, rk2, rn2, expectedRing, mC, mW, mCoc);
            MergeRingBin(rc3, rk3, rn3, expectedRing, mC, mW, mCoc);
            if (mW > 1e-6)
            {
                const float occScale = mW / max(farWS, 1e-6);
                farSum = mC;
                farWS = mW;
                wAllFarS *= occScale;
                farHitS *= occScale;
                wAllFarRefS *= occScale;
                lFarEven *= occScale; wFarEven *= occScale;
                lFarOdd  *= occScale; wFarOdd  *= occScale;
            }
        }
        else
        {
            [loop]
            for (int i = 0; i < (int)taps; ++i)
            {
            float t, rr, zoneScale, zoneSgn;
            if (i < nearTaps)
            {
                float u = ((float)i + 0.5) / (float)nearTaps;
                rr = sqrt(u) * nearRMax;
                t = saturate((rr * rcpR) * (rr * rcpR));
                zoneScale = nearAreaFrac * ((float)totalTaps / (float)nearTaps);
                zoneSgn = -1.0;
            }
            else
            {
                float u = ((float)(i - nearTaps) + 0.5) / (float)farTaps;
                t = (nearTaps > 0) ? lerp(nearAreaFrac, 1.0, u) : u;
                rr = sqrt(t) * radiusPx;
                zoneScale = (nearTaps > 0) ? (1.0 - nearAreaFrac) * ((float)totalTaps / (float)farTaps) : 1.0;
                zoneSgn = 1.0;
            }
            // The rotor advances every tap, across both near and far zones, so azimuths never
            // repeat at a zone boundary and the loop pays no per-tap trig or normalization.
            fib = float2(fib.x * HC_FIB_GA_C - fib.y * HC_FIB_GA_S,
                         fib.x * HC_FIB_GA_S + fib.y * HC_FIB_GA_C);
            float2 d0 = fib;

            GatherTapPlan tap = PlanGatherTap(uv, d0, t, rr, anam, radiusPx, rcpR, nearRMax,
                                              nearReach, pupilScale, fNumRaw, saStrength,
                                              pupilPre, pupil, qField, e_r, e_t,
                                              Astigmatism, Coma, zoneSgn, mipLevel, farOnly);
            float refOccl = saturate((nearRMax - rr) * (float)GATHER_DIV * 0.5 + 0.5);
            if (!farOnly)
                wAllNearS += zoneScale * refOccl;
            // Reference the full far zone, including taps that missed, so farHitS/wAllFarRefS
            // is a disk fraction rather than the mean occlusion of taps that already hit.
            if (zoneSgn > 0.0)
                wAllFarRefS += zoneScale;
            if (tap.valid <= 0.0)
                continue;
            // Mirror hole-fill: keep the far tap intact and add a separate near contribution from the
            // opposite foreground hit; never overwrite/drop the background sample.
            GatherTapPlan mirrorTap;
            bool hasMirror = false;
            if (!farOnly && tap.sgn > 0.0 && nearReach > 0.5 && rr <= nearRMax)
            {
                float2 suvM = GatherTapUV(uv, -d0, t, rr, anam, radiusPx, qField, e_r, e_t,
                                           Astigmatism, Coma, -1.0);
                const float4 mtC = GatherTapColor(suvM, mipLevel);
                if (mtC.a < 0.0)
                {
                    GatherTapPlan mt = PlanGatherTapCore(uv, -d0, t, rr, anam, radiusPx, rcpR, nearRMax,
                                                         nearReach, pupilScale, fNumRaw, saStrength,
                                                         pupilPre, pupil, qField, e_r, e_t,
                                                         Astigmatism, Coma, -1.0, mipLevel, farOnly,
                                                         suvM, mtC);
                    if (mt.valid > 0.0 && mt.sgn < 0.0 && mt.weight > 1e-4)
                    {
                        mirrorTap = mt;
                        hasMirror = true;
                    }
                }
            }
            tap.weight *= zoneScale;
            float tapOccl = (tap.sgn > 0.0 && nearReach > 0.5 && rr <= nearRMax) ? 1.0 : tap.occl;
            // Fixed full-resolution pixel floor: the old proportional cutoff followed the
            // background CoC and suppressed low-CoC pillar taps at the silhouette.
            float farSupport = (tap.sgn > 0.0 && cocCenter.y > 0.5 && nearReach <= 0.5)
                             ? smoothstep(0.25, 1.25, tap.coc * (float)GATHER_DIV) : 1.0;
            tap.weight *= farSupport;
            float baseWeight = tap.weight;
            if (tap.sgn > 0.0)
            {
                wAllFarS += baseWeight * tap.areaW;
                // Geometric far coverage, independent of pupil/AP/EFCS weight. The denominator counts
                // the same zone weights so this is a coverage fraction, like nearWCovS / wAllNearS.
                if (zoneSgn > 0.0)
                    farHitS += zoneScale * tapOccl;
            }
            float wNoArea = baseWeight;

            float wc = wNoArea * tap.areaW * tapOccl;
            if (wc <= 0.0)
                continue;

            if (tap.sgn > 0.0)
            {
                farSum += tap.sc * wc;
                farWS  += wc;
                const float tl = dot(tap.sc, HC_LUMA);
                if ((i & 1) == 0) { lFarEven += tl * wc; wFarEven += wc; }
                else               { lFarOdd  += tl * wc; wFarOdd  += wc; }
            }
            else if (!farOnly)
            {
                nearSum += tap.sc * wc;
                nearWS  += wc;
                const float tl = dot(tap.sc, HC_LUMA);
                if ((i & 1) == 0) { lNearEven += tl * wc; wNearEven += wc; }
                else               { lNearOdd  += tl * wc; wNearOdd  += wc; }
                if (tap.inNear > 0.5)
                    nearWCovS += zoneScale * tap.occl;
            }
            if (hasMirror && !farOnly)
            {
                // Mirror taps are a color/variance fill only: they must not increment nearWCovS
                // without a matching near denominator entry, or direct and mirrored hits stack.
                const float nearHole = saturate(1.0 - nearWCovS / max(wAllNearS, 1e-6));
                const float mw = mirrorTap.weight * zoneScale * mirrorTap.areaW * mirrorTap.occl * nearHole;
                if (mw > 0.0)
                {
                    nearSum += mirrorTap.sc * mw;
                    nearWS  += mw;
                    const float ml = dot(mirrorTap.sc, HC_LUMA);
                    if ((i & 1) == 0) { lNearEven += ml * mw; wNearEven += mw; }
                    else               { lNearOdd  += ml * mw; wNearOdd  += mw; }
                }
            }
            }
        }
        farW     = farWS.xxx;
        nearW    = nearWS.xxx;
        wAllNear = wAllNearS.xxx;
        nearWCov = nearWCovS.xxx;
        wAllFar  = wAllFarS.xxx;
        farHitW  = farHitS.xxx;
        wAllFarRef = wAllFarRefS.xxx;
    }

    float3 farOut  = farSum  / max(farW,  1e-6);
    float3 nearOut = nearSum / max(nearW, 1e-6);

    // Coverage: how much of the aperture actually landed on this pixel. 1 where the disc is fully
    // sampled, falling smoothly to 0 where a foreground's samples stop reaching - which is exactly the
    // distance its own blur spreads to, so the halo needs no cap or gate to end at the right place.


    // Which side of focus this pixel is on: the far layer may only take the remainder on the far side, or a
    // near pixel gets 1 - aNear of an empty layer, which is black. What neither layer claims goes to whichever
    // side owns the pixel, so only an in-focus pixel is left uncovered.
    // The near coverage uses the same local max the gather radius does. With the bilinear center alone, a one pixel
    // silhouette's own blur is a quarter of its neighbours' and the composite leaves it sharp.
    // Ownership is the pixel's own near CoC, deliberately not the dilated reach. The dilated value answers how wide a
    // spiral to cast to sample a foreground silhouette nearby; letting it answer whether this pixel is foreground as
    // well made every background pixel inside the halo claim full coverage through `rests`, and that claim ends on
    // the dilate pass's tile grid. `nearReach` stays in `nearRMax`, where it only sets the disc coverage is measured.
    // Ownership: the center or its 3x3 small-CoC neighborhood must show foreground presence
    // before the 3x3 max can promote it.
    float  nearEff   = (cocCenter.x > 0.25 || coCHalf.g > 0.5) ? max(cocCenter.x, coCHalf.g) : 0.0;
    // The far ramp starts where the gather early-outs (1.5 px) and reaches full ownership at
    // 3.0 px; the near side keeps its 1.0 px onset.
    float  nearSide  = saturate((nearEff - 1.0) / 1.5);
    float  farSide   = saturate((cocCenter.y - 1.5) / 1.5);
    float  own       = saturate(nearSide + farSide);
    float  nearShare = (own > 1e-4) ? nearSide / max(own, 1e-4) : 0.0;

    // A layer may only claim coverage it has samples for. `farOut` is the normalized mean of its own taps, so a
    // layer with no surviving tap divides 0 by 1e-6 and carries a black payload - and since the two coverages and
    // `uncovered` always sum to 1, an empty layer that still claims alpha takes that share away from the sharp
    // frame. The pixel is then multiplied by 0 and a silhouette grows a solid black fringe, one gather texel wide:
    // a far-CoC texel whose whole disc landed on near-blurred geometry, which is what a one-texel depth step along
    // a rim produces. Both the initial term and the `rests` share below have to be gated, or the leftover refills
    // the empty layer.
    // Faded in over the first quarter of a weight unit, not switched.
    // A texel with only a few sparse far taps must not normalize those taps into a full-brightness rim:
    // gate on the weight itself and on how much of the far disc actually landed (farW / wAllFar).
    DoFCoverage cov = ResolveDoFCoverage(nearWCov.x, wAllNear.x, farW.x, wAllFar.x,
                                           farHitW.x, wAllFarRef.x,
                                           farSide, nearSide, own, nearShare, nearReach,
                                           cocCenter.x, cocCenter.y);
    float aNear = cov.aNear;
    float aFar  = cov.aFar;

    float farVar = 0.0;
    float nearVar = 0.0;
    if (wFarEven > 1e-6 && wFarOdd > 1e-6)
    {
        const float d = lFarEven / wFarEven - lFarOdd / wFarOdd;
        farVar = 0.25 * d * d;
    }
    if (wNearEven > 1e-6 && wNearOdd > 1e-6)
    {
        const float d = lNearEven / wNearEven - lNearOdd / wNearOdd;
        nearVar = 0.25 * d * d;
    }
    tex2Dstore(stFar,       int2(tid.xy), float4(farOut * aFar, aFar));
    tex2Dstore(stNear,      int2(tid.xy), float4(nearOut * aNear, aNear));
    tex2Dstore(stGatherCoC, int2(tid.xy), float4(signedCentre, farVar, nearVar, 0.0));
}

// Per-layer luma variance over a 3x3 of gather texels, at a quarter of the frame. It exists because the
// variance-aware tolerance needs a variance, and there is no way to get one from the denoise's own taps
// without either fetching them twice or holding sixteen float4s in registers. A quarter-res 3x3 sees a
// 6x6 gather neighborhood, about the correlation length of the gather's grain, and costs a fraction of
// the pass it feeds. Skipped when the control is off, in which case the texture is stale and unread.
void SwapMedian(inout float la, inout float lb, inout float4 va, inout float4 vb)
{
    bool s = la > lb;
    float tl = s ? lb : la; lb = s ? la : lb; la = tl;
    float4 tv = s ? vb : va; vb = s ? va : vb; va = tv;
}

// Corner-preserving firefly gate: a 19-comparator median-of-9 selection network (index 4 is
// the exact median), with scalars precomputed once and a MAD/Hampel detector deciding whether
// the center is an outlier. Clean edges and polygonal corners stay untouched; a confirmed
// firefly is fully replaced at Denoise 0.7 by the doubled blend.
float4 Median9Hampel(float4 v[9], float4 center, float denoise)
{
    float l[9];
    [unroll]
    for (int k = 0; k < 9; ++k)
        l[k] = dot(v[k].rgb, HC_LUMA);

    SwapMedian(l[1], l[2], v[1], v[2]);
    SwapMedian(l[4], l[5], v[4], v[5]);
    SwapMedian(l[7], l[8], v[7], v[8]);
    SwapMedian(l[0], l[1], v[0], v[1]);
    SwapMedian(l[3], l[4], v[3], v[4]);
    SwapMedian(l[6], l[7], v[6], v[7]);
    SwapMedian(l[1], l[2], v[1], v[2]);
    SwapMedian(l[4], l[5], v[4], v[5]);
    SwapMedian(l[7], l[8], v[7], v[8]);
    SwapMedian(l[0], l[3], v[0], v[3]);
    SwapMedian(l[3], l[6], v[3], v[6]);
    SwapMedian(l[5], l[8], v[5], v[8]);
    SwapMedian(l[2], l[5], v[2], v[5]);
    SwapMedian(l[1], l[4], v[1], v[4]);
    SwapMedian(l[4], l[7], v[4], v[7]);
    SwapMedian(l[1], l[4], v[1], v[4]);
    SwapMedian(l[2], l[4], v[2], v[4]);
    SwapMedian(l[4], l[6], v[4], v[6]);
    SwapMedian(l[2], l[4], v[2], v[4]);

    const float medL = l[4];
    float madSum = 0.0;
    [unroll]
    for (int m = 0; m < 9; ++m)
        madSum += abs(l[m] - medL);
    const float sigma = madSum * (1.2533 / 9.0);
    const float lC = dot(center.rgb, HC_LUMA);
    const float isOutlier = smoothstep(2.5, 4.5,
                                       abs(lC - medL) / max(sigma, 0.02 + 0.05 * medL));
    return lerp(center, v[4], isOutlier * saturate(denoise * 2.0));
}

groupshared float4 gsDenoiseFarRaw[144];
groupshared float4 gsDenoiseNearRaw[144];
groupshared float  gsDenoiseCoCRaw[144];
groupshared float4 gsDenoiseFarMed[100];
groupshared float4 gsDenoiseNearMed[100];

[shader("compute")]
void DoFVariance_CS(uint3 tid : SV_DispatchThreadID)
{
    if (!DofActive())
        return;

    if (DenoiseVariance <= 0.0)
        return;

    if (tid.x >= VAR_W || tid.y >= VAR_H)
        return;

    // A quarter-res texel spans 4 screen px, which is 4/GATHER_DIV gather texels; the uv of its center is
    // therefore at gather index (2k + 1) for a half-res gather and (4k + 2) at full resolution.
    // Phase 12: smooth the inline split-sample variance (separate far/near channels) with a 3x3
    // separable [1,2,1]/4 kernel. The raw per-pixel 1-dof estimate is far too noisy to drive tolerance;
    // this pass is still skipped entirely when DenoiseVariance == 0.
    float2 c  = (float2(tid.xy) + 0.5) * (float)(4 / GATHER_DIV) - 0.5;
    float2 hi = float2((float)(GATHER_W - 1), (float)(GATHER_H - 1));

    float fSum = 0.0, nSum = 0.0, wSum = 0.0;
    [unroll]
    for (int dy = -1; dy <= 1; ++dy)
    {
        [unroll]
        for (int dx = -1; dx <= 1; ++dx)
        {
            float2 g = min(max(c + float2((float)dx, (float)dy), float2(0.0, 0.0)), hi);
            float2 uv = g * float2(RCP_GATHER_W, RCP_GATHER_H);
            float w = ((dx == 0) ? 2.0 : 1.0) * ((dy == 0) ? 2.0 : 1.0);
            float4 v = tex2Dlod(sGatherCoC, float4(uv, 0.0, 0.0));
            fSum += max(v.g, 0.0) * w;
            nSum += max(v.b, 0.0) * w;
            wSum += w;
        }
    }

    tex2Dstore(stVariance, int2(tid.xy),
               float4(max(fSum / wSum, 0.0), max(nSum / wSum, 0.0), 0.0, 1.0));
}

// Edge-aware 3x3 after the fused median gate: taps weighted by agreement on defocus,
// coverage and luminance, so sampling noise averages out without crossing a silhouette or layer edge.
// The weights and seed live in HC_Denoise.fxh; the fused halo and per-layer CoC/luma guides live here.

// One tap of the fused median+denoise pass. Both layers use their own raw signed-CoC side from
// the groupshared halo; no dilated reach fetch is needed here.
void DenoiseTap(int2 q, int2 origin, float coc0Signed, float n0a, float f0a,
                float lumStopFar, float lumStopNear, float2 variance,
                inout DenoiseAccum fAcc, inout DenoiseAccum nAcc)
{
    const int2 hi = int2(GATHER_W - 1, GATHER_H - 1);
    const int2 qc = clamp(q, int2(0, 0), hi);
    const int2 mi = clamp(qc - origin + int2(1, 1), int2(0, 0), int2(9, 9));
    const int2 ri = clamp(qc - origin + int2(2, 2), int2(0, 0), int2(11, 11));
    float4 ft = gsDenoiseFarMed[mi.y * 10 + mi.x];
    float4 nt = gsDenoiseNearMed[mi.y * 10 + mi.x];
    const float raw = gsDenoiseCoCRaw[ri.y * 12 + ri.x];
    const float gFar = max(raw, 0.0);
    const float gNear = max(-raw, 0.0);
    const float cFar = max(coc0Signed, 0.0);
    const float cNear = max(-coc0Signed, 0.0);

    // Far layer: defocus range plus its coverage fade. Each layer gets its own luma tolerance so a
    // bright foreground highlight cannot smear the dark far layer (or vice versa).
    DenoiseAddTwoGuidesVariance(fAcc, ft,
                                gFar, cFar, 0.16,    ft.a, f0a, 4.0,
                                lumStopFar, variance.r, DenoiseVariance, Denoise);

    // Near layer: coverage boundary plus its own near CoC. Coverage alone could exchange grain between
    // two near-blurred surfaces at different blur radii.
    DenoiseAddTwoGuidesVariance(nAcc, nt,
                                nt.a, n0a, 2.5,   gNear, cNear, 0.06,
                                lumStopNear, variance.g, DenoiseVariance, Denoise);
}

// Phase 9 fused median+denoise. An 8x8 output tile loads a 12x12 raw halo (+/-2), computes the
// 10x10 median outputs needed by the 3x3 denoise taps, then writes stFarS/stNearS directly.
// The raw pair TexFar/TexNear stays; the old median intermediates are deleted.
[shader("compute")]
void DoFMedianDenoise_CS(uint3 tid : SV_DispatchThreadID)
{
    if (!DofActive())
        return;

    const int2 p = int2(tid.xy);
    const bool valid = (p.x < GATHER_W && p.y < GATHER_H);
    const int2 hi = int2(GATHER_W - 1, GATHER_H - 1);
    const float2 rcp = float2(RCP_GATHER_W, RCP_GATHER_H);

    if (Denoise <= 0.0)
    {
        if (valid)
        {
            const float2 uv = (float2(p) + 0.5) * rcp;
            tex2Dstore(stFarS,  p, tex2Dlod(sFar,  float4(uv, 0.0, 0.0)));
            tex2Dstore(stNearS, p, tex2Dlod(sNear, float4(uv, 0.0, 0.0)));
        }
        return;
    }

    const int lx = p.x & 7;
    const int ly = p.y & 7;
    const int2 origin = p - int2(lx, ly);
    const int lid = ly * 8 + lx;

    [loop]
    for (int i = lid; i < 144; i += 64)
    {
        const int ix = i % 12;
        const int iy = i / 12;
        const int2 g = clamp(origin + int2(ix - 2, iy - 2), int2(0, 0), hi);
        const float2 uv = (float2(g) + 0.5) * rcp;
        gsDenoiseFarRaw[i]  = tex2Dlod(sFar,  float4(uv, 0.0, 0.0));
        gsDenoiseNearRaw[i] = tex2Dlod(sNear, float4(uv, 0.0, 0.0));
        gsDenoiseCoCRaw[i]  = tex2Dlod(sGatherCoC, float4(uv, 0.0, 0.0)).r;
    }
    barrier();

    // Median outputs for the 10x10 tile+/-1 region; each centre reproduces the old gated Hampel pass.
    [loop]
    for (int mi = lid; mi < 100; mi += 64)
    {
        const int mx = mi % 10;
        const int my = mi / 10;
        const int2 q = clamp(origin + int2(mx - 1, my - 1), int2(0, 0), hi);
        const int2 qi = q - origin + int2(2, 2);
        const float4 fC = gsDenoiseFarRaw[qi.y * 12 + qi.x];
        const float4 nC = gsDenoiseNearRaw[qi.y * 12 + qi.x];
        const float g0 = gsDenoiseCoCRaw[qi.y * 12 + qi.x];
        float4 fOut = fC;
        float4 nOut = nC;
        const int2 mt = q / TILE_STEP;
        const float4 dt = tex2Dlod(sDilateTile, float4((float2(mt) + 0.5) * float2(1.0 / (float)DIL_W,
                                                                   1.0 / (float)DIL_H), 0.0, 0.0));
        const float tileMaxM = max(dt.r, max(dt.g, dt.b));
        if (tileMaxM >= 3.0)
        {
            float4 fv[9], nv[9];
            [unroll]
            for (int y = 0; y < 3; ++y)
            {
                [unroll]
                for (int x = 0; x < 3; ++x)
                {
                    const int2 gn = clamp(q + int2(x - 1, y - 1), int2(0, 0), hi);
                    const int2 ni = gn - origin + int2(2, 2);
                    const float4 fs = gsDenoiseFarRaw[ni.y * 12 + ni.x];
                    const float4 ns = gsDenoiseNearRaw[ni.y * 12 + ni.x];
                    const float gS = gsDenoiseCoCRaw[ni.y * 12 + ni.x];
                    const bool sameCoc = (g0 == 0.0 || gS * g0 > 0.0)
                                      && abs(gS - g0) < max(2.0, abs(g0) * 0.25);
                    fv[y * 3 + x] = (abs(fs.a - fC.a) < 0.25 && sameCoc) ? fs : fC;
                    nv[y * 3 + x] = (abs(ns.a - nC.a) < 0.25 && sameCoc) ? ns : nC;
                }
            }
            fOut = Median9Hampel(fv, fC, Denoise);
            nOut = Median9Hampel(nv, nC, Denoise);
        }
        gsDenoiseFarMed[mi] = fOut;
        gsDenoiseNearMed[mi] = nOut;
    }
    barrier();

    if (!valid)
        return;

    const float2 uv = (float2(p) + 0.5) * rcp;
    const int2 pi = int2(lx + 1, ly + 1);
    const float4 f0 = gsDenoiseFarMed[pi.y * 10 + pi.x];
    const float4 n0 = gsDenoiseNearMed[pi.y * 10 + pi.x];
    const float coc0Signed = gsDenoiseCoCRaw[(ly + 2) * 12 + (lx + 2)];
    const float nearDil0 = tex2Dlod(sDilate, float4(uv, 0.0, 0.0)).r * HaloSpread;

    if (max(abs(coc0Signed), nearDil0) < 1.5)
    {
        tex2Dstore(stFarS,  p, f0);
        tex2Dstore(stNearS, p, n0);
        return;
    }

    // Luminance tolerances in linear luma, one per layer. A wide disc is sampled by fewer taps per
    // unit area, so it has more variance and may look further afield for samples that agree with it.
    // Tied to the local level as well as to the radius: a flat dark bokeh disc has almost no variance to
    // smooth, and a tolerance that big turns its polygonal rim into a circle.
    const float farLuma = dot(f0.rgb, HC_LUMA);
    const float nearLuma = dot(n0.rgb, HC_LUMA);
    const float lumStopFar = 0.03 + 0.08 * farLuma + 0.05 * f0.a;
    const float lumStopNear = 0.03 + 0.08 * nearLuma + 0.05 * n0.a;

    // The tolerance inflation comes from the quarter-res pass, read bilinearly so one value serves
    // this pixel's whole 3x3.
    float2 variance = float2(0.0, 0.0);
    [branch]
    if (DenoiseVariance > 0.0)
        variance = tex2Dlod(sVariance, float4(uv, 0.0, 0.0)).rg;

    DenoiseAccum fAcc = DenoiseSeed(f0);
    DenoiseAccum nAcc = DenoiseSeed(n0);

    DenoiseTap(p + int2(-1, -1), origin, coc0Signed, n0.a, f0.a, lumStopFar, lumStopNear, variance, fAcc, nAcc);
    DenoiseTap(p + int2( 0, -1), origin, coc0Signed, n0.a, f0.a, lumStopFar, lumStopNear, variance, fAcc, nAcc);
    DenoiseTap(p + int2( 1, -1), origin, coc0Signed, n0.a, f0.a, lumStopFar, lumStopNear, variance, fAcc, nAcc);
    DenoiseTap(p + int2(-1,  0), origin, coc0Signed, n0.a, f0.a, lumStopFar, lumStopNear, variance, fAcc, nAcc);
    DenoiseTap(p + int2( 1,  0), origin, coc0Signed, n0.a, f0.a, lumStopFar, lumStopNear, variance, fAcc, nAcc);
    DenoiseTap(p + int2(-1,  1), origin, coc0Signed, n0.a, f0.a, lumStopFar, lumStopNear, variance, fAcc, nAcc);
    DenoiseTap(p + int2( 0,  1), origin, coc0Signed, n0.a, f0.a, lumStopFar, lumStopNear, variance, fAcc, nAcc);
    DenoiseTap(p + int2( 1,  1), origin, coc0Signed, n0.a, f0.a, lumStopFar, lumStopNear, variance, fAcc, nAcc);

    // Convex weights cannot overshoot; DenoiseResolve filters .rgba together, so premultiplied
    // colour and alpha stay consistent with no post-resolve alpha override.
    tex2Dstore(stFarS,  p, DenoiseResolve(fAcc));
    tex2Dstore(stNearS, p, DenoiseResolve(nAcc));
}

// Validity-aware upsample: each corner weighted by defocus agreement, so a texel from the other side
// of a depth step is not used.
void UpSampleLayers(float2 uv, float2 coc, bool nearPresent, bool farPresent,
                    out float4 farOut, out float4 nearOut,
                    out float3 hminRgb, out float3 hmaxRgb, out float hminA)
{
    float2 g  = uv * float2(GATHER_W, GATHER_H) - 0.5;
    float2 b  = floor(g);
    float2 f  = g - b;
    float2 hi = float2(GATHER_W - 1, GATHER_H - 1);

    float4 hmin = float4(1e9, 1e9, 1e9, 1e9);
    float4 hmax = float4(-1e9, -1e9, -1e9, -1e9);
    bool hasFarBounds = false;

    // Far coverage uses normalized agreement weighting so empty low-CoC corners cannot pump or
    // drag its alpha; near coverage is a plain bilinear blend so foreground halos fade smoothly.
    // RGB is reconstructed un-premultiplied from valid corners and then scaled by coverage.
    float farAlphaNum = 0.0, farAlphaDen = 0.0, nearAlpha = 0.0;
    float farRgbDen = 0.0, nearRgbDen = 0.0;
    float3 farRgbNum = 0.0, nearRgbNum = 0.0;
    const float nearFade = saturate(coc.x * 2.0);

    // 1-px silhouette AA: a sharp pixel touching a blurred gather corner can borrow that
    // corner's far color at partial coverage. Each corner's edge factor is bilinear-weighted so
    // the blend ramps across the 2x2 cell instead of stamping a flat block; near-defocused
    // pixels (coc.x >= 0.5) are excluded so the pillar rim itself is not outlined.
    float edgeAcc = 0.0;

    [unroll]
    for (int dy = 0; dy <= 1; ++dy)
    {
        [unroll]
        for (int dx = 0; dx <= 1; ++dx)
        {
            float2 c   = clamp(b + float2((float)dx, (float)dy), float2(0.0, 0.0), hi);
            float2 tuv = (c + 0.5) * float2(RCP_GATHER_W, RCP_GATHER_H);

            const bool needFar = farPresent && (coc.y > 0.0 || coc.x > 0.0);
            float4 ft = needFar      ? tex2Dlod(sFarS,  float4(tuv, 0.0, 0.0)) : 0.0;
            float4 nt = nearPresent ? tex2Dlod(sNearS, float4(tuv, 0.0, 0.0)) : 0.0;
            float  tcSigned = tex2Dlod(sGatherCoC, float4(tuv, 0.0, 0.0)).r;
            float  tcFar = max(tcSigned, 0.0);
            float  tcNear = max(-tcSigned, 0.0);

            float2 bw   = float2((dx == 0) ? (1.0 - f.x) : f.x, (dy == 0) ? (1.0 - f.y) : f.y);
            float  bwxy = bw.x * bw.y;

            // Symmetric CoC agreement + smooth near fade; no step() gates on layer alpha.
            const float farSym = saturate(sqrt(min(coc.y, tcFar) / max(max(coc.y, tcFar), 1.0)));
            const float farAgree = lerp(farSym, 1.0, nearFade);
            const float nearAgree = lerp(1.0, exp2(-abs(tcNear - coc.x) * 0.75), nearFade);
            const float edgeCorner = saturate((tcFar - 0.5) / 4.0);
            edgeAcc += bwxy * edgeCorner;

            farAlphaNum += bwxy * farAgree * ft.a;
            farAlphaDen += bwxy * farAgree;
            nearAlpha += bwxy * nt.a;

            const float aaRgbW = (coc.y < 0.5 && coc.x < 0.5) ? edgeCorner : 0.0;
            const float rgbW = bwxy * max(farAgree, aaRgbW);
            if (ft.a > 1e-4 && rgbW > 1e-6)
            {
                farRgbNum += (ft.rgb / ft.a) * rgbW;
                farRgbDen += rgbW;
                float4 hu = float4(ft.rgb / max(ft.a, 1e-4), ft.a);
                hmin = min(hmin, hu);
                hmax = max(hmax, hu);
                hasFarBounds = true;
            }
            if (nt.a > 1e-4)
            {
                nearRgbNum += (nt.rgb / nt.a) * (bwxy * nearAgree);
                nearRgbDen += bwxy * nearAgree;
            }
        }
    }

    const float edgeAA = saturate(edgeAcc) * saturate(1.0 - coc.y * 2.0)
                       * saturate(1.0 - coc.x * 2.0);
    const float aFar = (farAlphaDen > 1e-6) ? saturate(farAlphaNum / farAlphaDen) : 0.0;
    const float aNear = saturate(nearAlpha);
    const float3 farRgb = farRgbNum / max(farRgbDen, 1e-6);
    const float3 nearRgb = nearRgbNum / max(nearRgbDen, 1e-6);

    // One visibility contract for far upsample, bridge clamp and scatter gate.
    const float farPresentGate = saturate(aFar * 2.0);
    const float farCocRamp = saturate(coc.y * 2.0);
    const float farNearBleed = saturate(coc.x * 2.0) * saturate(aFar * 4.0);
    const float farVisible = saturate(max(farNearBleed, farCocRamp * farPresentGate));
    float aOut = aFar * farVisible;
    if (edgeAA > 0.0 && farRgbDen > 1e-6)
        aOut = max(aOut, 0.5 * edgeAA);
    farOut = float4(farRgb * aOut, aOut);
    nearOut = float4(nearRgb * aNear, aNear);
    hminRgb = hasFarBounds ? hmin.rgb : 0.0;
    hmaxRgb = hasFarBounds ? hmax.rgb : 0.0;
    hminA = hasFarBounds ? hmin.a : 0.0;
}

// Depth-aware 2x2 scatter upsample. It shares UpSampleLayers' CoC weights so a half-res
// specular halo does not bleed across a sharp foreground silhouette.
float4 UpsampleScatter(float2 uv, float2 coc)
{
    float2 g  = uv * float2(GATHER_W, GATHER_H) - 0.5;
    float2 b  = floor(g);
    float2 f  = g - b;
    float2 hi = float2(GATHER_W - 1, GATHER_H - 1);
    float4 sum = 0.0;
    float  wsum = 0.0;
    [unroll]
    for (int dy = 0; dy <= 1; ++dy)
    {
        [unroll]
        for (int dx = 0; dx <= 1; ++dx)
        {
            float2 c   = clamp(b + float2((float)dx, (float)dy), float2(0.0, 0.0), hi);
            float2 tuv = (c + 0.5) * float2(RCP_GATHER_W, RCP_GATHER_H);
            float tcSigned = tex2Dlod(sGatherCoC, float4(tuv, 0.0, 0.0)).r;
            float tcFar = max(tcSigned, 0.0);
            float2 bw = float2((dx == 0) ? (1.0 - f.x) : f.x, (dy == 0) ? (1.0 - f.y) : f.y);
            float bwxy = bw.x * bw.y;
            float w = bwxy * saturate(sqrt(min(coc.y, tcFar) / max(max(coc.y, tcFar), 1.0)));
            sum  += tex2Dlod(sScatter, float4(tuv, 0.0, 0.0)) * w;
            wsum += w;
        }
    }
    return sum / max(wsum, 1e-6);
}

#if DOF_NEAR_SCATTER
float4 UpsampleScatterNear(float2 uv, float2 coc)
{
    float2 g  = uv * float2(GATHER_W, GATHER_H) - 0.5;
    float2 b  = floor(g);
    float2 f  = g - b;
    float2 hi = float2(GATHER_W - 1, GATHER_H - 1);
    float4 sum = 0.0;
    float  wsum = 0.0;
    [unroll]
    for (int dy = 0; dy <= 1; ++dy)
    {
        [unroll]
        for (int dx = 0; dx <= 1; ++dx)
        {
            float2 c   = clamp(b + float2((float)dx, (float)dy), float2(0.0, 0.0), hi);
            float2 tuv = (c + 0.5) * float2(RCP_GATHER_W, RCP_GATHER_H);
            float tcSigned = tex2Dlod(sGatherCoC, float4(tuv, 0.0, 0.0)).r;
            float tcNear = max(-tcSigned, 0.0);
            float2 bw = float2((dx == 0) ? (1.0 - f.x) : f.x, (dy == 0) ? (1.0 - f.y) : f.y);
            float bwxy = bw.x * bw.y;
            float w = bwxy * ((coc.x > 0.0)
                            ? exp2(-abs(tcNear - coc.x) * 0.75) * step(1e-4, tcNear)
                            : 1.0);
            sum  += tex2Dlod(sScatterNear, float4(tuv, 0.0, 0.0)) * w;
            wsum += w;
        }
    }
    return sum / max(wsum, 1e-6);
}
#endif

float4 DoFCompositeInner(float4 vpos : SV_Position, float2 uv : TEXCOORD0) : SV_Target
{
    float3 rawSharp = tex2Dlod(ReShade::BackBuffer, float4(uv, 0.0, 0.0)).rgb;
    float2 coc   = CoCFromSigned(tex2Dlod(sCoC, float4(uv, 0.0, 0.0)).r);

    if (DebugView == 1)
        return DofActive() ? float4(coc.x / max(MaxBlurNear, 1e-3), coc.y / max(MaxBlurFar, 1e-3), 0.0, 1.0)
                           : float4(0.0, 0.0, 0.0, 1.0);

    if (DebugView == 2)
        return DofActive() ? float4(tex2Dlod(sDilate, float4(uv, 0.0, 0.0)).rrr / max(MaxBlurNear, 1e-3), 1.0)
                           : float4(0.0, 0.0, 0.0, 1.0);

    if (DebugView == 3)
    {
        ApertureState pupil = LoadAperture();
        float2 cat = CatEyeAtField(uv, HCCam_CatEye(), HCCam_CatEyeStart());
        float2 d   = (uv - 0.5) * float2(ReShade::AspectRatio, 1.0) * pupil.size;
        return float4(PupilShape(d, cat.x, cat.y, 0.6 * rsqrt((float)TAP_COUNT), pupil).xxx, 1.0);
    }

    // This pixel's own blur. It is only used for the sub-pixel bridge and the upsample's validity
    // check now: the layers carry their own coverage, so nothing downstream has to infer a blend
    // weight from this number.
    // With both radii at zero the layers were never written, so this must not read them.
    if (!DofActive())
    {
        // No blur caps: never composite stale layers from the last active frame.
        if (DebugView >= 4 && DebugView <= 7)
            return float4(0.0, 0.0, 0.0, 1.0);
        return float4(rawSharp, 1.0);
    }

    float  ownCoc = max(coc.x, coc.y);

    // Sharp bypass: keep the raw back-buffer bits when the pixel and the four bilinear
    // upsample tiles it reads are all below the gather cutoff. The test must cover all four
    // tiles, not just the pixel's own tile, or a 1 px seam appears where a sharp tile borders a halo.
    float3 sharp = ToBlendSpace(rawSharp);

    // The layers are empty all over a sharp tile, so the upsample would return zeros twelve fetches later. The
    // test has to cover the four tiles the bilinear upsample actually reads - its own tile being sharp says
    // nothing about the neighbour it pulls a halo from, and skipping on the pixel's own tile dropped those halos
    // in eight-pixel blocks. The sub-pixel bridge below still runs: it works on the sharp frame.
    float2 gb    = uv * float2(GATHER_W, GATHER_H) - 0.5;
    int2   b0    = int2(floor(gb));
    int2   tA    = clamp(b0 / TILE_STEP, int2(0, 0), int2(DIL_W - 1, DIL_H - 1));
    int2   tB    = clamp((b0 + 1) / TILE_STEP, int2(0, 0), int2(DIL_W - 1, DIL_H - 1));
    float2 tRcp  = float2(1.0 / (float)DIL_W, 1.0 / (float)DIL_H);
    float4 bA = tex2Dlod(sDilateTile, float4((float2(tA) + 0.5) * tRcp, 0.0, 0.0));
    float4 bB = tex2Dlod(sDilateTile, float4((float2(tB) + 0.5) * tRcp, 0.0, 0.0));
    float4 bC = tex2Dlod(sDilateTile, float4((float2(int2(tA.x, tB.y)) + 0.5) * tRcp, 0.0, 0.0));
    float4 bD = tex2Dlod(sDilateTile, float4((float2(int2(tB.x, tA.y)) + 0.5) * tRcp, 0.0, 0.0));
    float  tMax  = max(max(max(bA.r, max(bA.g, bA.b)), max(bB.r, max(bB.g, bB.b))),
                       max(max(bC.r, max(bC.g, bC.b)), max(bD.r, max(bD.g, bD.b))));
    if (DebugView == 0 && !FocusHelper && ownCoc < 0.5 && tMax < 1.5)
        return float4(rawSharp, 1.0);
    bool nearPresent = max(max(max(bA.g, bA.r), max(bB.g, bB.r)),
                           max(max(bC.g, bC.r), max(bD.g, bD.r))) > 1e-4;
    bool farPresent  = nearPresent || max(max(bA.b, bB.b), max(bC.b, bD.b)) > 1e-4;
    float4 farT   = 0.0, nearT = 0.0;
    float3 hminRgb = 0.0, hmaxRgb = 0.0;
    float  hminA = 0.0;
    if (tMax >= 1.5)
    {
        UpSampleLayers(uv, coc, nearPresent, farPresent, farT, nearT,
                       hminRgb, hmaxRgb, hminA);
    }

    if (DebugView == 6)
        return float4(FromBlendSpace(tex2Dlod(sColor, float4(uv, 0.0, 0.0)).rgb), 1.0);

    // Debug views show un-premultiplied layer color; coverage itself is DebugView 7.
    if (DebugView == 4)
        return float4(nearT.a > 1e-4 ? FromBlendSpace(nearT.rgb / nearT.a) : 0.0, 1.0);
    if (DebugView == 5)
        return float4(farT.a > 1e-4 ? FromBlendSpace(farT.rgb / farT.a) : 0.0, 1.0);

    if (DebugView == 7)
        return float4(nearT.aaa, 1.0);

    // How much of this pixel is neither layer, which is the share the sharp frame keeps.
    float  aNear     = saturate(nearT.a);
    float  aFar      = saturate(farT.a);
    float  aLayerSum = aNear + aFar;
    if (aLayerSum > 1.0)
    {
        float invSum = 1.0 / aLayerSum;
        nearT.rgb *= invSum; farT.rgb *= invSum;
        aNear *= invSum; aFar *= invSum;
    }
    float  uncovered = saturate(1.0 - aNear - aFar);

    // A half-resolution gather cannot represent a disc under about 2 px, so cover that band at full
    // resolution. Only where the layers do not already own the pixel: the result is scaled by
    // `uncovered`, so inside a blurred region the fetches would be discarded.
    float3 color = sharp;
    // 0.5-3.5 px: the band the half-resolution gather cannot represent, matched to where it takes over above.
    float  small  = saturate((ownCoc - 0.5) / 1.25) * saturate((3.0 - ownCoc) / 1.25) * uncovered;
    // A permissive gate, because the result is already scaled by `uncovered` below: at 0.05 the bridge switched off
    // while it was still delivering five percent of the pixel, which is a small step in its own right.
    if (small > 0.01 && uncovered > 0.01)
    {
        // Weighted by agreement on *depth*, not on brightness. A defocused lens blurs texture - mortar lines and brick
        // grain included - and only refuses to cross a silhouette. Weighting by luminance did the opposite: it kept
        // the mortar crisp inside the blur and then handed the pixel to a gather that blurred it, which is the step
        // along the wall at whatever CoC the handover sits on.
        // The taps spread by the CoC itself, so what this delivers is the blur the CoC asks for - which is the
        // property that makes the handover invisible: whichever of the two owns the pixel, the reach is the same.
        // A fixed one-texel box was a faint smear next to a four-pixel gather, and half the CoC left a dip.
        // Incremental Fibonacci golden-angle disk samples over the 0.5-3.5 px band; the disc is
        // elliptical under Anamorphic.
        const float anam = HCLensAnamorphic();
        float2 ring = float2(BUFFER_RCP_WIDTH, BUFFER_RCP_HEIGHT * anam) * clamp(ownCoc, 0.5, 3.5);
        float  ign  = frac(52.9829189 * frac(dot(vpos.xy, float2(0.06711056, 0.00583715))));
        float  fibS, fibC;
        sincos(ign * 6.2831853072, fibS, fibC);
        float2 fib = float2(fibC, fibS);

        // Signed: a near-blurred pixel and a far-blurred one of the same magnitude have the same max, so
        // comparing magnitudes let them donate to each other straight through the focus plane.
        const float ownSigned = coc.y - coc.x;
        float3 b  = sharp;
        float  bw = 1.0;

        [loop]
        for (int k = 0; k < 12; ++k)
        {
            fib = float2(fib.x * HC_FIB_GA_C - fib.y * HC_FIB_GA_S,
                         fib.x * HC_FIB_GA_S + fib.y * HC_FIB_GA_C);
            // Golden-angle spiral over the 12-tap disk: the radial factor fills the disc instead
            // of sampling a hollow ring at ownCoc.
            float2 bd = fib * sqrt(((float)k + 0.5) / 12.0);
            float2 suv = uv + bd * ring;

            float2 nc  = CoCFromSigned(tex2Dlod(sCoC, float4(suv, 0.0, 0.0)).r);
            float  tapSigned = nc.y - nc.x;
            float  wt;
            if (tapSigned < 0.0 && ownSigned >= 0.0)
            {
                // Sharp foreground taps never smear onto the background bridge; TexNear owns that halo.
                wt = 0.0;
            }
            else
            {
                float dc = abs(tapSigned - ownSigned);
                wt = exp2(-dc * dc * 0.5);
            }
            b  += SampleSharp(suv) * wt;
            bw += wt;
        }
        float3 bridgeColor = b / max(bw, 1e-6);
        // Recombine clamp: the full-res stochastic gather is bounded by the 2x2 half-res layer
        // neighborhood exported by UpSampleLayers, so there are no extra layer reads here.
        const float clampGate = saturate(1.0 - aNear / 0.05)
                              * saturate((aFar - 0.20) / 0.10)
                              * saturate((hminA - 0.10) / 0.10);
        if (ownSigned > 0.0 && clampGate > 1e-4)
            bridgeColor = lerp(bridgeColor, clamp(bridgeColor, 0.95 * hminRgb, 1.05 * hmaxRgb),
                               clampGate);
        color = lerp(color, bridgeColor, small);
    }

    // One addition: both layers arrive premultiplied by complementary coverages, so the remainder is
    // the sharp frame. A halo ends where the foreground's samples stop reaching.
    if (aFar > 1e-4)
    {
        float4 sc = UpsampleScatter(uv, coc);
        // farT.a is already premultiplied by farLayerVisible inside UpSampleLayers; squaring the
        // visibility ramp here over-attenuated the scatter handover.
        color += sc.rgb * saturate(aFar);
    }
    color = color * uncovered + nearT.rgb + farT.rgb;
#if DOF_NEAR_SCATTER
    if (nearPresent)
    {
        float4 scNear = UpsampleScatterNear(uv, coc);
        color += scNear.rgb;
    }
#endif

    // A NaN upstream would turn the whole frame black.
#if __RESHADE__ >= 60900
    color = all(isfinite(color)) ? color : sharp;
#else
    color = (dot(color, color) < 3.0e38) ? color : sharp;
#endif

    // Focus helper: peaking, white where the pixel is sharp enough to see and nothing elsewhere, over the
    // final image only. A fixed half, so what is behind the highlight stays readable. Blended before
    // FromBlendSpace so literal 1.0 means linear white rather than a PQ code value.
    if (DebugView == 0 && FocusHelper && max(coc.x, coc.y) < 1.2)
        color = lerp(color, float3(1.0, 1.0, 1.0), 0.5 * smoothstep(1.2, 0.3, max(coc.x, coc.y)));

    color = FromBlendSpace(color);
    return float4(color, 1.0);
}

/*==============================================================================
    Technique
==============================================================================*/

// The camera-link warning is drawn here, after everything else, so it is visible in every view.
float4 DoFComposite_PS(float4 vpos : SV_Position, float2 uv : TEXCOORD0) : SV_Target
{
    return HCWarn(DoFCompositeInner(vpos, uv), uv);
}


technique HC_DoF <
    ui_label = "HC Depth of Field";
    ui_tooltip = "Blurs the background and foreground by depth.\n\nRequires compute, the depth buffer and HC Camera Link above it: set RESHADE_DEPTH_LINEARIZATION_FAR_PLANE to the scene far plane and verify with DisplayDepth.";
>
{
    pass DoFFocus     { ComputeShader = DoFFocus_CS<16, 16, 1>;  DispatchSizeX = 1; DispatchSizeY = 1; DispatchSizeZ = 1; }
    pass DoFCoC       { ComputeShader = DoFCoC_CS<16, 16, 1>;   DispatchSizeX = (BUFFER_WIDTH + 15) / 16;  DispatchSizeY = (BUFFER_HEIGHT + 15) / 16; DispatchSizeZ = 1; }
    pass DoFColor    { ComputeShader = DoFColor_CS<8, 8, 1>;   DispatchSizeX = (GATHER_W + 7) / 8;       DispatchSizeY = (GATHER_H + 7) / 8;       DispatchSizeZ = 1; }
    pass DoFScatterPrep { ComputeShader = DoFScatterPrep_CS<8, 8, 1>; DispatchSizeX = (GATHER_W + 7) / 8; DispatchSizeY = (GATHER_H + 7) / 8; DispatchSizeZ = 1; }
    pass DoFMip      { ComputeShader = DoFMip_CS<8, 8, 1>;    DispatchSizeX = (MIP_W + 7) / 8;           DispatchSizeY = (MIP_H + 7) / 8;           DispatchSizeZ = 1; }
#if DOF_MIP3
    pass DoFMip3     { ComputeShader = DoFMip3_CS<8, 8, 1>;   DispatchSizeX = (MIP3_W + 7) / 8;          DispatchSizeY = (MIP3_H + 7) / 8;          DispatchSizeZ = 1; }
#endif
    pass DoFCoCSmall  { ComputeShader = DoFCoCSmall_CS<8, 8, 1>;  DispatchSizeX = (GATHER_W + 7) / 8;      DispatchSizeY = (GATHER_H + 7) / 8;      DispatchSizeZ = 1; }
    pass DoFDilatePrep { ComputeShader = DoFDilatePrep_CS<8, 8, 1>; DispatchSizeX = (DIL_W + 7) / 8;    DispatchSizeY = (DIL_H + 7) / 8;       DispatchSizeZ = 1; }
    pass DoFDilateV    { ComputeShader = DoFDilateV_CS<8, 8, 1>;    DispatchSizeX = (DIL_W + 7) / 8;    DispatchSizeY = (DIL_H + 7) / 8;       DispatchSizeZ = 1; }
    pass DoFGather    { ComputeShader = DoFGather_CS<8, 8, 1>;  DispatchSizeX = (GATHER_W + 7) / 8;        DispatchSizeY = (GATHER_H + 7) / 8;        DispatchSizeZ = 1; }
    pass DoFVariance  { ComputeShader = DoFVariance_CS<8, 8, 1>; DispatchSizeX = (VAR_W + 7) / 8;          DispatchSizeY = (VAR_H + 7) / 8;           DispatchSizeZ = 1; }
    pass DoFMedianDenoise { ComputeShader = DoFMedianDenoise_CS<8, 8, 1>; DispatchSizeX = (GATHER_W + 7) / 8; DispatchSizeY = (GATHER_H + 7) / 8;      DispatchSizeZ = 1; }
    pass DoFScatter
    {
        VertexShader = DoFScatterVS;
        PixelShader = DoFScatterPS;
        PrimitiveTopology = TRIANGLELIST;
        VertexCount = MAX_SCATTERS * 6;
        RenderTarget0 = TexScatter;
#if DOF_NEAR_SCATTER
        RenderTarget1 = TexScatterNear;
#endif
        ClearRenderTargets = true;
        BlendEnable = true;
        SrcBlend = ONE;
        DestBlend = ONE;
    }
    pass DoFComposite { VertexShader = PostProcessVS; PixelShader = DoFComposite_PS; }
}
