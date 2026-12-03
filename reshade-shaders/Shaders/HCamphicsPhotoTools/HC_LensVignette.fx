/*==============================================================================

    HC Lens Vignette - a lens's corner falloff, parameterized the way a lens is.

    A radial gradient across normalized screen coordinates cannot tell a 24 mm from a 135 mm and ignores
    the aperture, so the same slider has to be re-tuned for every shot. This splits the loss into the two
    effects that actually cause it:

      natural   the chief ray leaves the exit pupil at theta, tan(theta) = r / f, and the illumination of
                an image point falls as cos^4(theta). Fixed for a given focal length: this is the floor a
                wide-angle can never get rid of, and it is why a 20 mm still has -2.2 EV corners at f/8.

      mechanical  at a field angle the barrel rims project onto the pupil and what survives is the
                overlap of the pupil with an offset circle - the same cat's-eye clip the bloom bakes and
                the depth of field gathers. It is read from HC_Aperture.fxh, so it carries the blade
                count, the blade curvature, the apodization and the spring-open at wide apertures, and it
                disappears as the iris closes because the pupil shrinks inside the rims.

    Because the second stage is the shared pupil rather than a formula of its own, the stop at which the
    corners stop clipping here is the stop at which the bokeh comes back round in the other two effects.

    Pipeline:
        LensTransmission  quarter  the surviving pupil area and the barrel term at each field point, times cos^4
        LensComposite     full     bilinear read of that, applied in linear light

    The quarter-resolution pass exists because each value costs a 16-tap integral of the pupil mask, and
    the result is a smooth function of field position with exactly one kink in it (where clipping starts);
    quarter res keeps that kink inside a four pixel bilinear ramp. Running it per screen pixel would be
    sixteen times the work for detail that cannot be seen.

    Needs no depth and no other effect, and its position in the preset does not matter. The lens it reads -
    focal length, aperture, exit pupil factor, cat's eye, pupil shape - is published by HC_CameraLink.fx,
    so there is nothing here to keep in agreement with the other effects by hand.

    The attenuation is a light quantity, so it is applied in linear light: the back buffer is decoded, multiplied, and
    encoded again. Which decode depends on the swapchain, and ReShade hands that over as BUFFER_COLOR_SPACE, so it is
    detected rather than assumed: sRGB for an SDR game, scRGB passed through (already linear), ST.2084 for an HDR10
    buffer. The first version of this file hardcoded sRGB on the belief that the encoding could not be detected from
    inside an effect, which double-darkened linear buffers and distorted PQ ones.

    Repo:    https://github.com/HCamphics/reshade-phototools
    License: CC BY-NC 4.0 - see LICENSE in the repository root.

==============================================================================*/

#include "ReShade.fxh"
#include "ReShadeUI.fxh"
#include "HC_Aperture.fxh"
#include "HC_Lens.fxh"
#include "HC_Color.fxh"

// Taps in the pupil integral. Both sums share their tap positions, so their difference is only the clipped
// part and the ratio is well conditioned. Measured against the closed-form vesica: 2% of the transmission on
// average, 6.5% at the worst rotation - under 0.1 EV. Eight taps would be 5.5% (see lens_check.py).
#ifndef LENS_TAPS
    #define LENS_TAPS 32
#endif

// Quarter-resolution transmission, as above. The define is here rather than a uniform because it changes
// a texture size and a dispatch count, which a uniform cannot.
#ifndef LENS_DIV
    #define LENS_DIV 4
#endif
#define LENS_W ((BUFFER_WIDTH  + LENS_DIV - 1) / LENS_DIV)
#define LENS_H ((BUFFER_HEIGHT + LENS_DIV - 1) / LENS_DIV)

// The sensor fit, the field radius in millimeters and the CoC law all come from HC_Lens.fxh, so this effect
// and the others cannot disagree about where the corner is.

/*==============================================================================
    UI uniforms
==============================================================================*/


