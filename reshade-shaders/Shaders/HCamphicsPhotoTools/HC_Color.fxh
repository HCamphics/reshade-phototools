/*==============================================================================

    HC Color - the perceptual working spaces, in one place.

    Five transforms, each a pair: linear sRGB in, a working-space triple out, and the exact inverse. They exist
    so a grade can be dialed in a space where "saturation" means the same thing at every hue and "contrast"
    means the same thing at every brightness - which is not true of RGB, and is why this file exists instead
    of three lines of lerp.

    Why more than one. The spaces trade different things, and the trade is a user choice here because the
    expensive part is baked once (see HC_Mastering.fx):

      Oklab   3x3, cube root, 3x3. ~80 ALU and no other dependency. The default.
      CIELAB  the classic. Its hue linearity is the worst of the four - blues drift toward purple when
              lightness moves - so it is kept for matching published Lab numbers, not because it is good.
      ICtCp   BT.2100. Defined for HDR, and the only one that needs the PQ transfer. Not for casual use: its
              input is BT.2020, not sRGB, so the primaries are crossed first (HCColor_SRGBToRec2020). The
              transform here takes SDR-white-normalised linear; HC_Mastering's ICtCp working space scales to
              absolute PQ (100/10000) and uses its own absolute anchors (18% gray I = 0.348, white = 0.508).
      IPT     best hue linearity of the four, but its I is not luminance, so it is the wrong space for a
              tone curve and the right one for a hue shift.

    Oklch is deliberately not one of them. With only a scalar chroma scale and a constant hue rotation, polar
    (L, C, h) and Cartesian (L, a, b) are the *same* operation - a radial scale and a 2D rotation - so exposing
    both would be a combo item that does nothing different. The conversions are here for the hue-band curves,
    which do need hue as an angle, and that is M4 in the development notes.

    Units. Every space is returned normalized so that a lightness of 1.0 is white: CIELAB's L* is divided by
    100, and its two opponent axes with it, so a chroma of 0.4 means roughly the same amount of color in all
    five. That is what lets one set of operators drive any space without a per-space scale factor.

    The one bug that matters. Out-of-gamut input produces negative LMS, and pow(negative, 1/3) is NaN in
    HLSL - which renders as black sparkle on saturated highlights, only where the sun is. Every cube root
    below goes through HCColor_Cbrt, which is sign-preserving, and run_tests.py checks that it stays that way.

    Repo:    https://github.com/HCamphics/reshade-phototools
    License: CC BY-NC 4.0 - see LICENSE in the repository root.

==============================================================================*/

#ifndef _HC_COLOR_INCLUDED
#define _HC_COLOR_INCLUDED

#include "ReShade.fxh"

#define HC_SPACE_OKLAB  0
#define HC_SPACE_LAB    1
#define HC_SPACE_ICTCP  2
#define HC_SPACE_IPT    3

/*------------------------------------------------------------------------------
    Per-space reference values, in space index order

    Lmid is the lightness of linear 18% gray for the normalised transform here (1.0 = SDR white). It is the
    anchor for the tone masks, the contrast pivot and the split-toning zone weights in every working space except
    ICtCp: HC_Mastering's ICtCp dispatch scales to absolute PQ and uses its own anchors (18% gray 0.347967, white
    0.508078), so the ICtCp rows here are kept for the derivation test, not read by the grade.

    cmax is the chroma of pure red, which is what normalizes vibrance and sizes a split tint.

    Both depend only on the space, so they are constants rather than four transforms per LUT cell. They are derived,
    not hand-picked - _dev/tools/tests/run_tests.py recomputes them from the matrices below and fails if these two
    lines drift from that. Space order here must match the defines above.
------------------------------------------------------------------------------*/

static const float HC_SPACE_LMID[4] = { 0.564622, 0.494961, 0.815943, 0.478376 };
static const float HC_SPACE_CMAX[4] = { 0.257683, 1.045500, 0.364756, 0.762649 };

/*==============================================================================
    The sign-preserving cube root

    pow(-0.2, 1/3) is undefined: HLSL gives NaN, and one NaN through the chain is a black pixel. Negative
    LMS is not hypothetical - any color outside the working gamut produces it, which is exactly the
    saturated highlight a camera points at.
==============================================================================*/

