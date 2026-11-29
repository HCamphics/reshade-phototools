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
        LensTransmission  quarter  the surviving pupil area at each field point, times cos^4
        LensComposite     full     bilinear read of that, applied in linear light

    The quarter-resolution pass exists because each value costs a 16-tap integral of the pupil mask, and
    the result is a smooth function of field position with exactly one kink in it (where clipping starts);
    quarter res keeps that kink inside a four pixel bilinear ramp. Running it per screen pixel would be
    sixteen times the work for detail that cannot be seen.

    Needs no depth and no other effect, and its position in the preset does not matter. The lens it reads -
    focal length, aperture, exit pupil factor, cat's eye, pupil shape - is published by HC_CameraLink.fx,
    so there is nothing here to keep in agreement with the other effects by hand.

    The attenuation is a light quantity, so it is applied in linear light: the back buffer is converted
    from sRGB, multiplied, and converted back. That assumes an sRGB-encoded back buffer, which is every
    SDR game. An HDR swapchain is already linear and would be darkened twice - deliberately not handled
    yet, because the encoding cannot be detected from inside an effect and guessing it is worse than a
    documented limitation. When the add-on reports the swapchain format, this becomes a switch on that
    flag; the conversion is already isolated in SRGBToLinear3 / LinearToSRGB3, so it is one line then.

    Repo:    https://github.com/HCamphics/reshade-phototools
    License: CC BY-NC 4.0 - see LICENSE in the repository root.

==============================================================================*/

#include "ReShade.fxh"
#include "ReShadeUI.fxh"
#include "HC_Aperture.fxh"
#include "HC_Lens.fxh"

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
    ui_tooltip = "How much of the cos^4 loss to apply. 0 isolates the mechanical stage; 1 is the physical value.";
> = 1.0;

uniform float MechanicalVignette <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Vignette";
    ui_label = "Mechanical";
    ui_tooltip = "How much barrel clipping to apply. 0 isolates the natural stage; it fades as you stop down.";
> = 1.0;

uniform float Amount <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Vignette";
    ui_label = "Amount";
    ui_tooltip = "Overall strength, applied after both stages. 0 leaves the frame untouched and is exactly inert.";
> = 1.0;

uniform int DebugView <
    ui_type = "combo";
    ui_items = "Final\0Transmission\0Stops\0Natural Only\0Mechanical Only\0";
    ui_category = "Debug";
    ui_category_closed = true;
    ui_label = "Debug View";
    ui_tooltip = "Transmission is the white-field lens chart; Stops draws it in half-stop bands.";
> = 0;

/*==============================================================================
    Helpers

    The two sRGB transfer curves are the same expressions the depth of field uses. Each effect compiles on
    its own, so there is no way to share them without a header for color maths alone, and two exact
    standards are a smaller liability than a third file.
==============================================================================*/

#define GOLDEN_ANGLE 2.39996323
#define SIN_GA       0.67549029      // sin(GOLDEN_ANGLE)
#define COS_GA      -0.73736888      // cos(GOLDEN_ANGLE)

float3 SRGBToLinear3(float3 c)
{
    c = max(c, 0.0);
    return (c <= 0.04045) ? c * 0.07739938 : pow(mad(c, 0.94786733, 0.052132703), 2.4);
}

float3 LinearToSRGB3(float3 c)
{
    c = max(c, 0.0);
    return (c <= 0.0031308) ? c * 12.92 : mad(pow(c, 0.41666666), 1.055, -0.055);
}

// cos^4 of the chief ray: tan(theta) = r/f, so cos(theta) = 1/sqrt(1 + (r/f)^2) and its fourth power is
// the square of 1/(1 + (r/f)^2). The exit-pupil factor scales the angle rather than the result, which is
// the only way to flatten a retrofocus design without moving its lens elements.
float NaturalTransmission(float2 uv)
{
    float t = length(FieldMm(uv)) * HCCam_ExitPupilFactor() / max(HCCam_FocalMm(), 1e-3);
    float c = 1.0 / (1.0 + t * t);

    return c * c;
}

