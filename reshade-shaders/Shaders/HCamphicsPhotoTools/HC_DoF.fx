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

    Pipeline, 10 passes, half resolution unless DOF_FULLRES=1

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
    define to the scene's far plane or the focus distance is off by that factor. DisplayDepth.fx is the
    tool for checking the RESHADE_DEPTH_INPUT_* flags first.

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
#define GOLDEN_ANGLE    2.39996323
#define SIN_GA          0.67549029      // sin(GOLDEN_ANGLE)
#define COS_GA         -0.73736888      // cos(GOLDEN_ANGLE)
// Wide-blur dense sampling is opt-in: at extreme CoC the 96-tap base curve leaves visible angular
// gaps, while the 4x wide-radius path removes them at a large performance cost. Off by default so
// normal presets keep the cheaper budget; define DOF_WIDE_TAPS=1 in the effect's preprocessor
// definitions to enable the high-quality wide path (MAX_TAPS 384).
#ifndef DOF_WIDE_TAPS
    #define DOF_WIDE_TAPS 0
#endif
#if DOF_WIDE_TAPS
    #define MAX_TAPS 384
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

// The Taps slider is the runtime control. Define DOF_TAPS to pin it at compile time instead, which
// lets the compiler unroll the gather - worth an A/B if the effect ever shows up in a profile.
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
    ui_tooltip = "How far a foreground highlight's halo reaches, as a multiple of its own blur. 1 is physical; above 1 is artistic.";
> = 1.0;

uniform int Quality <
    ui_type = "drag"; ui_min = 8; ui_max = 96; ui_step = 8;
    ui_category = "Depth of Field";
    ui_label = "Taps";
    ui_tooltip = "Base taps per pixel; blur radius and anamorphic stretch scale it from 8 to 96. Define DOF_WIDE_TAPS=1 for 4x wide-blur density (384 max). Higher is smoother and slower.";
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
    ui_tooltip = "Stretches the blur vertically, like an anamorphic lens. 1 is off. A Lens Preset in HC Camera Link overrides this; it applies only to the Manual lens.";
> = 1.0;

// Anamorphic and Longitudinal CA are properties of the glass, so with a lens selected HC Camera Link publishes
// both and the sliders above and below are what a Manual lens uses instead. Neutral bundles the manual lens, so
// a fresh install keeps the sliders: this is a follow, not a takeover.
#define HCLensAnamorphic() ((HCCam_Mode() == HC_CAM_MODE_PRESET) ? HCCam_Anamorphic() : Anamorphic)
#define HCLensLoCA()       ((HCCam_Mode() == HC_CAM_MODE_PRESET) ? HCCam_LoCA()       : LoCA)

uniform float LoCA <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Bokeh";
    ui_label = "Longitudinal CA";
    ui_tooltip = "Purple in front of the focus plane, green behind it, none at the plane. 0 is off. A Lens Preset in HC Camera Link overrides this; it applies only to the Manual lens.";
> = 0.0;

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
// Quarter-res colour for large defocus: built by DoFMip, read only by the gather on tiles whose CoC bound asks
// for it. The signed CoC stays in alpha, so one fetch still carries colour and classification together.
texture TexColor2 { Width = MIP_W; Height = MIP_H; Format = RGBA16F; };
texture TexCoC  { Width = BUFFER_WIDTH; Height = BUFFER_HEIGHT; Format = RG16F; };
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
// The gather radius each texel used. The layers' alpha carries coverage now, so the denoise and the
// upsample read their defocus signal from here.
texture TexGatherCoC { Width = GATHER_W; Height = GATHER_H; Format = R16F; };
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
sampler sGatherCoC { Texture = TexGatherCoC; AddressU = CLAMP; AddressV = CLAMP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };
sampler sFar  { Texture = TexFar;  AddressU = CLAMP; AddressV = CLAMP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };
sampler sNear { Texture = TexNear; AddressU = CLAMP; AddressV = CLAMP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };
sampler sVariance { Texture = TexVariance; AddressU = CLAMP; AddressV = CLAMP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };
sampler sFarS  { Texture = TexFarS;  AddressU = CLAMP; AddressV = CLAMP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };
sampler sNearS { Texture = TexNearS; AddressU = CLAMP; AddressV = CLAMP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };

