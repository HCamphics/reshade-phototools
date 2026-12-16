/*==============================================================================

    HC Mastering - the grade. Exposure, white balance, tone, color, and the dither the output needs.

    This is the effect that sits where a colorist sits: after the camera and the lens, before anything that
    sharpens. Every other shader in the pack decides what the light did; this one decides what the picture is.

    Why it is one shader and not nine. Stacking a contrast shader, a curve shader and a saturation shader
    costs three trips through an 8-bit buffer, and each trip rounds. That is what makes stacked grades band in
    a sky. Here the whole chain runs once, at 32-bit, inside a perceptual space.

    Why it is baked. The chain is a function of color, not of position, so it does not need to run per pixel.
    It runs once per lookup cell - 64^3 of them - into a texture the pixel shader then samples. Nothing is
    recomputed until a slider the bake reads has actually moved, which a signature hash decides. A user who
    loads a preset and plays pays four point fetches per pixel and nothing else; a user who never turns the
    effect on pays nothing at all, because the apply pass short-circuits.

    Pipeline, 3 passes
        GradeBake      64^3 3D   one thread per cell: the whole chain, into RGBA16F
        GradeSigCommit 1x1       the signature, so the bake knows when to run again
        GradeApply     full      tetrahedral fetch, Amount blend, dither

    The working space is a choice - Oklab, CIELAB, ICtCp, IPT - and it costs nothing per pixel, because the
    choice lives in the bake. HC_Color.fxh has the transforms and the reasoning, including why polar Oklch is
    not a fifth option: with only a scalar chroma scale and a constant rotation, it is the same operation as
    Oklab.

    Two things here are for judging a grade rather than making one: Compare Wipe splits the frame against the
    ungraded original, and Show Clipping paints the ends of the range so it is obvious what the grade is eating.

    Limits, stated rather than hidden:
      - The grade is display-referred by definition: the game already tone-mapped, and AgX on top is a look
        rather than a replacement for that transform.
      - An HDR10 or HLG buffer is Rec.2020, while the working spaces, the white balance and the 709 luma
        weights are sRGB maths, so the grade crosses the primaries at its edges and works in sRGB.
      - Gamut compression eases Oklab chroma toward the display's own edge - the sRGB cube on SDR and scRGB,
        Rec.2020 on HDR10 and HLG - holding hue and lightness; it is not ACES RGC's ratio compression.
      - ICtCp is absolute BT.2100 PQ in 100-nit units, so SDR white is I = 0.508 and 18% gray is I = 0.348.
      - Show Clipping flags the ends of the buffer's own range: on HDR10 that is 10,000 nits, not the display's.

    Order inside the chain follows Adobe's own documentation, which states that Exposure, Highlights, Shadows
    and Contrast must run in that order because the recovery stages are image-adaptive and contrast applied
    early destroys the data they would have used.

    Repo:    https://github.com/HCamphics/reshade-phototools
    License: CC BY-NC 4.0 - see LICENSE in the repository root.

==============================================================================*/

#include "ReShade.fxh"
#include "ReShadeUI.fxh"
#include "HC_Color.fxh"
#include "HC_ColorMixer.fxh"

/*==============================================================================
    The lookup table

    64^3 = 262,144 cells, one cell per texel of a 64x64x64 3D texture. The table is 3D because the index is
    then the texel address: a flattened 2D atlas puts slice N's last texel next to slice N+1's first, so any
    hardware-filtered tap near a boundary bleeds into the wrong slice. run_tests.py checks that the
    declaration is a real 3D texture and that the dispatch covers exactly the grid.
==============================================================================*/

#ifndef HC_LUT_G
    #define HC_LUT_G 64
#endif

// White balance is driven in mireds (10^6 / K), which is the perceptually even scale for color temperature.
// 6500 K is 153.85 mired. The slider spans +/-110 mired, so +1 lands near 23000 K and -1 near 3800 K; higher
// kelvin is the warmer picture, because that is how a converter compensates.
#define HC_MIRED_6500 153.846153846
#define HC_MIRED_SPAN 110.0

// Where the rolloff starts. Below this the curve is the identity; above it eases into a shoulder.
#define HC_ROLLOFF_KNEE 0.75

// Tint's full scale is +/-0.021 duv in CIE 1960 UCS, the green/magenta axis perpendicular to the Planckian locus.
#define HC_DUV_SPAN 0.021

/*------------------------------------------------------------------------------
    The LUT domain

    An 8-bit SDR buffer is already perceptually distributed, so the table is indexed by the encoded value
    directly rather than by linear light. An HDR buffer is not: it puts half its range above 0.5 and almost
    nothing in the shadows, so indexing it directly would spend the grid where a frame never goes and crush the
    darks. HDR therefore gets a log2 shaper over -12.473931..+7.526069 EV, placing 18% gray at the 0.5 grid
    midpoint, and the same shaper runs in the apply pass - a bake and an apply pass that disagree about the
    domain is a grade that is subtly wrong everywhere with no artifact to point at.
------------------------------------------------------------------------------*/

#if BUFFER_COLOR_SPACE >= 2
    #define HC_DOMAIN_LOG 1
#else
    #define HC_DOMAIN_LOG 0
#endif

#define HC_DOMAIN_EV_MIN (-12.473931)
#define HC_DOMAIN_EV_MAX (  7.526069)

// A real 3D texture, not a flattened 2D atlas: the cell index *is* the texel address, so there is no
// slice arithmetic to get wrong and no way for a filtered tap to read across a slice boundary.
texture3D TexGradeLut  { Width = HC_LUT_G; Height = HC_LUT_G; Depth = HC_LUT_G; Format = RGBA16F; };
sampler3D sGradeLut    { Texture = TexGradeLut; AddressU = CLAMP; AddressV = CLAMP; AddressW = CLAMP;
                         MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };
storage3D stGradeLut   { Texture = TexGradeLut; };

// A 1x1 stamp holding the signature of everything the bake reads - the same pattern HC_LensVignette uses to
// skip its own pupil integral. RGBA32F because it is one texel and precision is the entire point of it.
texture TexGradeSig  { Width = 1; Height = 1; Format = RGBA32F; };
sampler sGradeSig    { Texture = TexGradeSig; };
storage2D stGradeSig { Texture = TexGradeSig; };

// Color Mixer targets published for HC Scopes' vectorscope overlay.
storage2D stHC_ColorMixerState { Texture = HC_ColorMixerState; };
storage2D stHC_ColorMixerStamp { Texture = HC_ColorMixerStamp; };

uniform int GradeFrame < source = "framecount"; >;

/*==============================================================================
    UI

    Two categories a photographer can work in without knowing what a working space is, and one closed
    Advanced category for the people who do. Order inside Basic is the order Adobe uses, which is the order
    the hand reaches for.
==============================================================================*/

uniform float Warmth <
    ui_type = "drag"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Grade";
    ui_label = "Warmth";
    ui_tooltip = "White balance. Positive warms the frame, negative cools it, and equal moves are equal shifts. 0 is 6500 K.";
> = 0.0;

uniform float Tint <
    ui_type = "drag"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Grade";
    ui_label = "Tint";
    ui_tooltip = "Green to magenta. Positive leans green, negative magenta.";
> = 0.0;

uniform float Exposure <
    ui_type = "drag"; ui_min = -4.0; ui_max = 4.0; ui_step = 0.01;
    ui_category = "Grade";
    ui_label = "Exposure";
    ui_tooltip = "Brightens or darkens the frame in stops, in linear light. Keep at zero while HC Auto Exposure runs.";
> = 0.0;

uniform float Contrast <
    ui_type = "drag"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Grade";
    ui_label = "Contrast";
    ui_tooltip = "Pivots at middle gray, so both ends move.";
> = 0.0;

uniform float Highlights <
    ui_type = "drag"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Grade";
    ui_label = "Highlights";
    ui_tooltip = "Lifts or lowers the bright end. Can reshape a clipped highlight but never recover it.";
> = 0.0;

uniform float Shadows <
    ui_type = "drag"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Grade";
    ui_label = "Shadows";
    ui_tooltip = "Opens or deepens the dark end. The lift eases toward white, so it cannot wash the frame out.";
> = 0.0;

uniform float Whites <
    ui_type = "drag"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Grade";
    ui_label = "Whites";
    ui_tooltip = "Stretches or compresses the bright end from mid-gray upward; negative pulls whites down, positive pushes them up.";
> = 0.0;

uniform float Blacks <
    ui_type = "drag"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Grade";
    ui_label = "Blacks";
    ui_tooltip = "Deepens or lifts the dark end from mid-gray downward; negative crushes blacks, positive lifts them.";
> = 0.0;

uniform float Vibrance <
    ui_type = "drag"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Grade";
    ui_label = "Vibrance";
    ui_tooltip = "Artistic. Saturates muted colors more than already-saturated ones. Try this before Saturation.";
> = 0.0;

uniform float Saturation <
    ui_type = "drag"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Grade";
    ui_label = "Saturation";
    ui_tooltip = "Color intensity. -1 is monochrome, 0 the frame as it arrived, +1 twice the color.";
> = 0.0;


