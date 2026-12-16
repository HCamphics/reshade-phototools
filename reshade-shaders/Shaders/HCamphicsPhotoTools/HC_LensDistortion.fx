/*==============================================================================

    HC Lens Distortion - radial geometry, mustache, decentering and anamorphic desqueeze.

    Repo:    https://github.com/HCamphics/reshade-phototools
    License: CC BY-NC 4.0 - see LICENSE in the repository root.

    A lens does not project a rectilinear pinhole. Brown-Conrady says the radius on the sensor bends as
    r' = r (1 + k1 rn^2 + k2 rn^4), where r is measured in millimeters on the gate rather than in raw uv - so a
    24 mm on full frame bends its corners hard while the same glass on Super 35, or on a Micro Four Thirds body,
    crops the middle of the image circle and shows a fraction of it.

    Two shapes matter beyond plain barrel and pincushion:

      mustache    a retrofocus wide-angle barrels through the mid-field (k1 < 0) and reverses into pincushion at
                  the corner (k2 > 0), so a straight horizon acquires a wave.
      anamorphic  a cylindrical front element squeezes horizontally and adds its own vertical curvature, which is
                  where the "mumps" of a 2x front anamorphic comes from.

    rn is normalized against the *full-frame* half-diagonal, not the gate's, so k1 and k2 stay in the units lens
    reviews quote them in. A smaller gate therefore sees less distortion by construction, which is what cropping
    the image circle does.

    Pipeline, 1 pass
        LensDistort   full   remap in the backbuffer, optional auto-zoom, warning

    Place AFTER the depth-dependent and field-dependent effects - the depth of field reads ReShade's unwarped
    depth, and the chromatic aberration and the vignette both measure the field to decide where a ray lands. All
    of them describe the *undistorted* field; distortion is the remap of where the result ends up. Place it BEFORE
    the sensor, because grain and demosaic blotches live on the silicon grid and must not be resampled by glass.

==============================================================================*/

#include "ReShade.fxh"
#include "ReShadeUI.fxh"
#include "HC_Camera.fxh"
#include "HC_Lens.fxh"
#include "HC_Color.fxh"

// Full-frame 36x24 mm half-diagonal, the radius published distortion charts are quoted against.
static const float HC_FF_HALF_DIAG_MM = 21.63330765;

/*==============================================================================
    UI uniforms
==============================================================================*/

uniform int DistortionPreset <
    ui_type = "combo";
    ui_items = "From Lens Preset\0Rectilinear\0Retrofocus Wide\0Double-Gauss 50\0Telephoto 85\0Anamorphic 2x\0Fisheye 8\0Manual\0";
    ui_category = "Distortion";
    ui_label = "Distortion Preset";
    ui_tooltip = "From Lens Preset takes the bend from HC Camera Link. Any other choice overrides it; Manual uses the sliders below.";
> = 0;

uniform float Amount <
    ui_type = "drag"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01;
    ui_category = "Distortion";
    ui_label = "Amount";
    ui_tooltip = "Scales the bend. 0 leaves the frame untouched.";
> = 1.0;

uniform float K1 <
    ui_type = "drag"; ui_min = -0.60; ui_max = 0.60; ui_step = 0.002;
    ui_category = "Distortion - Manual";
    ui_category_closed = true;
    ui_label = "Barrel Amount";
    ui_tooltip = "Barrel or pincushion: negative bows lines outward, positive pinches them in.";
> = -0.015;

uniform float K2 <
    ui_type = "drag"; ui_min = -0.40; ui_max = 0.40; ui_step = 0.002;
    ui_category = "Distortion - Manual";
    ui_category_closed = true;
    ui_label = "Mustache Amount";
    ui_tooltip = "Mustache distortion, which waves a straight horizon as a wide-angle retrofocus lens does. Usually opposite in sign to Barrel Amount.";
> = 0.005;

uniform float AnamorphicDesqueeze <
    ui_type = "drag"; ui_min = 0.50; ui_max = 2.00; ui_step = 0.01;
    ui_category = "Distortion - Manual";
    ui_category_closed = true;
    ui_label = "Anamorphic Desqueeze";
    ui_tooltip = "Horizontal stretch. 1 is normal; 1.33 or 2 stretch the frame wider, as desqueezing anamorphic footage does.";
> = 1.0;

uniform float CylindricalVerticalK1 <
    ui_type = "drag"; ui_min = -0.30; ui_max = 0.30; ui_step = 0.002;
    ui_category = "Distortion - Manual";
    ui_category_closed = true;
    ui_label = "Cylindrical Squeeze";
    ui_tooltip = "Extra vertical bulge from a cylindrical front element, the anamorphic mumps. Negative bulges.";
