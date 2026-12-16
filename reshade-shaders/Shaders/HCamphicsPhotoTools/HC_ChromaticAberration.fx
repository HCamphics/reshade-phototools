/*==============================================================================

    HC Chromatic Aberration - the two fringes the depth of field cannot make.

    Lateral is a radial scale per channel: green anchored, zero on axis, and independent of depth and
    aperture. Blue moves against red at half the displacement, which is what fast glass measures (0.4 to
    0.6), and the slider is red's displacement in pixels at the frame corner, so a published per-channel
    measurement can be typed in. No channel gain is applied - a flat frame stays flat - so the scale is a
    look, not a photometry change.

    Longitudinal puts red and blue together against green - the depth of field's (-1, 1, -1) grouping - as
    a displacement rather than a per-channel blur. That is magenta on one side of the focus plane, green on
    the other, nothing at the plane, and it fades as the iris closes (1.4 to f/4 is most of it). The color
    is the part the DoF's own blur cannot make on a sharp edge, which is why there are two modes:

        Sharp edges   edge contrast drives it, and it fades as (1 - |CoC|/2) so the depth of field takes over
                      from 2 px of blur. Magenta on both sides of the edge: the gradient always points at
                      the bright side, so the pair cannot show its green half here - only in the depth mode
        Depth aware   the signed CoC drives it instead, so it needs no DoF and swaps magenta for green
                      across the focus plane

    Pipeline:
        CAColor   full   three channel samples, plus four luma taps in the edge mode

    Depth is read only for the longitudinal fades. Run it after whatever produced the image (depth of field,
    bloom); order in the preset does not matter beyond that.

    Repo:    https://github.com/HCamphics/reshade-phototools
    License: CC BY-NC 4.0 - see in the repository root.

==============================================================================*/

#include "ReShade.fxh"
#include "ReShadeUI.fxh"
#include "HC_Color.fxh"
#include "HC_Camera.fxh"
#include "HC_Lens.fxh"

// Scales the luma gradient into pixels: a full-contrast SDR edge at LoCA = 1 yields 1.5 px, clamped to
// LOCA_MAX_PX because a badly-scaled fringe is worse than none.
static const float LOCA_EDGE_PX = 3.0;
static const float LOCA_MAX_PX  = 2.5;

// Blue's share of the lateral displacement. Measured fast glass puts blue at 0.4 to 0.6 of red, not the
// mirror this used to assume; one constant, no control. The axial pair has no per-channel measurement, so
// it keeps the depth of field's 1:1 grouping.
static const float LOCA_BLUE_RATIO = 0.5;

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
ui_tooltip = "Master control. 0 is off, 1 is the physical amount, above 1 is artistic.";
> = 1.0;

uniform float LateralCA <
    ui_type = "drag"; ui_min = -2.5; ui_max = 2.5; ui_step = 0.01;
    ui_category = "Chromatic Aberration";
    ui_label = "Lateral CA";
    ui_tooltip = "Red's displacement at the frame corner, in pixels: about 0.5 for a Helios, 1.3 for a Rokkor 58. Blue moves the other way at half that. Negative flips it.";
> = 0.25;

uniform float LateralFalloff <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Chromatic Aberration";
    ui_label = "Lateral Falloff";
    ui_tooltip = "0 grows the fringe steadily from the center, 1 grows it sharply toward the corners; real glass is nearer 1.";
> = 0.75;

uniform float Coma <
    ui_type = "drag"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.01;
    ui_category = "Chromatic Aberration";
    ui_label = "Coma";
    ui_tooltip = "Estimated in-focus flare tail at the frame corners, in pixels: five radial taps biased outward and scaled by field radius squared. 0 is off and the center stays unaffected.";
> = 0.0;

uniform float LoCA <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Chromatic Aberration";
    ui_label = "Longitudinal CA";
    ui_tooltip = "Sharp edges reads as a magenta band on a hard edge; Depth aware swaps that for green across the focus plane. 0 is off, and it fades as the iris closes.";
> = 0.20;

uniform int LoCAMode <
    ui_type = "combo";
    ui_items = "Sharp edges\0Depth aware\0";
    ui_category = "Chromatic Aberration";
    ui_label = "Longitudinal Mode";
    ui_tooltip = "On sharp edges the fringe is gone by 2 px of blur, where the depth of field takes over; Depth aware drives it from the signed focus blur instead and needs no DoF.";
> = 0;

uniform int LoCATint <
    ui_type = "combo";
    ui_items = "Magenta / green\0Yellow / green\0";
    ui_category = "Chromatic Aberration";
    ui_label = "Longitudinal Tint";
    ui_tooltip = "Keeps the fringe yellow instead of magenta by moving green with red, as the SLRmagic 50/0.95 does.";
