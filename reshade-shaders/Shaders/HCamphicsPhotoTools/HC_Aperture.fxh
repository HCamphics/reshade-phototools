/*==============================================================================

    HC Aperture - the pupil shape, shared by the bloom bake and the depth-of-field gather.

    Repo:    https://github.com/HCamphics/reshade-phototools
    License: CC BY-NC 4.0 - see LICENSE in the repository root.

    Both effects ask the same question: given a point on the pupil, how much light gets through? The
    bloom bakes the answer into a PSF; the depth of field evaluates it per tap, per pixel, which lets
    it rotate the cat's-eye clip with the pixel's field angle - something a single baked kernel cannot
    do. Keeping one function means the two effects cannot drift apart.

    ApertureMask() in the bloom is now a thin wrapper; do not re-implement the shape there.

==============================================================================*/

#ifndef HC_APERTURE_INCLUDED
#define HC_APERTURE_INCLUDED

#include "ReShade.fxh"

// Self-contained: the depth-of-field effect includes this without the bloom around it.
static const float HC_TAU = 6.28318530718;

uniform int ApertureSides <
    ui_type = "drag"; ui_min = 3; ui_max = 32; ui_step = 1;
    ui_category = "Aperture";
    ui_label = "Sides";
    ui_tooltip = "Blade count. Fewer sides with 0 curvature give sharp corners and stronger spikes; 32 with curvature 1 is a circle.";
> = 6;

uniform float ApertureBladeCurvature <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Aperture";
    ui_label = "Blade Curvature";
    ui_tooltip = "0 = straight blades with sharp polygon corners, 1 = fully curved and round.";
> = 0.0;

uniform float ApertureSoftness <
    ui_type = "drag"; ui_min = 0.002; ui_max = 0.9; ui_step = 0.002;
    ui_category = "Aperture";
    ui_label = "Edge Softness";
    ui_tooltip = "Softness of the aperture edge. Below about 0.03 the rays stop getting brighter and only the haze grows.";
> = 0.03;

uniform float ApertureRim <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Aperture";
    ui_label = "Soap Bubble Rim";
    ui_tooltip = "Soap-bubble bokeh: weights the pupil toward its edge, giving a bright rim around a softer interior. 0 = flat disc.";
> = 0.0;

uniform float ApertureCenter <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Aperture";
    ui_label = "Pupil Center";
    ui_tooltip = "Hot-center bokeh: weights the pupil toward its middle, fading outward. 0 = flat disc.";
> = 0.0;

uniform float ApertureRing <
    ui_type = "drag"; ui_min = 0.0; ui_max = 0.95; ui_step = 0.01;
    ui_category = "Aperture";
    ui_label = "Ring";
    ui_tooltip = "Removes the aperture center, giving the donut bokeh of a catadioptric lens.";
> = 0.0;

uniform float ApertureSize <
    ui_type = "drag"; ui_min = 0.005; ui_max = 0.6; ui_step = 0.001;
    ui_category = "Aperture";
    ui_label = "Size";
    ui_tooltip = "Pupil size on the grid. Smaller means a wider glow, like stopping down; below 0.2 it aliases. 0.35-0.5 is clean.";
> = 0.35;

void ApertureParams(out float sides, out float curvature)
{
    sides = clamp((float)ApertureSides, 3.0, 32.0);
    curvature = ApertureBladeCurvature;
}

// How much of the pupil the barrel clips at a screen point, and which way it faces: the amount ramps from
// `start` of the way to the corner, so the center stays round and the corners bite hardest. The angle is in
// DEGREES because PupilShape converts with radians() - radians here would convert twice and pin the clip to
// one direction. Both callers share this, which keeps the stop where corners stop clipping equal to the stop
// where the bokeh discs go round.
float2 CatEyeAtField(float2 uv, float amount, float start)
{
    float2 field  = (uv - 0.5) * float2(ReShade::AspectRatio, 1.0);
    float2 corner = float2(ReShade::AspectRatio, 1.0) * 0.5;
    float  fr     = saturate(length(field) / length(corner));

    float s = min(start, 0.89);
    // pow(s, 1.5) written as s * sqrt(s): a log2/exp2 pair becomes a sqrt, and sopt measured it as
    // marginally closer to exact than the pow (1.19e-07 against 4.11e-07).
    float edgeT = saturate((fr - s) / (1.0 - s));
    float amt   = saturate(amount) * edgeT * sqrt(edgeT);

    return float2(amt, degrees(atan2(field.y, field.x)));
}

float PupilShape(float2 d, float catEye, float catEyeAngle, float pixSoft)
{
    float sides, curvature;
    ApertureParams(sides, curvature);

    float sector = HC_TAU / sides;

    float radius = length(d) * 2.0 / max(ApertureSize, 1e-4);
    float th = atan2(d.y, d.x);

    float a = th - sector * floor(th / sector) - 0.5 * sector;

    float aa = a * (1.0 - 0.995 * saturate(curvature));
    float edge = cos(0.5 * sector) / max(cos(aa), 1e-3);

    float rn = radius / max(edge, 1e-4);

    float soft = clamp(max(ApertureSoftness, pixSoft), 0.002, 0.9);
    float mask = 1.0 - smoothstep(1.0 - soft, 1.0 + 0.5 * soft, rn);

    float ring = saturate(ApertureRing);
    if (ring > 0.001)
        mask *= smoothstep(ring * 0.85, ring + 1e-4, rn);

    // Apodization: a narrow bright band at the pupil edge (soap-bubble rim) and a broad center glow, fitted
    // to six measured lens kernels at 5.8% mean profile error. Applied to the mask, so it composes with
    // blades, ring, cat's eye and dispersion for free; both at zero leaves the disc flat and the shader inert.
    float rim = saturate(ApertureRim);
    float cen = saturate(ApertureCenter);
    if (rim > 0.0 || cen > 0.0)
    {
        float band = exp(-(1.0 - rn) * (1.0 - rn) * 100.0);   // exp(-((1-rn)/0.10)^2)
        float hot  = exp(-rn * rn * 3.3058);                  // exp(-(rn/0.55)^2)
        mask *= max(1.0 + 1.8 * rim * band - cen * (1.0 - hot), 0.02);
    }

    // Mechanical vignetting: the barrel rims project onto the pupil, so what survives is the overlap of two
    // offset circles - a vesica, not a disc. Traced patents agree: a Helios 44-2 is 61% round in the corner at
    // f/2 and 95% at f/4, because stopping down pulls the iris inside the rims.
    catEye = saturate(catEye);
    if (catEye > 0.0)
    {
        // Offset in pupil radii, from the traced corners: 0.62 is a Helios 44-2 at f/2, 0.85 a Canon RF
        // 85/1.2. The bite falls with pupil area, so stopping down removes it; the clamp keeps the strongest
        // setting short of a sliver.
        float ap  = ApertureSize / 0.35;
        float u   = min(0.85 * catEye * ap * ap, 0.90);
        float ang = radians(catEyeAngle);
        float2 q  = d * (2.0 / max(ApertureSize, 1e-4)) - float2(cos(ang), sin(ang)) * u;
        // Softer than the blade edge, as the rim is defocused - but only the lens's own softness is amplified
        // by three. A per-tap footprint in that product eats the crescent into a blob.
        float rimSoft = clamp(max(3.0 * ApertureSoftness, pixSoft), 0.02, 0.35);
        mask *= 1.0 - smoothstep(1.0 - rimSoft, 1.0 + 0.5 * rimSoft, length(q));
    }

    return max(mask, 0.0);
}

#endif // HC_APERTURE_INCLUDED
