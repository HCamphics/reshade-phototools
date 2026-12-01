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
    loads a preset and plays pays one fetch per pixel and nothing else; a user who never turns the effect on
    pays nothing at all, because the apply pass short-circuits.

    Pipeline, 3 passes
        GradeBake      512x512   one thread per cell: the whole chain, at 32-bit, into RGBA16F
        GradeSigCommit 1x1       the signature, so the bake knows when to run again
        GradeApply     full      tetrahedral fetch, Amount blend, dither

    The working space is a choice - Oklab, CIELAB, ICtCp, IPT - and it costs nothing, because the choice lives in
    the bake. HC_Color.fxh has the transforms and the reasoning, including why polar Oklch is not a fifth option
    yet: with only a scalar chroma scale and a constant rotation, it is the same operation as Oklab.

    Two things here are for judging a grade rather than making one: Compare Wipe splits the frame against the
    ungraded original, and Show Clipping paints the ends of the range so it is obvious what the grade is eating.

    Limits, stated rather than hidden:
      - SDR only. An HDR swapchain is already linear and this assumes sRGB, exactly like the rest of the pack.
        The HDR path is designed (_dev/MASTERING-PLAN.md, M5) and not built.
      - No gamut compression yet (M4). Out-of-range results clip, as they do in every other ReShade grade.
      - AgX and other display transforms are M6. The grade is display-referred by definition: the game already
        tone-mapped, and a second display transform on top is double toning.

    Order inside the chain follows Adobe's own documentation, which states that Exposure, Highlights, Shadows
    and Contrast must run in that order because the recovery stages are image-adaptive and contrast applied
    early destroys the data they would have used.

    Repo:    https://github.com/HCamphics/reshade-phototools
    License: CC BY-NC 4.0 - see LICENSE in the repository root.

==============================================================================*/

#include "ReShade.fxh"
#include "ReShadeUI.fxh"
#include "HC_Color.fxh"

/*==============================================================================
    The lookup table

    64^3 = 262,144 cells, stored as 8x8 tiles of 64x64 slices in one 512x512 texture rather than as a 4096x64
    strip: the four corners of a tetrahedral fetch are neighbours inside a tile and 4096 texels apart in a
    strip, for the same texel count. The two helpers below are the layout, and run_tests.py checks that they
    invert each other.
==============================================================================*/

#ifndef HC_LUT_G
    #define HC_LUT_G 64
#endif

// White balance is driven in mireds (10^6 / K), which is the perceptually even scale for color temperature.
// 6500 K is 153.85 mired. The slider spans +/-110 mired, so +1 lands near 22000 K and -1 near 3800 K; higher
// kelvin is the warmer picture, because that is how a converter compensates.
#define HC_MIRED_6500 153.846153846
#define HC_MIRED_SPAN 110.0

// Where the rolloff starts. Below this the curve is the identity; above it eases into a shoulder.
#define HC_ROLLOFF_KNEE 0.75

/*------------------------------------------------------------------------------
    The LUT domain

    An 8-bit SDR buffer is already perceptually distributed, so the table is indexed by the encoded value directly
    and one cell is one code value. A linear HDR buffer is not: it puts half its range above 0.5 and almost nothing
    in the shadows, so indexing it directly would spend the grid where a frame never goes and crush the darks. HDR
    therefore gets a log2 shaper over -12..+8 EV, and the same shaper runs in the apply pass - a bake and an apply
    pass that disagree about the domain is a grade that is subtly wrong everywhere with no artifact to point at.
------------------------------------------------------------------------------*/

#if BUFFER_COLOR_SPACE >= 2
    #define HC_DOMAIN_LOG 1
#else
    #define HC_DOMAIN_LOG 0
#endif

#define HC_DOMAIN_EV_MIN (-12.0)
#define HC_DOMAIN_EV_MAX (  8.0)

// scRGB puts SDR white at 1.0 = 80 nits; PQ puts 10,000 nits at 1.0. The factor between them is 125.
#define HC_PQ_TO_SCRGB 125.0