// The lens - focal length, aperture, exit pupil factor, cat eye - comes from HC_CameraLink.fx through
// HC_Camera.fxh. Until this moved, the vignette carried its own copies, and its Aperture control was
// never read by anything: the pupil geometry it needs lives in the aperture module, which takes its own
// settings from the link.

uniform float NaturalFalloff <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Vignette";
    ui_label = "Natural Falloff";
    ui_tooltip = "How much of the physical brightness falloff to apply. 0 leaves it out; 1 is the real amount.";
> = 1.0;

uniform float OpticalVignetting <
    ui_type = "drag"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01;
    ui_category = "Vignette";
    ui_label = "Optical Vignetting";
    ui_tooltip = "How much extra the corners darken wide open, the way a real lens does. It fades as you stop down; 0 leaves only the natural falloff.";
> = 0.65;

uniform float HighlightPreservation <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Vignette";
    ui_label = "Keep Highlights";
    ui_tooltip = "Artistic. Holds bright corners back from the falloff, so a bright sky dims in tone instead of turning muddy gray. 0 darkens everything alike.";
> = 0.35;

uniform float MechanicalVignette <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Vignette";
    ui_label = "Mechanical";
    ui_tooltip = "How much the lens barrel blocks light at the corners, which is what makes the bokeh cat-eye shaped. It fades as you stop down.";
> = 1.0;

uniform float Amount <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Vignette";
    ui_label = "Amount";
    ui_tooltip = "Overall strength, applied after both stages. 0 leaves the frame untouched.";
> = 1.0;

uniform int DebugView <
    ui_type = "combo";
    ui_items = "Final\0Transmission\0Stops\0Natural Only\0Mechanical Only\0";
    ui_category = "Debug";
    ui_category_closed = true;
    ui_label = "Debug View";
    ui_tooltip = "Transmission shows the lens as a white field; Stops draws it in half-stop bands.";
> = 0;

// Declared last so the Debug section sits at the bottom of the panel, not the top.
#include "HC_Debug.fxh"

/*==============================================================================
    Helpers

    The back buffer's encoding is a ReShade macro, so it is detected rather than assumed: BUFFER_COLOR_SPACE is 0 for
    an unknown sRGB-ish buffer, 1 for sRGB, 2 for scRGB (already linear) and 3 for HDR10/PQ. The original note in this
    file said the encoding "cannot be detected from inside an effect" and hardcoded sRGB - that was simply wrong, and
    it double-darkened linear buffers and distorted PQ ones. Same three branches HC_LensFilters.fx uses.
==============================================================================*/

#define VIG_ENCODED (BUFFER_COLOR_SPACE == 0 || BUFFER_COLOR_SPACE == 1)
#define VIG_PQ      (BUFFER_COLOR_SPACE == 3)

// PQ is normalized to 10,000 nits; the filter works where 1.0 is SDR white.
#define VIG_PQ_NITS 100.0

float3 VignetteToLinear(float3 c)
{
#if VIG_PQ
    return float3(HCColor_PQDecode(c.r), HCColor_PQDecode(c.g), HCColor_PQDecode(c.b)) * VIG_PQ_NITS;
#elif VIG_ENCODED
    return HCColor_SRGBToLinear(max(c, 0.0));
#else
    return max(c, 0.0);
#endif
}

float3 VignetteToDisplay(float3 c)
{
#if VIG_PQ
    return float3(HCColor_PQEncode(c.r / VIG_PQ_NITS),
                  HCColor_PQEncode(c.g / VIG_PQ_NITS),
                  HCColor_PQEncode(c.b / VIG_PQ_NITS));
#elif VIG_ENCODED
    return HCColor_LinearToSRGB(max(c, 0.0));
#else
    return max(c, 0.0);
#endif
}

#define GOLDEN_ANGLE 2.39996323
#define SIN_GA       0.67549029      // sin(GOLDEN_ANGLE)
#define COS_GA      -0.73736888      // cos(GOLDEN_ANGLE)

