/*==============================================================================

    HC Chromatic Aberration - the two kinds, which are not the same thing.

    Lateral. Magnification varies with wavelength, so the three channels land at slightly different
    distances from the optical axis. Zero on axis, grows with field radius, and does not care about depth
    or aperture: 0.5 px at the corner on a Helios, 1.3 on a Rokkor 58/1.4. One radial scale per channel with
    green anchored, and the slider is in *pixels at the frame corner* so a published measurement can be
    typed straight in.

    Longitudinal. Focus distance varies with wavelength: red and blue cannot be in focus at the same plane
    as green, so they fringe on either side of it - magenta in front, green behind, nothing at the plane -
    and it fades fast as the iris closes (1.4 to f/4 is most of it).

    The depth of field already does longitudinal, correctly, inside its own blur: its per-channel disc
    radii are driven by the signed CoC, so blurred pixels fringe and in-focus ones do not. That leaves
    exactly one case for this effect, and it is the one the DoF cannot produce: an edge that is *sharp but
    fringed*, which is what fast primes look like wide open (spherochromatism). Which is why there are two
    LoCA modes:

        Sharp edges   a fringe on near-plane contrast only, fading out as the CoC grows, so it hands over
                      to the depth of field instead of doubling it
        Depth aware   the same radial machinery driven by the signed CoC instead, for running this effect
                      on its own. Magenta in front, green behind, and by construction zero at the plane -
                      but it is the same phenomenon the DoF models, so do not enable both.

    Pipeline:
        CAColor   full   three channel samples, plus four luma taps in the edge mode

    Needs depth only for the LoCA fades; lateral works with no depth at all. Order in the preset does not
    matter beyond running it after the effects that produce the image (depth of field, bloom).

    The back buffer is assumed to be sRGB-encoded; no conversion is needed here, because a channel shift
    moves hue without changing brightness, which is not true of the vignette's attenuation.

    Repo:    https://github.com/HCamphics/reshade-phototools
    License: CC BY-NC 4.0 - see LICENSE in the repository root.

==============================================================================*/

#include "ReShade.fxh"
#include "ReShadeUI.fxh"
#include "HC_Camera.fxh"
#include "HC_Lens.fxh"

// Pixels of fringe at LoCA = 1 for a full-contrast edge. The offsets are clamped to a couple of pixels
// whatever this says, because a badly-scaled fringe is worse than none.
static const float LOCA_EDGE_PX = 3.0;
static const float LOCA_MAX_PX  = 2.5;

// LoCA is a wide-open phenomenon; by f/4 there is almost nothing left to see.
static const float LOCA_REF_FNUMBER = 1.4;

// The corner's distance in pixels, inverted: a lateral split quoted in pixels at the corner is that over
// this. Uses the *plane* scale, because a chromatic aberration is a displacement, not a radius.
float CACornerFactor()
{
    return 1.0 / max(CornerMm() * PixelsPerMmPlane(), 1.0);
}

/*==============================================================================
    UI uniforms
==============================================================================*/

uniform float Amount <
ui_type = "drag"; ui_min = 0.0; ui_max = 3.0; ui_step = 0.01;
ui_category = "Chromatic Aberration";
ui_label = "Amount";
ui_tooltip = "0 is off, 1 is the physical result, above 1 is artistic.";
> = 1.0;

uniform float LateralCA <
    ui_type = "drag"; ui_min = -2.5; ui_max = 2.5; ui_step = 0.01;
    ui_category = "Chromatic Aberration";
    ui_label = "Lateral CA";
    ui_tooltip = "Radial split in pixels at the frame corner: 0.5 for a Helios, 1.3 for a Rokkor 58. Negative flips it.";
> = 0.5;

uniform float LateralFalloff <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Chromatic Aberration";
    ui_label = "Lateral Falloff";
    ui_tooltip = "0 grows the split with field radius, 1 with its cube; real glass sits nearer the cube.";
> = 0.75;

uniform float LoCA <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Chromatic Aberration";
    ui_label = "Longitudinal CA";
    ui_tooltip = "Adds the one case the depth of field cannot: a sharp edge that still splits magenta and green.";
> = 0.0;

uniform int LoCAMode <
    ui_type = "combo";
    ui_items = "Sharp edges\0Depth aware\0";
    ui_category = "Chromatic Aberration";
    ui_label = "Longitudinal Mode";
    ui_tooltip = "Sharp edges hands over to the depth of field as blur grows; Depth aware stands alone without it.";
> = 0;