> = 0;


uniform bool FollowLens <
    ui_category = "Chromatic Aberration";
    ui_label = "Follow Lens Preset";
    ui_tooltip = "Takes the fringe amounts from the lens chosen in HC Camera Link, so a triplet and an RF no longer fringe alike.";
> = true;

uniform float FocusDistance <
    ui_type = "drag"; ui_min = 0.05; ui_max = 100.0; ui_step = 0.01;
    ui_category = "Chromatic Aberration - Advanced";
    ui_category_closed = true;
    ui_label = "Focus Distance";
    ui_tooltip = "Must match the depth of field, in its depth units. Only the Longitudinal modes read it.";
> = 2.0;

// The focal length and the aperture come from HC_CameraLink.fx through HC_Camera.fxh. Focus stays here:
// it is a per-frame measurement belonging to the depth of field, and a published copy would have to be
// written after the effect that measured it.

uniform int DebugView <
    ui_type = "combo";
    ui_items = "Final\0Lateral only\0Longitudinal only\0Shift Map\0";
    ui_category = "Debug";
    ui_category_closed = true;
    ui_label = "Debug View";
    ui_tooltip = "Lateral and Longitudinal isolate one kind of fringing; Shift Map shows the largest channel displacement.";
> = 0;

// Declared last so the Debug section sits at the bottom of the panel, not the top.
#include "HC_Debug.fxh"


/*==============================================================================
    Helpers
==============================================================================*/

// Fraction of the field radius: 0 on axis, 1 at a frame corner. Measured in the aspect-corrected space so
// a 21:9 window does not fringe in an ellipse.
float CARadiusNorm(float2 uv)
{
    float2 d  = (uv - 0.5) * float2(ReShade::AspectRatio, 1.0);
    float2 c  = float2(ReShade::AspectRatio, 1.0) * 0.5;

    // length(c) = 0.5 * sqrt(aspect^2 + 1) >= 0.5 for every aspect >= 0, so a guard against a zero
    // denominator can never fire - it only costs an instruction/register.
    return length(d) / length(c);
}