// A real 3D texture, not a flattened 2D atlas. ReShade 6.8 exposes texture3D, sampler3D and storage3D, so there is
// no reason to tile slices into a grid - that layout puts slice N's last texel next to slice N+1's first, which means
// any hardware-filtered tap near a boundary bleeds into the wrong slice and leaves a seam every N blue steps. Point
// fetches dodge the bleed but keep the arithmetic, and arithmetic is what has a bug in it once. Here the cell index
// *is* the texel address.
texture3D TexGradeLut  { Width = HC_LUT_G; Height = HC_LUT_G; Depth = HC_LUT_G; Format = RGBA16F; };
sampler3D sGradeLut    { Texture = TexGradeLut; AddressU = CLAMP; AddressV = CLAMP; AddressW = CLAMP;
                         MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };
storage3D stGradeLut   { Texture = TexGradeLut; };

// A 1x1 stamp holding the signature of everything the bake reads - the same pattern HC_LensVignette uses to
// skip its own pupil integral. RGBA32F because it is one texel and precision is the entire point of it.
texture TexGradeSig  { Width = 1; Height = 1; Format = RGBA32F; };
sampler sGradeSig    { Texture = TexGradeSig; };
storage2D stGradeSig { Texture = TexGradeSig; };

uniform int GradeFrame < source = "framecount"; >;

/*==============================================================================
    UI

    Two categories a photographer can work in without knowing what a working space is, and one closed
    Advanced category for the people who do. Order inside Basic is the order Adobe uses, which is the order
    the hand reaches for.
==============================================================================*/

uniform float Warmth <
    ui_type = "drag"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Basic";
    ui_label = "Warmth";
    ui_tooltip = "White balance. +1 warms the frame and -1 cools it; the scale is mireds, so equal drag is an equal shift. 0 is 6500 K.";
> = 0.0;

uniform float Tint <
    ui_type = "drag"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Basic";
    ui_label = "Tint";
    ui_tooltip = "Green to magenta: positive leans green, negative magenta. Casts neutrals on purpose, which is what a tint is for.";
> = 0.0;

uniform float Exposure <
    ui_type = "drag"; ui_min = -4.0; ui_max = 4.0; ui_step = 0.01;
    ui_category = "Basic";
    ui_label = "Exposure";
    ui_tooltip = "In stops, applied in linear light before anything else. +1 is twice the light. Leave at zero with HC Auto Exposure on: the meter already sets the frame's exposure and the two would double.";
> = 0.0;

uniform float Contrast <
    ui_type = "drag"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Basic";
    ui_label = "Contrast";
    ui_tooltip = "Pivots at mid gray in the working space, so both ends move instead of one end painting the other.";
> = 0.0;

uniform float Highlights <
    ui_type = "drag"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Basic";
    ui_label = "Highlights";
    ui_tooltip = "Pulls the bright end down when negative. It can redistribute a clipped highlight, never recover it.";
> = 0.0;

uniform float Shadows <
    ui_type = "drag"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Basic";
    ui_label = "Shadows";
    ui_tooltip = "Opens or deepens the dark end. A lift eases off as it approaches white, so it cannot wash the frame out.";
> = 0.0;

uniform float Vibrance <
    ui_type = "drag"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Basic";
    ui_label = "Vibrance";
    ui_tooltip = "Artistic: weights the push toward muted color, so already-saturated color moves least. Reach for this before Saturation.";
> = 0.0;

uniform float Saturation <
    ui_type = "drag"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Basic";
    ui_label = "Saturation";
    ui_tooltip = "Chroma around the neutral axis. -1 is monochrome, 0 the frame as it arrived, +1 twice the chroma.";
> = 0.0;


uniform float Amount <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Basic";
    ui_label = "Amount";
    ui_tooltip = "Blends the grade over the original frame. 1 is the full grade, 0 leaves the frame untouched.";
> = 1.0;

uniform float ShadowHue <
    ui_type = "drag"; ui_min = 0.0; ui_max = 360.0; ui_step = 1.0;
    ui_category = "Color";
    ui_label = "Shadow Hue";
    ui_tooltip = "Which color the dark end takes, in degrees of hue. 30 is orange, 210 is blue.";
> = 30.0;

uniform float ShadowSaturation <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Color";
    ui_label = "Shadow Saturation";
    ui_tooltip = "How much color goes into the dark end. 0 is inert, so this is the first control to move.";
> = 0.0;