uniform int LoCATint <
    ui_type = "combo";
    ui_items = "Magenta / green\0Yellow / green\0";
    ui_category = "Chromatic Aberration";
    ui_label = "Longitudinal Tint";
    ui_tooltip = "Yellow instead of green on one side, as an SLRmagic 50/0.95 does.";
> = 0;


uniform bool FollowLens <
    ui_category = "Chromatic Aberration";
    ui_label = "Follow Lens Preset";
    ui_tooltip = "Takes the lateral and longitudinal amounts from HC Camera Link's lens, so a triplet and an RF no longer fringe alike. Off uses the sliders.";
> = true;

uniform float FocusDistance <
    ui_type = "drag"; ui_min = 0.05; ui_max = 100.0; ui_step = 0.01;
    ui_category = "Lens";
    ui_category_closed = true;
    ui_label = "Focus Distance";
    ui_tooltip = "Match the depth of field; only the Longitudinal modes read it.";
> = 2.0;

// The focal length and the aperture come from HC_CameraLink.fx through HC_Camera.fxh. Focus stays here:
// it is a per-frame measurement belonging to the depth of field, and a published copy would have to be
// written after the effect that measured it.

uniform int DebugView <
    ui_type = "combo";
    ui_items = "Final\0Lateral only\0LoCA only\0Shift Map\0";
    ui_category = "Debug";
    ui_category_closed = true;
    ui_label = "Debug View";
    ui_tooltip = "Lateral and Longitudinal isolate one mechanism each; Shift Map shows the displacement.";
> = 0;


/*==============================================================================
    Helpers
==============================================================================*/

// Fraction of the field radius: 0 on axis, 1 at a frame corner. Measured in the aspect-corrected space so
// a 21:9 window does not fringe in an ellipse.
float CARadiusNorm(float2 uv)
{
    float2 d  = (uv - 0.5) * float2(ReShade::AspectRatio, 1.0);
    float2 c  = float2(ReShade::AspectRatio, 1.0) * 0.5;

    return length(d) / max(length(c), 1e-4);
}

// The fringe test compares neighbouring luminances, and doing that on encoded values weights shadows far too
// heavily: a dark step reads as high contrast when it is not. Convert first, with the same piecewise curve
// the vignette, the depth of field and the flare use, so stacked effects agree near black.
float CALuma(float3 c)
{
    c = max(c, 0.0);
    float3 lin = (c <= 0.04045) ? c * 0.07739938 : pow(mad(c, 0.94786733, 0.052132703), 2.4);

    return dot(lin, float3(0.2126, 0.7152, 0.0722));
}

// The lens's own amounts when the link is publishing a lens preset, the sliders otherwise. Manual is a real
// choice here, not a sentinel: a lens with no preset should keep whatever the user dialled in.
bool CALensDriven()
{
    return FollowLens && HCCam_Linked() && HCCam_Mode() == HC_CAM_MODE_PRESET;
}

float CALateral()
{
    return CALensDriven() ? HCCam_LateralCA() : LateralCA;
}

float CALongitudinal()
{
    return CALensDriven() ? HCCam_LoCA() : LoCA;
}

// Squared rather than a straight ratio, because real LoCA is close to gone by f/4: 1.0 at f/1.4, 0.25 at
// f/2.8, 0.12 at f/4.
float CAApertureFade()
{
    return pow(saturate(LOCA_REF_FNUMBER / max(HCCam_FNumber(), 1.0)), 2.0);
}

float CADepth(float2 uv)
{
    return ReShade::GetLinearizedDepth(uv) * RESHADE_DEPTH_LINEARIZATION_FAR_PLANE;
}

// Signed circle of confusion in pixels for the pixel itself, positive in front of the plane.
float CACoC(float2 uv)
{
    float S1 = max(FocusDistance, 1e-3);

    return LensSignedCoCPixels(CADepth(uv), LensCoCSlopeK(S1, HCCam_FocalMm(), HCCam_FNumber()), S1);
}

/*==============================================================================
    Passes
==============================================================================*/

