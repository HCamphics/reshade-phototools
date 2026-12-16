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
                count, the blade curvature and the apodization. Its strength is a lens property (Cat Eye,
                Cat Eye Start and the pupil Size) scaled by the relative pupil area: the link publishes
                Cat Eye already times (max aperture / aperture)^2, so the clip clears as the iris
                closes. The barrel term below is the other per-stop loss, and Optical Vignetting scales
                it by the f-number.

    Pipeline:
        LensTransmission  quarter  the surviving pupil area and the barrel term at each field point, times cos^4
        LensComposite     full     bilinear read of that, applied in linear light

    The quarter-resolution pass exists because each value costs a 32-tap integral of the pupil mask, and
    the result is a smooth function of field position with exactly one kink in it (where clipping starts);
    quarter res keeps that kink inside a four pixel bilinear ramp. Running it per screen pixel would be
    sixteen times the work for detail that cannot be seen.

    Needs no depth, and no other effect has to run for it to work. The lens it reads - focal length,
    aperture, exit pupil factor, cat's eye, pupil shape - is published by HC_CameraLink.fx; with the link
    off it renders the fallback lens in HC_Camera.fxh and shows the warning banner, and its position in
    the preset does not matter.

    The attenuation is a light quantity, so it is applied in linear light: the back buffer is decoded, multiplied, and
    encoded again. Which decode depends on the swapchain, and ReShade hands that over as BUFFER_COLOR_SPACE, so it is
    detected rather than assumed: sRGB for an SDR game, scRGB passed through (already linear), ST.2084 for HDR10 and
    BT.2100 HLG for an HLG swapchain.

    Repo:    https://github.com/HCamphics/reshade-phototools
    License: CC BY-NC 4.0 - see LICENSE in the repository root.

==============================================================================*/

#include "ReShade.fxh"
#include "HC_Aperture.fxh"
#include "HC_Lens.fxh"
#include "HC_Color.fxh"

// Taps in the pupil integral. Measured against the closed-form vesica: 2% of the transmission on average,
// 6.5% at the worst rotation - under 0.1 EV. Eight taps would be 5.5% (see lens_check.py).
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
// HC_Camera.fxh; the pupil geometry it needs lives in the aperture module, which takes its own settings from
// the link.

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
    ui_label = "Mechanical Vignetting";
    ui_tooltip = "How much the lens barrel blocks light at the corners, which is what makes the bokeh cat-eye shaped. It fades as you stop down.";
> = 1.0;

uniform float MicrolensCRA <
    ui_type = "slider"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Vignette";
    ui_label = "Microlens CRA";
    ui_tooltip = "Adds the luminance loss from oblique chief rays missing the photodiode aperture. Up to 25-35 deg on compact short-flange vs <=15 deg telecentric; 0 leaves the physical falloff unchanged.";
> = 0.0;

uniform float CRAMismatch <
    ui_type = "slider"; ui_min = -30.0; ui_max = 30.0; ui_step = 0.5; ui_units = " deg";
    ui_category = "Vignette";
    ui_label = "CRA Mismatch";
    ui_tooltip = "Corner chief-ray angle mismatch in degrees between lens and microlens array; either sign loses light. Positive when lens rays arrive steeper than the sensor curve.";
> = 0.0;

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
    ui_tooltip = "Transmission shows the lens as a white field, Stops draws it in half-stop bands, and Natural Only and Mechanical Only isolate one stage.";
> = 0;

// Declared last so the Debug section sits at the bottom of the panel, not the top.
#include "HC_Debug.fxh"

/*==============================================================================
    Helpers
==============================================================================*/

// The buffer cases come from HC_Color.fxh, so the dither below tests the same thing the transfer does.
#define VIG_ENCODED HC_BUFFER_ENCODED

// The transfer lives in HC_Color.fxh: one copy for the whole pack.
float3 VignetteToLinear(float3 c)
{
    return HCColor_BufferToLinear(c);
}