uniform float HighlightHue <
    ui_type = "drag"; ui_min = 0.0; ui_max = 360.0; ui_step = 1.0;
    ui_category = "Color";
    ui_label = "Highlight Hue";
    ui_tooltip = "Which color the bright end takes, in degrees of hue. 210 is blue, 45 is gold.";
> = 210.0;

uniform float HighlightSaturation <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Color";
    ui_label = "Highlight Saturation";
    ui_tooltip = "How much color goes into the bright end. 0 is inert; both zones tint without moving lightness.";
> = 0.0;

uniform float HueShift <
    ui_type = "drag"; ui_min = -180.0; ui_max = 180.0; ui_step = 0.1;
    ui_category = "Color";
    ui_label = "Hue Shift";
    ui_tooltip = "Artistic: rotates every hue at once. Neutrals are unaffected because they have no hue to rotate.";
> = 0.0;

uniform int WorkingSpace <
    ui_type = "combo";
    ui_items = "Oklab\0CIELAB\0ICtCp\0IPT\0";
    ui_category = "Advanced";
    ui_category_closed = true;
    ui_label = "Working Space";
    ui_tooltip = "Where the math happens. Oklab is the intended default, CIELAB is legacy, ICtCp suits HDR. Baked, so it costs nothing per pixel.";
> = 0;

uniform float Rolloff <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Advanced";
    ui_category_closed = true;
    ui_label = "Highlight Rolloff";
    ui_tooltip = "Compresses the top end before it clips. Softens a hard shoulder but cannot reconstruct discarded detail.";
> = 0.0;

uniform int GamutCompress <
    ui_type = "combo";
    ui_items = "Clip\0Compress\0";
    ui_category = "Advanced";
    ui_category_closed = true;
    ui_label = "Gamut Compress";
    ui_tooltip = "What happens to color the display cannot show. Clip is what every other grade does; Compress eases chroma toward the boundary and keeps the hue.";
> = 0;

uniform float BleachBypass <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Advanced";
    ui_category_closed = true;
    ui_label = "Bleach Bypass";
    ui_tooltip = "Artistic: the silver-retention look, desaturating toward luminance while lifting contrast.";
> = 0.0;

uniform int Dither <
    ui_type = "combo";
    ui_items = "Off\0Auto\08 Bit\010 Bit\0";
    ui_category = "Advanced";
    ui_category_closed = true;
    ui_label = "Dither";
    ui_tooltip = "The noise an 8-bit output needs to hide the banding a grade exposes. Auto reads the buffer depth; off by default.";
> = 0;

uniform int ToneStage <
    ui_type = "combo";
    ui_items = "None\0AgX\0";
    ui_category = "Advanced";
    ui_category_closed = true;
    ui_label = "Tone Stage";
    ui_tooltip = "Artistic: AgX's tonescale and its 20% gamut inset. It cannot undo the game's own tone map, so it is a look, not a correction.";
> = 0;

uniform int ShowBake <
    ui_type = "combo";
    ui_items = "Off\0On\0";
    ui_category = "Advanced";
    ui_category_closed = true;
    ui_label = "Show Bake";
    ui_tooltip = "Draws the middle slice of the baked table across the frame, for looking at a grade without a test scene.";
> = 0;

uniform float CompareWipe <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Advanced";
    ui_category_closed = true;
    ui_label = "Compare Wipe";
    ui_tooltip = "Splits the frame: left of the line is ungraded, right is graded. 0 is off; it is the fastest A/B there is.";
> = 0.0;

uniform int ShowClipping <
    ui_type = "combo";
    ui_items = "Off\0On\0";
    ui_category = "Advanced";
    ui_category_closed = true;
    ui_label = "Show Clipping";
    ui_tooltip = "Paints crushed black blue and blown white red, so it is obvious which end the grade is eating.";
> = 0;

/*==============================================================================
    Signature

    Four chains, not one. A single float compared at 1e-5 is roughly 100,000 buckets for sixteen controls, which
    is close enough to a birthday problem that two sliders moving at once can land on the same value - and that
    failure is silent, because the table simply keeps the old grade. Four independent hashes cost three extra
    frac() calls and make the collision astronomically unlikely.

    The hash itself is HC_Camera.fxh's, widened: same shape, different weights per channel.
==============================================================================*/

float4 GradeHashStep(float4 s, float v)
{
    return frac(s * float4(3.17, 5.31, 7.73, 11.19) + v * float4(0.7331, 0.3771, 0.9173, 0.1911));
}