> = 0.0;

uniform float DecenterX <
    ui_type = "drag"; ui_min = -0.05; ui_max = 0.05; ui_step = 0.0005;
    ui_category = "Distortion - Manual";
    ui_category_closed = true;
    ui_label = "Decenter X";
    ui_tooltip = "Tangential horizontal decentering from a tilted lens element; positive shifts the image left.";
> = 0.0;

uniform float DecenterY <
    ui_type = "drag"; ui_min = -0.05; ui_max = 0.05; ui_step = 0.0005;
    ui_category = "Distortion - Manual";
    ui_category_closed = true;
    ui_label = "Decenter Y";
    ui_tooltip = "Tangential vertical decentering from a tilted lens element; positive shifts the image up.";
> = 0.0;

uniform bool AutoCrop <
    ui_category = "Framing";
    ui_label = "Auto-Zoom to Fill Frame";
    ui_tooltip = "Zooms in enough that the curved frame edge never shows. Turn it off to see the real edge.";
> = true;

uniform float ZoomTrim <
    ui_type = "drag"; ui_min = 0.80; ui_max = 1.25; ui_step = 0.001;
    ui_category = "Framing";
    ui_label = "Manual Zoom Trim";
    ui_tooltip = "Manual framing applied after the automatic correction. Above 1 crops in.";
> = 1.0;

uniform int FilterQuality <
    ui_type = "combo";
    ui_items = "Bilinear\0Catmull-Rom\0";
    ui_category = "Framing";
    ui_label = "Resample Filter";
    ui_tooltip = "Catmull-Rom keeps fine texture when zoomed; bilinear is cheaper and slightly softer.";
> = 1;

uniform int DebugView <
    ui_type = "combo";
    ui_items = "Final\0Distortion Grid\0Displacement\0";
    ui_category = "Debug";
    ui_category_closed = true;
    ui_label = "Debug View";
    ui_tooltip = "Distortion Grid overlays a chart so a bent line is obvious; Displacement shows how far pixels moved.";
> = 0;

// Declared last so the Debug section sits at the bottom of the panel, not the top.
#include "HC_Debug.fxh"

/*==============================================================================
    Helpers
==============================================================================*/

struct DistortParams
{
    float k1;
    float k2;
    float desqueeze;
    float cylY;
    float p1;
    float p2;
};

DistortParams GetDistortParams()
{
    DistortParams p;
    p.p1 = 0.0;
    p.p2 = 0.0;

    if (DistortionPreset == 1)          // Rectilinear: the control that proves the pass is inert
    {
        p.k1 = 0.0; p.k2 = 0.0; p.desqueeze = 1.0; p.cylY = 0.0;
    }
    else if (DistortionPreset == 2)
    {
        p.k1 = -0.140; p.k2 = 0.055; p.desqueeze = 1.0; p.cylY = 0.0;
    }
    else if (DistortionPreset == 3)
    {
        p.k1 = -0.028; p.k2 = 0.004; p.desqueeze = 1.0; p.cylY = 0.0;
    }
    else if (DistortionPreset == 4)
    {
        p.k1 =  0.032; p.k2 = 0.006; p.desqueeze = 1.0; p.cylY = 0.0;
    }
    else if (DistortionPreset == 5)
    {
        p.k1 = -0.065; p.k2 = 0.015; p.desqueeze = 1.33; p.cylY = -0.055;
    }
    else if (DistortionPreset == 6)
    {
        p.k1 = -0.380; p.k2 = -0.060; p.desqueeze = 1.0; p.cylY = 0.0;
    }
    else if (DistortionPreset == 7)
    {
        p.k1 = K1; p.k2 = K2; p.desqueeze = AnamorphicDesqueeze; p.cylY = CylindricalVerticalK1;
        p.p1 = DecenterX; p.p2 = DecenterY;
    }
    else                                // From Lens Preset: the link's opinion, or flat if it has none
    {
        p.k1       = HCCam_DistortionK1();
        p.k2       = HCCam_DistortionK2();
        p.desqueeze = AnamorphicDesqueeze;
        p.cylY      = CylindricalVerticalK1;
        p.p1        = DecenterX;
        p.p2        = DecenterY;
    }

    p.k1       *= Amount;
    p.k2       *= Amount;
    p.cylY     *= Amount;
    p.p1       *= Amount;
    p.p2       *= Amount;
    p.desqueeze = lerp(1.0, p.desqueeze, saturate(Amount));

    return p;
}