uniform float Amount <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Grade";
    ui_label = "Amount";
    ui_tooltip = "Blends the grade over the original frame. 1 is the full grade, 0 leaves it untouched.";
> = 1.0;

uniform float3 HueReds <
    ui_type = "color";
    ui_category = "Color Mixer";
    ui_category_closed = true;
    ui_label = "Reds";
    ui_tooltip = "Target color for the red range: its hue moves the range, saturation scales it and lightness shifts it. Keep swatches in hue order.";
> = float3(0.75, 0.25, 0.25);

uniform float3 HueOranges <
    ui_type = "color";
    ui_category = "Color Mixer";
    ui_category_closed = true;
    ui_label = "Oranges";
    ui_tooltip = "Target color for the orange range: its hue moves the range, saturation scales it and lightness shifts it. Keep swatches in hue order.";
> = float3(0.75, 0.50, 0.25);

uniform float3 HueYellows <
    ui_type = "color";
    ui_category = "Color Mixer";
    ui_category_closed = true;
    ui_label = "Yellows";
    ui_tooltip = "Target color for the yellow range: its hue moves the range, saturation scales it and lightness shifts it. Keep swatches in hue order.";
> = float3(0.75, 0.75, 0.25);

uniform float3 HueGreens <
    ui_type = "color";
    ui_category = "Color Mixer";
    ui_category_closed = true;
    ui_label = "Greens";
    ui_tooltip = "Target color for the green range: its hue moves the range, saturation scales it and lightness shifts it. Keep swatches in hue order.";
> = float3(0.25, 0.75, 0.25);

uniform float3 HueAquas <
    ui_type = "color";
    ui_category = "Color Mixer";
    ui_category_closed = true;
    ui_label = "Aquas";
    ui_tooltip = "Target color for the aqua range: its hue moves the range, saturation scales it and lightness shifts it. Keep swatches in hue order.";
> = float3(0.25, 0.75, 0.75);

uniform float3 HueBlues <
    ui_type = "color";
    ui_category = "Color Mixer";
    ui_category_closed = true;
    ui_label = "Blues";
    ui_tooltip = "Target color for the blue range: its hue moves the range, saturation scales it and lightness shifts it. Keep swatches in hue order.";
> = float3(0.25, 0.25, 0.75);

uniform float3 HuePurples <
    ui_type = "color";
    ui_category = "Color Mixer";
    ui_category_closed = true;
    ui_label = "Purples";
    ui_tooltip = "Target color for the purple range: its hue moves the range, saturation scales it and lightness shifts it. Keep swatches in hue order.";
> = float3(0.50, 0.25, 0.75);

uniform float3 HueMagentas <
    ui_type = "color";
    ui_category = "Color Mixer";
    ui_category_closed = true;
    ui_label = "Magentas";
    ui_tooltip = "Target color for the magenta range: its hue moves the range, saturation scales it and lightness shifts it. Keep swatches in hue order.";
> = float3(0.75, 0.25, 0.75);

uniform float3 ShadowTint <
    ui_type = "color";
    ui_category = "Highlights / Shadows";
    ui_label = "Shadow Tint";
    ui_tooltip = "Artistic. Swatch for the dark end: hue chooses the cast and chroma sets its strength. Neutral gray leaves shadows untouched.";
> = float3(0.5, 0.5, 0.5);

uniform float3 MidtoneTint <
    ui_type = "color";
    ui_category = "Highlights / Shadows";
    ui_label = "Midtone Tint";
    ui_tooltip = "Artistic. Swatch for the middle range: hue chooses the cast and chroma sets its strength. Neutral gray leaves midtones untouched.";
> = float3(0.5, 0.5, 0.5);

uniform float3 HighlightTint <
    ui_type = "color";
    ui_category = "Highlights / Shadows";
    ui_label = "Highlight Tint";
    ui_tooltip = "Artistic. Swatch for the bright end: hue chooses the cast and chroma sets its strength. Neutral gray leaves highlights untouched.";
> = float3(0.5, 0.5, 0.5);

uniform float Balance <
    ui_type = "drag"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Highlights / Shadows";
    ui_label = "Balance";
    ui_tooltip = "Shifts the split-tone crossover between shadows and highlights; negative favors shadows, positive favors highlights.";
> = 0.0;

uniform float Blending <
    ui_type = "drag"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Highlights / Shadows";
    ui_label = "Blending";
    ui_tooltip = "Widens or tightens the crossover between shadow, midtone and highlight tones; positive overlaps more.";
> = 0.0;

uniform float CurveShadows <
    ui_type = "drag"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Curves"; ui_category_closed = true;
    ui_label = "Curve Shadows";
    ui_tooltip = "Parametric tone curve: raises or lowers the darkest tones around the toe.";
> = 0.0;

uniform float CurveDarks <
    ui_type = "drag"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Curves"; ui_category_closed = true;
    ui_label = "Curve Darks";
    ui_tooltip = "Parametric tone curve: raises or lowers the dark quarter-tone range.";
> = 0.0;

uniform float CurveLights <
    ui_type = "drag"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Curves"; ui_category_closed = true;
    ui_label = "Curve Lights";
    ui_tooltip = "Parametric tone curve: raises or lowers the light quarter-tone range.";
> = 0.0;

uniform float CurveHighlights <
    ui_type = "drag"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Curves"; ui_category_closed = true;
    ui_label = "Curve Highlights";
    ui_tooltip = "Parametric tone curve: raises or lowers the brightest tones around the shoulder.";
> = 0.0;
uniform float BlackLift <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Curves"; ui_category_closed = true;
    ui_label = "Black Lift";
    ui_tooltip = "Lifts the black floor for a matte film toe without moving the white point.";
> = 0.0;
uniform float Rolloff <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Curves";
    ui_category_closed = true;
    ui_label = "Highlight Rolloff";
    ui_tooltip = "Compresses the top end before it clips. Cannot recover detail that is already gone.";
> = 0.0;
uniform float BleachBypass <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Curves"; ui_category_closed = true;
    ui_label = "Bleach Bypass";
    ui_tooltip = "Artistic. The silver-retention look: less color, more contrast.";
> = 0.0;
uniform float3 RedPrimary <
    ui_type = "color";
    ui_category = "Calibration";
    ui_category_closed = true;
    ui_label = "Red Primary";
    ui_tooltip = "Camera calibration: target color for the red primary. Hue rotates it; chroma scales its purity.";
> = float3(1.0, 0.0, 0.0);
uniform float3 GreenPrimary <
    ui_type = "color";
    ui_category = "Calibration";
    ui_category_closed = true;
    ui_label = "Green Primary";
    ui_tooltip = "Camera calibration: target color for the green primary. Hue rotates it; chroma scales its purity.";
> = float3(0.0, 1.0, 0.0);

uniform float3 BluePrimary <
    ui_type = "color";
    ui_category = "Calibration";
    ui_category_closed = true;
    ui_label = "Blue Primary";
    ui_tooltip = "Camera calibration: target color for the blue primary. Hue rotates it; chroma scales its purity.";
> = float3(0.0, 0.0, 1.0);

uniform int WorkingSpace <
    ui_type = "combo";
    ui_items = "Oklab\0CIELAB\0ICtCp\0IPT\0";
    ui_category = "Output";
    ui_category_closed = true;
    ui_label = "Working Space";
    ui_tooltip = "Color space the grade runs in. Oklab is the default; CIELAB is the older space, ICtCp suits HDR, and IPT is a perceptual alternative.";
> = 0;

uniform int GamutCompress <
    ui_type = "combo";
    ui_items = "Clip\0Compress\0";
    ui_category = "Output";
    ui_category_closed = true;
    ui_label = "Gamut Compress";
    ui_tooltip = "What to do with color the display cannot show. Clip is what most grades do; Compress eases it toward the edge and keeps the hue.";
> = 0;

uniform int Dither <
    ui_type = "combo";
    ui_items = "Off\0Auto\08 Bit\010 Bit\0";
    ui_category = "Output";
    ui_category_closed = true;
    ui_label = "Dither";
    ui_tooltip = "Adds noise to hide the banding an 8-bit output shows after grading. Auto reads the buffer depth.";
> = 1;

uniform int ToneStage <
    ui_category = "Output";
    ui_category_closed = true;
    ui_type = "combo";
    ui_label = "Tone Stage";
    ui_tooltip = "SDR display transform after the grade: AgX or an approximate OpenDRT shoulder. Ignored on HDR/scRGB buffers; cannot undo the game tone map.";
    ui_items = "None\0AgX\0OpenDRT\0";
    hidden = true;
> = 0;

uniform float CompareWipe <
    ui_category = "Output";
    ui_category_closed = true;
    ui_type = "drag";
    ui_label = "Compare Wipe";
    ui_tooltip = "Splits the frame: ungraded on the left, graded on the right. 0 is off.";
    ui_min = 0.0;
    ui_max = 1.0;
    ui_step = 0.01;
> = 0.0;

uniform bool ShowClipping <
    ui_category = "Output";
    ui_category_closed = true;
    ui_type = "checkbox";
    ui_label = "Show Clipping";
    ui_tooltip = "Paints crushed black blue and blown white red, so you can see which end the grade is eating.";
> = false;

