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

    Pipeline, 13 passes (incl. importance, median and scatter), half resolution unless DOF_FULLRES=1

        DoFFocus      one      autofocus: measures a window, smooths and holds the plane
        DoFCoC        full     depth -> signed near and far CoC, in pixels
        DoFColor     half     2x2 downsample weighted by CoC, and the 2x2 CoC reduction with it
        DoFMip       quarter   bilateral second colour level for wide discs, signed CoC in alpha
        DoFCoCSmall   half     small max on the CoC, which stabilizes thin geometry
        DoFDilate     eighth   dilated reach of the near CoC - this is what sets the halo's width
        DoFGather     half     the gather, into separate far and near layers with coverage
        DoFVariance   quarter  per-layer luma variance, for the variance-aware denoise tolerance
        DoFDenoise    half     edge-aware 3x3 over both layers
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
#define SCATTER_W ((BUFFER_WIDTH + 7) / 8)
#define SCATTER_H ((BUFFER_HEIGHT + 7) / 8)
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
#define MIP_W           ((GATHER_W + 1) / 2)
#define MIP_H           ((GATHER_H + 1) / 2)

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
    ui_tooltip = "Stretches the blur vertically, like an anamorphic lens. 1 is off. Ignored with a named HC Camera Link lens; active on its manual row, including Neutral.";
> = 1.0;

// Anamorphic is a property of the glass, so with a lens selected HC Camera Link publishes it and the slider
// above is what a Manual lens uses instead. Neutral bundles the manual lens, so a fresh install keeps the slider:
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
// r = dilated near CoC, g = the tile's max near, b = its max far, a = the tile's luminance contrast.
// Bilinear on r so a halo fades between cells; bounds and contrast are read with a POINT sampler, because
// interpolating a max (or the contrast gate) gives a number that belongs to neither tile.
texture TexDilate  { Width = DIL_W;    Height = DIL_H;    Format = RGBA16F; };
#if DOF_HIGHLIGHT_QUALITY
// Per-tile importance from DoFDilate, then its footprint max from DoFImportance. R16F: one scalar.
texture TexTileImportance { Width = DIL_W; Height = DIL_H; Format = R16F; };
texture TexImportance     { Width = DIL_W; Height = DIL_H; Format = R16F; };
#endif
// The gather radius each texel used. The layers' alpha carries coverage now, so the denoise and the
// upsample read their defocus signal from here.
texture TexGatherCoC { Width = GATHER_W; Height = GATHER_H; Format = R16F; };
texture TexScatterList { Width = SCATTER_W; Height = SCATTER_H; Format = RGBA16F; };
texture TexScatterPos { Width = SCATTER_W; Height = SCATTER_H; Format = RG16F; };
texture TexScatter { Width = GATHER_W; Height = GATHER_H; Format = RGBA16F; };
texture TexScatterMask { Width = GATHER_W; Height = GATHER_H; Format = R16F; };
texture TexFarM  { Width = GATHER_W; Height = GATHER_H; Format = RGBA16F; };
texture TexNearM { Width = GATHER_W; Height = GATHER_H; Format = RGBA16F; };
// Pooling lets ReShade alias these two with another effect's identically-described transient. The saving is exact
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


// Denoised layers, written by DoFDenoise_CS. Pooled with the raw pair above for the same reason.
#if DOF_POOLED
texture TexFarS  < pooled = true; > { Width = GATHER_W; Height = GATHER_H; Format = RGBA16F; };
texture TexNearS < pooled = true; > { Width = GATHER_W; Height = GATHER_H; Format = RGBA16F; };
#else
texture TexFarS  { Width = GATHER_W;    Height = GATHER_H;     Format = RGBA16F; };
texture TexNearS { Width = GATHER_W;    Height = GATHER_H;     Format = RGBA16F; };
#endif

sampler sColorSub { Texture = TexColorSub; AddressU = CLAMP; AddressV = CLAMP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };
sampler sColor { Texture = TexColor; AddressU = CLAMP; AddressV = CLAMP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };
sampler sColorPoint { Texture = TexColor; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };
sampler sColor2 { Texture = TexColor2; AddressU = CLAMP; AddressV = CLAMP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };
// Bilinear on purpose: one fetch brings back the color and the signed CoC averaged over the same 2x2, so a tap's
// classification always describes the footprint its color came from. The full-resolution CoC below carries no
// color to stay paired with, so that one is point-sampled.
sampler sCoC  { Texture = TexCoC;  AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };
sampler sCoCHalf  { Texture = TexCoCHalf;  AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT;  MinFilter = POINT;  MipFilter = POINT; };
sampler sCoCSmall { Texture = TexCoCSmall; AddressU = CLAMP; AddressV = CLAMP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };
sampler sDilate  { Texture = TexDilate;  AddressU = CLAMP; AddressV = CLAMP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };
sampler sDilateTile { Texture = TexDilate; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };
#if DOF_HIGHLIGHT_QUALITY
sampler sTileImportance { Texture = TexTileImportance; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT;  MinFilter = POINT;  MipFilter = POINT; };
sampler sImportance     { Texture = TexImportance;     AddressU = CLAMP; AddressV = CLAMP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };
#endif
sampler sGatherCoC { Texture = TexGatherCoC; AddressU = CLAMP; AddressV = CLAMP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };
sampler sScatterList { Texture = TexScatterList; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };
sampler sScatterPos { Texture = TexScatterPos; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };
sampler sScatterMask { Texture = TexScatterMask; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };
sampler sScatter { Texture = TexScatter; AddressU = CLAMP; AddressV = CLAMP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };
sampler sFarM  { Texture = TexFarM;  AddressU = CLAMP; AddressV = CLAMP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };
sampler sNearM { Texture = TexNearM; AddressU = CLAMP; AddressV = CLAMP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };
sampler sFar  { Texture = TexFar;  AddressU = CLAMP; AddressV = CLAMP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };
sampler sNear { Texture = TexNear; AddressU = CLAMP; AddressV = CLAMP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };
sampler sVariance { Texture = TexVariance; AddressU = CLAMP; AddressV = CLAMP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };
sampler sFarS  { Texture = TexFarS;  AddressU = CLAMP; AddressV = CLAMP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };
sampler sNearS { Texture = TexNearS; AddressU = CLAMP; AddressV = CLAMP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };

storage2D stColor { Texture = TexColor; };
storage2D stColorSub { Texture = TexColorSub; };
storage2D stColor2 { Texture = TexColor2; };
storage2D stCoC  { Texture = TexCoC; };
storage2D stCoCHalf  { Texture = TexCoCHalf; };
storage2D stCoCSmall { Texture = TexCoCSmall; };
storage2D stDilate  { Texture = TexDilate; };
#if DOF_HIGHLIGHT_QUALITY
storage2D stTileImportance { Texture = TexTileImportance; };
storage2D stImportance     { Texture = TexImportance; };
#endif
storage2D stGatherCoC { Texture = TexGatherCoC; };
storage2D stScatterList { Texture = TexScatterList; };
storage2D stScatterPos { Texture = TexScatterPos; };
storage2D stScatterMask { Texture = TexScatterMask; };
storage2D stFarM  { Texture = TexFarM; };
storage2D stNearM { Texture = TexNearM; };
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

    // Diffraction floor: quadrature on the signed magnitude, so the in-focus plane softens too.
    if (Diffraction != 0.0)
    {
        float pitch = max(HCCam_PitchUm(), 1e-3);
        float sigma = Diffraction * 0.42 * 0.55 * max(HCCam_FNumber(), 1.0) / pitch;
        float mag   = abs(signed_px);
        float fl    = sqrt(mag * mag + sigma * sigma);
        float side  = (signed_px > 0.0) ? 1.0 : ((signed_px < 0.0) ? -1.0
                      : ((MaxBlurNear > 0.0) ? 1.0 : -1.0));
        signed_px = side * fl;
    }

    return float2(min(max( signed_px, 0.0), MaxBlurNear),
                  min(max(-signed_px, 0.0), MaxBlurFar));
}

float2 CoCFromSigned(float s)
{
    return float2(max(-s, 0.0), max(s, 0.0));
}