storage2D stColor { Texture = TexColor; };
storage2D stColor2 { Texture = TexColor2; };
storage2D stCoC  { Texture = TexCoC; };
storage2D stCoCHalf  { Texture = TexCoCHalf; };
storage2D stCoCSmall { Texture = TexCoCSmall; };
storage2D stDilate  { Texture = TexDilate; };
storage2D stGatherCoC { Texture = TexGatherCoC; };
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
    const float2 coc0 = tex2Dlod(sCoC, float4(t0, 0.0, 0.0)).xy;
    float3 c    = SampleSharp(t0);
    float2 cocSum = coc0;
    float  wsum = 1.0;
    float  maxNear = coc0.x;
    float  maxFar  = coc0.y;
    [unroll]
    for (int dy = -1; dy <= 1; dy += 2)
    {
        [unroll]
        for (int dx = -1; dx <= 1; dx += 2)
        {
            if (dx != -1 || dy != -1)
            {
                float2 t   = uv + float2((float)dx, (float)dy) * tex;
                float2 coc = tex2Dlod(sCoC, float4(t, 0.0, 0.0)).xy;
                float  d   = max(abs(coc.x - coc0.x), abs(coc.y - coc0.y));
                float  w   = exp2(-d * d * 0.09);
                c      += SampleSharp(t) * w;
                cocSum += coc * w;
                wsum   += w;
                maxNear = max(maxNear, coc.x);
                maxFar  = max(maxFar,  coc.y);
            }
        }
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
            const float d = max(abs(coc.x - coc0.x), abs(coc.y - coc0.y));
            const float w = exp2(-d * d * 0.09);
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
        AutoFocusCarryForward();

    if (!DofActive())
        return;

    if (tid.x >= BUFFER_WIDTH || tid.y >= BUFFER_HEIGHT)
        return;

    float2 uv = (float2(tid.xy) + 0.5) * float2(BUFFER_RCP_WIDTH, BUFFER_RCP_HEIGHT);
    float2 coc = CoCPixels(uv);

    tex2Dstore(stCoC, int2(tid.xy), float4(coc, 0.0, 1.0));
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
            // fetched: at MaxBlurNear 12 the disc window visits 29 cells and fetches 21.
            float  dist = length(float2((float)dx, (float)dy)) * 8.0;
            if (dist <= reachPx + 8.0)
            {
                float near = tex2Dlod(sCoCSmall, float4(c, 0.0, 0.0)).x;
                m = max(m, near >= max(dist - 8.0, 0.0) ? near : 0.0);
            }
        }
    }

    // The dilated value is a max over the neighbourhood, so the tile the gather tests includes any halo that
    // reaches into it - a tile next to a big foreground blur is not skipped. Alpha carries the tile's
    // luminance contrast, used by the gather's low-contrast far-tile tap-budget reduction.
    const float lumMean = lumSum / (float)(TILE_STEP * TILE_STEP);
    const float contrast = (lumMax - lumMin) / max(lumMean, 0.02);
    tex2Dstore(stDilate, p, float4(max(m, 0.0), tileNear, tileFar, contrast));
}

// One tap's planning and classification, shared by the LoCA-zero scalar loop and the full colour loop.
// The fetch, pupil/aberration evaluation and occlusion test are identical in both paths; only the layer
// weights (and therefore the accumulators) change.
struct GatherTapPlan
{
    float3 sc;
    float  weight;
    float  areaW;
    float  occl;
    float  sgn;
    float  inNear;
    float  valid;
};