// cos^4 of the chief ray, split out from the barrel term because they answer to different sliders: this one is what
// Natural Falloff scales, and the barrel below is what Optical Vignetting is.
//
// tan(theta) = r/f, so cos(theta) = 1/sqrt(1 + (r/f)^2) and its fourth power is the square of 1/(1 + (r/f)^2). The
// exit-pupil factor scales the angle rather than the result, which is the only way to flatten a retrofocus design
// without moving its lens elements.
//
// cos^4 alone is a weak function at normal and long focal lengths: -0.50 EV at the corner of a 50 mm and -0.18 EV at
// 85 mm, which is invisible. That is why the barrel term exists.
float NaturalCos4(float2 uv)
{
    float f = max(HCCam_FocalMm(), 1e-3);
    float r = length(FieldMm(uv));

    float t = r * HCCam_ExitPupilFactor() / f;
    float c = 1.0 / (1.0 + t * t);

    return c * c;
}

// Real fast primes lose 1.5-2.5 EV wide open because an oblique bundle is cut by the barrel *length*, and that clears
// as the iris closes. That term is aperture-dependent on purpose: at f/1.4 the factor is 1, at f/5.6 it is 0.21, so
// stopping down does the cleaning up a real lens does. r is normalised against the full-frame corner (21.633 mm) so
// focal length and sensor size scale it physically rather than by taste.
float NaturalBarrel(float2 uv)
{
    float r = length(FieldMm(uv));

    // 1/N, scaled so f/1.4 is 1 and f/5.6 is 0: the barrel cuts an oblique bundle in proportion to the pupil radius, so
    // the term has to keep rising as the lens opens. The first version was `saturate(4/N - 0.5)`, which reached 1.0 at
    // f/2.67 and therefore gave f/1.4, f/2 and f/2.5 exactly the same vignetting - a fast prime stopped down one stop
    // looked identical to wide open.
    const float openFactor = saturate((1.0 / max(HCCam_FNumber(), 0.7) - 0.17857) * 1.86667);

    // The radius is normalised against the gate the lens is actually on, not against full frame. A Super 16 corner is a
    // third of the way out on a 36x24 ruler, so the old hard-coded 21.633 mm gave the same lens the same vignette on
    // every gate. At full frame this is 21.633 mm exactly, so the reference look does not move.
    const float halfDiagonal = max(0.5 * length(float2(HCCam_GateW(), HCCam_GateH())), 1e-3);
    float rNorm = r / halfDiagonal;

    return exp(-OpticalVignetting * openFactor * rNorm * rNorm * 0.85);
}

// The physical loss at this field point is `NaturalCos4(uv) * NaturalBarrel(uv)`, which is what the debug views show;
// the composite below applies the two amount controls separately so neither can switch the other off.

// The share of the pupil that survives the barrel rims here, against the same pupil un-clipped: a
// uniform-area spiral, rotating so a fixed pattern cannot print its own sampling rings into a field that is meant to
// be smooth. Blades, curvature, softness, apodization and the ring come along free because it is the module's own mask.
//
// The un-clipped integral does not depend on the pixel at all - the mask is radially symmetric - so it is computed
// once per thread group and passed in. It used to be summed per pixel, which doubled the PupilShape calls in the loop
// for a number that was the same everywhere.
// A trig-free spatial hash (the "hash without sine" integer mix, in float form): the same value on every driver, which
// the sin-based one could not promise.
float VignetteHash(float2 p)
{
    float3 p3 = frac(p.xyx * 0.1031);
    p3 += dot(p3, p3.yzx + 33.33);
    return frac((p3.x + p3.y) * p3.z);
}

// Triangular PDF in [-1, 1] with zero mean: two hashes subtracted. One uniform sample would put the quantisation
// error's variance on the signal; the triangle does not, and it costs one extra hash.
float VignetteTriDither(float2 p)
{
    return VignetteHash(p) - VignetteHash(p + 19.37);
}