uniform int ShowBake <
    ui_category = "Debug";
    ui_category_closed = true;
    ui_type = "combo";
    ui_label = "Debug View";
    ui_tooltip = "Draws the middle-gray slice of the baked grade table across the frame, for judging a look without a scene.";
    ui_items = "Final\0Bake\0";
> = 0;

// This effect draws no link banner and has no Debug control, so the opt-out: HC_Debug.fxh then declares nothing and
// HC_Camera.fxh does not instantiate the 3.7 MB warning texture. Included last, where the pack puts it.
#ifndef HC_NO_LINK_WARNING
#define HC_NO_LINK_WARNING
#endif
#include "HC_Debug.fxh"

/*==============================================================================
    Signature

    Four chains, not one. A single float compared at 1e-5 is roughly 100,000 buckets for twenty-six controls,
    which is close enough to a birthday problem that two sliders moving at once can land on the same value -
    and that failure is silent, because the table simply keeps the old grade. Four independent hashes cost
    three extra frac() calls and make the collision astronomically unlikely.

    The hash itself is HC_Camera.fxh's, widened: same shape, different weights per channel.
==============================================================================*/

float4 GradeHashStep(float4 s, float v)
{
    return frac(s * float4(3.17, 5.31, 7.73, 11.19) + v * float4(0.7331, 0.3771, 0.9173, 0.1911));
}

// Everything the bake reads, in one list with two consumers: the hash below and GradeIsIdentity. Two hand-written
// lists of the same controls is how the next operator ships as a dead slider, and the harness pins only one of
// them. The third tag is the inert comparison; `true` means inert without being at zero (hue at zero saturation).
float4 GradeSignature()
{
    float4 s = float4(0.5, 0.31, 0.77, 0.13);

    // Defined in here rather than at file scope because run_tests.py scans this function's body for every uniform
    // the bake reads; a definition is global from this point on, which is what lets GradeIsIdentity expand it.
    #define HC_GRADE_CONTROLS(OP) \
        OP(Warmth,             Warmth * 0.5 + 0.5,        Warmth == 0.0) \
        OP(Tint,               Tint * 0.5 + 0.5,          Tint == 0.0) \
        OP(Exposure,           Exposure / 8.0 + 0.5,      Exposure == 0.0) \
        OP(Contrast,           Contrast * 0.5 + 0.5,      Contrast == 0.0) \
        OP(Highlights,         Highlights * 0.5 + 0.5,    Highlights == 0.0) \
        OP(Shadows,            Shadows * 0.5 + 0.5,       Shadows == 0.0) \
        OP(Whites,             Whites * 0.5 + 0.5,        Whites == 0.0) \
        OP(Blacks,             Blacks * 0.5 + 0.5,        Blacks == 0.0) \
        OP(RedPrimary, dot(RedPrimary, float3(0.7331, 0.3771, 0.9173)), all(abs(RedPrimary - float3(1.0, 0.0, 0.0)) < 1e-4)) \
        OP(GreenPrimary, dot(GreenPrimary, float3(0.7331, 0.3771, 0.9173)), all(abs(GreenPrimary - float3(0.0, 1.0, 0.0)) < 1e-4)) \
        OP(BluePrimary, dot(BluePrimary, float3(0.7331, 0.3771, 0.9173)), all(abs(BluePrimary - float3(0.0, 0.0, 1.0)) < 1e-4)) \
        OP(CurveShadows, CurveShadows * 0.5 + 0.5, CurveShadows == 0.0) \
        OP(CurveDarks, CurveDarks * 0.5 + 0.5, CurveDarks == 0.0) \
        OP(CurveLights, CurveLights * 0.5 + 0.5, CurveLights == 0.0) \
        OP(CurveHighlights, CurveHighlights * 0.5 + 0.5, CurveHighlights == 0.0) \
        OP(BlackLift, BlackLift, BlackLift == 0.0) \
        OP(Vibrance,           Vibrance * 0.5 + 0.5,      Vibrance == 0.0) \
        OP(Saturation,         Saturation * 0.5 + 0.5,    Saturation == 0.0) \
        OP(ShadowTint,         dot(ShadowTint, float3(0.7331, 0.3771, 0.9173)), all(abs(ShadowTint - float3(0.5, 0.5, 0.5)) < 1e-4)) \
        OP(HighlightTint,      dot(HighlightTint, float3(0.7331, 0.3771, 0.9173)), all(abs(HighlightTint - float3(0.5, 0.5, 0.5)) < 1e-4)) \
        OP(MidtoneTint,        dot(MidtoneTint, float3(0.7331, 0.3771, 0.9173)), all(abs(MidtoneTint - float3(0.5, 0.5, 0.5)) < 1e-4)) \
        OP(Balance,            Balance * 0.5 + 0.5,       Balance == 0.0) \
        OP(Blending,           Blending * 0.5 + 0.5,      Blending == 0.0) \
        OP(Rolloff,            Rolloff,                   Rolloff == 0.0) \
        OP(BleachBypass,       BleachBypass,              BleachBypass == 0.0) \
        OP(WorkingSpace,       WorkingSpace / 4.0,        true) \
        OP(GamutCompress,      GamutCompress,             GamutCompress == 0) \
        OP(HueReds, dot(HueReds, float3(0.7331, 0.3771, 0.9173)), all(abs(HueReds - float3(0.75, 0.25, 0.25)) < 1e-4)) \
        OP(HueOranges, dot(HueOranges, float3(0.7331, 0.3771, 0.9173)), all(abs(HueOranges - float3(0.75, 0.50, 0.25)) < 1e-4)) \
        OP(HueYellows, dot(HueYellows, float3(0.7331, 0.3771, 0.9173)), all(abs(HueYellows - float3(0.75, 0.75, 0.25)) < 1e-4)) \
        OP(HueGreens, dot(HueGreens, float3(0.7331, 0.3771, 0.9173)), all(abs(HueGreens - float3(0.25, 0.75, 0.25)) < 1e-4)) \
        OP(HueAquas, dot(HueAquas, float3(0.7331, 0.3771, 0.9173)), all(abs(HueAquas - float3(0.25, 0.75, 0.75)) < 1e-4)) \
        OP(HueBlues, dot(HueBlues, float3(0.7331, 0.3771, 0.9173)), all(abs(HueBlues - float3(0.25, 0.25, 0.75)) < 1e-4)) \
        OP(HuePurples, dot(HuePurples, float3(0.7331, 0.3771, 0.9173)), all(abs(HuePurples - float3(0.50, 0.25, 0.75)) < 1e-4)) \
        OP(HueMagentas, dot(HueMagentas, float3(0.7331, 0.3771, 0.9173)), all(abs(HueMagentas - float3(0.75, 0.25, 0.75)) < 1e-4)) \
        OP(ToneStage,          ToneStage,                 ToneStage == 0)

    #define HC_SIG_STEP(name, hash, inert) s = GradeHashStep(s, hash);
    HC_GRADE_CONTROLS(HC_SIG_STEP)
    #undef HC_SIG_STEP

    return 0.5 + 0.5 * s;
}

bool GradeNeeded()
{
    float4 stored = tex2Dlod(sGradeSig, float4(0.5, 0.5, 0.0, 0.0));
    return any(abs(stored - GradeSignature()) > 1e-5);
}

// True when the grade itself is the identity: every control that changes the picture is at its inert value. That
// is what makes the effect byte-identical at its defaults instead of "identical to half-float rounding", which is
// not the same thing to a diff tool or a user. Dither is deliberately not part of this: it is a per-pixel job that
// must still run when the grade is inert.
bool GradeIsIdentity()
{
    #define HC_IDENT_STEP(name, hash, inert) && (inert)
    return true HC_GRADE_CONTROLS(HC_IDENT_STEP);
    #undef HC_IDENT_STEP
}

/*==============================================================================
    White balance

    A temperature slider moves the white point, and the gain that does it is a von Kries diagonal in linear
    RGB: normalize the channels so the chosen white lands on the reference white.

    The locus is Kim et al.'s cubic fit of the Planckian locus, 1667 K to 25000 K, the fit most camera
    firmware uses. Everything is divided by its own value at 6500 K, so the default gain is exactly 1.0 by
    construction rather than by luck, and the luminance is normalized so a warm shift does not also brighten.
==============================================================================*/

float2 GradePlanckianXY(float kelvin)
{
    float t  = clamp(kelvin, 1667.0, 25000.0);
    float t2 = t * t;
    float t3 = t2 * t;

    float x = (t <= 4000.0)
        ? (-0.2661239e9 / t3 - 0.2343589e6 / t2 + 0.8776956e3 / t + 0.179910)
        : (-3.0258469e9 / t3 + 2.1070379e6 / t2 + 0.2226347e3 / t + 0.240390);

    float x2 = x * x;
    float x3 = x2 * x;

    float y;
    if (t <= 2222.0)      y = -1.1063814 * x3 - 1.34811020 * x2 + 2.18555832 * x - 0.20219683;
    else if (t <= 4000.0) y = -0.9549476 * x3 - 1.37418593 * x2 + 2.09137015 * x - 0.16748867;
    else                  y =  3.0817580 * x3 - 5.87338670 * x2 + 3.75112997 * x - 0.37001483;

    return float2(x, y);
}