float3 VignetteToDisplay(float3 c)
{
    return HCColor_LinearToBuffer(c);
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
// as the iris closes. That term is aperture-dependent on purpose: at f/1.4 the factor is 1 and by f/5.6 the barrel no
// longer cuts the bundle, so stopping down does the cleaning up a real lens does.
float NaturalBarrel(float2 uv)
{
    float r = length(FieldMm(uv));

    // 1/N, scaled so f/1.4 is 1 and f/5.6 is 0, because the barrel cuts an oblique bundle in proportion to the pupil
    // radius. Linear rather than clamped: a clamp makes f/1.4, f/2 and f/2.5 identical.
    const float openFactor = saturate((1.0 / max(HCCam_FNumber(), 0.7) - 0.17857) * 1.86667);

    // Normalized against the gate the lens is on, not full frame: a Super 16 corner sits where its own gate's corner
    // is. At full frame this is 21.633 mm exactly, so the reference look does not move.
    const float halfDiagonal = max(0.5 * length(float2(HCCam_GateW(), HCCam_GateH())), 1e-3);
    float rNorm = r / halfDiagonal;

    return exp(-OpticalVignetting * openFactor * rNorm * rNorm * 0.85);
}

// [ESTIMATE] Extra luminance loss beyond cos^4 when focused spots miss the photodiode aperture because the lens
// chief-ray angle and the microlens shift disagree. The sensor curve is linear in radius and matched at the corner;
// CRAMismatch (degrees) is the corner disagreement. cos^2(dTheta) treats the acceptance as a projected cone, 1.0
// at alignment and 0.5 at 45 deg, falling monotonically with |dTheta|.
float MicrolensCRATransmission(float2 uv)
{
    float f = max(HCCam_FocalMm(), 1e-3);

    // ExitPupilFactor is focal length / exit-pupil distance, so d_exit = f / factor.
    float dExit = f / max(HCCam_ExitPupilFactor(), 1e-3);
    float r  = length(FieldMm(uv));
    float rC = max(CornerMm(), 1e-3);

    float thetaLens   = atan(r / dExit);
    float thetaCorner = atan(rC / dExit);
    float thetaSensor = (thetaCorner - radians(CRAMismatch)) * (r / rC);

    float dTheta = thetaLens - thetaSensor;
    float s = sin(dTheta);
    return saturate(1.0 - s * s);
}

// The physical natural loss at this field point is `NaturalCos4(uv) * NaturalBarrel(uv)` - the Natural Only view; the
// composite below applies the mix controls separately so neither can switch the other off.

// A trig-free spatial hash (the "hash without sine" integer mix, in float form): the same value on every driver, which
// the sin-based seed could not promise. It seeds both the tap rotation and the dither, so a driver-dependent value
// would leave every machine with its own quarter-res noise pattern.
float VignetteHash(float2 p)
{
    float3 p3 = frac(p.xyx * 0.1031);
    p3 += dot(p3, p3.yzx + 33.33);
    return frac((p3.x + p3.y) * p3.z);
}

// Triangular PDF in [-1, 1] with zero mean: two hashes subtracted. One uniform sample would put the quantization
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

    // Anti-alias width for the rim, in the same units as p, so it scales with the pupil rather than washing the
    // cat's-eye clip out at a small Size.
    float soft = 0.6 * rsqrt((float)LENS_TAPS) * pupil.size;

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

// The transmission depends only on the lens, the gate and the three amount sliders - all of which sit still while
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
    s = HashStep(s, MicrolensCRA);
    s = HashStep(s, CRAMismatch / 30.0);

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

    // The two natural terms answer to their own sliders: Natural Falloff scales cos^4 and Optical Vignetting is the
    // strength of the barrel term, so neither needs a second gate and setting one to 0 leaves the other alive.
    const float cos4   = NaturalCos4(uv);
    const float barrel = NaturalBarrel(uv);

    float  nat  = lerp(1.0, cos4, NaturalFalloff) * barrel;

    float  mech = (MechanicalVignette > 0.0 || DebugView == 4)
                ? MechanicalTransmission(uv, pupil, g_openPupilArea)
                : 1.0;

    float  t    = nat * lerp(1.0, mech, MechanicalVignette);

    float  cra  = (MicrolensCRA > 0.0)
                ? lerp(1.0, MicrolensCRATransmission(uv), saturate(MicrolensCRA))
                : 1.0;
    t *= cra;

    // Both stage transmissions are stored beside the result, so the debug views can show either one without running
    // the integral a second time. The natural channel is the physical product, not the Amount-scaled one: a calibration
    // reference that moves when a taste control moves is a worse reference.
    tex2Dstore(stLensT, int2(tid.xy), float4(t, mech, cos4 * barrel, 1.0));
}

float4 LensCompositeInner(float4 vpos : SV_Position, float2 uv : TEXCOORD0) : SV_Target
{
    float3 color = tex2D(ReShade::BackBuffer, uv).rgb;
    float4 lens   = tex2Dlod(sLensT, float4(uv, 0.0, 0.0));

    // The debug views show the staged transmission rather than the Amount-scaled one, so the master mix does not
    // move the reference.
    // Each channel view is a light gain, so it leaves through the buffer transfer like the composite: raw, 0.47 was a
    // PQ code (about 68 cd/m2) instead of the 47 the field holds.
    if (DebugView == 1)
        return float4(VignetteToDisplay(lens.xxx), 1.0);
    if (DebugView == 2)
        return float4(lerp(color * 0.25, StopsColor(lens.x), 0.8), 1.0);
    if (DebugView == 3)
        return float4(VignetteToDisplay(lens.zzz), 1.0);
    if (DebugView == 4)
        return float4(VignetteToDisplay(lens.yyy), 1.0);

    // Nothing to do at Amount 0: returning the back buffer as it came avoids a round trip through the transfer
    // curves, which is not bit-exact.
    if (Amount <= 0.0 || (NaturalFalloff <= 0.0 && MechanicalVignette <= 0.0 && OpticalVignetting <= 0.0 && MicrolensCRA <= 0.0))
        return float4(color, 1.0);

    // Linear multiply, back to display: the falloff is a light quantity.
    float3 lin  = VignetteToLinear(color);
    float  gain = lerp(1.0, lens.x, Amount);

    // Bright corners are held back from the falloff. A real lens loses them too, but the eye reads a sky that dims in
    // tone as a sky, and a sky multiplied down as gray paint. The knee is at a quarter of linear luma: below it the
    // falloff is full strength, which is where most of a frame's midtones and all of its shadows live.
    const float luma = dot(lin, float3(0.2126, 0.7152, 0.0722));
    const float prot = HighlightPreservation * saturate((luma - 0.25) / (0.75 + luma));

    lin *= lerp(gain, 1.0, prot);

    float3 displayed = VignetteToDisplay(lin);

#if VIG_ENCODED
    // Three quarters of a code of triangular noise on the way out, and only on the SDR buffer: a smooth corner
    // gradient crosses a code boundary along a long, straight line and the eye finds straight lines. Skipped on PQ,
    // HLG and a float back buffer, where 1/255 is not the size of a step - and the early-outs above have already
    // dealt with Amount 0 and the debug views, so nothing here dithers a frame the effect did not touch. Three
    // independent channels, so the noise is not one luminance pattern printed over the image.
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