// Everything the bake reads. Adding an operator means adding a line here, and run_tests.py checks that every
// uniform the bake body touches is covered by this function - a missing line is a slider that does nothing
// until something else happens to move.
float4 GradeSignature()
{
    float4 s = float4(0.5, 0.31, 0.77, 0.13);

    s = GradeHashStep(s, Warmth * 0.5 + 0.5);
    s = GradeHashStep(s, Tint * 0.5 + 0.5);
    s = GradeHashStep(s, Exposure / 8.0 + 0.5);
    s = GradeHashStep(s, Contrast * 0.5 + 0.5);
    s = GradeHashStep(s, Highlights * 0.5 + 0.5);
    s = GradeHashStep(s, Shadows * 0.5 + 0.5);
    s = GradeHashStep(s, Vibrance * 0.5 + 0.5);
    s = GradeHashStep(s, Saturation * 0.5 + 0.5);
    s = GradeHashStep(s, ShadowHue / 360.0);
    s = GradeHashStep(s, ShadowSaturation);
    s = GradeHashStep(s, HighlightHue / 360.0);
    s = GradeHashStep(s, HighlightSaturation);
    s = GradeHashStep(s, HueShift / 360.0 + 0.5);
    s = GradeHashStep(s, Rolloff);
    s = GradeHashStep(s, BleachBypass);
    s = GradeHashStep(s, WorkingSpace / 4.0);
    s = GradeHashStep(s, GamutCompress);
    s = GradeHashStep(s, ToneStage);

    return 0.5 + 0.5 * s;
}

bool GradeNeeded()
{
    float4 stored = tex2Dlod(sGradeSig, float4(0.5, 0.5, 0.0, 0.0));
    return any(abs(stored - GradeSignature()) > 1e-5);
}

// True when nothing the bake reads has moved. That is what makes the effect byte-identical at its defaults
// instead of "identical to half-float rounding", which is not the same thing to a diff tool or a user.
// Dither is deliberately not part of this: it is a per-pixel job that must still run when the grade is inert.
bool GradeIsIdentity()
{
    return Warmth == 0.0
        && Tint == 0.0
        && Exposure == 0.0
        && Contrast == 0.0
        && Highlights == 0.0
        && Shadows == 0.0
        && Vibrance == 0.0
        && Saturation == 0.0
        && ShadowSaturation == 0.0
        && HighlightSaturation == 0.0
        && HueShift == 0.0
        && Rolloff == 0.0
        && BleachBypass == 0.0
        && GamutCompress == 0
        && ToneStage == 0;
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

    float3 target = HCColor_XYZToLinear(float3(xy.x / xy.y, 1.0, (1.0 - xy.x - xy.y) / xy.y));
    float3 base   = HCColor_XYZToLinear(float3(ref.x / ref.y, 1.0, (1.0 - ref.x - ref.y) / ref.y));

    float3 gain = base / max(target, 1e-4);

    // A white balance changes color, not exposure.
    gain /= max(dot(gain, float3(0.2126, 0.7152, 0.0722)), 1e-4);

    // Tint is the perpendicular axis: green one way, magenta the other.
    gain.y *= 1.0 + 0.25 * tint;
    gain.x *= 1.0 - 0.125 * tint;
    gain.z *= 1.0 - 0.125 * tint;

    return gain;
}

/*==============================================================================
    The grade

    Ordered, and the order is the look. Exposure and white balance move light; everything after them works in
    the perceptual space, which is the only reason the space is a control.

    Highlights and shadows run before contrast - Adobe's own stated ordering - and each is weighted by
    lightness so the two ends cannot fight over the midtones. Both are written to approach white or black but
    never pass it, which is what stops a recovery from posterizing.

    Cost: this whole function runs 262,144 times per bake, once, and never again until a slider moves.
==============================================================================*/

/*==============================================================================
    Buffer and domain conversions

    Three buffer encodings, all normalized to "SDR white is 1.0" internally so the grade itself never has to know
    which one it is running on. The bake and the apply pass both go through these, which is the whole point.
==============================================================================*/