// CIE 1960 UCS (u, v), the space duv is measured in. The pair is the exact inverse of the 1931 xy conversion.
float2 GradeXyToUv(float2 xy)
{
    float d = max(-2.0 * xy.x + 12.0 * xy.y + 3.0, 1e-6);
    return float2(4.0 * xy.x / d, 6.0 * xy.y / d);
}

float2 GradeUvToXy(float2 uv)
{
    float d = max(2.0 * uv.x - 8.0 * uv.y + 4.0, 1e-6);
    return float2(3.0 * uv.x / d, 2.0 * uv.y / d);
}

float3 GradeWhiteGain(float warmth, float tint)
{
    // Mired-linear, because kelvin is not: 2500 -> 3000 K moves the white point far more than 11000 -> 11500 K,
    // so a slider in kelvin has a huge dead zone at the top and a twitchy bottom. Equal mireds are equal
    // perceived steps, and 0 stays exactly 6500 K, which is what makes the default inert rather than lucky.
    //
    // The sign matches Lightroom, not the naive reading of "target white": higher kelvin warms the picture,
    // because it tells the converter the light was bluer than it is and it compensates by adding red. So +1 on
    // the slider takes kelvin *up*, and mired, being the reciprocal, down.
    float mired  = HC_MIRED_6500 - warmth * HC_MIRED_SPAN;
    float kelvin = 1e6 / max(mired, 1.0);

    float2 xy  = GradePlanckianXY(kelvin);
    float2 ref = GradePlanckianXY(6500.0);

    // Tint is the green/magenta axis, perpendicular to the locus in CIE 1960 UCS (duv), the way a camera's tint
    // axis is: the tangent is the locus's own finite difference and the normal is oriented so positive tint moves
    // the white point below the locus, whose correction is greener. The guard keeps Tint = 0 exactly the identity.
    if (tint != 0.0)
    {
        float2 uv  = GradeXyToUv(xy);
        float2 uv2 = GradeXyToUv(GradePlanckianXY(kelvin + max(kelvin * 0.002, 1.0)));
        float2 tan = uv2 - uv;
        float  tl  = length(tan);
        tan = (tl > 1e-9) ? tan / tl : float2(1.0, 0.0);
        float2 nor = float2(-tan.y, tan.x);
        nor = (nor.y > 0.0) ? -nor : nor;
        xy = GradeUvToXy(uv + nor * (HC_DUV_SPAN * tint));
    }

    float3 target = HCColor_XYZToLinear(float3(xy.x / xy.y, 1.0, (1.0 - xy.x - xy.y) / xy.y));
    float3 base   = HCColor_XYZToLinear(float3(ref.x / ref.y, 1.0, (1.0 - ref.x - ref.y) / ref.y));

    float3 gain = base / max(target, 1e-4);

    // A white balance changes color, not exposure.
    gain /= max(dot(gain, float3(0.2126, 0.7152, 0.0722)), 1e-4);

    return gain;
}

/*==============================================================================
    The grade

    Ordered, and the order is the look. Exposure and white balance move light; everything after them works in
    the perceptual space, which is the only reason the space is a control.

    Highlights and shadows run before contrast - Adobe's own stated ordering - and each is weighted by
    lightness so the two ends cannot fight over the midtones. In SDR both approach white or black without passing
    it, which is what stops a recovery from posterizing; above white an HDR highlight keeps lifting instead of
    folding back.

    Cost: this whole function runs 262,144 times per bake, once, and never again until a slider moves.
==============================================================================*/

/*==============================================================================
    Buffer and domain conversions

    Every buffer encoding is normalized to "SDR white is 1.0" internally so the grade itself never has to know
    which one it is running on. The bake and the apply pass both go through these, which is the whole point;
    the conversion itself is HC_Color.fxh's, so this file shares the pack's one white point.
==============================================================================*/

float3 GradeBufferToLinear(float3 c)
{
    return HCColor_BufferToLinear(c);
}

float3 GradeLinearToBuffer(float3 lin)
{
    return HCColor_LinearToBuffer(lin);
}

float3 GradeDomainEncode(float3 lin)
{
#if HC_DOMAIN_LOG
    return saturate((log2(max(lin, 1e-6)) - HC_DOMAIN_EV_MIN) * (1.0 / (HC_DOMAIN_EV_MAX - HC_DOMAIN_EV_MIN)));
#else
    return HCColor_LinearToSRGB(saturate(lin));
#endif
}

float3 GradeDomainDecode(float3 d)
{
#if HC_DOMAIN_LOG
    float3 lin = exp2(d * (HC_DOMAIN_EV_MAX - HC_DOMAIN_EV_MIN) + HC_DOMAIN_EV_MIN);
    // Fade the first grid interval to true zero so pure black stays black on an HDR buffer.
    float cell = 1.0 / (float)(HC_LUT_G - 1);
    return lin * saturate(d / cell);
#else
    return HCColor_SRGBToLinear(d);
#endif
}

// The apply pass reads the backbuffer, not linear light, so it takes this shortcut on SDR: the encoded value *is*
// the domain, and an sRGB round trip there would only add rounding.
float3 GradeDomainFromBuffer(float3 c)
{
#if HC_DOMAIN_LOG
    return GradeDomainEncode(GradeBufferToLinear(c));
#else
    return saturate(c);
#endif
}

float2 GradeHueDir(float deg)
{
    float rad = radians(deg);
    return float2(cos(rad), sin(rad));
}

// A shoulder that starts at the knee instead of at black. Below the knee this is the identity, above it the curve
// eases into an asymptote below 1, and the slope is continuous at the knee - which is what keeps a rolloff from
// showing as a crease. It never lifts, and white lands at 0.91 at full strength, which is what a rolloff costs.
float GradeRolloff(float lum, float amount)
{
    float t = max(lum - HC_ROLLOFF_KNEE, 0.0);
    float rolled = (lum - t) + (1.0 - HC_ROLLOFF_KNEE) * (1.0 - exp(-t / (1.0 - HC_ROLLOFF_KNEE)));
    return lerp(lum, rolled, amount);
}

/*==============================================================================
    Gamut compression

    A grade pushes color outside the display's gamut all the time - saturation, contrast, a split tint - and the
    store's clamp then clips it, which is why a saturated highlight goes white instead of staying at the edge of
    the gamut. This eases chroma toward that boundary instead, holding hue and lightness. The boundary is the
    display's own gamut: sRGB on SDR and scRGB, Rec.2020 on HDR10 and HLG.

    Done in the bake, where it is affordable: finding the boundary is a ten-step bisection on chroma, which at
    one pixel would be indefensible and at 262,144 cells once per slider drag is free.

    Deliberately not the full two-clip method from the literature. That one also solves for the nearest lightness at
    fixed chroma and blends the two, because chroma-only compression pulls a sun disk toward white and
    lightness-only compression over-saturates its halo. The blend needs the cusp, and the visible benefit is
    confined to colors far outside the gamut - where the soft knee below already avoids the hard edge. Recorded in
    the development notes as a known simplification rather than a finished implementation.
==============================================================================*/

#define HC_GAMUT_EPS    1e-4
#define HC_GAMUT_STEPS  10
#define HC_GAMUT_CHROMA 0.62     // bisection ceiling: pure sRGB red is ~0.26 in Oklab, so this cannot bind

// The display's gamut. HDR10 and HLG are Rec.2020, and after the crossing to sRGB primaries a legal Rec.2020 color
// can have negative sRGB components - testing the sRGB cube there would compress color the display can show.
bool GradeInGamut(float3 lin, float eps)
{
#if BUFFER_COLOR_SPACE >= 3
    return HCColor_InGamut(HCColor_SRGBToRec2020(lin), eps);
#else
    return HCColor_InGamut(lin, eps);
#endif
}

float GradeMaxChroma(float L, float2 dir)
{
    float lo = 0.0;
    float hi = HC_GAMUT_CHROMA;

    for (int i = 0; i < HC_GAMUT_STEPS; ++i)
    {
        float mid = 0.5 * (lo + hi);

        if (GradeInGamut(HCColor_OklabToLinear(float3(L, dir * mid)), HC_GAMUT_EPS))
            lo = mid;
        else
            hi = mid;
    }

    return lo;
}

// The lightness half of the problem, for colors whose L is outside [0, 1] to begin with. Contracting the whole
// triple toward a mid grey shrinks chroma and lightness together and therefore keeps the hue - while clamping L
// first leaves a single point (white) available and throws the hue away. Mid grey is in gamut by construction,
// so the bisection always terminates.
float3 GradeContractToGrey(float3 w)
{
    const float3 grey = float3(0.6, 0.0, 0.0);

    float lo = 0.0;
    float hi = 1.0;

    for (int i = 0; i < HC_GAMUT_STEPS; ++i)
    {
        float mid = 0.5 * (lo + hi);

        if (GradeInGamut(HCColor_OklabToLinear(lerp(w, grey, mid)), HC_GAMUT_EPS))
            hi = mid;
        else
            lo = mid;
    }

    return HCColor_OklabToLinear(lerp(w, grey, hi));
}