float HCColor_Cbrt(float x)
{
    // The floor is 1e-30, not 1e-12: it only exists so a driver that computes pow(0, 1/3) through log2 never sees
    // log2(0) = -inf, and 1e-30 is far enough below any real color that its root (1e-10) is invisible. A larger
    // floor would be worse than the problem - it would flatten genuinely tiny values, which do occur in deep
    // shadows, to a fixed non-zero.
    return sign(x) * pow(max(abs(x), 1e-30), 1.0 / 3.0);
}

float3 HCColor_Cbrt3(float3 x)
{
    return float3(HCColor_Cbrt(x.x), HCColor_Cbrt(x.y), HCColor_Cbrt(x.z));
}

/*==============================================================================
    Transfers

    sRGB is the SDR container this pack assumes everywhere (HC_LensVignette's header has the reasoning). PQ is
    here because ICtCp needs it, not because an SDR buffer ever should. Branchless: step() selects, lerp picks,
    so there is no bool3 ternary for a compiler to disagree about.
==============================================================================*/

float3 HCColor_SRGBToLinear(float3 c)
{
    // Clamped first: below zero the linear segment would mirror the input through the curve instead of pinning it.
    c = max(c, 0.0);
    float3 lo = c / 12.92;
    float3 hi = pow(max(c + 0.055, 0.0) / 1.055, 2.4);
    return lerp(lo, hi, step(0.04045, c));
}

float3 HCColor_LinearToSRGB(float3 c)
{
    c = max(c, 0.0);
    float3 lo = c * 12.92;
    float3 hi = 1.055 * pow(max(c, 0.0), 1.0 / 2.4) - 0.055;
    return lerp(lo, hi, step(0.0031308, c));
}

// ST.2084, normalized to 10,000 nits. y is luminance / 10000, n is the encoded signal.
#define HC_PQ_M1  0.1593017578125     // 2610/16384
#define HC_PQ_M2 78.84375             // 2523/32
#define HC_PQ_C1  0.8359375           // 3424/4096
#define HC_PQ_C2 18.8515625           // 2413/128
#define HC_PQ_C3 18.6875              // 2392/128

float HCColor_PQEncode(float y)
{
    float t = pow(max(y, 0.0), HC_PQ_M1);
    return pow((HC_PQ_C1 + HC_PQ_C2 * t) / (1.0 + HC_PQ_C3 * t), HC_PQ_M2);
}

float HCColor_PQDecode(float n)
{
    float t = pow(max(n, 0.0), 1.0 / HC_PQ_M2);
    return pow(max(t - HC_PQ_C1, 0.0) / max(HC_PQ_C2 - HC_PQ_C3 * t, 1e-6), 1.0 / HC_PQ_M1);
}

/*==============================================================================
    Buffer encodings

    What the back buffer holds, per ReShade's BUFFER_COLOR_SPACE: 0 unknown, 1 sRGB-encoded, 2 scRGB (linear),
    3 HDR10 (ST.2084 code values). Every effect that touches a buffer needs all three cases with a matching
    inverse, and each one used to carry its own copy - nine of them under five names, with two different sRGB
    decodes (one of them open-coded with magic numbers) and two different white points. They are here once now.

    The unit is SDR white = 1.0, and PQ is the only encoding that hides a scale behind its code values: ST.2084
    is normalized to 10,000 cd/m2, so the decode target has to be named. HC_PQ_WHITE_NITS is 100, the classic
    SDR reference and what seven of the nine copies already used. BT.2408 puts graphics white at 203 cd/m2, and
    80 is what Windows' scRGB desktop composites SDR at; both are defensible, neither is worth moving a finished
    preset over, so 100 stays and HC_Mastering's 80 (a 0.32-stop outlier) moves to it.

    scRGB is deliberately *not* rescaled. Its 1.0 is the swapchain's own SDR white - the OS decided which nits
    that is - and the shader's contract is "1.0 means SDR white", which both encodings then satisfy. What the
    forms below have to guarantee is that a value means the same *light* on the way in as on the way out, which
    is why each decode has exactly one encode that undoes it.
==============================================================================*/