// The radial scale at a normalized full-frame radius squared. Sampling with a scale below 1 pulls the source
// inward, which magnifies the center and bows straight lines outward - the barrel look; above 1 is pincushion.
// The floor keeps the map monotonic: Amount multiplies the coefficients with no limit of its own, and past the
// radius where the polynomial crosses zero the frame folds back on itself and a corner shows the opposite side.
// Every preset, every default and any one slider stays far above it.
float RadialScale(float rn2, float k1, float k2)
{
    return max(1.0 + k1 * rn2 + k2 * rn2 * rn2, 0.05);
}

// The zoom that keeps the sample inside [0, 1]: the reciprocal of the largest scale below, clamped to 1 for a scale
// at or below 1, which pulls the source inward and cannot leave the frame. A desqueeze below 1 is the exception -
// the frame is then narrower than the gate it was sampled from, so the crop has to follow it down. Clamping it at 1
// is what painted black side bars on every squeezed frame.
float ComputeAutoCropScale(DistortParams p)
{
    if (!AutoCrop)
        return 1.0;

    // The desqueeze is applied to the sample after this scale, so the gate the radial scales below are measured on is
    // narrower on x by 1/desqueeze.
    float2 halfMm    = SensorHalfMm(ReShade::AspectRatio);
    halfMm.x        /= max(p.desqueeze, 0.25);
    float  rn2Edge   = (halfMm.x * halfMm.x) / (HC_FF_HALF_DIAG_MM * HC_FF_HALF_DIAG_MM);
    float  rn2Corner = dot(halfMm, halfMm) / (HC_FF_HALF_DIAG_MM * HC_FF_HALF_DIAG_MM);

    float sEdge   = RadialScale(rn2Edge,   p.k1, p.k2);

    // The corner takes the worse of the two axes: a negative cylindrical squeeze shrinks y there while x keeps
    // sampling at its own radius, so a factor below 1 must not loosen the crop; one above 1 still has to.
    float sCorner = RadialScale(rn2Corner, p.k1, p.k2) * max(1.0, 1.0 + p.cylY * rn2Corner);

    // Only a squeeze below 1 lets the crop fall under 1. Above 1 the frame is wider than the gate, and a barrel's
    // scale below 1 already covers the difference. The floor matches the one the warp divides by.
    float squeeze = clamp(p.desqueeze, 0.25, 1.0);

    return min(1.0, squeeze / max(max(sEdge, sCorner), 1e-3));
}

// Five-tap Catmull-Rom: a full 4x4 bicubic is sixteen fetches for a difference nobody
// can see under magnification.
float3 SampleBicubic(float2 uv)
{
    float2 texSize = float2(BUFFER_WIDTH, BUFFER_HEIGHT);
    float2 pos     = uv * texSize;
    float2 tc      = floor(pos - 0.5) + 0.5;
    float2 f       = pos - tc;
    float2 f2      = f * f;
    float2 f3      = f2 * f;

    float2 w0 = f2 - 0.5 * (f3 + f);
    float2 w1 = 1.5 * f3 - 2.5 * f2 + 1.0;
    float2 w3 = 0.5 * (f3 - f2);
    float2 w2 = 1.0 - w0 - w1 - w3;

    float2 w12  = w1 + w2;
    float2 tc0  = (tc - 1.0) * float2(BUFFER_RCP_WIDTH, BUFFER_RCP_HEIGHT);
    float2 tc3  = (tc + 2.0) * float2(BUFFER_RCP_WIDTH, BUFFER_RCP_HEIGHT);
    float2 tc12 = (tc + w2 / w12) * float2(BUFFER_RCP_WIDTH, BUFFER_RCP_HEIGHT);

    float3 s = tex2Dlod(ReShade::BackBuffer, float4(tc12.x, tc0.y,  0.0, 0.0)).rgb * (w12.x * w0.y)
             + tex2Dlod(ReShade::BackBuffer, float4(tc0.x,  tc12.y, 0.0, 0.0)).rgb * (w0.x  * w12.y)
             + tex2Dlod(ReShade::BackBuffer, float4(tc12.x, tc12.y, 0.0, 0.0)).rgb * (w12.x * w12.y)
             + tex2Dlod(ReShade::BackBuffer, float4(tc3.x,  tc12.y, 0.0, 0.0)).rgb * (w3.x  * w12.y)
             + tex2Dlod(ReShade::BackBuffer, float4(tc12.x, tc3.y,  0.0, 0.0)).rgb * (w12.x * w3.y);

    float wSum = (w12.x * w0.y) + (w0.x * w12.y) + (w12.x * w12.y) + (w3.x * w12.y) + (w12.x * w3.y);

    return s / wSum;
}


/*==============================================================================
    Pass
==============================================================================*/