float3 GradeCompress(float3 lin)
{
    if (GradeInGamut(lin, HC_GAMUT_EPS))
        return lin;

    float3 w = HCColor_LinearToOklab(lin);
    float  C = length(w.yz);

    float3 mapped;

    if (C < 1e-5 || w.x < 0.0 || w.x > 1.0)
    {
        mapped = GradeContractToGrey(w);
    }
    else
    {
        float2 dir  = w.yz / C;
        float  cmax = GradeMaxChroma(w.x, dir);

        // Ease the last quarter of the distance to the boundary, so compression does not start with a crease.
        float knee = 0.75 * cmax;
        float outC = (C <= knee)
            ? C
            : knee + (cmax - knee) * (1.0 - exp(-(C - knee) / max(cmax - knee, 1e-4)));

        mapped = HCColor_OklabToLinear(float3(w.x, dir * outC));

        // The knee lands inside the boundary by construction; if it did not, the lightness goes too.
        if (!GradeInGamut(mapped, 2.0 * HC_GAMUT_EPS))
            mapped = GradeContractToGrey(w);
    }

    // Ten bisection steps land just inside, not on, the boundary; anything still outside is numerical residue.
    return GradeInGamut(mapped, 2.0 * HC_GAMUT_EPS) ? mapped : saturate(mapped);
}

/*==============================================================================
    AgX (M6)

    The AgX display transform, with its tonescale parameters: -10..+6.5 EV around an 0.18
    middle grey, power 1.5, slope 2.4. Structure is the reference one - inset the gamut, encode to log, run the
    sigmoid per channel, outset - and the sigmoid is the exact curve rather than a fit:

        exponential(x) = x / (1 + |x|^p)^(1/p)          (odd extension; the reference is undefined for x < 0)
        sigmoid(x)     = s(x) * exponential((slope * (x - xp)) / s(x)) + yp

    with xp = -minEV / (maxEV - minEV) and yp = midGrey^(1/slope), and s the scale that makes the curve pass through
    both pivots. The tonescale and the *inset* use two different matrices - see the note on the constants below.

    One honest caveat, and it is in the tooltip as well: the input is display-referred. The game already tone-mapped,
    so this is a look on top of another transform, not a replacement for one.
==============================================================================*/

#define HC_AGX_MIN_EV (-10.0)
#define HC_AGX_MAX_EV (  6.5)
#define HC_AGX_MID     0.18
#define HC_AGX_POWER   1.5
#define HC_AGX_SLOPE   2.4

// The reference computes four of these per call from the constants above. They are constants, so they are folded
// here instead: xp = -minEV / (maxEV - minEV), yp = midGrey^(1/slope), and the two scale values that make the curve
// pass through both pivots. run_tests.py recomputes them from the formula and fails on drift - the same deal as the
// per-space anchors. Folding removes two pow chains from every sigmoid call, which is three calls per LUT cell; it
// is a bigger win than any single rewrite sopt found in this file, and it is exact rather than a fit.
#define HC_AGX_XPIVOT    0.606060606061    // 10 / 16.5
#define HC_AGX_YPIVOT    0.489437089574    // 0.18 ^ (1/2.4)
#define HC_AGX_SCALE_HI  0.715198286279
#define HC_AGX_SCALE_LO (-0.565675606654)

// The AgX inset: the AgX Log XYZ-to-RGB matrix composed with Rec.2020's RGB-to-XYZ matrix, with its true
// matrix inverse as the outset. Its input is therefore linear Rec.2020. It is
// *not* a plain 20 % compression toward D65: the blue column weights green (0.10144) above red (0.04825), which
// is what takes a saturated blue toward cyan-white instead of letting the Abney shift pull it to magenta. Both
// row sums are 1, so white is untouched.
#define HC_AGX_INSET_0 float3(0.8566300000, 0.0951200000, 0.0482500000)
#define HC_AGX_INSET_1 float3(0.1373200000, 0.7612400000, 0.1014400000)
#define HC_AGX_INSET_2 float3(0.1119000000, 0.0768000000, 0.8113000000)
#define HC_AGX_OUTSET_0 float3( 1.1974367611, -0.1442596012, -0.0531771598)
#define HC_AGX_OUTSET_1 float3(-0.1964754922,  1.3540988706, -0.1576233785)
#define HC_AGX_OUTSET_2 float3(-0.1465596644, -0.1082856451,  1.2548453096)

float GradeAgXSigmoid(float x)
{
    float s = (x < HC_AGX_XPIVOT) ? HC_AGX_SCALE_LO : HC_AGX_SCALE_HI;

    float u = (HC_AGX_SLOPE * (x - HC_AGX_XPIVOT)) / s;

    // The reference's power is 3/2, and x * sqrt(x) is that power exactly without a pow: checked against
    // pow(|u|, 1.5) over [-10, 10] to 4e-15 by run_tests.py.
    float w = abs(u) * sqrt(abs(u));
    float d = pow(1.0 + w, 1.0 / HC_AGX_POWER);

    return s * (u / d) + HC_AGX_YPIVOT;
}

float3 GradeAgX(float3 lin)
{
    // The inset above expects linear Rec.2020 while the grade hands it linear sRGB: without
    // the crossing sRGB green comes out (0.59, 0.95, 0.57) instead of the reference's (0.76, 0.92, 0.66) - a 0.16 error
    // in red and 0.10 in blue on a neon or a sky, while neutrals (the rows sum to 1) stay put.
    lin = HCColor_SRGBToRec2020(max(lin, 0.0));
    lin = float3(dot(lin, HC_AGX_INSET_0), dot(lin, HC_AGX_INSET_1), dot(lin, HC_AGX_INSET_2));

    // Log over -10..+6.5 EV relative to middle grey, normalized to [0, 1] because that is the sigmoid's domain.
    float3 lg = saturate((log2(max(lin, 1e-6) / HC_AGX_MID) - HC_AGX_MIN_EV) / (HC_AGX_MAX_EV - HC_AGX_MIN_EV));

    float3 s = float3(GradeAgXSigmoid(lg.r), GradeAgXSigmoid(lg.g), GradeAgXSigmoid(lg.b));
    float3 o = float3(dot(s, HC_AGX_OUTSET_0), dot(s, HC_AGX_OUTSET_1), dot(s, HC_AGX_OUTSET_2));

    // The outset undoes the inset and gives Rec.2020 back, so the chain after it - gamut compression, the store's
    // encode - gets the sRGB primaries it expects.
    return HCColor_Rec2020ToSRGB(o);
}

// Approximate OpenDRT: a hue-preserving shoulder in Oklab lightness that keeps the midtones linear and rolls
// the top end smoothly toward white without AgX's inset desaturation. Not a full OpenDRT implementation.
float3 GradeOpenDRT(float3 lin)
{
    lin = max(lin, 0.0);
    float3 w = HCColor_LinearToOklab(lin);
    float L = max(HCColor_Lightness(w), 0.0);
    float mapped = (L > 0.5) ? (0.5 + 0.5 * tanh((L - 0.5) / 0.55)) : L;
    w = HCColor_SetLightness(w, mapped);
    return HCColor_OklabToLinear(w);
}

// Hue swatches: click one color box per hue band. The picked
// color's hue is the target hue for that band, its saturation scales the band's saturation (2x at the neutral 0.5)
// and its lightness shifts the band's lightness (so 0.5 is neutral). The target is interpolated between the two
// neighboring swatches by the pixel's hue position, so colors between bands blend instead of stepping; gray keeps
// its saturation and only picks up the small lightness floor the model has (0.05).
float3 GradeRgbToHsl(float3 c)
{
    float mx = max(max(c.r, c.g), c.b);
    float mn = min(min(c.r, c.g), c.b);
    float l  = (mx + mn) * 0.5;
    float d  = mx - mn;
    float s  = (d > 1e-9) ? d / max(1.0 - abs(2.0 * l - 1.0), 1e-9) : 0.0;
    float h  = 0.0;
    if (d > 1e-9)
    {
        if (mx == c.r)      h = (c.g - c.b) / d;
        else if (mx == c.g) h = (c.b - c.r) / d + 2.0;
        else                h = (c.r - c.g) / d + 4.0;
    }
    h = (h / 6.0);
    h -= floor(h);
    return float3(h, s, l);
}

float2 GradeTintDir(float3 swatch)
{
    float3 hsl = GradeRgbToHsl(saturate(swatch));
    float chroma = hsl.y * (1.0 - abs(2.0 * hsl.z - 1.0));
    return GradeHueDir(hsl.x * 360.0) * saturate(chroma);
}

float3 GradeHslToRgb(float3 hsl)
{
    float h = frac(hsl.x) * 6.0;
    float c = (1.0 - abs(2.0 * hsl.z - 1.0)) * hsl.y;
    float h2 = h - 2.0 * floor(h * 0.5);
    float x = c * (1.0 - abs(h2 - 1.0));
    int sector = (int)floor(h);
    float3 rgb;
    if (sector == 0)      rgb = float3(c, x, 0.0);
    else if (sector == 1) rgb = float3(x, c, 0.0);
    else if (sector == 2) rgb = float3(0.0, c, x);
    else if (sector == 3) rgb = float3(0.0, x, c);
    else if (sector == 4) rgb = float3(x, 0.0, c);
    else                  rgb = float3(c, 0.0, x);
    float m = hsl.z - c * 0.5;
    return max(rgb + float3(m, m, m), 0.0);
}