GatherTapPlan PlanGatherTap(float2 uv, float2 d0, float t, float rr,
                            float anam, float radiusPx, float rcpR,
                            float nearRMax, float pupilScale, float pixSoft,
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
            tapC = tex2Dlod(sColor, float4(suv, 0.0, 0.0));
    }
    else
    {
        tapC = tex2Dlod(sColor, float4(suv, 0.0, 0.0));
    }

    float2 scoc = float2(max(-tapC.a, 0.0), max(tapC.a, 0.0));
    float  srad = max(scoc.x, scoc.y) / (float)GATHER_DIV;

    // A tap with no CoC cannot own any of this pixel. Without this the inner spiral taps (rr < 1) still
    // got occl > 0 and sgn = +1, so zero-CoC taps accumulated farW and the far layer claimed coverage
    // it had no color for. The spiral direction is advanced in the loop before this call, so skipping
    // cannot desynchronize it.
    if (srad <= 1e-4)
        return p;

    // A sample only contributes if its own disc reaches this pixel, which is what stops a sharp
    // background from bleeding through the edge of a blurred foreground. Centered on the disc edge with a
    // 2 texel ramp, so a tap fades in as the disc grows instead of switching on at a threshold.
    float occl = saturate((srad - rr) * 0.5 + 0.5);

    // Which side of focus this tap is on, and therefore which way the pupil is imaged. Light from a point in
    // front of the focus plane passes through the aperture and lands inverted, so the cat's-eye clip and the
    // dust lean the other way on a foreground disc - which is what `sgn` does to the pupil coordinate.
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
        float rNorm = saturate(rr * rcpR);
        float sa    = (SphericalAberration >= 0.0) ? lerp(0.35, 1.45, rNorm * rNorm)
                                                   : lerp(1.45, 0.35, rNorm * rNorm);
        float saEff = (sgn > 0.0) ? sa : (1.8 - sa);
        ap *= lerp(1.0, saEff, saStrength);
    }

    // Weighted by the tap's own brightness. saturate() capped an HDR specular at the same boost as a white
    // SDR pixel, so above 1.0 the term adds headroom instead - identical on an SDR frame, which tops out at 1.
    float lvl = max(tapC.r, max(tapC.g, tapC.b));
    float hl  = 1.0 + HighlightBoost * (saturate(lvl) + 0.25 * max(lvl - 1.0, 0.0));

    // Area weighting. A wider disc spreads the same energy over more texels, so a tap from it stands for
    // less light than a tap from a tighter one; it cancels exactly in a region where every sample has the
    // same radius, which is why the layers cannot darken.
    p.sc     = tapC.rgb;
    p.weight = ap * hl;
    p.areaW  = rcp(max(srad * srad, 1.0));
    p.occl   = occl;
    p.sgn    = sgn;
    p.inNear = (rr <= nearRMax) ? 1.0 : 0.0;
    p.valid  = 1.0;
    return p;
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
    float  signedCentre = tex2Dlod(sColor, float4(uv, 0.0, 0.0)).a;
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
        tex2Dstore(stGatherCoC, int2(tid.xy), float4(gatherFull, 0.0, 0.0, 0.0));
        return;
    }

    ApertureState pupil = LoadAperture();
    float2 cat        = CatEyeAtField(uv, HCCam_CatEye(), HCCam_CatEyeStart());
    float  pupilScale = pupil.size * 0.5;      // the module puts the pupil edge at |d| = size/2

    // Resolved once per pixel: each of these is a read of HC_CameraState - two, in fact, because the accessor
    // re-tests the link before returning - so reading them inside the tap loop would cost a fetch per tap for a
    // value that cannot change within a draw.
    float  anam = HCLensAnamorphic();
    float  loca = HCLensLoCA();

    // The quarter-res level is chosen per dilate tile, from the same bound the gather skip already reads.
    const bool mip = tileMax >= DOF_MIP_MIN_PX * (float)GATHER_DIV;

    // Low-contrast, far-only tiles can give up some taps the smooth surface would hide. The tile bound's
    // alpha is the source-tile contrast; a specular in the same tile or any near blur keeps full taps. The
    // per-pixel fade removes a hard tap-density contour across a smooth far-defocus ramp.
    const bool lowContrastFar = (max(bounds.r, bounds.g) < 0.5)
                             && (bounds.a < 0.65)
                             && (bounds.b >= 8.0);
    const float farFade = saturate((cocCenter.y - 4.0) * 0.25);