float4 LensDistortInner(float2 uv : TEXCOORD0)
{
    DistortParams p = GetDistortParams();

    float  cropScale = ComputeAutoCropScale(p) / max(ZoomTrim, 0.1);
    float2 d = (uv - 0.5) * cropScale;

    // Horizontal stretch first: a 2x front anamorphic is squeezed on the negative, so desqueezing widens x.
    d.x /= max(p.desqueeze, 0.25);

    // Position on the gate in millimeters, the same measurement HC_Lens.fxh uses everywhere else.
    float2 mm  = d * 2.0 * SensorHalfMm(ReShade::AspectRatio);
    float  rn2 = dot(mm, mm) / (HC_FF_HALF_DIAG_MM * HC_FF_HALF_DIAG_MM);

    float  radial = RadialScale(rn2, p.k1, p.k2);
    float2 scale  = float2(radial, radial * (1.0 + p.cylY * rn2));

    // Brown-Conrady tangential terms in the same full-frame-normalized coordinates as rn2; the offset is converted
    // from that gate back to uv so it tracks the sensor gate and aspect like the radial term.
    float2 n = mm / HC_FF_HALF_DIAG_MM;
    float2 tangential = float2(
        p.p1 * (rn2 + 2.0 * n.x * n.x) + 2.0 * p.p2 * n.x * n.y,
        p.p2 * (rn2 + 2.0 * n.y * n.y) + 2.0 * p.p1 * n.x * n.y);
    float2 tangentialUV = tangential * HC_FF_HALF_DIAG_MM / (2.0 * SensorHalfMm(ReShade::AspectRatio));

    float2 warpedUV = 0.5 + d * scale + tangentialUV;

    if (DebugView == 2)
    {
        float pxShift = length((warpedUV - uv) * float2(BUFFER_WIDTH, BUFFER_HEIGHT));

        // 40 px of shift is white. The value is a synthetic gray, so it goes through the buffer transfer: as a raw
        // code 0.5 is about 92 nits on an HDR10 buffer, and the scale has to mean the same share of white in both tiers.
        return float4(HCColor_LinearToBuffer(saturate(pxShift / 40.0).xxx), 1.0);
    }

    bool inside = (warpedUV.x >= 0.0 && warpedUV.x <= 1.0 && warpedUV.y >= 0.0 && warpedUV.y <= 1.0);

    float3 color = 0.0;
    if (inside)
    {
        // A real branch, not a select: `?:` over two fetches samples both and throws one away.
        [branch]
        if (FilterQuality == 1)
            color = SampleBicubic(warpedUV);
        else
            color = tex2Dlod(ReShade::BackBuffer, float4(warpedUV, 0.0, 0.0)).rgb;
    }

    if (DebugView == 1)
    {
        // The chart is drawn in warped space, so the bent line is the thing you are looking at. The line and the gap
        // are synthetic colors, so they are encoded like any other: as raw codes the line's green is about 6 228
        // nits on an HDR10 buffer, a neon chart over a near-black frame.
        float2 gridCoord = warpedUV * float2(16.0 * ReShade::AspectRatio, 16.0);
        float2 lineDist  = abs(frac(gridCoord + 0.5) - 0.5);
        float  gridLine  = 1.0 - smoothstep(0.0, 0.035, min(lineDist.x, lineDist.y));
        float3 base      = inside ? color * 0.35 : HCColor_LinearToBuffer(float3(0.04, 0.04, 0.05));

        return float4(lerp(base, HCColor_LinearToBuffer(float3(0.15, 0.95, 0.45)), gridLine), 1.0);
    }

    return float4(color, 1.0);
}

// SV_Position is not read but must stay first: the input registers are assigned by declaration
// order, and a lone TEXCOORD0 binds to the unwritten position slot, so uv would read (0, 0).
float4 LensDistort_PS(float4 vpos : SV_Position, float2 uv : TEXCOORD0) : SV_Target
{
    // Nothing to do: hand the frame back untouched, with the warning on the same path as everywhere else. The manual
    // zoom trim is framing rather than bend, so it cannot take this exit - at Amount 0 it still has to zoom.
    if (Amount <= 0.0 && DebugView == 0 && ZoomTrim == 1.0)
        return HCWarn(tex2D(ReShade::BackBuffer, uv), uv);

    return HCWarn(LensDistortInner(uv), uv);
}

/*==============================================================================
    Technique
==============================================================================*/

technique HC_LensDistortion <
    ui_label = "HC Lens Distortion";
    ui_tooltip = "Barrel, pincushion and mustache distortion, plus anamorphic stretch.\n\nAfter Depth of Field, Chromatic Aberration and Vignette, and before HC Digital Sensor.";
>
{
    pass LensDistort { VertexShader = PostProcessVS; PixelShader = LensDistort_PS; }
}