float MechanicalTransmission(float2 uv, ApertureState pupil, float openArea)
{
    float2 cat = CatEyeAtField(uv, HCCam_CatEye(), HCCam_CatEyeStart());

    // Inside CatEyeStart the clip amount is exactly zero, so the clipped and open integrals are the same
    // numbers and the ratio is 1 - no taps needed across the middle of the frame.
    if (cat.x <= 0.0 || openArea <= 1e-6)
        return 1.0;

    float R = pupil.size * 0.5;                       // the module puts the pupil edge at |d| = size/2

    // Anti-alias width for the rim, in the same units as p - which means it has to scale with the pupil. It did not,
    // and at a stopped-down size the softness was wider than the whole pupil, washing the cat's-eye clip out entirely.
    float soft = 0.6 * rsqrt((float)LENS_TAPS) * pupil.size;

    // A trig-free spatial hash. It used to go through sin(dot(uv, ...)), and sin is not bit-identical across drivers,
    // so the tap rotation - and with it the dither pattern of a quarter-res integral - differed between machines.
    float2 dir;
    float sn, cs;
    sincos(VignetteHash(uv) * 6.28318530718, sn, cs);
    dir = float2(cs, sn);

    float clipped = 0.0;

    [loop]
    for (int i = 0; i < LENS_TAPS; ++i)
    {
        float  t = ((float)i + 0.5) / (float)LENS_TAPS;
        float2 p = dir * (sqrt(t) * R);
        dir = float2(dir.x * COS_GA - dir.y * SIN_GA,
                     dir.x * SIN_GA + dir.y * COS_GA);

        clipped += PupilShape(p, cat.x, cat.y, soft, pupil);
    }

    return saturate(clipped / openArea);
}

// Half-stop bands from green through yellow and orange to red, which is what a lens test's EV contour
// looks like. Snapped to 0.5 EV so the bands can be counted rather than compared.
float3 StopsColor(float t)
{
    float ev = clamp(floor(-log2(max(t, 1e-4)) * 2.0 + 0.5) * 0.5, 0.0, 3.0);

    const float3 a = float3(0.15, 1.00, 0.35);
    const float3 b = float3(1.00, 0.95, 0.15);
    const float3 c = float3(1.00, 0.45, 0.05);
    const float3 d = float3(0.85, 0.10, 0.35);

    return (ev < 1.0) ? lerp(a, b, ev)
         : (ev < 2.0) ? lerp(b, c, ev - 1.0)
                      : lerp(c, d, saturate(ev - 2.0));
}

/*==============================================================================
    Resources
==============================================================================*/


texture TexLensT { Width = LENS_W; Height = LENS_H; Format = RGBA16F; };
sampler sLensT { Texture = TexLensT; AddressU = CLAMP; AddressV = CLAMP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };

storage2D stLensT { Texture = TexLensT; };

// The transmission depends only on the lens, the gate and the two amount sliders - all of which sit still while
// gameplay runs. Hashing them into a 1x1 texel lets the 32-tap integral be skipped entirely on a frame where
// nothing moved, which is every frame that is not being tuned.
texture TexLensSig { Width = 1; Height = 1; Format = R32F; };
sampler sLensSig { Texture = TexLensSig; };
storage2D stLensSig { Texture = TexLensSig; };

float LensSignature()
{
    ApertureState ap = LoadAperture();

    float s = 0.5;
    s = HashStep(s, HCCam_FocalMm() / 300.0);
    s = HashStep(s, HCCam_FNumber() / 32.0);
    s = HashStep(s, HCCam_ExitPupilFactor());
    s = HashStep(s, HCCam_CatEye());
    s = HashStep(s, HCCam_CatEyeStart());
    s = HashStep(s, HCCam_GateW() / 100.0);
    s = HashStep(s, HCCam_GateH() / 100.0);
    s = HashStep(s, ap.sides / 32.0);
    s = HashStep(s, ap.curvature);
    s = HashStep(s, ap.softness);
    s = HashStep(s, ap.rim);
    s = HashStep(s, ap.center);
    s = HashStep(s, ap.ring);
    s = HashStep(s, ap.size);
    s = HashStep(s, NaturalFalloff);
    s = HashStep(s, OpticalVignetting / 2.0);
    s = HashStep(s, MechanicalVignette);

    // The bake skips the integral unless something reads it, and Debug View 4 is a reader: without its value in the
    // signature, switching to Mechanical Only with Mechanical Vignette at 0 showed the cached 1.0 instead of the field.
    s = HashStep(s, float(DebugView) / 8.0);

    // Offset away from zero so a freshly created (zeroed) texel always reads as changed.
    return 0.5 + 0.5 * s;
}