// EFCS exposure ramp across the pupil. Anchors: d_s 7 mm, v_c 6 m/s, 1/4000 s -> 2.33.
float EfcsPupilWeight(float pupilY, float defocusSign, float fNumber, float efcsStrength)
{
    return max(0.0, 1.0 + defocusSign * pupilY * (efcsStrength / max(fNumber, 0.7)));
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

[shader("compute")]
void DoFColor_CS(uint3 tid : SV_DispatchThreadID)
{
    if (!DofActive())
        return;

    if (tid.x >= GATHER_W || tid.y >= GATHER_H)
        return;

    float2 uv  = (float2(tid.xy) + 0.5) * float2(RCP_GATHER_W, RCP_GATHER_H);
    float2 tex = float2(BUFFER_RCP_WIDTH, BUFFER_RCP_HEIGHT) * max((float)(GATHER_DIV - 1), 0.0) * 0.5;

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
    float s0 = c0.y - c0.x, s1 = c1.y - c1.x, s2 = c2.y - c2.x, s3 = c3.y - c3.x;
    float cost0 = abs(s0 - s0) + abs(s0 - s1) + abs(s0 - s2) + abs(s0 - s3);
    float cost1 = abs(s1 - s0) + abs(s1 - s1) + abs(s1 - s2) + abs(s1 - s3);
    float cost2 = abs(s2 - s0) + abs(s2 - s1) + abs(s2 - s2) + abs(s2 - s3);
    float cost3 = abs(s3 - s0) + abs(s3 - s1) + abs(s3 - s2) + abs(s3 - s3);
    float2 coc0 = c0;
    float  bestCost = cost0;
    if (cost1 < bestCost) { bestCost = cost1; coc0 = c1; }
    if (cost2 < bestCost) { bestCost = cost2; coc0 = c2; }
    if (cost3 < bestCost) { bestCost = cost3; coc0 = c3; }

    float3 c      = 0.0;
    float2 cocSum = 0.0;
    float  wsum   = 0.0;
    float  maxNear = 0.0;
    float  maxFar  = 0.0;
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

    float luma = max(c.r, max(c.g, c.b));
    c *= 1.0 / (1.0 + max(luma - HIGHLIGHT_CLAMP, 0.0) / max(HIGHLIGHT_CLAMP, 1.0));

    // Signed and dominant: the sign says which side of focus the texel is on and the magnitude how far,
    // which is all the gather needs from it.
    float  dom = (cocSum.y >= cocSum.x) ? cocSum.y : -cocSum.x;
    tex2Dstore(stColor,  int2(tid.xy), float4(c, dom));
    tex2Dstore(stCoCHalf,  int2(tid.xy), float4(maxNear, maxFar, 0.0, 0.0));

    // The layer buffers are not seeded here: the gather writes every texel of both, including the ones
    // it skips.
}

[shader("compute")]
void DoFScatterPrep_CS(uint3 tid : SV_DispatchThreadID)
{
    if (!DofActive())
        return;
    if (tid.x >= SCATTER_W || tid.y >= SCATTER_H)
        return;
    float3 sumC = 0.0;
    float maxAbsCoc = 0.0;
    float sumWeight = 0.0;
    float bestEnergy = 0.0;
    float2 bestPos = float2(0.5, 0.5);
    int2 base = int2(tid.xy) * TILE_STEP;
    for (int y = 0; y < TILE_STEP; ++y)
        for (int x = 0; x < TILE_STEP; ++x)
        {
            int2 g = base + int2(x, y);
            if (g.x >= GATHER_W || g.y >= GATHER_H)
                continue;
            float2 uv = (float2(g) + 0.5) * float2(RCP_GATHER_W, RCP_GATHER_H);
            float4 c = tex2Dlod(sColor, float4(uv, 0.0, 0.0));
            float lm = max(c.r, max(c.g, c.b));
            float dom = c.a;
            float3 scatterC = 0.0;
            if (lm > 1.5 && dom > 6.0)
            {
                float2 px = float2(BUFFER_RCP_WIDTH, BUFFER_RCP_HEIGHT) * (float)GATHER_DIV;
                float nb = max(max(dot(SampleSharp(uv + float2(px.x, 0.0)), HC_LUMA),
                                   dot(SampleSharp(uv - float2(px.x, 0.0)), HC_LUMA)),
                               max(dot(SampleSharp(uv + float2(0.0, px.y)), HC_LUMA),
                                   dot(SampleSharp(uv - float2(0.0, px.y)), HC_LUMA)));
                if (lm > max(nb * 1.75, 1.5))
                {
                    float excess = max(lm - 1.0, 0.0);
                    scatterC = c.rgb * (excess / max(lm, 1e-4));
                    sumC += scatterC;
                    maxAbsCoc = max(maxAbsCoc, abs(dom));
                    sumWeight += 1.0;
                    float e = max(scatterC.r, max(scatterC.g, scatterC.b));
                    if (e > bestEnergy)
                    {
                        bestEnergy = e;
                        bestPos = (float2(x, y) + 0.5) / (float)TILE_STEP;
                    }
                }
            }
            tex2Dstore(stColorSub, g, float4(c.rgb - scatterC, dom));
            tex2Dstore(stScatterMask, g, float4(max(scatterC.r, max(scatterC.g, scatterC.b)) > 1e-5 ? 1.0 : 0.0, 0.0, 0.0, 0.0));
        }
    tex2Dstore(stScatterList, int2(tid.xy), float4(sumC, maxAbsCoc));
    tex2Dstore(stScatterPos, int2(tid.xy), float4(bestPos, 0.0, 0.0));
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
    const float signedCentre = tex2Dlod(sColor, float4(uv, 0.0, 0.0)).a;
    const float2 coc0 = float2(max(-signedCentre, 0.0), max(signedCentre, 0.0));

    float3 c = 0.0;
    float2 cocSum = 0.0;
    float  wsum = 0.0;
    [unroll]
    for (int dy = 0; dy < 2; ++dy)
    {
        [unroll]
        for (int dx = 0; dx < 2; ++dx)
        {
            const int2 p = clamp(base + int2(dx, dy), int2(0, 0), hi);
            const float4 t = tex2Dlod(sColorPoint, float4((float2(p) + 0.5) * rcp, 0.0, 0.0));
            const float2 coc = float2(max(-t.a, 0.0), max(t.a, 0.0));
            const bool sameSign = ((coc.x > 0.0) == (coc0.x > 0.0)) && ((coc.y > 0.0) == (coc0.y > 0.0));
            const float d = max(abs(coc.x - coc0.x), abs(coc.y - coc0.y));
            const float w = sameSign ? exp2(-d * d * 0.45) : 0.0;
            c      += t.rgb * w;
            cocSum += coc * w;
            wsum   += w;
        }
    }
    // All four weights underflow when one block straddles very large near/far CoCs; fall back to the
    // centre instead of writing 0/0. The old implementation carried this guard.
    if (wsum > 1e-5)
    {
        c      /= wsum;
        cocSum /= wsum;
    }
    else
    {
        c      = tex2Dlod(sColor, float4(uv, 0.0, 0.0)).rgb;
        cocSum = coc0;
    }
    const float luma = max(c.r, max(c.g, c.b));
    c *= 1.0 / (1.0 + max(luma - HIGHLIGHT_CLAMP, 0.0) / max(HIGHLIGHT_CLAMP, 1.0));
    const float dom = (cocSum.y >= cocSum.x) ? cocSum.y : -cocSum.x;
    tex2Dstore(stColor2, int2(tid.xy), float4(c, dom));
}

[shader("compute")]
void DoFCoC_CS(uint3 tid : SV_DispatchThreadID)
{
    // Carry the focus plane forward before DoFFocus_CS can read the texel it would otherwise write.
    if (tid.x == 0 && tid.y == 0)
    {
        AutoFocusCarryForward();
        const bool active = DofActive();
        tex2Dstore(stHC_DoFState, int2(0, 0),
            float4(max(FocusPlane(), 1e-3),
                   active ? 0.0 : -1.0,
                   active ? Petzval : 0.0,
                   (float)(HC_FRAMECOUNT & HC_DOF_STAMP_MASK)));
    }

    if (!DofActive())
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

// Dilation of the near CoC, which is what lets a blurred foreground's halo reach pixels whose own CoC is
// zero. A max filter at one eighth of the frame, read back bilinearly: continuous, where a coarser grid
// quantizes the halo's extent and leaves stair-steps along the silhouette.
[shader("compute")]
void DoFDilate_CS(uint3 tid : SV_DispatchThreadID)
{
    if (!DofActive())
        return;

    if (tid.x >= DIL_W || tid.y >= DIL_H)
        return;

    int2   p   = int2(tid.xy);
    int2   hi  = int2(DIL_W - 1, DIL_H - 1);
    float2 rcp = float2(RCP_GATHER_W, RCP_GATHER_H);   // the source is at gather resolution

    // How many gather texels one dilation cell spans: 8 / GATHER_DIV, so 4 at half resolution and 8 at full.
    const float stepGather = 8.0 / (float)GATHER_DIV;

    // The cell's own bounds, over the gather texels it owns. Feeding these to the gather is what lets a tile
    // whose every pixel is in focus skip the whole spiral - and the composite skip its twelve-fetch upsample.
    float tileNear = 0.0;
    float tileFar  = 0.0;
    float lumMin   = 1e9;
    float lumMax   = 0.0;
    float lumSum   = 0.0;
    const int2 baseG = p * TILE_STEP;

    [unroll]
    for (int ty = 0; ty < TILE_STEP; ++ty)
    {
        [unroll]
        for (int tx = 0; tx < TILE_STEP; ++tx)
        {
            int2   g   = clamp(baseG + int2(tx, ty), int2(0, 0), int2(GATHER_W - 1, GATHER_H - 1));
            float2 guv = (float2(g) + 0.5) * rcp;
            float4 cen = tex2Dlod(sColor, float4(guv, 0.0, 0.0));
            float  c   = cen.a;                                          // signed dominant CoC
            float  lum = dot(cen.rgb, HC_LUMA);
            lumMin = min(lumMin, lum);
            lumMax = max(lumMax, lum);
            lumSum += lum;

            tileFar  = max(tileFar,  c);
            tileNear = max(tileNear, max(-c, tex2Dlod(sCoCSmall, float4(guv, 0.0, 0.0)).r));
        }
    }

    // One cell of padding, and a window sized from the cap. `near >= dist` leaves the first cell outside a halo
    // empty, and sDilate is read bilinearly - so across that boundary the reach interpolates to a value *below*
    // the distance it has to span, the spiral comes out short and the outer part of the halo is never sampled.
    const float reachPx = MaxBlurNear * max(HaloSpread, 1.0);
    const int rad = clamp((int)ceil(reachPx * 0.125) + 1, 1, 9);

    float m = 0.0;
    [loop]
    for (int dy = -rad; dy <= rad; ++dy)
    {
        // A square window around a circle is a quarter wasted work at high settings, and the reach test
        // discards what it finds there anyway.
        const int maxDx = (int)floor(sqrt(max((float)(rad * rad - dy * dy), 0.0)));
        [loop]
        for (int dx = -maxDx; dx <= maxDx; ++dx)
        {
            // The center of the block of gather texels this cell owns.
            float2 c = (float2(clamp(p + int2(dx, dy), int2(0, 0), hi)) * stepGather
                        + 0.5 * stepGather) * rcp;

            // Disc-limited: a foreground's blur reaches its own CoC past its silhouette, so a neighbor
            // only counts while the distance to it is within that CoC.
            //
            // What is stored is the CoC itself, not what is left of it after `dist`: a pixel d past a silhouette
            // needs a spiral of radius d to touch it, and d grows while the CoC does not, so a remaining-reach
            // value would fall below d for everything past half the radius and the outer half of every halo would
            // stop being sampled. Over-reaching only costs taps; `occl` already drops the ones that cannot land.
            // The plateau this leaves is harmless for coverage, because the fraction of the disc that lands goes to
            // zero at the same radius the plateau ends at.
            // A cell farther away than the CoC cap cannot hold a value that reaches, so it need not be
            // fetched: padding by one tile diagonal keeps the disc window conservative.
            float  dist = length(float2((float)dx, (float)dy)) * 8.0;
            if (dist <= reachPx + 11.3)
            {
                float2 qOff = float2(0.25 * stepGather, 0.25 * stepGather) * rcp;
                float near = max(
                    max(tex2Dlod(sCoCSmall, float4(c - qOff, 0.0, 0.0)).x,
                        tex2Dlod(sCoCSmall, float4(c + float2(qOff.x, -qOff.y), 0.0, 0.0)).x),
                    max(tex2Dlod(sCoCSmall, float4(c + float2(-qOff.x, qOff.y), 0.0, 0.0)).x,
                        tex2Dlod(sCoCSmall, float4(c + qOff, 0.0, 0.0)).x));
                m = max(m, (near * max(HaloSpread, 1.0)) >= max(dist - 16.0, 0.0) ? near : 0.0);
            }
        }
    }

    // The dilated value is a max over the neighbourhood, so the tile the gather tests includes any halo that
    // reaches into it - a tile next to a big foreground blur is not skipped. Alpha carries the tile's
    // luminance contrast, used by the gather's low-contrast far-tile tap-budget reduction.
    const float lumMean = lumSum / (float)(TILE_STEP * TILE_STEP);
    const float contrast = (lumMax - lumMin) / max(lumMean, 0.02);
#if DOF_HIGHLIGHT_QUALITY
    const float excess = saturate((lumMax - lumMean) / 0.5);
    const float importance = min(contrast, 8.0) * 0.20 + excess * 0.5;
    tex2Dstore(stTileImportance, p, float4(importance, 0.0, 0.0, 0.0));
#endif
    tex2Dstore(stDilate, p, float4(max(m, 0.0), tileNear, tileFar, contrast));
}

#if DOF_HIGHLIGHT_QUALITY
// Footprint priority: every output pixel whose gather disc can reach a bright/high-contrast source
// tile inherits its importance. The window is the gather reach in 8 px DIL cells, clamped to radius
// 1..9 (about 72 px); extreme near caps above that are under-covered, not mis-trimmed.
[shader("compute")]
void DoFImportance_CS(uint3 tid : SV_DispatchThreadID)
{
    if (!DofActive())
        return;
    if (tid.x >= DIL_W || tid.y >= DIL_H)
        return;

    const int2 p = int2(tid.xy);
    const int2 hi = int2(DIL_W - 1, DIL_H - 1);
    const float2 rcp = float2(1.0 / (float)DIL_W, 1.0 / (float)DIL_H);
    const float reachPx = max(MaxBlurFar, MaxBlurNear * max(HaloSpread, 1.0));
    if (reachPx <= 8.0)
    {
        tex2Dstore(stImportance, int2(tid.xy), float4(0.0, 0.0, 0.0, 0.0));
        return;
    }
    const int rad = clamp((int)ceil(reachPx * 0.125) + 1, 1, 9);

    float m = 0.0;
    [loop]
    for (int dy = -rad; dy <= rad; ++dy)
    {
        const int maxDx = (int)floor(sqrt(max((float)(rad * rad - dy * dy), 0.0)));
        [loop]
        for (int dx = -maxDx; dx <= maxDx; ++dx)
        {
            const int2 q = clamp(p + int2(dx, dy), int2(0, 0), hi);
            m = max(m, tex2Dlod(sTileImportance, float4((float2(q) + 0.5) * rcp, 0.0, 0.0)).r);
        }
    }
    tex2Dstore(stImportance, p, float4(m, 0.0, 0.0, 0.0));
}
#endif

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

GatherTapPlan PlanGatherTap(float2 uv, float2 d0, float t, float rr,
                            float anam, float radiusPx, float rcpR,
                            float nearRMax, float nearReach, float pupilScale, float pixSoft,
                            float fNumRaw, float saStrength,
                            float2 cat, ApertureState pupil,
                            float qField, float2 e_r, float2 e_t,
                            float astig, float coma, bool mip)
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

    // Seidel field aberrations: astigmatism stretches the tap disc along the radial/tangential
    // basis, coma shifts the marginal ring outward along the field radius.
    float2 off = d0 * float2(1.0, anam) * rr;
    if (astig != 0.0 && qField > 0.0)
    {
        float sag = 1.0 - qField * astig;
        float tan = 1.0 + qField * astig;
        off = e_r * (dot(off, e_r) * sag) + e_t * (dot(off, e_t) * tan);
    }
    if (coma != 0.0)
        off += coma * sqrt(qField) * t * radiusPx * e_r;

    // Clamped, not skipped. A dropped tap contributes no weight, so coverage falls away at the
    // frame border and a blurred object at the edge of the screen loses part of its halo; repeating
    // the border texel keeps the weight, which is what the coverage term below depends on.
    float2 suv = saturate(uv + off * float2(RCP_GATHER_W, RCP_GATHER_H));

    // Bilinear, not point: a tap stands for the 2x2 gather texels around it, and point-sampling one of them is
    // what made thin bright lines break into granular aliasing at a large radius. Color and CoC come back from
    // this one fetch, so the classification always describes the footprint the colour was read from.
    float4 tapC;
    [branch]
    if (mip)
    {
        tapC = tex2Dlod(sColor2, float4(suv, 0.0, 0.0));
        // Defensive fallback for a failed/empty quarter-res read: a zero colour with zero CoC has no
        // valid blur source. Re-read the gather level rather than let coverage go black; the case is
        // rare, so the extra branch is off the hot path of every valid tap.
        if (tapC.a == 0.0 && dot(tapC.rgb, tapC.rgb) <= 0.0)
            tapC = tex2Dlod(sColorSub, float4(suv, 0.0, 0.0));
    }
    else
    {
        // Keep the gather level bilinear: point sampling removed the 2x2 antialiasing of every tap
        // across depth/contrast edges and introduced nearest-neighbour staircasing. Cross-plane taps
        // are rejected by the coverage/CoC logic instead.
        tapC = tex2Dlod(sColorSub, float4(suv, 0.0, 0.0));
    }

    float2 scoc = float2(max(-tapC.a, 0.0) * max(HaloSpread, 1.0), max(tapC.a, 0.0));
    float  srad = max(scoc.x, scoc.y) / (float)GATHER_DIV;

    // A tap with no CoC cannot own any of this pixel. Without this the inner spiral taps (rr < 1) still
    // got occl > 0 and sgn = +1, so zero-CoC taps accumulated farW and the far layer claimed coverage
    // it had no color for. The spiral direction is advanced in the loop before this call, so skipping
    // cannot desynchronize it.
        float sgn  = (scoc.y >= scoc.x) ? 1.0 : -1.0;

    // The pupil direction is unstretched; the anamorphic ellipse is only transport.
    float ap = PupilShapeGather(d0 * sqrt(t) * pupilScale * sgn, cat.x, cat.y, pixSoft, pupil);

    // EFCS: the curtain shades the pupil linearly in the vertical pupil coordinate. pupilY is the geometric
    // vertical pupil coordinate (d0 * sqrt(t), unflipped); sgn is the defocus sign and must not also flip it,
    // or sgn * sgn cancels the asymmetry EFCS exists to model.
    if (EFCS != 0.0)
        ap *= EfcsPupilWeight(d0.y * sqrt(t), sgn, fNumRaw, EFCS);

    // Spherical aberration: positive concentrates the energy at the rim of a background disc and softens a
    // foreground rim; negative reverses it. The layer is a normalized average of its taps, so this reshapes
    // the disc without changing how bright it is.
    if (SphericalAberration != 0.0)
    {
        float rNorm2 = saturate(rr * rcpR);
        rNorm2 *= rNorm2;
        // Energy-conserving antisymmetric profile: integral over the disk of 1 + k(2r^2 - 1) is 1.
        // Positive SA brightens the background rim and the foreground core; negative reverses both.
        float k = clamp(SphericalAberration, -1.0, 1.0) * saStrength * ((sgn > 0.0) ? 1.0 : -1.0);
        ap *= 1.0 + k * (2.0 * rNorm2 - 1.0);
    }

    // Weighted by the tap's own brightness. saturate() capped an HDR specular at the same boost as a white
    // SDR pixel, so above 1.0 the term adds headroom instead - identical on an SDR frame, which tops out at 1.
    float lvl = max(tapC.r, max(tapC.g, tapC.b));
    float scatMask = tex2Dlod(sScatterMask, float4(suv, 0.0, 0.0)).r;
    float hl  = 1.0 + HighlightBoost * (1.0 - saturate(scatMask)) * (saturate(lvl) + 0.25 * max(lvl - 1.0, 0.0));

    if (srad <= 1e-4)
    {
        if (nearReach > 0.5 && tapC.a >= 0.0)
        {
            p.sc     = tapC.rgb;
            p.weight = ap * hl;
            p.areaW  = 1.0;
            p.occl   = 1.0;
            p.sgn    = 1.0;
            p.inNear = (rr <= nearRMax) ? 1.0 : 0.0;
            p.coc    = 0.5 / (float)GATHER_DIV;
            p.valid  = 1.0;
        }
        return p;
    }

    float occl = saturate((srad - rr) * (float)GATHER_DIV * 0.5 + 0.5);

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

struct DoFCoverage
{
    float3 aNear;
    float3 aFar;
};

DoFCoverage ResolveDoFCoverage(float3 nearWCov, float3 wAllNear, float3 farW, float3 wAllFar,
                               float3 farHitW, float3 farSide, float nearSide, float own,
                               float nearShare, float nearReach, float centerNear, float centerFar)
{
    float3 farDiscShare = saturate(farW / max(wAllFar, 1e-6));
    float3 farGate = smoothstep(0.0, 0.05, farDiscShare);
    float3 farValid = (centerFar > 0.5)
                    ? step(1e-5, farW) * saturate((centerFar - 0.5) / 1.5) * farGate
                    : saturate(farHitW * 0.5) * farGate;

    // Both layers leave premultiplied by their own coverage, so the composite can simply add them.
    // Geometric, and in [0,1] by construction - but it still has to ramp in over the same 1.5-4 px the far side
    // does, or it steps from nothing to two thirds of a pixel across the gather's cutoff. The gate reads the
    // dilated reach, so a background pixel under a wide halo keeps its full coverage while a surface receding
    // through the band fades in.
    float  nearGate = saturate((nearReach - 1.0) / 1.5);
    float3 aNear    = saturate(nearWCov / max(wAllNear, 1e-6)) * nearGate;
    float3 bgValid = (centerNear > 0.5 && nearReach > 0.5)
                   ? max(farSide * farValid, step(1e-5, farW) * nearGate)
                   : (farSide * farValid);
    float3 aFar  = saturate(1.0 - aNear) * bgValid;
    float3 rests = saturate(1.0 - aNear - aFar) * own;
    if (wAllNear.g <= 1e-6)
        aNear += rests * nearShare * nearGate;
    aFar  += rests * (1.0 - nearShare) * bgValid;
    DoFCoverage cov;
    cov.aNear = aNear;
    cov.aFar  = aFar;
    return cov;

}


// Shirley-Chiu concentric square-to-disk map (R2 low-discrepancy directions).
float2 ShirleyChiuDisk(float2 u)
{
    u = u * 2.0 - 1.0;
    if (dot(u, u) <= 1e-12)
        return float2(0.0, 0.0);
    float r, phi;
    if (abs(u.x) > abs(u.y))
    {
        r = u.x;
        phi = 0.78539816339 * (u.y / u.x);
    }
    else
    {
        r = u.y;
        phi = 1.57079632679 - 0.78539816339 * (u.x / u.y);
    }
    float s, c;
    sincos(phi, s, c);
    return r * float2(c, s);
}

struct DoFScatterVSOut
{
    float4 pos : SV_Position;
    float3 col : TEXCOORD0;
    float2 qUv : TEXCOORD1;
    float  signedCoc : TEXCOORD2;
    float2 uv : TEXCOORD3;
    float2 cat : TEXCOORD4;
};

DoFScatterVSOut DoFScatterVS(uint vid : SV_VertexID)
{
    DoFScatterVSOut o;
    o.pos = float4(0.0, 0.0, -2.0, 1.0);
    o.col = 0.0;
    o.qUv = float2(0.0, 0.0);
    o.signedCoc = 0.0;
    o.uv = float2(0.0, 0.0);
    o.cat = float2(0.0, 0.0);
    uint quad = vid / 6u;
    uint k = vid % 6u;
    int2 cell = int2(quad % (uint)SCATTER_W, quad / (uint)SCATTER_W);
    float4 d = tex2Dlod(sScatterList, float4((float2(cell) + 0.5) / float2(SCATTER_W, SCATTER_H), 0.0, 0.0));
    float absCoc = abs(d.a);
    if (max(d.r, max(d.g, d.b)) <= 1e-5 || absCoc < 6.0)
        return o;
    static const float2 Q[6] = {
        float2(-1.0, -1.0), float2(1.0, -1.0), float2(-1.0, 1.0),
        float2(-1.0, 1.0), float2(1.0, -1.0), float2(1.0, 1.0)
    };
    float2 corner = Q[k];
    float2 sp = tex2Dlod(sScatterPos, float4((float2(cell) + 0.5) / float2(SCATTER_W, SCATTER_H), 0.0, 0.0)).rg;
    float2 center = (float2(cell) + sp) * float2((float)TILE_STEP / (float)GATHER_W, (float)TILE_STEP / (float)GATHER_H);
    float2 extent = absCoc * float2(BUFFER_RCP_WIDTH, BUFFER_RCP_HEIGHT * HCLensAnamorphic());
    float2 p = center + corner * extent;
    o.pos = float4(p.x * 2.0 - 1.0, 1.0 - p.y * 2.0, 0.0, 1.0);
    float rs = absCoc / (float)GATHER_DIV;
    o.col = d.rgb / max(3.14159265 * rs * rs, 1.0);
    o.qUv = corner * 0.5 + 0.5;
    o.signedCoc = d.a;
    o.uv = center;
    o.cat = CatEyeAtField(center, HCCam_CatEye(), HCCam_CatEyeStart());
    return o;
}

float4 DoFScatterPS(DoFScatterVSOut i) : SV_Target
{
    float2 q = i.qUv * 2.0 - 1.0;
    ApertureState pupil = LoadAperture();
    float sgn = (i.signedCoc >= 0.0) ? 1.0 : -1.0;
    float shape = PupilShapeGather(q * pupil.size * 0.5 * sgn, i.cat.x, i.cat.y, 0.02, pupil);
    float fN = max(HCCam_FNumber(), 1.0);
    if (EFCS != 0.0)
        shape *= EfcsPupilWeight(q.y, sgn, fN, EFCS);
    if (SphericalAberration != 0.0)
    {
        float r2 = saturate(dot(q, q));
        float saStrength = abs(SphericalAberration) * min((2.8 / fN) * (2.8 / fN), 1.0);
        float saK = clamp(SphericalAberration, -1.0, 1.0) * saStrength * sgn;
        shape *= 1.0 + saK * (2.0 * r2 - 1.0);
    }
    return float4(i.col * shape, 1.0);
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
            float4 nb = tex2Dlod(sDilateTile, float4((float2(clamp(tile + int2(mx, my), int2(0, 0),
                            int2(DIL_W - 1, DIL_H - 1))) + 0.5) * float2(1.0 / (float)DIL_W,
                            1.0 / (float)DIL_H), 0.0, 0.0));
            mixedNear = max(mixedNear, max(nb.g, nb.r));
            mixedFar  = max(mixedFar, nb.b);
        }
    const bool mixedTile = (mixedNear >= 0.5) && (mixedFar >= 0.5);
    const bool mip = (tileMax >= DOF_MIP_MIN_PX * (float)GATHER_DIV) && !mixedTile;

    // A tile with no near ownership can run the scalar far-only path: no near accumulators, no near
    // coverage, and the near layer is left empty for the composite. The flag is per dilate tile, so it
    // is uniform across every thread of a full-res workgroup and across a 2x2 tile group at half-res.
    const bool farOnly = (max(bounds.g, bounds.r) < 0.5);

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
    const float hiScale = 1.0 + priority;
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
    const float  radiusTaps = (mip ? radiusPx * (1.0 - 0.4 * reduce) : radiusPx);
    float  tapsExact  = clamp((float)TAP_COUNT * sqrt(max(radiusTaps, 1.0) / 6.0)
                                    * sqrt(max(anam, 0.01)) * tapScale,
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
    float  saStrength = abs(SphericalAberration) * min((2.8 / fN) * (2.8 / fN), 1.0);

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
    float3 farW   = 0.0, nearW   = 0.0;
    float3 wAllFar = 0.0;
    float3 farHitW = 0.0;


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
        float farHitS = 0.0;
        const int RB = 6;
        float3 farRingC[RB];
        float  farRingW[RB], farRingCoc[RB], farRingN[RB];
        [unroll]
        for (int r = 0; r < RB; ++r)
        {
            farRingC[r] = 0.0; farRingW[r] = 0.0; farRingCoc[r] = 0.0;
            farRingN[r] = 0.0;
        }
        [loop]
        for (int i = 0; i < (int)taps; ++i)
        {
            float t, rr, zoneScale;
            if (i < nearTaps)
            {
                float u = ((float)i + 0.5) / (float)nearTaps;
                rr = sqrt(u) * nearRMax;
                t = saturate((rr * rcpR) * (rr * rcpR));
                zoneScale = nearAreaFrac * ((float)totalTaps / (float)nearTaps);
            }
            else
            {
                float u = ((float)(i - nearTaps) + 0.5) / (float)farTaps;
                t = (nearTaps > 0) ? lerp(nearAreaFrac, 1.0, u) : u;
                rr = sqrt(t) * radiusPx;
                zoneScale = (nearTaps > 0) ? (1.0 - nearAreaFrac) * ((float)totalTaps / (float)farTaps) : 1.0;
            }
            float2 r2 = frac(float2(0.7548776662, 0.5698402909) * (float)(i + 1)
                           + float2(ign * 0.7548776662, ign * 0.5698402909));
            float2 disk = ShirleyChiuDisk(r2);
            float2 d0 = (dot(disk, disk) > 1e-8) ? normalize(disk) : float2(1.0, 0.0);

            GatherTapPlan tap = PlanGatherTap(uv, d0, t, rr, anam, radiusPx, rcpR, nearRMax,
                                              nearReach, pupilScale, pixSoft, fNumRaw, saStrength,
                                              cat, pupil, qField, e_r, e_t,
                                              Astigmatism, Coma, mip);
            float refOccl = saturate((nearRMax - rr) * (float)GATHER_DIV * 0.5 + 0.5);
            if (!farOnly)
                wAllNearS += zoneScale * refOccl;
            if (tap.valid <= 0.0)
                continue;
            // Mirror hole-fill: keep the far tap intact and add a separate near contribution from the
            // opposite foreground hit; never overwrite/drop the background sample.
            GatherTapPlan mirrorTap;
            bool hasMirror = false;
            if (tap.sgn > 0.0 && nearReach > 0.5 && rr <= nearRMax)
            {
                GatherTapPlan mt = PlanGatherTap(uv, -d0, t, rr, anam, radiusPx, rcpR, nearRMax,
                                                 nearReach, pupilScale, pixSoft, fNumRaw, saStrength,
                                                 cat, pupil, qField, e_r, e_t,
                                                 Astigmatism, Coma, mip);
                if (mt.valid > 0.0 && mt.sgn < 0.0 && mt.weight > 1e-4)
                {
                    mirrorTap = mt;
                    hasMirror = true;
                }
            }
            tap.weight *= zoneScale;
            float tapOccl = (tap.sgn > 0.0 && nearReach > 0.5 && rr <= nearRMax) ? 1.0 : tap.occl;
            float farSupport = (tap.sgn > 0.0 && cocCenter.y > 0.5 && nearReach <= 0.5)
                             ? saturate((tap.coc * (float)GATHER_DIV - cocCenter.y * 0.35) * 0.5 + 0.5) : 1.0;
            tap.weight *= farSupport;
            float baseWeight = tap.weight;
            if (tap.sgn > 0.0)
            {
                wAllFarS += baseWeight * tap.areaW;
                farHitS += baseWeight * tapOccl;
            }
            float wNoArea = baseWeight;

            float wc = wNoArea * tap.areaW * tapOccl;
            if (wc <= 0.0)
                continue;

            if (tap.sgn > 0.0)
            {
                farSum += tap.sc * wc;
                farWS  += wc;
                if (mixedTile)
                {
                    int rb = min((int)(t * (float)RB), RB - 1);
                    farRingC[rb] += tap.sc * wc;
                    farRingW[rb] += wc;
                    farRingCoc[rb] += tap.coc * wc;
                    farRingN[rb] += zoneScale;
                }
            }
            else if (!farOnly)
            {
                nearSum += tap.sc * wc;
                nearWS  += wc;
                if (tap.inNear > 0.5)
                    nearWCovS += zoneScale * tap.occl;
            }
            if (hasMirror && !farOnly)
            {
                float mw = mirrorTap.weight * zoneScale * mirrorTap.areaW * mirrorTap.occl;
                if (mw > 0.0)
                {
                    nearSum += mirrorTap.sc * mw;
                    nearWS  += mw;
                    if (mirrorTap.inNear > 0.5)
                        nearWCovS += zoneScale * mirrorTap.occl;
                }
            }
        }
        if (mixedTile)
        {
            const float expectedRing = max((float)farTaps / (float)RB, 1.0) * (1.0 - nearAreaFrac);
            float3 mC = 0.0; float mW = 0.0, mCoc = 0.0;
            [unroll]
            for (int r = RB - 1; r >= 0; --r)
            {
                float rw = farRingW[r];
                if (rw > 1e-6)
                {
                    float rc = farRingCoc[r] / rw;
                    float ringOpacity = saturate(farRingN[r] / expectedRing);
                    float occ = (mW > 1e-6) ? saturate((mCoc / mW - rc) * (float)GATHER_DIV * 0.5) : 0.0;
                    float prevFactor = (mW > 1e-6) ? saturate(1.0 - ringOpacity * occ) : 0.0;
                    mC = mC * prevFactor + farRingC[r];
                    mCoc = mCoc * prevFactor + farRingCoc[r];
                    mW = mW * prevFactor + rw;
                }
            }
            if (mW > 1e-6) { farSum = mC; farWS = mW; }
        }
        farW     = farWS.xxx;
        nearW    = nearWS.xxx;
        wAllNear = wAllNearS.xxx;
        nearWCov = nearWCovS.xxx;
        wAllFar  = wAllFarS.xxx;
        farHitW  = farHitS.xxx;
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
    // Ownership: only a texel that already has foreground presence may use the 3x3 max.
    float  nearEff   = (cocCenter.x > 0.25 || coCHalf.g > 0.5) ? max(cocCenter.x, coCHalf.g) : 0.0;
    // The ramp starts where the gather early-outs (1.5 px) and reaches full ownership at 4 px.
    float  nearSide  = saturate((nearEff - 1.0) / 1.5);
    float  farSide   = saturate((cocCenter.y - 1.0) / 1.5);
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
    DoFCoverage cov = ResolveDoFCoverage(nearWCov, wAllNear, farW, wAllFar, farHitW,
                                           farSide, nearSide, own, nearShare, nearReach, cocCenter.x, cocCenter.y);
    float3 aNear = cov.aNear;
    float3 aFar  = cov.aFar;

    tex2Dstore(stFar,       int2(tid.xy), float4(farOut * aFar, dot(aFar, HC_LUMA)));
    tex2Dstore(stNear,      int2(tid.xy), float4(nearOut * aNear, dot(aNear, HC_LUMA)));
    tex2Dstore(stGatherCoC, int2(tid.xy), float4(signedCentre, 0.0, 0.0, 0.0));
}

// Per-layer luma variance over a 3x3 of gather texels, at a quarter of the frame. It exists because the
// variance-aware tolerance needs a variance, and there is no way to get one from the denoise's own taps
// without either fetching them twice or holding sixteen float4s in registers. A quarter-res 3x3 sees a
// 6x6 gather neighborhood, about the correlation length of the gather's grain, and costs a fraction of
// the pass it feeds. Skipped when the control is off, in which case the texture is stale and unread.
float4 Median9(float4 v[9])
{
    // Keep these as real loops: fxc cannot unroll the data-dependent insertion loop.
    for (int i = 1; i < 9; ++i)
    {
        float4 key = v[i];
        int j = i - 1;
        float keyL = dot(key.rgb, HC_LUMA);
        for (; j >= 0 && dot(v[j].rgb, HC_LUMA) > keyL; --j)
            v[j + 1] = v[j];
        v[j + 1] = key;
    }
    return v[4];
}

[shader("compute")]
void DoFMedian_CS(uint3 tid : SV_DispatchThreadID)
{
    if (!DofActive())
        return;
    if (tid.x >= GATHER_W || tid.y >= GATHER_H)
        return;
    int2 p = int2(tid.xy);
    float2 uvC = (float2(p) + 0.5) * float2(RCP_GATHER_W, RCP_GATHER_H);
    float4 fC = tex2Dlod(sFar,  float4(uvC, 0.0, 0.0));
    float4 nC = tex2Dlod(sNear, float4(uvC, 0.0, 0.0));
    int2 hi = int2(GATHER_W - 1, GATHER_H - 1);
    int2 mt = p / (4 * (2 / GATHER_DIV));
    float4 dt = tex2Dlod(sDilateTile, float4((float2(mt) + 0.5) * float2(1.0 / (float)DIL_W, 1.0 / (float)DIL_H), 0.0, 0.0));
    float tileMaxM = max(dt.r, max(dt.g, dt.b));
    if (Denoise <= 0.0 || tileMaxM < 3.0)
    {
        tex2Dstore(stFarM,  p, fC);
        tex2Dstore(stNearM, p, nC);
        return;
    }
    float4 fv[9], nv[9];
    [unroll]
    for (int y = 0; y < 3; ++y)
    {
        [unroll]
        for (int x = 0; x < 3; ++x)
        {
            int2 q = clamp(p + int2(x - 1, y - 1), int2(0, 0), hi);
            float2 uv = (float2(q) + 0.5) * float2(RCP_GATHER_W, RCP_GATHER_H);
            float4 fs = tex2Dlod(sFar,  float4(uv, 0.0, 0.0));
            float4 ns = tex2Dlod(sNear, float4(uv, 0.0, 0.0));
            fv[y * 3 + x] = (abs(fs.a - fC.a) < 0.25) ? fs : fC;
            nv[y * 3 + x] = (abs(ns.a - nC.a) < 0.25) ? ns : nC;
        }
    }
    tex2Dstore(stFarM,  p, lerp(fC, Median9(fv), saturate(Denoise * 2.0)));
    tex2Dstore(stNearM, p, lerp(nC, Median9(nv), saturate(Denoise * 2.0)));
}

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
    float2 c  = (float2(tid.xy) + 0.5) * (float)(4 / GATHER_DIV);
    float2 hi = float2((float)(GATHER_W - 1), (float)(GATHER_H - 1));

    float fSum = 0.0, fSq = 0.0;
    float nSum = 0.0, nSq = 0.0;

    [unroll]
    for (int dy = -1; dy <= 1; ++dy)
    {
        [unroll]
        for (int dx = -1; dx <= 1; ++dx)
        {
            float2 g = min(max(c + float2((float)dx, (float)dy), float2(0.0, 0.0)), hi);
            float2 uv = g * float2(RCP_GATHER_W, RCP_GATHER_H);

            float lf = dot(tex2Dlod(sFarM,  float4(uv, 0.0, 0.0)).rgb, HC_LUMA);
            float ln = dot(tex2Dlod(sNearM, float4(uv, 0.0, 0.0)).rgb, HC_LUMA);

            fSum += lf;  fSq += lf * lf;
            nSum += ln;  nSq += ln * ln;
        }
    }

    const float NINTH = 1.0 / 9.0;
    float fMean = fSum * NINTH;
    float nMean = nSum * NINTH;

    tex2Dstore(stVariance, int2(tid.xy),
               float4(max(fSq * NINTH - fMean * fMean, 0.0),
                      max(nSq * NINTH - nMean * nMean, 0.0), 0.0, 1.0));
}

// Edge-aware 3x3 after the a-trous pass: taps weighted by agreement on defocus,
// coverage and luminance, so sampling noise averages out without crossing a silhouette or layer edge.
// The weights, the seed and the overshoot clamp live in HC_Denoise.fxh; what stays here is the part that
// is specific to this effect - two payloads and one guide, fetched once per tap and shared between two
// accumulators.

// One tap, written out eight times by the pass below: a stacked [unroll] over a body with `continue` is a
// shape DXC refuses to unroll.
void DenoiseTap(float2 t, float coc0, float n0a, float f0a, float nearDil0, float lumStop, float2 variance,
                inout DenoiseAccum fAcc, inout DenoiseAccum nAcc)
{
    float4 ft = tex2Dlod(sFarM,       float4(t, 0.0, 0.0));
    float4 nt = tex2Dlod(sNearM,      float4(t, 0.0, 0.0));
    float  g  = abs(tex2Dlod(sGatherCoC, float4(t, 0.0, 0.0)).r);
    float  nd = tex2Dlod(sDilate,    float4(t, 0.0, 0.0)).r;


    // Far layer: defocus range plus its coverage fade. Two separate stops, one shared payload weight.
    DenoiseAddTwoGuidesVariance(fAcc, ft,
                                g, coc0, 0.16,    ft.a, f0a, 4.0,
                                lumStop, variance.r, DenoiseVariance, Denoise);

    // Near layer: coverage boundary plus its own near CoC. Coverage alone could exchange grain between
    // two near-blurred surfaces at different blur radii; the total gather reach would be dominated by a
    // far halo at the same pixel.
    DenoiseAddTwoGuidesVariance(nAcc, nt,
                                nt.a, n0a, 2.5,   nd, nearDil0, 0.06,
                                lumStop, variance.g, DenoiseVariance, Denoise);
}

// The tap's uv. Uses the caller's p, hi and rcp, which exist only to keep eight calls short.
#define DN_TEXEL(dx, dy) ((float2(clamp(p + int2(dx, dy), int2(0, 0), hi)) + 0.5) * rcp)

[shader("compute")]
void DoFDenoise_CS(uint3 tid : SV_DispatchThreadID)
{
    if (!DofActive())
        return;

    if (tid.x >= GATHER_W || tid.y >= GATHER_H)
        return;

    int2   p   = int2(tid.xy);
    int2   hi  = int2(GATHER_W - 1, GATHER_H - 1);
    float2 rcp = float2(RCP_GATHER_W, RCP_GATHER_H);
    float2 uv  = (float2(p) + 0.5) * rcp;

    float4 f0 = tex2Dlod(sFarM,  float4(uv, 0.0, 0.0));
    float4 n0 = tex2Dlod(sNearM, float4(uv, 0.0, 0.0));
    float  coc0     = abs(tex2Dlod(sGatherCoC, float4(uv, 0.0, 0.0)).r);
    float  nearDil0 = tex2Dlod(sDilate,    float4(uv, 0.0, 0.0)).r;

    if (Denoise <= 0.0 || max(coc0, nearDil0) < 1.5)
    {
        tex2Dstore(stFarS,  p, f0);
        tex2Dstore(stNearS, p, n0);
        return;
    }

    // Luminance tolerance in linear luma. A wide disc is sampled by fewer taps per unit area, so it
    // has more variance and may look further afield for samples that agree with it.
    // Tied to the local level as well as to the radius: a flat dark bokeh disc has almost no variance to
    // smooth, and a tolerance that big turns its polygonal rim into a circle.
    float peakLuma = max(dot(f0.rgb, HC_LUMA), dot(n0.rgb, HC_LUMA));
    float lumStop  = 0.03 + 0.08 * peakLuma + 0.05 * max(f0.a, n0.a);

    // The tolerance inflation comes from the quarter-res pre-pass, read bilinearly so one value serves
    // this pixel's whole 3x3.
    float2 variance = float2(0.0, 0.0);
    [branch]
    if (DenoiseVariance > 0.0)
        variance = tex2Dlod(sVariance, float4(uv, 0.0, 0.0)).rg;

    DenoiseAccum fAcc = DenoiseSeed(f0);
    DenoiseAccum nAcc = DenoiseSeed(n0);

    DenoiseTap(DN_TEXEL(-1, -1), coc0, n0.a, f0.a, nearDil0, lumStop, variance, fAcc, nAcc);
    DenoiseTap(DN_TEXEL( 0, -1), coc0, n0.a, f0.a, nearDil0, lumStop, variance, fAcc, nAcc);
    DenoiseTap(DN_TEXEL( 1, -1), coc0, n0.a, f0.a, nearDil0, lumStop, variance, fAcc, nAcc);
    DenoiseTap(DN_TEXEL(-1,  0), coc0, n0.a, f0.a, nearDil0, lumStop, variance, fAcc, nAcc);
    DenoiseTap(DN_TEXEL( 1,  0), coc0, n0.a, f0.a, nearDil0, lumStop, variance, fAcc, nAcc);
    DenoiseTap(DN_TEXEL(-1,  1), coc0, n0.a, f0.a, nearDil0, lumStop, variance, fAcc, nAcc);
    DenoiseTap(DN_TEXEL( 0,  1), coc0, n0.a, f0.a, nearDil0, lumStop, variance, fAcc, nAcc);
    DenoiseTap(DN_TEXEL( 1,  1), coc0, n0.a, f0.a, nearDil0, lumStop, variance, fAcc, nAcc);

    // The far layer takes the overshoot clamp; the near layer is premultiplied by a coverage and is left
    // as it was, which is also what the shipped look was tuned against. DenoiseResolve filters .rgba
    // together, so premultiplied colour and alpha stay consistent; no post-resolve alpha override.
    tex2Dstore(stFarS,  p, DenoiseResolve(fAcc, true));
    tex2Dstore(stNearS, p, DenoiseResolve(nAcc, false));
}

// Validity-aware upsample: each corner weighted by defocus agreement, so a texel from the other side
// of a depth step is not used.
void UpSampleLayers(float2 uv, float2 coc, bool nearPresent, bool farPresent,
                    out float4 farOut, out float4 nearOut, out float farLayerVisible)
{
    float2 g  = uv * float2(GATHER_W, GATHER_H) - 0.5;
    float2 b  = floor(g);
    float2 f  = g - b;
    float2 hi = float2(GATHER_W - 1, GATHER_H - 1);

    const float ownSigned = coc.y - coc.x;
    float4 fs = 0.0, ns = 0.0;
    float  wsF = 0.0, wsN = 0.0;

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
            float  tcFar    = max(tcSigned, 0.0);

            float2 bw   = float2((dx == 0) ? (1.0 - f.x) : f.x, (dy == 0) ? (1.0 - f.y) : f.y);
            float  bwxy = bw.x * bw.y;

            float  tcNear = max(-tcSigned, 0.0);
            float  nearAgree = (coc.x > 0.0)
                             ? exp2(-abs(tcNear - coc.x) * 0.75) * step(1e-4, nt.a)
                             : 1.0;
            float  wNear = bwxy * nearAgree;
            float  wFar  = bwxy * ((coc.x > 0.0) ? step(1e-4, ft.a) : saturate(sqrt(coc.y / max(tcFar, 1.0))));

            fs  += ft * wFar;
            ns  += nt * wNear;
            wsF += wFar;
            wsN += wNear;
        }
    }

    // One visibility contract for far upsample, bridge clamp and scatter gate.
    float invWF = 1.0 / max(wsF, 1e-30);
    farOut = fs * invWF;
    float farPresentGate = saturate(wsF * 2.0);
    float farCocRamp     = saturate(coc.y * 2.0);
    float farNearBleed   = saturate(coc.x * 2.0) * step(1e-4, farOut.a);
    farLayerVisible = max(farNearBleed, farCocRamp * farPresentGate);
    farOut *= farLayerVisible;
    nearOut = ns / max(wsN, 1e-30);

}