#if DOF_WIDE_TAPS
    // Wide blur needs more angular samples: above 12 gather px the base curve's tap spacing grows past
    // the tap footprint and the gaps read as streaks along bright/dark edges. Raise density to 4x at
    // wide radii; low-contrast far tiles still take their 0.75 reduction, so their net boost is 3x.
    const float wideFade = saturate((radiusPx - 12.0) / 12.0);
    const float contrastBoost = 1.0 + 3.0 * wideFade;
#else
    const float contrastBoost = 1.0;
#endif
    const float tapScale = (lowContrastFar ? lerp(1.0, 0.75, farFade) : 1.0) * contrastBoost;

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
    const float  radiusTaps = mip ? radiusPx * (1.0 - 0.4 * reduce) : radiusPx;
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

    // Rotate the spiral per pixel: a fixed spiral puts its rings in the same place in every pixel, which reads as
    // concentric banding on small bright sources.
    float rot = ign * 6.28318530718;

    // The spiral's direction is the same rotation every tap, so it is advanced with a 2x2 rotation
    // instead of a sincos: one transcendental for the loop rather than one per tap. It advances before
    // any `continue` so a skipped tap cannot desynchronize it.
    float sn0, cs0;
    sincos(rot, sn0, cs0);
    float2 dir = float2(cs0, sn0);

    if (loca > 0.0)
    {
        // Full three-channel weights: LoCA gives red and blue their own radii, so the colour factor is a vector.
        [loop]
        for (int i = 0; i < (int)taps; ++i)
        {
            float  t  = ((float)i + 0.5) / taps;
            float  rr = sqrt(t) * radiusPx;
            float2 d0 = dir;
            dir = float2(d0.x * COS_GA - d0.y * SIN_GA,
                         d0.x * SIN_GA + d0.y * COS_GA);

            GatherTapPlan tap = PlanGatherTap(uv, d0, t, rr, anam, radiusPx, rcpR, nearRMax,
                                              pupilScale, pixSoft, fNumRaw, saStrength,
                                              cat, pupil, qField, e_r, e_t,
                                              Astigmatism, Coma, mip);
            if (tap.valid <= 0.0)
                continue;

            // Longitudinal CA: red and blue defocus together against the sharp green channel.
            float  dlt = loca * 0.18 * tap.sgn * radiusPx;
            float3 lc  = saturate((radiusPx + dlt * float3(-1.0, 1.0, -1.0) - rr) * 3.0 + 0.5);
            float3 wNoArea = tap.weight * lc;
            if (tap.inNear > 0.5)
                wAllNear += wNoArea;

            float3 wc = wNoArea * tap.areaW * tap.occl;
            if (wc.r + wc.g + wc.b <= 0.0)
                continue;

            if (tap.sgn > 0.0)
            {
                farSum += tap.sc * wc;
                farW   += wc;
            }
            else
            {
                nearSum += tap.sc * wc;
                nearW   += wc;
                if (tap.inNear > 0.5)
                    nearWCov += wNoArea * tap.occl;
            }
        }
    }
    else
    {
        // LoCA is off, so every channel has the same weight. Keep the four coverage/weight accumulators
        // scalar instead of float3: this is the common bokeh/default path and the register saving is the point.
        float farWS = 0.0, nearWS = 0.0, wAllNearS = 0.0, nearWCovS = 0.0;
        [loop]
        for (int i = 0; i < (int)taps; ++i)
        {
            float  t  = ((float)i + 0.5) / taps;
            float  rr = sqrt(t) * radiusPx;
            float2 d0 = dir;
            dir = float2(d0.x * COS_GA - d0.y * SIN_GA,
                         d0.x * SIN_GA + d0.y * COS_GA);

            GatherTapPlan tap = PlanGatherTap(uv, d0, t, rr, anam, radiusPx, rcpR, nearRMax,
                                              pupilScale, pixSoft, fNumRaw, saStrength,
                                              cat, pupil, qField, e_r, e_t,
                                              Astigmatism, Coma, mip);
            if (tap.valid <= 0.0)
                continue;

            float wNoArea = tap.weight;
            if (tap.inNear > 0.5)
                wAllNearS += wNoArea;

            float wc = wNoArea * tap.areaW * tap.occl;
            if (wc <= 0.0)
                continue;

            if (tap.sgn > 0.0)
            {
                farSum += tap.sc * wc;
                farWS  += wc;
            }
            else
            {
                nearSum += tap.sc * wc;
                nearWS  += wc;
                if (tap.inNear > 0.5)
                    nearWCovS += wNoArea * tap.occl;
            }
        }
        farW     = farWS.xxx;
        nearW    = nearWS.xxx;
        wAllNear = wAllNearS.xxx;
        nearWCov = nearWCovS.xxx;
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
    float  nearEff   = max(cocCenter.x, coCHalf.g);
    // The ramp starts exactly where this pass early-outs. Below 1.5 px the layers are empty, so an ownership share
    // that had already begun at 0.5 px would jump from its value to zero across a single pixel - which is a contour
    // drawn along any surface receding through it. The full-res bridge covers everything under 1.5, and its share
    // falls away as this one rises, so the two cross-fade to full ownership at 4 px where the gather can resolve a
    // disc.
    float  nearSide  = saturate((nearEff - 1.5) / 2.5);
    float  farSide   = saturate((cocCenter.y - 1.5) / 2.5);
    float  own       = saturate(nearSide + farSide);
    float  nearShare = (own > 1e-4) ? nearSide / max(own, 1e-4) : 0.0;

    // A layer may only claim coverage it has samples for. `farOut` is the normalized mean of its own taps, so a
    // layer with no surviving tap divides 0 by 1e-6 and carries a black payload - and since the two coverages and
    // `uncovered` always sum to 1, an empty layer that still claims alpha takes that share away from the sharp
    // frame. The pixel is then multiplied by 0 and a silhouette grows a solid black fringe, one gather texel wide:
    // a far-CoC texel whose whole disc landed on near-blurred geometry, which is what a one-texel depth step along
    // a rim produces. Both the initial term and the `rests` share below have to be gated, or the leftover refills
    // the empty layer.
    // Faded in over the first quarter of a weight unit, not switched: a texel whose last surviving tap weighs a
    // millionth used to jump from full coverage to none, which is a 2x2 notch out of every layer boundary.
    float3 farValid  = saturate(farW * 4.0);
    float3 nearValid = saturate(nearW * 4.0);

    // Both layers leave premultiplied by their own coverage, so the composite can simply add them.
    // Geometric, and in [0,1] by construction - but it still has to ramp in over the same 1.5-4 px the far side
    // does, or it steps from nothing to two thirds of a pixel across the gather's cutoff. The gate reads the
    // dilated reach, so a background pixel under a wide halo keeps its full coverage while a surface receding
    // through the band fades in.
    float  nearGate = saturate((nearReach - 1.5) / 2.5);
    float3 aNear    = saturate(nearWCov / max(wAllNear, 1e-6)) * nearGate;
    float3 aFar  = (1.0 - aNear) * farSide * farValid;

    // Scaled by `own`, so an in-focus pixel keeps its sharp frame and nothing is invented for it.
    float3 rests = saturate(1.0 - aNear - aFar) * own;
    aNear += rests * nearShare * nearValid;
    aFar  += rests * (1.0 - nearShare) * farValid;

    tex2Dstore(stFar,       int2(tid.xy), float4(farOut * aFar, dot(aFar, HC_LUMA)));
    tex2Dstore(stNear,      int2(tid.xy), float4(nearOut * aNear, dot(aNear, HC_LUMA)));
    tex2Dstore(stGatherCoC, int2(tid.xy), float4(gatherFull, 0.0, 0.0, 0.0));
}