bool LensNeeded()
{
    return SignatureChanged(tex2Dlod(sLensSig, float4(0.5, 0.5, 0.0, 0.0)).x, LensSignature());
}

// Its own pass: the transmission pass must not read the texel it is about to write, and a 1x1 target cannot share
// a pass with the quarter-res one anyway.
[shader("compute")]
void LensSigCommit_CS(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x != 0 || tid.y != 0)
        return;

    tex2Dstore(stLensSig, int2(0, 0), float4(LensSignature(), 0.0, 0.0, 0.0));
}

/*==============================================================================
    Passes
==============================================================================*/


// The un-clipped pupil integral, shared by the group: it depends only on the pupil, so every thread in the group would
// otherwise compute the same 32-tap sum.
groupshared float g_openPupilArea;

[shader("compute")]
void LensTransmission_CS(uint3 tid : SV_DispatchThreadID, uint3 gtid : SV_GroupThreadID)
{
    // A barrier below has to be reached by the whole group, so this is a flag rather than an early return. The
    // condition is uniform across the dispatch - one state texel against uniforms - so the group always agrees.
    const bool needed = LensNeeded();

    ApertureState pupil = LoadAperture();

    if (gtid.x == 0 && gtid.y == 0)
    {
        float open = 0.0;

        // Mechanical Vignette at zero means nothing reads it, so nothing pays for it. The debug view still needs it.
        if (needed && (MechanicalVignette > 0.0 || DebugView == 4))
        {
            const float R    = pupil.size * 0.5;
            const float soft = 0.6 * rsqrt((float)LENS_TAPS) * pupil.size;
            float2      dir  = float2(1.0, 0.0);

            [loop]
            for (int i = 0; i < LENS_TAPS; ++i)
            {
                const float t = ((float)i + 0.5) / (float)LENS_TAPS;
                open += PupilShape(dir * (sqrt(t) * R), 0.0, 0.0, soft, pupil);
                dir = float2(dir.x * COS_GA - dir.y * SIN_GA,
                             dir.x * SIN_GA + dir.y * COS_GA);
            }
        }

        g_openPupilArea = open;
    }

    barrier();

    if (!needed || tid.x >= LENS_W || tid.y >= LENS_H)
        return;

    float2 uv   = (float2(tid.xy) + 0.5) * float2(1.0 / (float)LENS_W, 1.0 / (float)LENS_H);

    // The two natural terms answer to their own sliders. Multiplying the barrel in with cos^4 and then scaling the
    // product by Natural Falloff meant that setting Natural Falloff to 0 - the obvious way to inspect the barrel alone -
    // silently switched Optical Vignetting off as well. Optical Vignetting is the strength of its own term, so it needs
    // no second gate.
    const float cos4   = NaturalCos4(uv);
    const float barrel = NaturalBarrel(uv);

    float  nat  = lerp(1.0, cos4, NaturalFalloff) * barrel;

    float  mech = (MechanicalVignette > 0.0 || DebugView == 4)
                ? MechanicalTransmission(uv, pupil, g_openPupilArea)
                : 1.0;

    float  t    = nat * lerp(1.0, mech, MechanicalVignette);

    // Both stage transmissions are stored beside the result, so the debug views can show either one without running
    // the integral a second time. The natural channel is the physical product, not the Amount-scaled one: a calibration
    // reference that moves when a taste control moves is a worse reference.
    tex2Dstore(stLensT, int2(tid.xy), float4(t, mech, cos4 * barrel, 1.0));
}