#define HC_PQ_WHITE_NITS   100.0     // 1.0 in linear light, in cd/m2, on an HDR10 buffer
#define HC_PQ_PEAK_NITS  10000.0     // ST.2084's own normalization

#define HC_BUFFER_PQ      (BUFFER_COLOR_SPACE == 3)
#define HC_BUFFER_HLG     (BUFFER_COLOR_SPACE == 4)
#define HC_BUFFER_ENCODED (BUFFER_COLOR_SPACE == 0 || BUFFER_COLOR_SPACE == 1)

// BT.2100 HLG. ReShade reports an HLG swapchain as BUFFER_COLOR_SPACE 4, and without this branch it fell through
// to "already linear": every effect in the pack then treated a compressed signal as light, which is the same
// class of error as reading sRGB codes as linear.
//
// The OETF's input is normalized to the *peak*, not to diffuse white - HLG puts nominal white at signal 0.75 and
// the top of its nominal range at 1.0. The pack's linear unit is one diffuse white (100 nits, the same unit PQ
// uses), so the decode divides by the OETF's own scene value at 0.75 and the encode multiplies by it.
#define HC_HLG_A     0.17883277
#define HC_HLG_B     0.28466892
#define HC_HLG_C     0.55991073
#define HC_HLG_WHITE 0.264962560    // (exp((0.75 - C) / A) + B) / 12, the OETF at signal 0.75 = diffuse white

float HCColor_HLGToLinear(float e)
{
    e = saturate(e);

    // The OETF's two pieces inverted: a square root below signal 0.5, a log above it. Continuous at the seam,
    // which is why the test is 0.5 and not 1/12 - the seam is in the OETF's own domain, one step removed.
    float x = (e <= 0.5) ? (e * e / 3.0)
                         : (exp((e - HC_HLG_C) / HC_HLG_A) + HC_HLG_B) * (1.0 / 12.0);

    return x / HC_HLG_WHITE;
}

float HCColor_LinearToHLG(float x)
{
    float e = saturate(x * HC_HLG_WHITE);

    return (e <= 1.0 / 12.0) ? sqrt(3.0 * e)
                            : HC_HLG_A * log(max(12.0 * e - HC_HLG_B, 1e-6)) + HC_HLG_C;
}

float3 HCColor_HLGToLinear3(float3 c) { return float3(HCColor_HLGToLinear(c.r), HCColor_HLGToLinear(c.g), HCColor_HLGToLinear(c.b)); }
float3 HCColor_LinearToHLG3(float3 c) { return float3(HCColor_LinearToHLG(c.r), HCColor_LinearToHLG(c.g), HCColor_LinearToHLG(c.b)); }

float3 HCColor_BufferToLinear(float3 c)
{
#if HC_BUFFER_PQ
    return float3(HCColor_PQDecode(c.r), HCColor_PQDecode(c.g), HCColor_PQDecode(c.b))
         * (HC_PQ_PEAK_NITS / HC_PQ_WHITE_NITS);
#elif HC_BUFFER_HLG
    return HCColor_HLGToLinear3(max(c, 0.0));
#elif HC_BUFFER_ENCODED
    return HCColor_SRGBToLinear(max(c, 0.0));
#else
    // scRGB and unknown: already linear. The clamp is the one added for scRGB mid-tones, which arrive as small
    // negatives from an upstream effect's matrix and then render as black sparkle through a pow.
    return max(c, 0.0);
#endif
}

float3 HCColor_LinearToBuffer(float3 c)
{
#if HC_BUFFER_PQ
    float3 y = max(c, 0.0) * (HC_PQ_WHITE_NITS / HC_PQ_PEAK_NITS);
    return float3(HCColor_PQEncode(y.r), HCColor_PQEncode(y.g), HCColor_PQEncode(y.b));
#elif HC_BUFFER_HLG
    // HLG's signal is bounded to [0, 1] by definition - unlike PQ, which is defined to 10,000 nits - so the
    // clamp is on this side, in the encode, exactly as it is for an sRGB buffer.
    return HCColor_LinearToHLG3(max(c, 0.0));
#elif HC_BUFFER_ENCODED
    // The clamp belongs on this side only: an sRGB encode of a value above 1 leaves the range, while PQ is
    // defined to 10,000 nits and is exactly where an HDR highlight is supposed to go.
    return HCColor_LinearToSRGB(saturate(c));
#else
    return max(c, 0.0);
#endif
}