// The share of the pupil that survives the barrel rims here, against the same pupil un-clipped: a
// uniform-area spiral with two evaluations per tap, once with the cat's-eye clip and once without. Blades,
// curvature, softness, apodization and the ring come along free because it is the module's own mask.
float MechanicalTransmission(float2 uv)
{
    ApertureState pupil = LoadAperture();
    float2 cat  = CatEyeAtField(uv, HCCam_CatEye(), HCCam_CatEyeStart());

    // Inside CatEyeStart the clip amount is exactly zero, so the clipped and open integrals are the same
    // numbers and the ratio is 1 - no taps needed across the middle of the frame.
    if (cat.x <= 0.0)
        return 1.0;

    float  R    = pupil.size * 0.5;                   // the module puts the pupil edge at |d| = size/2
    float  soft = 0.6 * rsqrt((float)LENS_TAPS);      // half the tap spacing, so the rim cannot alias

    // Rotate the spiral per point: a fixed one would print its own sampling rings into a field that is
    // meant to be smooth.
    float sn, cs;
    sincos(frac(sin(dot(uv, float2(12.9898, 78.233))) * 43758.5453) * 6.28318530718, sn, cs);
    float2 dir = float2(cs, sn);

    float clipped = 0.0;
    float open    = 0.0;

    [loop]
    for (int i = 0; i < LENS_TAPS; ++i)
    {
        float  t = ((float)i + 0.5) / (float)LENS_TAPS;
        float2 p = dir * (sqrt(t) * R);
        dir = float2(dir.x * COS_GA - dir.y * SIN_GA,
                     dir.x * SIN_GA + dir.y * COS_GA);

        clipped += PupilShape(p, cat.x, cat.y, soft, pupil);
        open    += PupilShape(p, 0.0,   cat.y, soft, pupil);
    }

    return saturate(clipped / max(open, 1e-6));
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
    s = HashStep(s, MechanicalVignette);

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


[shader("compute")]
void LensTransmission_CS(uint3 tid : SV_DispatchThreadID)
{
    if (!LensNeeded() || tid.x >= LENS_W || tid.y >= LENS_H)
        return;

    float2 uv   = (float2(tid.xy) + 0.5) * float2(1.0 / (float)LENS_W, 1.0 / (float)LENS_H);
    float  nat  = NaturalTransmission(uv);
    float  mech = MechanicalTransmission(uv);
    float  t    = lerp(1.0, nat, NaturalFalloff) * lerp(1.0, mech, MechanicalVignette);

    // Both stage transmissions are stored beside the result, so the debug views can show either one
    // without running the integral a second time.
    tex2Dstore(stLensT, int2(tid.xy), float4(t, mech, nat, 1.0));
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

    // sRGB in, linear multiply, sRGB out: the falloff is a light quantity. See the header for why the
    // encoding is assumed rather than detected.
    float3 lin = SRGBToLinear3(color);
    lin *= lerp(1.0, lens.x, Amount);

    return float4(LinearToSRGB3(lin), 1.0);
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
    ui_tooltip = "Corner falloff from the focal length and the aperture: cos^4, plus the barrel clipping the pupil.\n\nThe lens comes from HC Camera Link, so the corners stop clipping at the same stop the bokeh goes round.";
>
{
    pass LensTransmission { ComputeShader = LensTransmission_CS<8, 8, 1>; DispatchSizeX = (LENS_W + 7) / 8; DispatchSizeY = (LENS_H + 7) / 8; DispatchSizeZ = 1; }
    pass LensSigCommit    { ComputeShader = LensSigCommit_CS<1, 1, 1>; DispatchSizeX = 1; DispatchSizeY = 1; DispatchSizeZ = 1; }
    pass LensComposite    { VertexShader = PostProcessVS; PixelShader = LensComposite_PS; }
}