bool GradeHueActive()
{
    return any(abs(HueReds     - float3(0.75, 0.25, 0.25)) > 1e-4)
        || any(abs(HueOranges  - float3(0.75, 0.50, 0.25)) > 1e-4)
        || any(abs(HueYellows  - float3(0.75, 0.75, 0.25)) > 1e-4)
        || any(abs(HueGreens   - float3(0.25, 0.75, 0.25)) > 1e-4)
        || any(abs(HueAquas    - float3(0.25, 0.75, 0.75)) > 1e-4)
        || any(abs(HueBlues    - float3(0.25, 0.25, 0.75)) > 1e-4)
        || any(abs(HuePurples  - float3(0.50, 0.25, 0.75)) > 1e-4)
        || any(abs(HueMagentas - float3(0.75, 0.25, 0.75)) > 1e-4);
}

float3 GradeHueShift(float3 c)
{
    float3 hsl     = GradeRgbToHsl(c);
    float  hueDeg  = hsl.x * 360.0;

    // Segment between the two neighboring band centers.
    float  c0;
    float  c1;
    float3 h0;
    float3 h1;
    if (hueDeg < 30.0)
    {
        c0 = 0.0;   c1 = 30.0;
        h0 = GradeRgbToHsl(HueReds);     h1 = GradeRgbToHsl(HueOranges);
    }
    else if (hueDeg < 60.0)
    {
        c0 = 30.0;  c1 = 60.0;
        h0 = GradeRgbToHsl(HueOranges);  h1 = GradeRgbToHsl(HueYellows);
    }
    else if (hueDeg < 120.0)
    {
        c0 = 60.0;  c1 = 120.0;
        h0 = GradeRgbToHsl(HueYellows);  h1 = GradeRgbToHsl(HueGreens);
    }
    else if (hueDeg < 180.0)
    {
        c0 = 120.0; c1 = 180.0;
        h0 = GradeRgbToHsl(HueGreens);   h1 = GradeRgbToHsl(HueAquas);
    }
    else if (hueDeg < 240.0)
    {
        c0 = 180.0; c1 = 240.0;
        h0 = GradeRgbToHsl(HueAquas);    h1 = GradeRgbToHsl(HueBlues);
    }
    else if (hueDeg < 270.0)
    {
        c0 = 240.0; c1 = 270.0;
        h0 = GradeRgbToHsl(HueBlues);    h1 = GradeRgbToHsl(HuePurples);
    }
    else if (hueDeg < 300.0)
    {
        c0 = 270.0; c1 = 300.0;
        h0 = GradeRgbToHsl(HuePurples);  h1 = GradeRgbToHsl(HueMagentas);
    }
    else
    {
        c0 = 300.0; c1 = 360.0;
        h0 = GradeRgbToHsl(HueMagentas); h1 = GradeRgbToHsl(HueReds);
    }

    float  w = saturate((hueDeg - c0) / (c1 - c0));
    h1.x += (h1.x < h0.x) ? 1.0 : 0.0;              // the wrap across red
    float3 shift = frac(lerp(h0, h1, w));

    // Lightness offset only where the colour can show it; neutral grays stay neutral.
    float wl = saturate(hsl.y * 4.0) * max(1.0 - hsl.z, 0.0);
    shift.z = (shift.z - 0.5) * wl * 2.0;

    return GradeHslToRgb(float3(shift.x,
                                hsl.y * (shift.y * 2.0),
                                hsl.z * (1.0 + shift.z)));
}

// Working-space dispatch. HC_Color's ICtCp is BT.2100's absolute PQ (1.0 is 10,000 nits) while the pack's linear
// unit is SDR white (100 nits), so the linear light is scaled by 100 / 10000 before the transform and back after
// it. The two anchors are the absolute space's: 18% gray at I = 0.347967, white at I = 0.508078, red chroma
// 0.277863. Every other space goes through HC_Color's dispatch and its own HC_Color anchors unchanged.
#define HC_ICTCP_LMID  0.347967
#define HC_ICTCP_WHITE 0.508078
#define HC_ICTCP_CMAX  0.277863

float3 GradeToWorking(float3 lin, int space)
{
    if (space == HC_SPACE_ICTCP)
        return HCColor_LinearToICtCp(HCColor_SRGBToRec2020(lin) * (HC_PQ_WHITE_NITS / HC_PQ_PEAK_NITS));
    return HCColor_ToWorking(lin, space);
}

float3 GradeFromWorking(float3 w, int space)
{
    if (space == HC_SPACE_ICTCP)
        return HCColor_Rec2020ToSRGB(HCColor_ICtCpToLinear(w) * (HC_PQ_PEAK_NITS / HC_PQ_WHITE_NITS));
    return HCColor_FromWorking(w, space);
}

float3 GradeCalibrate(float3 lin)
{
    if (all(abs(RedPrimary - float3(1.0, 0.0, 0.0)) < 1e-4)
        && all(abs(GreenPrimary - float3(0.0, 1.0, 0.0)) < 1e-4)
        && all(abs(BluePrimary - float3(0.0, 0.0, 1.0)) < 1e-4))
        return lin;
    float3 pR = HCColor_SRGBToLinear(saturate(RedPrimary));
    float3 pG = HCColor_SRGBToLinear(saturate(GreenPrimary));
    float3 pB = HCColor_SRGBToLinear(saturate(BluePrimary));
    float3 luma = float3(0.2126, 0.7152, 0.0722);
    pR *= 0.2126 / max(dot(pR, luma), 1e-4);
    pG *= 0.7152 / max(dot(pG, luma), 1e-4);
    pB *= 0.0722 / max(dot(pB, luma), 1e-4);
    float3 drift = (pR + pG + pB - 1.0) / 3.0;
    pR -= drift;
    pG -= drift;
    pB -= drift;
    return lin.r * pR + lin.g * pG + lin.b * pB;
}