/*==============================================================================
    Oklab - Ottosson, 2020
==============================================================================*/

float3 HCColor_LinearToOklab(float3 c)
{
    float3 lms = float3(
        dot(c, float3(0.4122214708, 0.5363325363, 0.0514459929)),
        dot(c, float3(0.2119034982, 0.6806995451, 0.1073969566)),
        dot(c, float3(0.0883024619, 0.2817188376, 0.6299787005)));

    lms = HCColor_Cbrt3(lms);

    return float3(
        dot(lms, float3( 0.2104542553,  0.7936177850, -0.0040720468)),
        dot(lms, float3( 1.9779984951, -2.4285922050,  0.4505937099)),
        dot(lms, float3( 0.0259040371,  0.7827717662, -0.8086757660)));
}

float3 HCColor_OklabToLinear(float3 lab)
{
    float3 lms = float3(
        dot(lab, float3(1.0,  0.3963377774,  0.2158037573)),
        dot(lab, float3(1.0, -0.1055613458, -0.0638541728)),
        dot(lab, float3(1.0, -0.0894841775, -1.2914855480)));

    lms = lms * lms * lms;

    return float3(
        dot(lms, float3( 4.0767416621, -3.3077115913,  0.2309699292)),
        dot(lms, float3(-1.2684380046,  2.6097574011, -0.3413193965)),
        dot(lms, float3(-0.0041960863, -0.7034186147,  1.7076147010)));
}

// Polar form, kept for the hue-band curves in M4 and not exposed as a working space today: with only a scalar
// chroma scale and a constant rotation, polar and Cartesian give the same answer, so a combo item for it would do
// nothing a user could see. At C = 0 the hue is undefined, which is what makes a rotation leave a neutral alone.
float3 HCColor_OklabToOklch(float3 lab)
{
    return float3(lab.x, length(lab.yz), atan2(lab.z, lab.y));
}

float3 HCColor_OklchToOklab(float3 lch)
{
    return float3(lch.x, lch.y * cos(lch.z), lch.y * sin(lch.z));
}

/*==============================================================================
    CIELAB - D65, normalized to 1.0 at white

    Kept despite the weakest hue linearity of the five, because every published "Lab tint" number is quoted in
    it. The 0.008856 / 7.787 pair is the CIE's own piecewise fit; negatives fall into the linear branch, so an
    out-of-gamut color is clamped smoothly instead of producing NaN.
==============================================================================*/

float3 HCColor_LinearToXYZ(float3 c)
{
    return float3(
        dot(c, float3(0.4123907993, 0.3575843394, 0.1804807884)),
        dot(c, float3(0.2126390059, 0.7151686788, 0.0721923154)),
        dot(c, float3(0.0193308187, 0.1191947798, 0.9505321522)));
}

float3 HCColor_XYZToLinear(float3 c)
{
    return float3(
        dot(c, float3( 3.2409699419, -1.5373831776, -0.4986107603)),
        dot(c, float3(-0.9692436363,  1.8759675015,  0.0415550574)),
        dot(c, float3( 0.0556300797, -0.2039769589,  1.0569715142)));
}

// True when a linear color is inside the sRGB cube. The epsilon is generous on purpose: matrix round trips leave
// values like -2e-8 on colors that are plainly in gamut, and a gamut test that bisects on numerical noise is worse
// than useless.
bool HCColor_InGamut(float3 lin, float eps)
{
    float lo = min(lin.x, min(lin.y, lin.z));
    float hi = max(lin.x, max(lin.y, lin.z));
    return lo >= -eps && hi <= 1.0 + eps;
}

float HCColor_LabF(float t)
{

    // A guarded cube root through the helper, so the sign-preserving rule has exactly one implementation.
    return (t > 0.008856) ? HCColor_Cbrt(t) : (7.787 * t + 16.0 / 116.0);
}

float HCColor_LabFinv(float u)
{
    return (u > 0.206893) ? (u * u * u) : ((u - 16.0 / 116.0) / 7.787);
}