float4 LensCompositeInner(float4 vpos : SV_Position, float2 uv : TEXCOORD0) : SV_Target
{
    float3 color = tex2D(ReShade::BackBuffer, uv).rgb;
    float4 lens   = tex2Dlod(sLensT, float4(uv, 0.0, 0.0));

    // The debug views show the physical values rather than the Amount-scaled ones: they are a calibration
    // reference, and a chart that moves when a taste control moves is a worse reference.
    if (DebugView == 1)
        return float4(lens.xxx, 1.0);
    if (DebugView == 2)
        return float4(lerp(color * 0.25, StopsColor(lens.x), 0.8), 1.0);
    if (DebugView == 3)
        return float4(lens.zzz, 1.0);
    if (DebugView == 4)
        return float4(lens.yyy, 1.0);

    // Nothing to do at Amount 0: returning the back buffer as it came avoids a round trip through the transfer
    // curves, which is not bit-exact and used to cost an 8-bit requantisation for a control set to zero.
    if (Amount <= 0.0 || (NaturalFalloff <= 0.0 && MechanicalVignette <= 0.0 && OpticalVignetting <= 0.0))
        return float4(color, 1.0);

    // Linear multiply, back to display: the falloff is a light quantity, and the encoding is detected rather than
    // assumed now.
    float3 lin  = VignetteToLinear(color);
    float  gain = lerp(1.0, lens.x, Amount);

    // Bright corners are held back from the falloff. A real lens loses them too, but the eye reads a sky that dims in
    // tone as a sky, and a sky multiplied down as grey paint. The knee is at a quarter of linear luma: below it the
    // falloff is full strength, which is where most of a frame's midtones and all of its shadows live. The first
    // version weighted by luma / (1 + luma), which already holds 0.25 of the falloff back at 0.33 luma - visible as a
    // lift in the midtones of a dark ramp once Highlight Preservation was raised.
    const float luma = dot(lin, float3(0.2126, 0.7152, 0.0722));
    const float prot = HighlightPreservation * saturate((luma - 0.25) / (0.75 + luma));

    lin *= lerp(gain, 1.0, prot);

    float3 displayed = VignetteToDisplay(lin);

#if VIG_ENCODED
    // Three quarters of a code of triangular noise on the way out, and only on an encoded buffer: a smooth corner
    // gradient crosses a code boundary along a long, straight line and the eye finds straight lines. Skipped on PQ and
    // on a float back buffer, where 1/255 is not the size of a step - and the early-outs above have already dealt with
    // Amount 0 and the debug views, so nothing here dithers a frame the effect did not touch. Three independent
    // channels, so the noise is not one luminance pattern printed over the image.
    //
    // Measured on a 1600 px row through the falloff at a middling barrel strength, the share of the row sitting in flat
    // runs of 8 px or more: 99.8% undithered, 58.4% at half a code, 35.8% at three quarters, 19.1% at a full code. A
    // quarter of a code costs 0.07 code of noise rms over the half-code case and removes another 22 points of banding.
    const float2 px = vpos.xy;
    displayed = saturate(displayed + float3(VignetteTriDither(px),
                                            VignetteTriDither(px + 7.13),
                                            VignetteTriDither(px + 13.71)) * (0.75 / 255.0));
#endif

    return float4(displayed, 1.0);
}

/*==============================================================================
    Technique
==============================================================================*/

float4 LensComposite_PS(float4 vpos : SV_Position, float2 uv : TEXCOORD0) : SV_Target
{
    return HCWarn(LensCompositeInner(vpos, uv), uv);
}

technique HC_LensVignette <
    ui_label = "HC Lens Vignette";
    ui_tooltip = "Corner darkening from the focal length and the aperture: natural falloff plus the lens barrel clipping the pupil.";
>
{
    pass LensTransmission { ComputeShader = LensTransmission_CS<8, 8, 1>; DispatchSizeX = (LENS_W + 7) / 8; DispatchSizeY = (LENS_H + 7) / 8; DispatchSizeZ = 1; }
    pass LensSigCommit    { ComputeShader = LensSigCommit_CS<1, 1, 1>; DispatchSizeX = 1; DispatchSizeY = 1; DispatchSizeZ = 1; }
    pass LensComposite    { VertexShader = PostProcessVS; PixelShader = LensComposite_PS; }
}