// The fringe test compares neighbouring luminances, and doing that on encoded values weights shadows far too
// heavily: a dark step reads as high contrast when it is not. The pack's buffer curve decodes first, so an
// HDR10 or HLG buffer is read as the light the edge actually has.
float CALuma(float3 c)
{
    return dot(HCColor_BufferToLinear(c), float3(0.2126, 0.7152, 0.0722));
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

// Signed CoC in pixels at a linear depth; the caller passes the depth so it is linearised once.
float CACoC(float depth)
{
    float S1 = max(FocusDistance, 1e-3);

    return LensSignedCoCPixels(depth, LensCoCSlopeK(S1, HCCam_FocalMm(), HCCam_FNumber()), S1);
}

// Coma is an estimate, not a fitted model: five taps at 0, 0.35, 0.8, 1.35 and 2.0 times the radial reach,
// with dyadic weights that sum exactly to 1 so a flat frame stays flat and the axis has zero reach.
static const float COMA_T1 = 0.35;
static const float COMA_T2 = 0.80;
static const float COMA_T3 = 1.35;
static const float COMA_T4 = 2.00;

float3 CAComaSample(float2 uv, float2 radial, float reachPx)
{
    float2 t     = float2(BUFFER_RCP_WIDTH, BUFFER_RCP_HEIGHT);
    float2 inset = t * 0.5;
    float2 stepUV = radial * reachPx * t;

    // Sample toward the axis so a point's marginal-ray tail extends outward toward the corner.
    float3 c = tex2D(ReShade::BackBuffer, clamp(uv, inset, 1.0 - inset)).rgb * 0.375;
    c += tex2D(ReShade::BackBuffer, clamp(uv - stepUV * COMA_T1, inset, 1.0 - inset)).rgb * 0.25;
    c += tex2D(ReShade::BackBuffer, clamp(uv - stepUV * COMA_T2, inset, 1.0 - inset)).rgb * 0.1875;
    c += tex2D(ReShade::BackBuffer, clamp(uv - stepUV * COMA_T3, inset, 1.0 - inset)).rgb * 0.125;
    c += tex2D(ReShade::BackBuffer, clamp(uv - stepUV * COMA_T4, inset, 1.0 - inset)).rgb * 0.0625;
    return c;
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

    // LateralFalloff shapes the fringe distribution: 0 leaves the radius alone, 1 is the pure cubic
    // roll-off. Clamped once here rather than inside the lerp, because a preset is read straight into the
    // uniform and is NOT clamped to ui_min/ui_max - the guard is the contract, not the slider.
    float  falloff = saturate(LateralFalloff);
    float  shape   = lerp(rn, rn * rn * rn, falloff);

    // Lateral: a pure scale about the optical axis, green anchored, and the slider is in pixels at the
    // corner - so the fractional magnification is that divided by the corner's distance in pixels.
    float eLat = (DebugView == 2) ? 0.0 : CALateral() * CACornerFactor() * shape;

    float  eDepth  = 0.0;
    float2 gradOff = float2(0.0, 0.0);
    float  loca    = CALongitudinal();

    if (loca > 0.0 && DebugView != 1)
    {
        // One depth fetch and one linearisation for both users below.
        float depth = CADepth(uv);

        // Baked UI sits at a depth of about zero; fringing it is how a HUD ends up with colored text.
        if (depth > 5e-4)
        {
            float coc  = CACoC(depth);
            float fade = loca * CAApertureFade();

            if (LoCAMode == 1)
            {
                // Radial scale from the signed CoC, red and blue together against green, so the pair swaps
                // sides across the plane. 0.02 is 2% of the field radius once the CoC passes 8 px.
                eDepth = fade * clamp(coc * 0.125, -1.0, 1.0) * 0.02;
            }
            else
            {
                // The DoF's fringe grows with the disc radius, so this one fades out as it does and the two meet.
                float hand = saturate(1.0 - abs(coc) / 2.0);

                float lW = CALuma(tex2D(ReShade::BackBuffer, clamp(uv - float2(t.x, 0.0), inset, 1.0 - inset)).rgb);
                float lE = CALuma(tex2D(ReShade::BackBuffer, clamp(uv + float2(t.x, 0.0), inset, 1.0 - inset)).rgb);
                float lN = CALuma(tex2D(ReShade::BackBuffer, clamp(uv - float2(0.0, t.y), inset, 1.0 - inset)).rgb);
                float lS = CALuma(tex2D(ReShade::BackBuffer, clamp(uv + float2(0.0, t.y), inset, 1.0 - inset)).rgb);

                // Luma gradient per pixel. Red and blue follow it and green opposes it.
                float2 grad = float2(lE - lW, lS - lN) * 0.5;
                gradOff = grad * (LOCA_EDGE_PX * fade * hand) * t;

                float len = length(gradOff / t);
                // Clamp the offset's length to LOCA_MAX_PX, so a badly scaled fringe cannot smear further.
                gradOff *= saturate(LOCA_MAX_PX / max(len, 1e-6));
            }
        }
    }

    // Per-channel scale and offset, so the channel grouping is one decision: green anchors the lateral split,
    // and the longitudinal pair moves red and blue together against green (the DoF's (-1, 1, -1) grouping).
    float  sR = 1.0 + eLat + eDepth;
    float  sG = 1.0 - eDepth;
    float  sB = 1.0 - eLat * LOCA_BLUE_RATIO + eDepth;

    float2 offR =  gradOff;
    float2 offG = -gradOff;
    float2 offB =  gradOff;

    // Yellow tint: keep 30% of the blue push and move green with red, so the magenta side reads yellow.
    if (LoCATint == 1)
    {
        offB = -gradOff * 0.3;
        offG =  gradOff * 0.7;
    }

    float2 uvR = 0.5 + d * sR + offR;
    float2 uvG = 0.5 + d * sG + offG;
    float2 uvB = 0.5 + d * sB + offB;

    if (DebugView == 3)
        return float4((length((uvR - uv) / t) / 4.0).xxx, 1.0);

    float  comaReach  = 0.0;
    float2 comaRadial = float2(0.0, 0.0);

    // q = r_mm^2 / r_corner^2 keeps the optical axis and the centre untouched.
    if (Coma > 0.0 && DebugView == 0)
    {
        float2 field = FieldMm(uv);
        float  corner = max(CornerMm(), 1e-6);
        float  q = dot(field, field) / (corner * corner);

        comaReach  = max(Coma, 0.0) * q;
        comaRadial = field / max(length(field), 1e-6);
    }

    float3 ca;
    if (comaReach > 0.0)
    {
        ca = float3(CAComaSample(uvR, comaRadial, comaReach).r,
                    CAComaSample(uvG, comaRadial, comaReach).g,
                    CAComaSample(uvB, comaRadial, comaReach).b);
    }
    else
    {
        ca = float3(tex2D(ReShade::BackBuffer, clamp(uvR, inset, 1.0 - inset)).r,
                    tex2D(ReShade::BackBuffer, clamp(uvG, inset, 1.0 - inset)).g,
                    tex2D(ReShade::BackBuffer, clamp(uvB, inset, 1.0 - inset)).b);
    }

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
    ui_tooltip = "Colored fringing toward the frame corners, plus the sharp-edge fringe that depth of field cannot make.";
>
{
    pass CAColor { VertexShader = PostProcessVS; PixelShader = CAColor_PS; }
}