float3 HCColor_LinearToLab(float3 c)
{
    // No clamp on entry. A negative channel would be hard-clipped by max(c, 0) and lose the out-of-gamut color
    // before it is measured; unclamped, it lands in the linear branch below, which is defined for negatives and
    // hands the inverse the same color it was given.
    float3 xyz = HCColor_LinearToXYZ(c);

    float fx = HCColor_LabF(xyz.x / 0.9504559271);
    float fy = HCColor_LabF(xyz.y / 1.0);
    float fz = HCColor_LabF(xyz.z / 1.0890577508);

    // L*/100 and a*/b*/100, so a chroma of 0.4 is roughly the same amount of color as in Oklab.
    return float3((116.0 * fy - 16.0) / 100.0, (500.0 * (fx - fy)) / 100.0, (200.0 * (fy - fz)) / 100.0);
}

float3 HCColor_LabToLinear(float3 lab)
{
    float L = lab.x * 100.0;
    float a = lab.y * 100.0;
    float b = lab.z * 100.0;

    float fy = (L + 16.0) / 116.0;
    float fx = fy + a / 500.0;
    float fz = fy - b / 200.0;

    float3 xyz = float3(
        HCColor_LabFinv(fx) * 0.9504559271,
        HCColor_LabFinv(fy) * 1.0,
        HCColor_LabFinv(fz) * 1.0890577508);

    return HCColor_XYZToLinear(xyz);
}

/*==============================================================================
    IPT - Ebner and Fairchild, 1998

    Best hue linearity of the five, and the reason it is not the default: I is a perceptual intensity, not
    luminance, so a contrast curve in it moves brightness and chroma together. Exposed for hue work.
==============================================================================*/

float3 HCColor_LinearToIPT(float3 c)
{
    float3 xyz = HCColor_LinearToXYZ(c);

    float3 lms = float3(
        dot(xyz, float3( 0.4002,  0.7075, -0.0807)),
        dot(xyz, float3(-0.2280,  1.1500,  0.0612)),
        dot(xyz, float3( 0.0000,  0.0000,  0.9184)));

    // The 0.43 exponent is the original's; sign-preserving for the same reason the cube root is.
    lms = sign(lms) * pow(abs(lms), 0.43);

    return float3(
        dot(lms, float3(0.4000,  0.4000,  0.2000)),
        dot(lms, float3(4.4550, -4.8510,  0.3960)),
        dot(lms, float3(0.8056,  0.3572, -1.1628)));
}

float3 HCColor_IPTToLinear(float3 ipt)
{
    float3 lms = float3(
        dot(ipt, float3( 1.0,  0.0975689305,  0.2052264332)),
        dot(ipt, float3( 1.0, -0.1138764855,  0.1332171584)),
        dot(ipt, float3( 1.0,  0.0326151099, -0.6768871831)));

    lms = sign(lms) * pow(abs(lms), 1.0 / 0.43);

    float3 xyz = float3(
        dot(lms, float3( 1.8502429449, -1.1383016379,  0.2384349585)),
        dot(lms, float3( 0.3668307752,  0.6438845448, -0.0106734436)),
        dot(lms, float3( 0.0000000000,  0.0000000000,  1.0888501742)));

    return HCColor_XYZToLinear(xyz);
}

/*==============================================================================
    ICtCp - ITU-R BT.2100

    Two things are easy to get wrong and both are silent:

      The input is BT.2020, not sRGB. Crossing the primaries first is not optional; skip it and every hue is
      shifted by one matrix, which reads as "a slightly odd grade" rather than as a bug.

      PQ is absolute. Here the SDR buffer is treated as if 1.0 were 10,000 nits, which makes PQ a perceptual
      shaper over exactly the range the buffer has. That is a deliberate, exactly invertible choice for an SDR
      source. A real HDR buffer needs its own normalization - that is M5 in the development notes.

    The matrices are BT.2100's integer /4096 forms. The RGB -> LMS one preserves white, so every row sums to 4096.
    The LMS' -> ICtCp one does not: only the intensity row is unit, and the two chroma rows sum to zero, which is
    exactly why white lands on I = 1 with no chroma. run_tests.py asserts both, because a transposed element
    would break them.
==============================================================================*/