float3 GradeBufferToLinear(float3 c)
{
#if BUFFER_COLOR_SPACE == 2
    return c;                                       // scRGB: already linear, 1.0 = 80 nits
#elif BUFFER_COLOR_SPACE == 3
    return float3(HCColor_PQDecode(c.r), HCColor_PQDecode(c.g), HCColor_PQDecode(c.b)) * HC_PQ_TO_SCRGB;
#else
    return HCColor_SRGBToLinear(c);
#endif
}

float3 GradeLinearToBuffer(float3 lin)
{
#if BUFFER_COLOR_SPACE == 2
    return max(lin, 0.0);                           // the swapchain wants linear light
#elif BUFFER_COLOR_SPACE == 3
    float3 y = max(lin, 0.0) * (1.0 / HC_PQ_TO_SCRGB);
    return float3(HCColor_PQEncode(y.r), HCColor_PQEncode(y.g), HCColor_PQEncode(y.b));
#else
    return HCColor_LinearToSRGB(saturate(lin));
#endif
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
    return exp2(d * (HC_DOMAIN_EV_MAX - HC_DOMAIN_EV_MIN) + HC_DOMAIN_EV_MIN);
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
// showing as a crease. It never lifts: the previous form was normalized so that white stayed at 1, which bowed
// every midtone *up* (0.5 -> 0.6 at full strength) and only ever compressed values above 1, i.e. the opposite of
// what the control says. White now lands at 0.91 at full strength, which is what a rolloff costs.
float GradeRolloff(float lum, float amount)
{
    float t = max(lum - HC_ROLLOFF_KNEE, 0.0);
    float rolled = (lum - t) + (1.0 - HC_ROLLOFF_KNEE) * (1.0 - exp(-t / (1.0 - HC_ROLLOFF_KNEE)));
    return lerp(lum, rolled, amount);
}

/*==============================================================================
    Gamut compression

    A grade pushes color outside sRGB all the time - saturation, contrast, a split tint - and every other ReShade
    grade then clips it, which is why a saturated highlight goes white instead of staying at the edge of the gamut.
    This eases chroma toward the boundary instead, holding hue and lightness.

    Done in the bake, where it is affordable: finding the boundary is an eight-step bisection on chroma, which at
    one pixel would be indefensible and at 262,144 cells once per slider drag is free.

    Deliberately not the full two-clip method from the literature. That one also solves for the nearest lightness at
    fixed chroma and blends the two, because chroma-only compression pulls a sun disk toward white and
    lightness-only compression over-saturates its halo. The blend needs the cusp, and the visible benefit is
    confined to colors far outside the gamut - where the soft knee below already avoids the hard edge. Recorded in
    _dev/PHYSICS-AUDIT.md as a known simplification rather than a finished implementation.
==============================================================================*/

#define HC_GAMUT_EPS    1e-4
#define HC_GAMUT_STEPS  8
#define HC_GAMUT_CHROMA 0.62     // bisection ceiling: pure sRGB red is ~0.26 in Oklab, so this cannot bind

float GradeMaxChroma(float L, float2 dir)
{
    float lo = 0.0;
    float hi = HC_GAMUT_CHROMA;

    for (int i = 0; i < HC_GAMUT_STEPS; ++i)
    {
        float mid = 0.5 * (lo + hi);

        if (HCColor_InGamut(HCColor_OklabToLinear(float3(L, dir * mid)), HC_GAMUT_EPS))
            lo = mid;
        else
            hi = mid;
    }

    return lo;
}

// The lightness half of the problem, for colors whose L is outside [0, 1] to begin with. Contracting the whole
// triple toward a mid grey shrinks chroma and lightness together and therefore keeps the hue - while clamping L
// first, which is what this replaced, leaves a single point (white) available and throws the hue away. Mid grey is
// in gamut by construction, so the bisection always terminates.
float3 GradeContractToGrey(float3 w)
{
    const float3 grey = float3(0.6, 0.0, 0.0);

    float lo = 0.0;
    float hi = 1.0;

    for (int i = 0; i < HC_GAMUT_STEPS; ++i)
    {
        float mid = 0.5 * (lo + hi);

        if (HCColor_InGamut(HCColor_OklabToLinear(lerp(w, grey, mid)), HC_GAMUT_EPS))
            hi = mid;
        else
            lo = mid;
    }

    return HCColor_OklabToLinear(lerp(w, grey, hi));
}

float3 GradeCompress(float3 lin)
{
    if (HCColor_InGamut(lin, HC_GAMUT_EPS))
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
        if (!HCColor_InGamut(mapped, 2.0 * HC_GAMUT_EPS))
            mapped = GradeContractToGrey(w);
    }

    // Eight bisection steps land just inside, not on, the boundary; anything still outside is numerical residue.
    return HCColor_InGamut(mapped, 2.0 * HC_GAMUT_EPS) ? mapped : saturate(mapped);
}