float4 CAColorInner(float4 vpos : SV_Position, float2 uv : TEXCOORD0) : SV_Target
{
    float3 center = tex2D(ReShade::BackBuffer, uv).rgb;
    float2 t      = float2(BUFFER_RCP_WIDTH, BUFFER_RCP_HEIGHT);
    float2 inset  = t * 0.5;

    float2 d     = uv - 0.5;
    float  rn    = CARadiusNorm(uv);
    float  shape = lerp(rn, rn * rn * rn, saturate(LateralFalloff));

    // Lateral: a pure scale about the optical axis, green anchored, and the slider is in pixels at the
    // corner - so the fractional magnification is that divided by the corner's distance in pixels.
    float eLat = (DebugView == 2) ? 0.0 : CALateral() * CACornerFactor() * shape;

    // Longitudinal, in the two modes described in the header. Nothing here runs when the control is off or
    // when the debug view is isolating the other mechanism.
    float  eDepth  = 0.0;
    float2 gradOff = float2(0.0, 0.0);

    if (CALongitudinal() > 0.0 && DebugView != 1)
    {
        float depth = CADepth(uv);

        // Baked UI sits at a depth of about zero; fringing it is how a HUD ends up with colored text.
        if (depth > 5e-4)
        {
            float coc  = CACoC(uv);
            float fade = CALongitudinal() * CAApertureFade();

            if (LoCAMode == 1)
            {
                // Radial chroma scale from the signed CoC: red out in front of the plane, blue out behind
                // it, nothing at the plane. Only visible where there is contrast, which is exactly right -
                // a flat wall does not fringe.
                eDepth = fade * saturate(abs(coc) / 8.0) * sign(coc) * 0.02;
            }
            else
            {
                // Sharp-edge fringe, handing the phenomenon over to the depth of field as the blur grows:
                // its own LoCA is proportional to the disc radius, so the two meet rather than add.
                float hand = 1.0 - saturate(abs(coc) / 2.0);

                float lW = CALuma(tex2D(ReShade::BackBuffer, clamp(uv - float2(t.x, 0.0), inset, 1.0 - inset)).rgb);
                float lE = CALuma(tex2D(ReShade::BackBuffer, clamp(uv + float2(t.x, 0.0), inset, 1.0 - inset)).rgb);
                float lN = CALuma(tex2D(ReShade::BackBuffer, clamp(uv - float2(0.0, t.y), inset, 1.0 - inset)).rgb);
                float lS = CALuma(tex2D(ReShade::BackBuffer, clamp(uv + float2(0.0, t.y), inset, 1.0 - inset)).rgb);

                // Luma gradient per pixel. Red is pushed along it and blue against it, so one side of an
                // edge gains both and reads magenta while the other loses both and reads green.
                float2 grad = float2(lE - lW, lS - lN) * 0.5;
                gradOff = grad * (LOCA_EDGE_PX * fade * hand) * t;

                float len = length(gradOff / t);
                gradOff *= (len > LOCA_MAX_PX) ? (LOCA_MAX_PX / max(len, 1e-6)) : 1.0;
            }
        }
    }

    float2 uvR = 0.5 + d * (1.0 + eLat + eDepth) + gradOff;
    float2 uvB = 0.5 + d * (1.0 - eLat - eDepth) - gradOff;
    float2 uvG = uv;

    // The yellow tint lowers the blue push and gives green the rest, which turns red-plus-blue into
    // red-plus-green on the bright side.
    if (LoCATint == 1)
    {
        uvB = 0.5 + d * (1.0 - eLat - eDepth) - gradOff * 0.3;
        uvG = uv + gradOff * 0.7;
    }

    if (DebugView == 3)
        return float4((length((uvR - uv) / t) / 4.0).xxx, 1.0);

    float3 ca = float3(tex2D(ReShade::BackBuffer, clamp(uvR, inset, 1.0 - inset)).r,
                       tex2D(ReShade::BackBuffer, clamp(uvG, inset, 1.0 - inset)).g,
                       tex2D(ReShade::BackBuffer, clamp(uvB, inset, 1.0 - inset)).b);

    // Above Amount 1 this extrapolates, which is the point of allowing it, but a channel can then go
    // negative - so clamp at zero rather than handing a negative value to whatever runs next.
    float3 shaded = max(lerp(center, ca, Amount), 0.0);

    return float4(shaded, 1.0);
}

/*==============================================================================
    Technique
==============================================================================*/

float4 CAColor_PS(float4 vpos : SV_Position, float2 uv : TEXCOORD0) : SV_Target
{
    return HCWarn(CAColorInner(vpos, uv), uv);
}

technique HC_ChromaticAberration <
    ui_label = "HC Chromatic Aberration";
    ui_tooltip = "Lateral color fringing in pixels at the corner, plus the longitudinal fringe the depth of field cannot produce.";
>
{
    pass CAColor { VertexShader = PostProcessVS; PixelShader = CAColor_PS; }
}