float3 HCColor_SRGBToRec2020(float3 c)
{
    return float3(
        dot(c, float3(0.6274038959, 0.3292830384, 0.0433130657)),
        dot(c, float3(0.0690972894, 0.9195403951, 0.0113623156)),
        dot(c, float3(0.0163914389, 0.0880133079, 0.8955952532)));
}

float3 HCColor_Rec2020ToSRGB(float3 c)
{
    return float3(
        dot(c, float3( 1.6604910023, -0.5876411389, -0.0728498633)),
        dot(c, float3(-0.1245504746,  1.1328998971, -0.0083494226)),
        dot(c, float3(-0.0181507634, -0.1005788980,  1.1187296614)));
}

float3 HCColor_LinearToICtCp(float3 c)
{
    float3 lms = float3(
        dot(c, float3(0.4121093750, 0.5239257812, 0.0639648438)),
        dot(c, float3(0.1667480469, 0.7204589844, 0.1127929688)),
        dot(c, float3(0.0241699219, 0.0754394531, 0.9003906250)));

    lms = float3(HCColor_PQEncode(lms.x), HCColor_PQEncode(lms.y), HCColor_PQEncode(lms.z));

    return float3(
        dot(lms, float3( 0.5000000000,  0.5000000000,  0.0000000000)),
        dot(lms, float3( 1.6137695312, -3.3234863281,  1.7097167969)),
        dot(lms, float3( 4.3781738281, -4.2456054688, -0.1325683594)));
}

float3 HCColor_ICtCpToLinear(float3 ictcp)
{
    float3 lms = float3(
        dot(ictcp, float3( 1.0000000000,  0.0086090370,  0.1110296250)),
        dot(ictcp, float3( 1.0000000000, -0.0086090370, -0.1110296250)),
        dot(ictcp, float3( 1.0000000000,  0.5600313357, -0.3206271750)));

    lms = float3(HCColor_PQDecode(lms.x), HCColor_PQDecode(lms.y), HCColor_PQDecode(lms.z));

    return float3(
        dot(lms, float3( 3.4366066943, -2.5064521187,  0.0698454243)),
        dot(lms, float3(-0.7913295556,  1.9836004518, -0.1922708962)),
        dot(lms, float3(-0.0259498997, -0.0989137147,  1.1248636144)));
}

/*==============================================================================
    Dispatch

    One pair of functions for all four spaces, so the grade itself never branches on the space except through
    these. The space index is a uniform, and the bake pays that branch once per LUT cell, not once per pixel.
==============================================================================*/

float3 HCColor_ToWorking(float3 lin, int space)
{
    if (space == HC_SPACE_LAB)   return HCColor_LinearToLab(lin);
    if (space == HC_SPACE_ICTCP) return HCColor_LinearToICtCp(HCColor_SRGBToRec2020(lin));
    if (space == HC_SPACE_IPT)   return HCColor_LinearToIPT(lin);
    return HCColor_LinearToOklab(lin);
}

float3 HCColor_FromWorking(float3 w, int space)
{
    if (space == HC_SPACE_LAB)   return HCColor_LabToLinear(w);
    if (space == HC_SPACE_ICTCP) return HCColor_Rec2020ToSRGB(HCColor_ICtCpToLinear(w));
    if (space == HC_SPACE_IPT)   return HCColor_IPTToLinear(w);
    return HCColor_OklabToLinear(w);
}

/*==============================================================================
    Accessors

    Every space is (lightness, two chroma channels), so the operators only ask four questions: what is the
    lightness, what is the chroma, give it back with a new lightness, give it back with the chroma scaled or
    rotated. All four are Cartesian - see the header for why polar is not a fifth option today.
==============================================================================*/

float HCColor_Lightness(float3 w)
{
    return w.x;
}

float3 HCColor_SetLightness(float3 w, float L)
{
    return float3(L, w.y, w.z);
}

float HCColor_Chroma(float3 w)
{
    return length(w.yz);
}

float3 HCColor_ScaleChroma(float3 w, float k)
{
    return float3(w.x, w.yz * k);
}

float3 HCColor_RotateHue(float3 w, float rad)
{
    float cs = cos(rad);
    float sn = sin(rad);
    return float3(w.x, w.y * cs - w.z * sn, w.y * sn + w.z * cs);
}

#endif // _HC_COLOR_INCLUDED