// The largest defocus bound published for one tile, point-sampled: a max must never be interpolated.
float Bounds1(int2 tile, float2 rcp)
{
    float4 b = tex2Dlod(sDilateTile, float4((float2(tile) + 0.5) * rcp, 0.0, 0.0));
    return max(b.r, max(b.g, b.b));
}

float4 DoFCompositeInner(float4 vpos : SV_Position, float2 uv : TEXCOORD0) : SV_Target
{
    float3 sharp = SampleSharp(uv);
    float2 coc   = CoCFromSigned(tex2Dlod(sCoC, float4(uv, 0.0, 0.0)).r);

    if (DebugView == 1)
        return float4(coc.x / max(MaxBlurNear, 1e-3), coc.y / max(MaxBlurFar, 1e-3), 0.0, 1.0);

    if (DebugView == 2)
        return float4(tex2Dlod(sDilate, float4(uv, 0.0, 0.0)).rrr / max(MaxBlurNear, 1e-3), 1.0);

    if (DebugView == 3)
    {
        ApertureState pupil = LoadAperture();
        float2 cat = CatEyeAtField(uv, HCCam_CatEye(), HCCam_CatEyeStart());
        float2 d   = (uv - 0.5) * pupil.size;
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
        return float4(FromBlendSpace(sharp), 1.0);
    }

    float  ownCoc = max(coc.x, coc.y);

    // Sharp, and surrounded by sharp: nothing here is touched. The entry `sharp` has already gone through
    // ToBlendSpace; the transfer pair round-trips it to buffer space for the bypass. The pow/clamp round-trip
    // is visually equivalent and preserves the 8-bit result, though it is not bit-identical in linear-blend
    // mode (float error ~1e-7), so the bypass reuses the entry sample rather than fetching the buffer again.
    //
    // The guard is `ownCoc`, the same quantity the bridge's `small` is built from, and not the tile test on
    // its own: a surface sitting at 0.6 to 1.4 px of defocus has an empty tile and still needs the bridge, so
    // `tMax < 1.5` alone would skip the blur on exactly the gentle transitions the bridge exists for. Below
    // 0.5 px `small` is saturate(negative) - exactly zero - so the bridge cannot fire. The two constants are
    // tied: the bridge needs ownCoc > 0.53, and this is stricter.
    if (DebugView == 0 && !FocusHelper && ownCoc < 0.5)
    {
        int2   st = min(int2(vpos.xy) >> 3, int2(DIL_W - 1, DIL_H - 1));
        float4 sb = tex2Dlod(sDilateTile, float4((float2(st) + 0.5) * float2(1.0 / (float)DIL_W,
                                                           1.0 / (float)DIL_H), 0.0, 0.0));
        if (max(sb.r, max(sb.g, sb.b)) < 1.5)
            return float4(FromBlendSpace(sharp), 1.0);   // reuse the entry sample; same alpha the normal path writes
    }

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
    bool nearPresent = max(max(max(bA.g, bA.r), max(bB.g, bB.r)),
                           max(max(bC.g, bC.r), max(bD.g, bD.r))) > 1e-4;
    bool farPresent  = nearPresent || max(max(bA.b, bB.b), max(bC.b, bD.b)) > 1e-4;
    float4 farT   = 0.0, nearT = 0.0;
    float  farLayerVisible = 0.0;
    if (tMax >= 1.5)
    {
        UpSampleLayers(uv, coc, nearPresent, farPresent, farT, nearT, farLayerVisible);
    }

    if (DebugView == 6)
        return float4(tex2Dlod(sColor, float4(uv, 0.0, 0.0)).rgb, 1.0);

    if (DebugView == 4)
        return float4(nearT.rgb, 1.0);
    if (DebugView == 5)
        return float4(farT.rgb, 1.0);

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
        // R2/Shirley-Chiu disk samples over the 0.5-3.5 px band; the disc is elliptical under Anamorphic.
        const float anam = HCLensAnamorphic();
        float2 ring = float2(BUFFER_RCP_WIDTH, BUFFER_RCP_HEIGHT * anam) * clamp(ownCoc, 0.5, 3.5);
        float  ign  = frac(52.9829189 * frac(dot(vpos.xy, float2(0.06711056, 0.00583715))));

        // Signed: a near-blurred pixel and a far-blurred one of the same magnitude have the same max, so
        // comparing magnitudes let them donate to each other straight through the focus plane.
        const float ownSigned = coc.y - coc.x;
        float3 b  = SampleSharp(uv);
        float  bw = 1.0;

        [loop]
        for (int k = 0; k < 12; ++k)
        {
            float2 r2 = frac(float2(0.7548776662, 0.5698402909) * (float)(k + 1)
                           + float2(ign * 0.7548776662, ign * 0.5698402909));
            float2 bd = ShirleyChiuDisk(r2);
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
        // neighborhood so it cannot flicker on specular highlights or alpha foliage.
        int2 hc = int2(floor(uv * float2(GATHER_W, GATHER_H) - 0.5));
        int2 hiG = int2(GATHER_W - 1, GATHER_H - 1);
        float4 hmin = float4(1e9, 1e9, 1e9, 1e9);
        float4 hmax = float4(-1e9, -1e9, -1e9, -1e9);
        [unroll]
        for (int cy = 0; cy <= 1; ++cy)
        {
            [unroll]
            for (int cx = 0; cx <= 1; ++cx)
            {
                int2 q = clamp(hc + int2(cx, cy), int2(0, 0), hiG);
                float4 hv = tex2Dlod(sFarS, float4((float2(q) + 0.5) * float2(RCP_GATHER_W, RCP_GATHER_H), 0.0, 0.0))
                          + tex2Dlod(sNearS, float4((float2(q) + 0.5) * float2(RCP_GATHER_W, RCP_GATHER_H), 0.0, 0.0));
                float4 hu = float4(hv.rgb / max(hv.a, 1e-4), hv.a);
                hmin = min(hmin, hu);
                hmax = max(hmax, hu);
            }
        }
        if (ownSigned > 0.0 && aNear < 0.05 && aFar > 0.25 && hmin.a > 0.15)
            bridgeColor = clamp(bridgeColor, 0.95 * hmin.rgb, 1.05 * hmax.rgb);
        color = lerp(color, bridgeColor, small);
    }

    // One addition: both layers arrive premultiplied by complementary coverages, so the remainder is
    // the sharp frame. A halo ends where the foreground's samples stop reaching.
    float4 sc = tex2Dlod(sScatter, float4(uv, 0.0, 0.0));
    float scatterGate = saturate(aFar) * farLayerVisible;
    color = color * uncovered + nearT.rgb + farT.rgb + sc.rgb * scatterGate;

    // A NaN upstream would turn the whole frame black.
    color = (dot(color, color) < 3.0e38) ? color : sharp;

    color = FromBlendSpace(color);

    // Focus helper: peaking, white where the pixel is sharp enough to see and nothing elsewhere, over the
    // final image only. A fixed half, so what is behind the highlight stays readable.
    // Feathered: a hard cutoff at one pixel draws a contour exactly where the near ramp is weakest.
    if (DebugView == 0 && FocusHelper && max(coc.x, coc.y) < 1.2)
        color = lerp(color, 1.0, 0.5 * smoothstep(1.2, 0.3, max(coc.x, coc.y)));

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
    pass DoFColor    { ComputeShader = DoFColor_CS<16, 16, 1>; DispatchSizeX = (GATHER_W + 15) / 16;     DispatchSizeY = (GATHER_H + 15) / 16;     DispatchSizeZ = 1; }
    pass DoFScatterPrep { ComputeShader = DoFScatterPrep_CS<8, 8, 1>; DispatchSizeX = (SCATTER_W + 7) / 8; DispatchSizeY = (SCATTER_H + 7) / 8; DispatchSizeZ = 1; }
    pass DoFMip      { ComputeShader = DoFMip_CS<8, 8, 1>;    DispatchSizeX = (MIP_W + 7) / 8;           DispatchSizeY = (MIP_H + 7) / 8;           DispatchSizeZ = 1; }
    pass DoFCoCSmall  { ComputeShader = DoFCoCSmall_CS<8, 8, 1>;  DispatchSizeX = (GATHER_W + 7) / 8;      DispatchSizeY = (GATHER_H + 7) / 8;      DispatchSizeZ = 1; }
    pass DoFDilate    { ComputeShader = DoFDilate_CS<8, 8, 1>;  DispatchSizeX = (DIL_W + 7) / 8;         DispatchSizeY = (DIL_H + 7) / 8;         DispatchSizeZ = 1; }
#if DOF_HIGHLIGHT_QUALITY
    pass DoFImportance { ComputeShader = DoFImportance_CS<8, 8, 1>; DispatchSizeX = (DIL_W + 7) / 8;      DispatchSizeY = (DIL_H + 7) / 8;      DispatchSizeZ = 1; }
#endif
    pass DoFGather    { ComputeShader = DoFGather_CS<8, 8, 1>;  DispatchSizeX = (GATHER_W + 7) / 8;        DispatchSizeY = (GATHER_H + 7) / 8;        DispatchSizeZ = 1; }
    pass DoFMedian   { ComputeShader = DoFMedian_CS<8, 8, 1>; DispatchSizeX = (GATHER_W + 7) / 8;        DispatchSizeY = (GATHER_H + 7) / 8;        DispatchSizeZ = 1; }
    pass DoFVariance  { ComputeShader = DoFVariance_CS<8, 8, 1>; DispatchSizeX = (VAR_W + 7) / 8;          DispatchSizeY = (VAR_H + 7) / 8;           DispatchSizeZ = 1; }
    pass DoFDenoise   { ComputeShader = DoFDenoise_CS<8, 8, 1>; DispatchSizeX = (GATHER_W + 7) / 8;        DispatchSizeY = (GATHER_H + 7) / 8;        DispatchSizeZ = 1; }
    pass DoFScatter
    {
        VertexShader = DoFScatterVS;
        PixelShader = DoFScatterPS;
        PrimitiveTopology = TRIANGLELIST;
        VertexCount = SCATTER_W * SCATTER_H * 6;
        RenderTarget = TexScatter;
        ClearRenderTargets = true;
        BlendEnable = true;
        SrcBlend = ONE;
        DestBlend = ONE;
    }
    pass DoFComposite { VertexShader = PostProcessVS; PixelShader = DoFComposite_PS; }
}