// Per-layer luma variance over a 3x3 of gather texels, at a quarter of the frame. It exists because the
// variance-aware tolerance needs a variance, and there is no way to get one from the denoise's own taps
// without either fetching them twice or holding sixteen float4s in registers. A quarter-res 3x3 sees a
// 6x6 gather neighborhood, about the correlation length of the gather's grain, and costs a fraction of
// the pass it feeds. Skipped when the control is off, in which case the texture is stale and unread.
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

            float lf = dot(tex2Dlod(sFar,  float4(uv, 0.0, 0.0)).rgb, HC_LUMA);
            float ln = dot(tex2Dlod(sNear, float4(uv, 0.0, 0.0)).rgb, HC_LUMA);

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
void DenoiseTap(float2 t, float coc0, float n0a, float f0a, float nearCoc0, float lumStop, float2 variance,
                inout DenoiseAccum fAcc, inout DenoiseAccum nAcc)
{
    float4 ft = tex2Dlod(sFar,       float4(t, 0.0, 0.0));
    float4 nt = tex2Dlod(sNear,      float4(t, 0.0, 0.0));
    float  g  = tex2Dlod(sGatherCoC, float4(t, 0.0, 0.0)).r;
    float  nc = tex2Dlod(sCoCSmall,  float4(t, 0.0, 0.0)).r;

    // Far layer: defocus range plus its coverage fade. Two separate stops, one shared payload weight.
    DenoiseAddTwoGuidesVariance(fAcc, ft,
                                g, coc0, 0.16,    ft.a, f0a, 16.0,
                                lumStop, variance.r, DenoiseVariance, Denoise);

    // Near layer: coverage boundary plus its own near CoC. Coverage alone could exchange grain between
    // two near-blurred surfaces at different blur radii; the total gather reach would be dominated by a
    // far halo at the same pixel.
    DenoiseAddTwoGuidesVariance(nAcc, nt,
                                nt.a, n0a, 16.0,  nc, nearCoc0, 0.16,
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

    float4 f0 = tex2Dlod(sFar,  float4(uv, 0.0, 0.0));
    float4 n0 = tex2Dlod(sNear, float4(uv, 0.0, 0.0));
    float  coc0 = tex2Dlod(sGatherCoC, float4(uv, 0.0, 0.0)).r;

    // At zero strength the filter is an identity, so pass the layers through instead of averaging them
    // with weights of zero. In-focus pixels are the same case: the gather wrote zeros into both layers there, so
    // eight taps and their variance would only reproduce zero.
    if (Denoise <= 0.0 || coc0 < 1.5)
    {
        tex2Dstore(stFarS,  p, f0);
        tex2Dstore(stNearS, p, n0);
        return;
    }

    float  nearCoc0 = tex2Dlod(sCoCSmall, float4(uv, 0.0, 0.0)).r;

    // Luminance tolerance in linear luma. A wide disc is sampled by fewer taps per unit area, so it
    // has more variance and may look further afield for samples that agree with it.
    // Tied to the local level as well as to the radius: a flat dark bokeh disc has almost no variance to
    // smooth, and a tolerance that big turns its polygonal rim into a circle.
    float peakLuma = max(dot(f0.rgb, HC_LUMA), dot(n0.rgb, HC_LUMA));
    float lumStop  = 0.02 + 0.06 * peakLuma + 0.02 * f0.a;

    // The tolerance inflation comes from the quarter-res pre-pass, read bilinearly so one value serves
    // this pixel's whole 3x3.
    float2 variance = float2(0.0, 0.0);
    [branch]
    if (DenoiseVariance > 0.0)
        variance = tex2Dlod(sVariance, float4(uv, 0.0, 0.0)).rg;

    DenoiseAccum fAcc = DenoiseSeed(f0);
    DenoiseAccum nAcc = DenoiseSeed(n0);

    DenoiseTap(DN_TEXEL(-1, -1), coc0, n0.a, f0.a, nearCoc0, lumStop, variance, fAcc, nAcc);
    DenoiseTap(DN_TEXEL( 0, -1), coc0, n0.a, f0.a, nearCoc0, lumStop, variance, fAcc, nAcc);
    DenoiseTap(DN_TEXEL( 1, -1), coc0, n0.a, f0.a, nearCoc0, lumStop, variance, fAcc, nAcc);
    DenoiseTap(DN_TEXEL(-1,  0), coc0, n0.a, f0.a, nearCoc0, lumStop, variance, fAcc, nAcc);
    DenoiseTap(DN_TEXEL( 1,  0), coc0, n0.a, f0.a, nearCoc0, lumStop, variance, fAcc, nAcc);
    DenoiseTap(DN_TEXEL(-1,  1), coc0, n0.a, f0.a, nearCoc0, lumStop, variance, fAcc, nAcc);
    DenoiseTap(DN_TEXEL( 0,  1), coc0, n0.a, f0.a, nearCoc0, lumStop, variance, fAcc, nAcc);
    DenoiseTap(DN_TEXEL( 1,  1), coc0, n0.a, f0.a, nearCoc0, lumStop, variance, fAcc, nAcc);

    // The far layer takes the overshoot clamp; the near layer is premultiplied by a coverage and is left
    // as it was, which is also what the shipped look was tuned against.
    tex2Dstore(stFarS,  p, DenoiseResolve(fAcc, true));
    tex2Dstore(stNearS, p, DenoiseResolve(nAcc, false));
}

// Validity-aware upsample: each corner weighted by defocus agreement, so a texel from the other side
// of a depth step is not used.
void UpSampleLayers(float2 uv, float2 coc, out float4 farOut, out float4 nearOut)
{
    float2 g  = uv * float2(GATHER_W, GATHER_H) - 0.5;
    float2 b  = floor(g);
    float2 f  = g - b;
    float2 hi = float2(GATHER_W - 1, GATHER_H - 1);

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

            float4 ft = tex2Dlod(sFarS,  float4(tuv, 0.0, 0.0));
            float4 nt = tex2Dlod(sNearS, float4(tuv, 0.0, 0.0));
            float  tc = tex2Dlod(sGatherCoC, float4(tuv, 0.0, 0.0)).r;

            // Asymmetric on purpose: a texel blurred more than this pixel is a halo arriving, which is
            // exactly what has to be let through. A texel sharper than the pixel is what drags sharp
            // color into a blurred edge. Comparing for equality rejected both.
            float2 bw = float2((dx == 0) ? (1.0 - f.x) : f.x, (dy == 0) ? (1.0 - f.y) : f.y);
            float  sharper = min(max(coc.x - tc, 0.0), 40.0);   // clamped so the weight cannot underflow
            float  bwxy   = bw.x * bw.y;

            // The near layer keeps the one-sided rule: a foreground blur legitimately spills onto pixels that are
            // sharper than it, which is what its halo is.
            float  wNear  = bwxy * exp2(-sharper * sharper * 0.02);

            // The far layer does not: it sits behind the geometry that carries it, so it may only reach a pixel
            // that is itself about as blurred. Weighted by the ratio of the two blurs, a texel eighteen pixels out
            // of focus arrives at a fifth of its weight on a half-pixel pixel instead of at all of it.
            float  wFar   = bwxy * saturate(sqrt(coc.y / max(tc, 1.0)));

            fs  += ft * wFar;
            ns  += nt * wNear;
            wsF += wFar;
            wsN += wNear;
        }
    }

    // The ratios above normalize, so a weight that is merely small still divides out to a full layer. Where this
    // pixel is nearly sharp the far layer has to be scaled down *after* that normalization, or a background texel
    // eighteen pixels out of focus arrives at 1.0 on a pixel with a tenth of a pixel of defocus. The scale is the
    // *far* CoC: on a foreground pixel the max is all near blur, and scaling by it let background blur be
    // upsampled onto the foreground's rim.
    const float farScale = saturate(coc.y * 2.0);
    farOut  = fs / max(wsF, 1e-30) * farScale;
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
    float2 coc   = tex2Dlod(sCoC,  float4(uv, 0.0, 0.0)).xy;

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
    if (!DofActive() && !FocusHelper)
        return float4(FromBlendSpace(sharp), 1.0);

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
    float  tMax  = max(max(Bounds1(tA, tRcp), Bounds1(tB, tRcp)),
                       max(Bounds1(int2(tB.x, tA.y), tRcp), Bounds1(int2(tA.x, tB.y), tRcp)));
    float4 farT   = 0.0, nearT = 0.0;
    if (tMax >= 1.5)
        UpSampleLayers(uv, coc, farT, nearT);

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
    float  uncovered = saturate(1.0 - aNear - aFar);

    // A half-resolution gather cannot represent a disc under about 2 px, so cover that band at full
    // resolution. Only where the layers do not already own the pixel: the result is scaled by
    // `uncovered`, so inside a blurred region the fetches would be discarded.
    float3 color = sharp;
    // 0.5-4 px: the band the half-resolution gather cannot represent, matched to where it takes over above.
    float  small  = saturate((ownCoc - 0.5) / 3.0);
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
        // A golden-angle ring rather than a 3x3 square. An axis-aligned box has four-fold symmetry, and beside
        // a circular gather disc that reads as faint square ghosting in the last pixel or two before the
        // handover. Same nine fetches, and the ring's own rotation is dithered per pixel so it cannot be seen.
        // The gather's disc is an ellipse - `off = d0 * float2(1, anam) * rr` - so a round ring here would change the
        // blur's shape across the cross-fade. At Anamorphic above about 2 that reads as the disc turning circular in
        // the band and elliptical outside it.
        const float anam = HCLensAnamorphic();
        float2 ring = float2(BUFFER_RCP_WIDTH, BUFFER_RCP_HEIGHT * anam) * max(ownCoc, 0.5);
        float  ign  = frac(52.9829189 * frac(dot(vpos.xy, float2(0.06711056, 0.00583715))));
        float  rot  = ign * 6.28318530718;
        float2 dir  = float2(cos(rot), sin(rot));

        // Signed: a near-blurred pixel and a far-blurred one of the same magnitude have the same max, so
        // comparing magnitudes let them donate to each other straight through the focus plane.
        const float ownSigned = coc.y - coc.x;
        float3 b  = SampleSharp(uv);
        float  bw = 1.0;

        [unroll]
        for (int k = 0; k < 8; ++k)
        {
            float2 suv = uv + dir * ring;
            dir = float2(dir.x * COS_GA - dir.y * SIN_GA,
                         dir.x * SIN_GA + dir.y * COS_GA);

            float2 nc  = tex2Dlod(sCoC, float4(suv, 0.0, 0.0)).xy;
            float  dc  = abs((nc.y - nc.x) - ownSigned);
            float  wt  = exp2(-dc * dc * 0.5);   // half weight about 1.2 px of defocus apart
            b  += SampleSharp(suv) * wt;
            bw += wt;
        }
        color = lerp(color, b / max(bw, 1e-6), small);
    }

    // One addition: both layers arrive premultiplied by complementary coverages, so the remainder is
    // the sharp frame. A halo ends where the foreground's samples stop reaching.
    color = color * uncovered + nearT.rgb + farT.rgb;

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
    pass DoFMip      { ComputeShader = DoFMip_CS<8, 8, 1>;    DispatchSizeX = (MIP_W + 7) / 8;           DispatchSizeY = (MIP_H + 7) / 8;           DispatchSizeZ = 1; }
    pass DoFCoCSmall  { ComputeShader = DoFCoCSmall_CS<8, 8, 1>;  DispatchSizeX = (GATHER_W + 7) / 8;      DispatchSizeY = (GATHER_H + 7) / 8;      DispatchSizeZ = 1; }
    pass DoFDilate    { ComputeShader = DoFDilate_CS<8, 8, 1>;  DispatchSizeX = (DIL_W + 7) / 8;         DispatchSizeY = (DIL_H + 7) / 8;         DispatchSizeZ = 1; }
    pass DoFGather    { ComputeShader = DoFGather_CS<8, 8, 1>;  DispatchSizeX = (GATHER_W + 7) / 8;        DispatchSizeY = (GATHER_H + 7) / 8;        DispatchSizeZ = 1; }
    pass DoFVariance  { ComputeShader = DoFVariance_CS<8, 8, 1>; DispatchSizeX = (VAR_W + 7) / 8;          DispatchSizeY = (VAR_H + 7) / 8;           DispatchSizeZ = 1; }
    pass DoFDenoise   { ComputeShader = DoFDenoise_CS<8, 8, 1>; DispatchSizeX = (GATHER_W + 7) / 8;        DispatchSizeY = (GATHER_H + 7) / 8;        DispatchSizeZ = 1; }
    pass DoFComposite { VertexShader = PostProcessVS; PixelShader = DoFComposite_PS; }
}