float3 GradeLinear(float3 lin, float3 whiteGain)
{
    int space = WorkingSpace;

    // 0: primaries. An HDR10 or HLG buffer is Rec.2020 while the von Kries gain, the working spaces, the 709 luma
    // weights and the gamut test are sRGB maths - so the frame crosses into sRGB here and back at the return.
    // scRGB is linear sRGB already and is left alone.
#if BUFFER_COLOR_SPACE >= 3
    lin = HCColor_Rec2020ToSRGB(lin);
#endif

    // 1, 2: light first. The white-balance gain arrives as an argument because it depends only on Warmth and Tint
    // and does not vary across the 262,144 cells - it is computed once per work group, in thread 0.
    lin *= exp2(Exposure);
    lin *= whiteGain;
    lin = GradeCalibrate(lin);

    // 3: into the working space.
    float3 w = GradeToWorking(lin, space);

    // Per-space anchors are constants, not derived here. Deriving them cost four extra transforms per cell - six
    // cube roots and two PQ round trips among them - which was about two thirds of the bake's transform work, and
    // they depend on nothing but the space index.
    float Lmid = HC_SPACE_LMID[space];
    float cmax = HC_SPACE_CMAX[space];

    // The masks and the contrast pivot measure in a lightness where white is 1 and black is 0, as every other
    // space is scaled. ICtCp is absolute (SDR white 0.508, 18% gray 0.348), so both anchors and the lightness are
    // divided by its white level; the rest keeps HC_Color's anchors.
    float Lwhite = 1.0;
    if (space == HC_SPACE_ICTCP)
    {
        Lmid   = HC_ICTCP_LMID;
        cmax   = HC_ICTCP_CMAX;
        Lwhite = HC_ICTCP_WHITE;
    }
    Lmid /= Lwhite;

    // 4, 5: highlights, then shadows, both weighted from mid gray *of this space*. Anchoring at Lmid instead of a
    // literal 0.5 is what keeps these masks meaningful in ICtCp, where 18% gray is 0.68 of white.
    float L  = HCColor_Lightness(w) / Lwhite;
    float Ln = saturate(L);

    // Overlapping Resolve-style stop zones: the smooth base mask is widened by a small shoulder term in EV
    // around mid gray so the light/highlight and shadow/dark transitions overlap instead of stepping.
    float ev = log2(max(dot(max(lin, 0.0), float3(0.2126, 0.7152, 0.0722)), 1e-6) / 0.18);
    float dhBase = smoothstep(Lmid, 1.0, Ln);
    float dsBase = 1.0 - smoothstep(0.0, Lmid, Ln);
    float zoneHi = smoothstep(-0.5, 1.5, ev);
    float zoneLo = 1.0 - smoothstep(-1.5, 0.5, ev);
    float dh = Highlights * 0.5 * max(dhBase, 0.35 * zoneHi);
    float ds = Shadows    * 0.5 * max(dsBase, 0.35 * zoneLo);

    // Above white (1 - L) is negative, so a plain (1 - L) lift darkened HDR speculars; abs() fixed the sign but
    // pinned L = 1.0 (SDR white) to zero delta, pinching a gradient that crosses 100 nits. The smooth headroom
    // curve stays non-zero across white so positive Highlights lifts monotonically through it.
    L += dh * ((dh > 0.0) ? sqrt((1.0 - L) * (1.0 - L) + 0.04) : L);
    L += ds * ((ds > 0.0) ? (1.0 - L) : L);

    if (Whites != 0.0)
        L += (L - Lmid) * (Whites * 0.35) * smoothstep(Lmid, 1.0, L);
    if (Blacks != 0.0)
        L += (Lmid - L) * (Blacks * 0.35) * (1.0 - smoothstep(0.0, Lmid, L));

    if (CurveShadows != 0.0 || CurveDarks != 0.0 || CurveLights != 0.0 || CurveHighlights != 0.0)
    {
        float Ln = saturate(L);
        float pin = 4.0 * Ln * (1.0 - Ln);
        float w0 = pin * smoothstep(0.0, 1.0, saturate(1.0 - abs(Ln - 0.0) / 0.5));
        float w1 = pin * smoothstep(0.0, 1.0, saturate(1.0 - abs(Ln - 0.25) / 0.5));
        float w3 = pin * smoothstep(0.0, 1.0, saturate(1.0 - abs(Ln - 0.75) / 0.5));
        float w4 = pin * smoothstep(0.0, 1.0, saturate(1.0 - abs(Ln - 1.0) / 0.5));
        L += 0.25 * (CurveShadows * w0 + CurveDarks * w1 + CurveLights * w3 + CurveHighlights * w4);
    }
    if (BlackLift != 0.0)
        L += BlackLift * 0.15 * (1.0 - smoothstep(0.0, Lmid, L));

    // 6: contrast as a gain about mid gray. -1 is flat, 0 is inert, +1 doubles.
    L = Lmid + (L - Lmid) * (1.0 + Contrast);
    w = HCColor_SetLightness(w, L * Lwhite);

    // 7: chroma. Saturation is the even scale; vibrance weighs by existing chroma, so saturated color moves least.
    float c  = HCColor_Chroma(w);
    float cn = saturate(c / cmax);
    w = HCColor_ScaleChroma(w, (1.0 + Saturation) * (1.0 + Vibrance * (1.0 - cn)));

    // 8: global hue rotation is intentionally absent; the Color Mixer owns per-range hue.

    // 9: split toning as a chroma offset, not a per-channel gain. Adding to the two chroma axes cannot move
    // lightness, so a strong shadow tint tints without darkening. The two zones meet at mid gray instead of
    // summing to 1, so neutral middle gray no longer takes half of each tint.
    float Lh = saturate(HCColor_Lightness(w) / Lwhite);
    float pivot  = clamp(Lmid + Balance * 0.25, 0.05, 0.95);
    float edgeLo = clamp(0.15 + Balance * 0.25 - Blending * 0.10, 0.0, pivot - 1e-3);
    float edgeHi = clamp(0.85 + Balance * 0.25 + Blending * 0.10, pivot + 1e-3, 1.0);
    float ws = 1.0 - smoothstep(edgeLo, pivot, Lh);
    float wh = smoothstep(pivot, edgeHi, Lh);
    float wm = smoothstep(edgeLo, pivot, Lh) * (1.0 - smoothstep(pivot, edgeHi, Lh));

    float2 tintDir = GradeTintDir(ShadowTint) * ws
                   + GradeTintDir(MidtoneTint) * wm
                   + GradeTintDir(HighlightTint) * wh;

    w += float3(0.0, tintDir * (0.35 * cmax));

    lin = GradeFromWorking(w, space);

    // 12: the hue swatches, on the display-encoded sRGB the vectorscope and histogram read. They
    // run before the tone stage and the gamut check, so the display transform and the compression see the mixed
    // colors and the shift cannot undo the compression.
    if (GradeHueActive())
    {
        // Peak-normalized: values above 1 (HDR highlights, SDR overshoot) are shifted as one color instead of
        // being clipped to 1 with the excess added back unshifted.
        float3 enc  = HCColor_LinearToSRGB(max(lin, 0.0));
        float  peak = max(enc.r, max(enc.g, enc.b));
        float  norm = max(peak, 1.0);
        enc = GradeHueShift(enc / norm);
        lin = HCColor_SRGBToLinear(enc * norm);
    }

    // 10: bleach bypass. First order on purpose: desaturate toward luminance, then give the contrast back.
    if (BleachBypass > 0.0)
    {
        float lum = dot(lin, float3(0.2126, 0.7152, 0.0722));
        lin = lerp(lin, float3(lum, lum, lum), 0.7 * BleachBypass);

        // Silver retention is contrast, not a lift: a log-space S-curve about mid gray, as a luminance ratio so
        // hue survives. A flat gain raised the shadows along with the highlights.
        float l2 = max(dot(lin, float3(0.2126, 0.7152, 0.0722)), 1e-5);
        float exp = 1.0 + 0.25 * BleachBypass;
        float gain = HC_AGX_MID * pow(l2 / HC_AGX_MID, exp);
        float white = HC_AGX_MID * pow(1.0 / HC_AGX_MID, exp);
        lin *= (gain / max(white, 1e-5)) / l2;
    }

    // 11: rolloff, applied as a luminance ratio so the hue survives it.
    if (Rolloff > 0.0)
    {
        float lum = max(dot(lin, float3(0.2126, 0.7152, 0.0722)), 1e-5);
        lin *= GradeRolloff(lum, Rolloff) / lum;
    }

    // 13: the tone stage, if asked for. It is a display transform, so it runs after the grade has decided what the
    // picture is, and before the gamut check decides what can actually be shown.
    if (BUFFER_COLOR_SPACE < 2)
    {
        if (ToneStage == 1)
            lin = GradeAgX(lin);
        else if (ToneStage == 2)
            lin = GradeOpenDRT(lin);
    }

    // 14: gamut compression, last because its entire job is to decide what to do with colors the display cannot
    // show - and because everything above it is allowed to create them.
    if (GamutCompress != 0)
        lin = GradeCompress(lin);

    // Back into the buffer's primaries, because the store's PQ or HLG encode writes buffer codes.
#if BUFFER_COLOR_SPACE >= 3
    lin = HCColor_SRGBToRec2020(lin);
#endif

    return lin;
}

/*==============================================================================
    The table as a layout

    Cell to value, and the fetch. The table is 3D, so the index is the address. run_tests.py checks that the
    declaration is a real 3D texture and that the dispatch covers exactly the grid, which is the pair that can
    still go wrong.
==============================================================================*/

float3 GradeCellValue(int3 cell)
{
    return (float3)cell / (float)(HC_LUT_G - 1);
}

float3 GradeLutFetch(int3 cell)
{
    return tex3Dfetch(sGradeLut, cell).rgb;
}

/*==============================================================================
    Tetrahedral sampling

    The cell is split into six tetrahedra and only four of its corners are read, which is both more accurate
    than trilinear (no 1.5-2.5 dE banding across a gradient) and cheaper in fetches, 4 against 8.

    Which tetrahedron holds the point is decided by the ordering of the fractional coordinates. The corners are
    the low corner, the one reached by the largest fraction, the one reached by the largest and the middle, and
    the high corner; the weights are the fractions sorted descending. Written that way the six cases collapse
    into one expression plus a two-corner select.
==============================================================================*/

float3 GradeLutSample(float3 enc)
{
    // Kept strictly inside the grid rather than clamped after the floor: clamping the *cell* to G-2 moves the
    // cell origin under the sample, so f comes out bigger than 1 on the top face and the fetch blends the wrong
    // tetrahedron - the classic "round-cropped at the top corner" LUT bug. 1e-4 of a cell is 1/40 of an 8-bit
    // LSB and buys a clean f in [0, 1) with no corner special cases.
    float3 p  = min(saturate(enc), 0.9999) * (float)(HC_LUT_G - 1);
    int3   i0 = (int3)floor(p);

    float3 f = p - (float3)i0;

    float w1 = max(f.x, max(f.y, f.z));
    float w3 = min(f.x, min(f.y, f.z));
    float w2 = f.x + f.y + f.z - w1 - w3;

    int3 o1;
    int3 o2;

    // A select tree rather than a branch chain. Adjacent pixels frequently land in different tetrahedra, and each
    // arm is three int3 constants, so a branch costs more than computing both sides. Ties are safe by construction:
    // two equal fractions put the sample on a face the sharing tetrahedra agree on, and the matching weights are
    // equal too, so either corner order gives the same result.
    bool xMax = (f.x >= f.y) && (f.x >= f.z);
    bool yMax = (f.y >= f.z) && (f.y > f.x);

    o1 = xMax ? int3(1, 0, 0) : (yMax ? int3(0, 1, 0) : int3(0, 0, 1));

    o2 = xMax ? ((f.y >= f.z) ? int3(1, 1, 0) : int3(1, 0, 1))
       : yMax ? ((f.x >= f.z) ? int3(1, 1, 0) : int3(0, 1, 1))
              : ((f.x >= f.y) ? int3(1, 0, 1) : int3(0, 1, 1));

    float3 c0 = GradeLutFetch(i0);
    float3 c1 = GradeLutFetch(i0 + o1);
    float3 c2 = GradeLutFetch(i0 + o2);
    float3 c3 = GradeLutFetch(i0 + int3(1, 1, 1));

    return c0 + w1 * (c1 - c0) + w2 * (c2 - c1) + w3 * (c3 - c2);
}