/*==============================================================================
    AgX (M6)

    Troy Sobotka's display transform, from the tonescale parameters in his own config: -10..+6.5 EV around an 0.18
    middle grey, power 1.5, slope 2.4. Structure is the reference one - inset the gamut, encode to log, run the
    sigmoid per channel, outset - and the sigmoid is the exact curve rather than a fit:

        exponential(x) = x / (1 + |x|^p)^(1/p)          (odd extension; the reference is undefined for x < 0)
        sigmoid(x)     = s(x) * exponential((slope * (x - xp)) / s(x)) + yp

    with xp = -minEV / (maxEV - minEV) and yp = midGrey^(1/slope), and s the scale that makes the curve pass through
    both pivots.

    Two honest caveats, both in the tooltip as well. The inset is derived from the documented 20% global compression
    rather than lifted from Blender's per-channel matrices, so this is AgX's *shape*, not its shipped bit-exact
    numbers. And the input is display-referred: the game already tone-mapped, so this is a look on top of another
    transform, not a replacement for one.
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

// sRGB primaries compressed 20% toward D65 and rebuilt: the reference's inset, and its inverse as the outset.
#define HC_AGX_INSET_0 float3(0.8425278012, 0.1430337358, 0.0144384631)
#define HC_AGX_INSET_1 float3(0.0425278012, 0.9430337358, 0.0144384631)
#define HC_AGX_INSET_2 float3(0.0425278012, 0.1430337358, 0.8144384631)
#define HC_AGX_OUTSET_0 float3( 1.1968402485, -0.1787921697, -0.0180480788)
#define HC_AGX_OUTSET_1 float3(-0.0531597515,  1.0712078303, -0.0180480788)
#define HC_AGX_OUTSET_2 float3(-0.0531597515, -0.1787921697,  1.2319519212)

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
    lin = max(lin, 0.0);
    lin = float3(dot(lin, HC_AGX_INSET_0), dot(lin, HC_AGX_INSET_1), dot(lin, HC_AGX_INSET_2));

    // Log over -10..+6.5 EV relative to middle grey, normalized to [0, 1] because that is the sigmoid's domain.
    float3 lg = saturate((log2(max(lin, 1e-6) / HC_AGX_MID) - HC_AGX_MIN_EV) / (HC_AGX_MAX_EV - HC_AGX_MIN_EV));

    float3 s = float3(GradeAgXSigmoid(lg.r), GradeAgXSigmoid(lg.g), GradeAgXSigmoid(lg.b));

    return float3(dot(s, HC_AGX_OUTSET_0), dot(s, HC_AGX_OUTSET_1), dot(s, HC_AGX_OUTSET_2));
}

float3 GradeLinear(float3 lin, float3 whiteGain)
{
    int space = WorkingSpace;

    // 1, 2: light first. The white-balance gain arrives as an argument because it depends only on Warmth and Tint
    // and does not vary across the 262,144 cells - it is computed once per work group, in thread 0.
    lin *= exp2(Exposure);
    lin *= whiteGain;

    // 3: into the working space.
    float3 w = HCColor_ToWorking(lin, space);

    // Per-space anchors are constants, not derived here. Deriving them cost four extra transforms per cell - six
    // cube roots and two PQ round trips among them - which was about two thirds of the bake's transform work, and
    // they depend on nothing but the space index.
    float Lmid = HC_SPACE_LMID[space];
    float cmax = HC_SPACE_CMAX[space];

    // 4, 5: highlights, then shadows, both weighted from mid gray *of this space*. Anchoring at Lmid instead of a
    // literal 0.5 is what keeps these masks meaningful in ICtCp: PQ puts 18% gray at I = 0.82, so a 0.5 split
    // there would file every midtone under "highlights" and squeeze "shadows" into the bottom 1% of linear light.
    float L  = HCColor_Lightness(w);
    float Ln = saturate(L);

    float dh = Highlights * 0.5 * smoothstep(Lmid, 1.0, Ln);
    float ds = Shadows    * 0.5 * (1.0 - smoothstep(0.0, Lmid, Ln));

    L += dh * ((dh > 0.0) ? (1.0 - L) : L);
    L += ds * ((ds > 0.0) ? (1.0 - L) : L);

    // 6: contrast as a gain about mid gray. -1 is flat, 0 is inert, +1 doubles.
    L = Lmid + (L - Lmid) * (1.0 + Contrast);
    w = HCColor_SetLightness(w, L);

    // 7: chroma. Saturation is the even scale; vibrance weighs by existing chroma, so saturated color moves least.
    float c  = HCColor_Chroma(w);
    float cn = saturate(c / cmax);
    w = HCColor_ScaleChroma(w, (1.0 + Saturation) * (1.0 + Vibrance * (1.0 - cn)));

    // 8: hue.
    w = HCColor_RotateHue(w, radians(HueShift));

    // 9: split toning as a chroma offset, not a per-channel gain. Adding to the two chroma axes cannot move
    // lightness, so a strong shadow tint tints without darkening - the old per-channel form subtracted 0.5 from a
    // raw colour, and any pick darker than mid gray therefore pulled the shadows down as well as colouring them.
    float Lh = saturate(HCColor_Lightness(w));
    float ws = 1.0 - smoothstep(0.15, 0.85, Lh);
    float wh = smoothstep(0.15, 0.85, Lh);

    float2 tintDir = GradeHueDir(ShadowHue) * (ShadowSaturation * ws)
                   + GradeHueDir(HighlightHue) * (HighlightSaturation * wh);

    w += float3(0.0, tintDir * (0.35 * cmax));

    lin = HCColor_FromWorking(w, space);

    // 10: bleach bypass. First order on purpose: desaturate toward luminance, then give the contrast back.
    if (BleachBypass > 0.0)
    {
        float lum = dot(lin, float3(0.2126, 0.7152, 0.0722));
        lin = lerp(lin, float3(lum, lum, lum), 0.7 * BleachBypass) * (1.0 + 0.25 * BleachBypass);
    }

    // 11: rolloff, applied as a luminance ratio so the hue survives it.
    if (Rolloff > 0.0)
    {
        float lum = max(dot(lin, float3(0.2126, 0.7152, 0.0722)), 1e-5);
        lin *= GradeRolloff(lum, Rolloff) / lum;
    }

    // 12: the tone stage, if asked for. It is a display transform, so it runs after the grade has decided what the
    // picture is, and before the gamut check decides what can actually be shown.
    if (ToneStage != 0)
        lin = GradeAgX(lin);

    // 13: gamut compression, last because its entire job is to decide what to do with colors the display cannot
    // show - and because everything above it is allowed to create them.
    if (GamutCompress != 0)
        lin = GradeCompress(lin);

    return lin;
}

/*==============================================================================
    The table as a layout

    Cell to value, and the fetch. There is no cell-to-texel mapping any more because the table *is* 3D: the index is
    the address. run_tests.py checks that the declaration is a real 3D texture and that the dispatch covers exactly
    the grid, which is the pair that can still go wrong.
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
    // One thread per work group does the uniform-only work: the signature compare and the white-balance gain.
    // Checking the signature per thread meant 64 identical hash chains and 64 identical Planckian fits per tile.
    if (gtid.x == 0 && gtid.y == 0 && gtid.z == 0)
    {
        g_bakeNeeded = GradeNeeded() ? 1u : 0u;
        g_whiteGain  = GradeWhiteGain(Warmth, Tint);
    }

    // Every thread must reach this barrier, so it comes before any early out.
    barrier();

    if (g_bakeNeeded == 0u || any(dtid >= (uint3)HC_LUT_G))
        return;

    // 4x4x4 groups: 64 threads, one full Wave64 on RDNA with no idle lanes, and a dispatch that is exactly the grid.
    int3 cell = int3(dtid);

    float3 lin    = GradeDomainDecode(saturate(GradeCellValue(cell)));
    float3 graded = GradeLinear(lin, g_whiteGain);

    tex3Dstore(stGradeLut, cell, float4(GradeLinearToBuffer(graded), 1.0));
}

// Its own pass: the bake must not read the texel it is about to write. The guard also stops the unconditional
// 1x1 UAV write that used to happen on every idle frame.
[shader("compute")]
void GradeSigCommit_CS(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x != 0 || tid.y != 0 || !GradeNeeded())
        return;

    tex2Dstore(stGradeSig, int2(0, 0), GradeSignature());
}

// Interleaved gradient noise: one frac and two dots, no transcendental, and no diagonal structure at high
// resolution - the old sin(dot(...)) hash showed faint stripes once the frame went past 1080p.
float GradeNoise(float2 p)
{
    return frac(52.9829189 * frac(dot(p, float2(0.06711056, 0.00583715))));
}

float4 GradeApply_PS(float4 vpos : SV_Position, float2 uv : TEXCOORD0) : SV_Target
{
    float3 src = tex2D(ReShade::BackBuffer, uv).rgb;

    // The debug view shows the middle blue slice of the cube, which is what a 2D preview of a 3D table can show.
    if (ShowBake != 0)
        return float4(tex3Dlod(sGradeLut, float4(uv, 0.5, 0.0)).rgb, 1.0);

    bool inert = GradeIsIdentity();

    // The only true no-op: nothing to grade, nothing to dither, nothing to compare. Dither is deliberately not
    // part of GradeIsIdentity(), because cleaning up banding an earlier effect left behind is a reason to run
    // this shader with no grade at all - the old early-out returned before the dither branch and silently did
    // nothing for exactly that case.
    if (inert && Dither == 0 && CompareWipe <= 0.0 && ShowClipping == 0)
        return float4(src, 1.0);

    float3 graded = src;

    if (!inert)
    {
        // The table is indexed in the domain its bake used - encoded SDR, or a log shaper on an HDR buffer.
        graded = GradeLutSample(GradeDomainFromBuffer(src));

        if (Amount < 1.0)
            graded = lerp(src, graded, Amount);
    }

    // Straight A/B: everything left of the line is the frame as it arrived.
    if (CompareWipe > 0.0 && uv.x < CompareWipe)
        graded = src;

    if (ShowClipping != 0)
    {
        float brightest = max(graded.r, max(graded.g, graded.b));
        float darkest   = min(graded.r, min(graded.g, graded.b));

        float crushed = 1.0 - step(0.002, brightest);   // every channel at the floor
        float blown   = step(0.998, darkest);           // every channel at the ceiling

        graded = lerp(graded, float3(0.0, 0.0, 1.0), crushed * 0.9);
        graded = lerp(graded, float3(1.0, 0.0, 0.0), blown * 0.9);
    }

    if (Dither != 0)
    {
        // Triangular, one LSB of the container, per pixel and per frame: a fixed pattern reads as texture and a
        // per-pixel-only pattern reads as static in motion. Auto takes the depth from the swapchain.
        int bits = (Dither == 1) ? BUFFER_COLOR_BIT_DEPTH : ((Dither == 2) ? 8 : 10);
        float scale = (float)((1 << bits) - 1);

        float2 phase = float2((float)(GradeFrame % 128), (float)(GradeFrame % 97)) * 1.618;

        float n1 = GradeNoise(vpos.xy + phase);
        float n2 = GradeNoise(vpos.xy + phase + float2(37.0, 17.0));

        graded += (n1 - n2) / scale;
    }

    return float4(saturate(graded), 1.0);
}

technique HC_Mastering <
    ui_label = "HC Mastering";
    ui_tooltip = "The grade: white balance, exposure, tone, color, dither.\n\nBaked into a 64^3 table and rebuilt only when a slider moves, so it costs one fetch per pixel while you play. Works with or without HC Camera Link.";
>
{
    pass GradeBake      { ComputeShader = GradeBake_CS<4, 4, 4>; DispatchSizeX = HC_LUT_G / 4; DispatchSizeY = HC_LUT_G / 4; DispatchSizeZ = HC_LUT_G / 4; }
    pass GradeSigCommit { ComputeShader = GradeSigCommit_CS<1, 1, 1>; DispatchSizeX = 1; DispatchSizeY = 1; DispatchSizeZ = 1; }
    pass GradeApply     { VertexShader = PostProcessVS; PixelShader = GradeApply_PS; }
}