/*==============================================================================
    Passes
==============================================================================*/

groupshared uint  g_bakeNeeded;
groupshared float3 g_whiteGain;

[shader("compute")]
void GradeBake_CS(uint3 dtid : SV_DispatchThreadID, uint3 gtid : SV_GroupThreadID)
{
    // One thread per work group does the uniform-only work: the signature compare and, when a bake is due, the
    // white-balance gain - rather than 64 identical copies of both in the tile.
    if (gtid.x == 0 && gtid.y == 0 && gtid.z == 0)
    {
        g_bakeNeeded = GradeNeeded() ? 1u : 0u;
        if (g_bakeNeeded != 0u)
            g_whiteGain = GradeWhiteGain(Warmth, Tint);
    }

    // Every thread must reach this barrier, so it comes before any early out.
    barrier();

    if (g_bakeNeeded == 0u || any(dtid >= (uint3)HC_LUT_G))
        return;

    // 4x4x4 groups: 64 threads, one full Wave64 on RDNA with no idle lanes, and a dispatch that is exactly the grid.
    int3 cell = int3(dtid);

    float3 lin    = GradeDomainDecode(GradeCellValue(cell));
    float3 graded = GradeLinear(lin, g_whiteGain);

    tex3Dstore(stGradeLut, cell, float4(GradeLinearToBuffer(graded), 1.0));
}

// Publish the eight Color Mixer swatches for HC Scopes. This is one 1x1 thread writing nine texels; it does
// not depend on the grade bake being needed, so the vectorscope targets stay live when the grade is inert.
void PublishMixerTargets()
{
    tex2Dstore(stHC_ColorMixerState, int2(0, 0), float4(HueReds,     1.0));
    tex2Dstore(stHC_ColorMixerState, int2(1, 0), float4(HueOranges,  1.0));
    tex2Dstore(stHC_ColorMixerState, int2(2, 0), float4(HueYellows,  1.0));
    tex2Dstore(stHC_ColorMixerState, int2(3, 0), float4(HueGreens,   1.0));
    tex2Dstore(stHC_ColorMixerState, int2(4, 0), float4(HueAquas,    1.0));
    tex2Dstore(stHC_ColorMixerState, int2(5, 0), float4(HueBlues,    1.0));
    tex2Dstore(stHC_ColorMixerState, int2(6, 0), float4(HuePurples,  1.0));
    tex2Dstore(stHC_ColorMixerState, int2(7, 0), float4(HueMagentas, 1.0));
    tex2Dstore(stHC_ColorMixerStamp, int2(0, 0),
               float4((float)((uint)GradeFrame & HC_COLOR_MIXER_STAMP_MASK), 0.0, 0.0, 0.0));
}

// Its own pass: the bake must not read the texel it is about to write. The guard also stops the 1x1 UAV write on
// idle frames; the mixer-target publish below still runs every frame.
[shader("compute")]
void GradeSigCommit_CS(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x != 0 || tid.y != 0)
        return;

    if (GradeNeeded())
        tex2Dstore(stGradeSig, int2(0, 0), GradeSignature());

    PublishMixerTargets();
}

// Interleaved gradient noise: one frac and two dots, no transcendental, and no diagonal structure at high
// resolution.
float GradeNoise(float2 p)
{
    return frac(52.9829189 * frac(dot(p, float2(0.06711056, 0.00583715))));
}

float4 GradeApply_PS(float4 vpos : SV_Position, float2 uv : TEXCOORD0) : SV_Target
{
    float3 src = tex2D(ReShade::BackBuffer, uv).rgb;

    // The debug view shows the slice through middle gray of the cube, which is what a 2D preview of a 3D table can
    // show. The domain's middle index is not middle gray on the HDR log shaper: 0.5 is -2 EV (0.25 linear), while
    // 18% gray sits at 0.476 there and 0.461 on the SDR encoded domain.
    if (ShowBake != 0)
    {
        float zSlice = GradeDomainEncode(float3(HC_AGX_MID, HC_AGX_MID, HC_AGX_MID)).x;
        float3 bake = tex3Dlod(sGradeLut, float4(uv, zSlice, 0.0)).rgb;
#if BUFFER_COLOR_SPACE == 2
        bake = bake / (1.0 + bake);
#endif
        return float4(bake, 1.0);
    }

    bool inert = GradeIsIdentity();

    // The only true no-op: nothing to grade, nothing to dither, nothing to compare.
    if (inert && Dither == 0 && CompareWipe <= 0.0 && ShowClipping == 0)
        return float4(src, 1.0);

    float3 graded = src;

    if (!inert)
    {
        // The table is indexed in the domain its bake used - encoded SDR, or a log shaper on an HDR buffer.
        graded = GradeLutSample(GradeDomainFromBuffer(src));
    }

    if (Amount < 1.0)
        graded = GradeLinearToBuffer(lerp(GradeBufferToLinear(src), GradeBufferToLinear(graded), Amount));

    // Straight A/B: everything left of the line is the frame as it arrived; the boundary gets a hairline.
    if (CompareWipe > 0.0)
    {
        if (uv.x < CompareWipe)
            graded = src;
        if (abs(vpos.x - CompareWipe * BUFFER_WIDTH) < 1.0)
            graded = HCColor_LinearToBuffer(float3(0.5, 0.5, 0.5));
    }

    if (ShowClipping != 0)
    {
        float brightest = max(graded.r, max(graded.g, graded.b));
        float darkest   = min(graded.r, min(graded.g, graded.b));

        // Thresholds and paint are in the buffer's own units: 0.998 is 9,811 nits on PQ and SDR white on scRGB,
        // and a raw (0, 0, 1) paints a 10,000-nit blue on HDR10.
#if BUFFER_COLOR_SPACE == 2
        // scRGB is linear and unbounded: the floor is 0, where the store clips a negative, and the top is four
        // times SDR white, the peak the meter stops counting headroom at, less the 2 % it treats as already gone.
        float crushed = (brightest <= 0.0) ? 1.0 : 0.0;
        float blown   = step(4.0 * 0.98, brightest);    // any channel at the ceiling
#else
        float crushed = 1.0 - step(0.002, brightest);   // every channel at the floor
        float blown   = step(0.998, brightest);         // any channel at the ceiling
#endif

        // The paint is a light level too: encoded, so a 100-nit marker on HDR10 rather than a 10,000-nit code.
        float3 crushedPaint = HCColor_LinearToBuffer(float3(0.0, 0.0, 1.0));
        float3 blownPaint   = HCColor_LinearToBuffer(float3(1.0, 0.0, 0.0));

        graded = lerp(graded, crushedPaint, crushed * 0.9);
        graded = lerp(graded, blownPaint, blown * 0.9);
    }

    if (Dither != 0)
    {
        // Triangular, one LSB of the container, per pixel and per frame: a fixed pattern reads as texture and a
        // per-pixel-only pattern reads as static in motion. Temporal on purpose, unlike the meter's fixed blue
        // noise, so two captures of a frozen frame do differ - and Auto's swapchain depth on a half-float buffer is
        // below the ulp it writes into, so 10 Bit is the honest choice on scRGB.
        int bits = (Dither == 1) ? BUFFER_COLOR_BIT_DEPTH : ((Dither == 2) ? 8 : 10);
        float scale = (float)((1 << bits) - 1);

        float2 phase = float2((float)(GradeFrame % 128), (float)(GradeFrame % 97)) * 1.618;

        float n1 = GradeNoise(vpos.xy + phase);
        float n2 = GradeNoise(vpos.xy + phase + float2(37.0, 17.0));

        // True black stays black, and the amplitude eases down near the OLED floor so 10-bit dark fades do
        // not shimmer a code above black.
        float floorFade = smoothstep(0.0, 0.02, max(dot(graded, float3(0.2126, 0.7152, 0.0722)), 0.0));
        graded += ((n1 - n2) / scale) * step(1e-9, graded) * floorFade;
    }

    // scRGB (BUFFER_COLOR_SPACE 2) legitimately exceeds 1.0 - that is what 1.0 means on that buffer, 80 nits - so an
    // unconditional saturate here clipped every highlight back to white and killed negative wide-gamut values. The
    // encoded and PQ buffers still need it: their code values are bounded by definition.
#if BUFFER_COLOR_SPACE == 2
    return float4(graded, 1.0);
#else
    return float4(saturate(graded), 1.0);
#endif
}

technique HC_Mastering <
    ui_label = "HC Mastering";
    ui_tooltip = "The grade: white balance, exposure, tone, color and dither. Works with or without HC Camera Link.";
>
{
    pass GradeBake      { ComputeShader = GradeBake_CS<4, 4, 4>; DispatchSizeX = (HC_LUT_G + 3) / 4; DispatchSizeY = (HC_LUT_G + 3) / 4; DispatchSizeZ = (HC_LUT_G + 3) / 4; }
    pass GradeSigCommit { ComputeShader = GradeSigCommit_CS<1, 1, 1>; DispatchSizeX = 1; DispatchSizeY = 1; DispatchSizeZ = 1; }
    pass GradeApply     { VertexShader = PostProcessVS; PixelShader = GradeApply_PS; }
}
