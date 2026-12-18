/*==============================================================================

    HC Lens Coating - air-to-glass reflectance, veiling glare, and glass cast.

    Repo:    https://github.com/HCamphics/reshade-phototools
    License: CC BY-NC 4.0 - see LICENSE in the repository root.

    Every air-to-glass surface reflects a fraction of the light reaching it: about 4 % per surface uncoated,
    1.5 % on single-layer MgF2, and 0.2 % on a modern multi-coating. Six to ten elements turn that into a 35-55 %
    transmission loss, and two bounces send part of the reflected light back to the sensor as a broad, unfocused
    veil. That is why uncoated glass looks low-contrast rather than merely soft: the shadow floor is lifted by
    light that arrived twice, and it lifts further whenever a bright source sits in or near the frame.

    A coating's quarter-wave layer is tuned near 550 nm, so the light it reflects and loses carries the
    complement of its transmission: amber-magenta on single-coated vintage glass, faint green-cyan on a
    multi-coating. Older flint and lanthanum glass also absorbs slightly in the blue, which warms what it passes.

    Pipeline, 3 passes
        CoatingDownsample  64x64   linear scene binned with an oblique-incidence weight
        CoatingScatter     64x64   wide Lorentzian scatter across the frame
        CoatingComposite   full    glass cast, contrast loss, veiling lift, warning

    Needs no depth. Reads the focal length and aperture from HC Camera Link, so a wide-angle at f/1.4 hazes more
    than a telephoto at f/8 - steeper chief-ray angles reflect more, and stopping down trims the oblique marginal
    rays that bounce.

    Place it before HC_DigitalSensor: the lifted floor then runs through the read noise and the tone shoulder,
    which is what makes vintage glass look grainy in the shadows instead of washed out over them.

==============================================================================*/

#include "ReShade.fxh"
#include "ReShadeUI.fxh"
#include "HC_Camera.fxh"
#include "HC_Color.fxh"
#include "HC_Lens.fxh"
#include "HC_Protector.fxh"

#define COAT_GRID 64
#define RCP_COAT_GRID (1.0 / (float)COAT_GRID)

/*==============================================================================
    UI uniforms
==============================================================================*/

uniform int CoatingEra <
    ui_type = "combo";
    ui_items = "From Lens Preset\0Manual\0Uncoated\0Single-Coated MgF2\0Early Multi-Coated\0Modern Nano-Coated\0";
    ui_category = "Lens Coating";
    ui_label = "Coating Era";
    ui_tooltip = "Surface reflectance, reflection color and glass tint for an era of coating. From Lens Preset follows HC Camera Link; Manual uses the sliders below.";
> = 0;

uniform float Amount <
    ui_type = "drag"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01;
    ui_category = "Lens Coating";
    ui_label = "Amount";
    ui_tooltip = "Overall strength of the veiling glare and glass tint. 0 leaves the frame untouched.";
> = 1.0;

uniform float ThinFilm <
    ui_type = "slider"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Lens Coating";
    ui_label = "Thin Film";
    ui_tooltip = "Blends Airy MgF2 thin-film reflectance into the reflection tint: quarter-wave minimum at 550 nm on-axis, shifted amber at 45 deg air; 0 keeps the era tint.";
> = 0.0;

uniform float CoatingReflectance <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Coating - Manual";
    ui_category_closed = true;
    ui_label = "Internal Reflectance";
    ui_tooltip = "How much light scatters into the haze. High on uncoated glass, near zero on a modern coating.";
> = 0.25;

uniform float VeilSpread <
    ui_type = "drag"; ui_min = 0.2; ui_max = 2.5; ui_step = 0.01;
    ui_category = "Coating - Manual";
    ui_category_closed = true;
    ui_label = "Veil Spread";
    ui_tooltip = "Artistic. How broadly the internal reflections spread. Larger is more diffuse.";
> = 1.0;

uniform float3 ReflectionTint <
    ui_type = "color";
    ui_category = "Coating - Manual";
    ui_category_closed = true;
    ui_label = "Veil Reflection Tint";
    ui_tooltip = "Artistic. Color of light reflected twice inside the lens: amber-magenta for old coatings, green-cyan for modern.";
> = float3(1.0, 0.78, 0.86);

uniform float3 TransmissionTint <
    ui_type = "color";
    ui_category = "Coating - Manual";
    ui_category_closed = true;
    ui_label = "Glass Transmission Tint";
    ui_tooltip = "Artistic. Color the glass itself gives. Vintage glass leans warm, modern ED glass is neutral.";
> = float3(1.0, 0.985, 0.94);

uniform int DebugView <
    ui_type = "combo";
    ui_items = "Final\0Veil Only\0Contrast Loss\0";
    ui_category = "Debug";
    ui_category_closed = true;
    ui_label = "Debug View";
    ui_tooltip = "Veil Only shows the haze on black; Contrast Loss shows how much of each pixel it takes over.";
> = 0;

// Declared last so the Debug section sits at the bottom of the panel, not the top.
#include "HC_Debug.fxh"

/*==============================================================================
    Resources
==============================================================================*/

texture TexCoatField { Width = COAT_GRID; Height = COAT_GRID; Format = RGBA16F; };
texture TexCoatVeil  { Width = COAT_GRID; Height = COAT_GRID; Format = RGBA16F; };

sampler sCoatField { Texture = TexCoatField; AddressU = CLAMP; AddressV = CLAMP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };
sampler sCoatVeil  { Texture = TexCoatVeil;  AddressU = CLAMP; AddressV = CLAMP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };

storage2D stCoatField { Texture = TexCoatField; };
storage2D stCoatVeil  { Texture = TexCoatVeil; };

/*==============================================================================
    Helpers
==============================================================================*/

static const float3 LUMA = float3(0.2126, 0.7152, 0.0722);

// Single-layer MgF2 on crown, quarter-wave at 550 nm: d = 550 / (4 * 1.38) = 99.64 nm.
#define COAT_FILM_NF 1.38
#define COAT_FILM_NG 1.52
#define COAT_FILM_D_NM (550.0 / (4.0 * COAT_FILM_NF))
static const float3 COAT_FILM_LAMBDA_NM = float3(630.0, 532.0, 465.0);

struct CoatingParams
{
    float  veil;
    float  spread;
    float3 reflTint;
    float3 transTint;
};

// CoatingEra: 0 = from the lens preset, 1 = manual, 2..5 = a named era. The default is 0, because the era the link
// publishes is the one thing the lens preset exists to carry, and a lens row with no coating opinion (Manual) or no
// link at all falls back to modern - the near-inert end, so a missing link cannot wash the frame out.
int CoatingEraResolved()
{
    if (CoatingEra != 0)
        return CoatingEra - 1;

    int e = (HCCam_Linked() && HCCam_Mode() == HC_CAM_MODE_PRESET) ? (int)HCCam_CoatingEra() : 0;

    return (e >= 1) ? e : 4;
}

// Field angle in air for this pixel: r / f, so the oblique coating shift follows the frame position and lens.
float CoatingFieldAngle(float2 uv)
{
    float focal = max(HCCam_FocalMm(), 12.0);
    return atan(length(FieldMm(uv)) / focal);
}

// Unpolarized Airy reflectance of the single film, normalized to its brightest channel: the era table owns
// the veil magnitude, so the slider only moves the reflection hue as the field angle shifts the interference.
float3 CoatingFilmTint(float thetaAir)
{
    float s0 = sin(thetaAir);
    float c0 = max(cos(thetaAir), 1e-4);
    float s1 = s0 / COAT_FILM_NF;
    float s2 = s0 / COAT_FILM_NG;
    float c1 = sqrt(max(1.0 - s1 * s1, 1e-6));
    float c2 = sqrt(max(1.0 - s2 * s2, 1e-6));

    // Fresnel amplitude coefficients for s and p; their squares average to the unpolarized reflection.
    float r01s = (c0 - COAT_FILM_NF * c1) / max(c0 + COAT_FILM_NF * c1, 1e-5);
    float r12s = (COAT_FILM_NF * c1 - COAT_FILM_NG * c2) / max(COAT_FILM_NF * c1 + COAT_FILM_NG * c2, 1e-5);
    float r01p = (COAT_FILM_NF * c0 - c1) / max(COAT_FILM_NF * c0 + c1, 1e-5);
    float r12p = (COAT_FILM_NG * c1 - COAT_FILM_NF * c2) / max(COAT_FILM_NG * c1 + COAT_FILM_NF * c2, 1e-5);

    // delta = 4*pi*n_f*d*cos(theta_film)/lambda; lambda in nm and d in nm keep it dimensionless.
    float3 cosDelta = cos((4.0 * 3.14159265 * COAT_FILM_NF * COAT_FILM_D_NM * c1) / COAT_FILM_LAMBDA_NM);
    float3 rs = (r01s * r01s + r12s * r12s + 2.0 * r01s * r12s * cosDelta)
              / max(1.0 + r01s * r01s * r12s * r12s + 2.0 * r01s * r12s * cosDelta, 1e-6);
    float3 rp = (r01p * r01p + r12p * r12p + 2.0 * r01p * r12p * cosDelta)
              / max(1.0 + r01p * r01p * r12p * r12p + 2.0 * r01p * r12p * cosDelta, 1e-6);
    float3 R = 0.5 * (rs + rp);

    return R / max(max(R.r, max(R.g, R.b)), 1e-5);
}

CoatingParams GetCoatingParams()
{
    CoatingParams p;
    int era = CoatingEraResolved();

    if (era == 1)          // uncoated: ~4 % per surface, 6-10 surfaces
    {
        p.veil      = 0.55;
        p.spread    = 1.45;
        p.reflTint  = float3(1.00, 0.93, 0.82);
        p.transTint = float3(1.00, 0.97, 0.90);
    }
    else if (era == 2)     // single-layer MgF2: amber-magenta reflected
    {
        p.veil      = 0.26;
        p.spread    = 1.10;
        p.reflTint  = float3(1.00, 0.76, 0.88);
        p.transTint = float3(1.00, 0.985, 0.935);
    }
    else if (era == 3)     // early multi-coating: SMC / SSC era
    {
        p.veil      = 0.10;
        p.spread    = 0.85;
        p.reflTint  = float3(0.78, 1.00, 0.88);
        p.transTint = float3(1.00, 0.995, 0.975);
    }
    else if (era == 4)     // modern nano-coating: ~0.2 % per surface
    {
        p.veil      = 0.025;
        p.spread    = 0.65;
        p.reflTint  = float3(0.82, 0.96, 1.00);
        p.transTint = float3(1.00, 1.00, 1.00);
    }
    else                          // Manual
    {
        p.veil      = CoatingReflectance;
        p.spread    = VeilSpread;
        p.reflTint  = ReflectionTint;
        p.transTint = TransmissionTint;
    }

    // Fresnel reflectance rises with the chief-ray angle, so a wide lens puts more light into the barrel than a
    // long one, and stopping down removes the oblique marginal rays that do the bouncing.
    float focalScale    = clamp(50.0 / max(HCCam_FocalMm(), 12.0), 0.65, 1.75);
    float apertureScale = clamp(2.8 / max(HCCam_FNumber(), 1.0), 0.45, 1.35);
    p.veil *= focalScale * lerp(1.0, apertureScale, 0.5);

    return p;
}

/*==============================================================================
    Pass 1 - the scene, binned into a 64x64 grid of frame energy
==============================================================================*/

[shader("compute")]
void CoatingDownsampleCS(uint3 tid : SV_DispatchThreadID)
{
    if (Amount <= 0.0 || tid.x >= COAT_GRID || tid.y >= COAT_GRID)
        return;

    float2 uv  = (float2(tid.xy) + 0.5) * RCP_COAT_GRID;
    float2 sub = float2(0.25, 0.25) * RCP_COAT_GRID;

    // Four stratified taps per cell, so a small specular is less likely to fall between samples.
    // The buffer transfer, not the sRGB curve: an HDR10 or scRGB frame is PQ or already linear, and reading it as
    // sRGB codes puts the veil's luma on the wrong scale.
    float3 c = HCColor_BufferToLinear(tex2Dlod(ReShade::BackBuffer, float4(uv + float2(-sub.x, -sub.y), 0.0, 0.0)).rgb)
             + HCColor_BufferToLinear(tex2Dlod(ReShade::BackBuffer, float4(uv + float2( sub.x, -sub.y), 0.0, 0.0)).rgb)
             + HCColor_BufferToLinear(tex2Dlod(ReShade::BackBuffer, float4(uv + float2(-sub.x,  sub.y), 0.0, 0.0)).rgb)
             + HCColor_BufferToLinear(tex2Dlod(ReShade::BackBuffer, float4(uv + float2( sub.x,  sub.y), 0.0, 0.0)).rgb);
    c *= 0.25;

    // Oblique rays near the frame edge meet the curved front element at a steeper angle and reflect more of
    // themselves into the barrel, so the edges feed the veil harder than the center.
    float2 centered = (uv - 0.5) * 2.0;
    float  oblique  = 1.0 + 0.45 * dot(centered, centered);

    tex2Dstore(stCoatField, int2(tid.xy), float4(c * oblique, 1.0));
}

/*==============================================================================
    Pass 2 - the wide internal scatter

    A heavy-tailed Lorentzian, because internally reflected light is unfocused: what a multi-bounce path produces
    is a broad skirt, not a disc of a fixed size. [loop] on both loops matters - their bounds are compile-time
    constants, so without it the compiler unrolls 1024 texture fetches per cell.
==============================================================================*/

[shader("compute")]
void CoatingScatterCS(uint3 tid : SV_DispatchThreadID)
{
    if (Amount <= 0.0 || tid.x >= COAT_GRID || tid.y >= COAT_GRID)
        return;

    CoatingParams cp = GetCoatingParams();
    float2 uv = (float2(tid.xy) + 0.5) * RCP_COAT_GRID;

    float  invSpread2 = 1.0 / max(cp.spread * cp.spread * 0.35, 0.02);
    float3 acc  = 0.0;
    float  wsum = 0.0;

    [loop]
    for (int y = 0; y < COAT_GRID; y += 2)
    {
        float sy = ((float)y + 0.5) * RCP_COAT_GRID;
        float dy = uv.y - sy;

        [loop]
        for (int x = 0; x < COAT_GRID; x += 2)
        {
            float sx = ((float)x + 0.5) * RCP_COAT_GRID;
            float dx = (uv.x - sx) * ReShade::AspectRatio;   // circular in screen space, not in UV space

            float r2 = dx * dx + dy * dy;
            float w  = 1.0 / (1.0 + r2 * invSpread2 * 18.0);

            acc  += tex2Dlod(sCoatField, float4(sx, sy, 0.0, 0.0)).rgb * w;
            wsum += w;
        }
    }

    float3 veil = (acc / max(wsum, 1e-5)) * cp.veil * 0.14;

    tex2Dstore(stCoatVeil, int2(tid.xy), float4(veil, 1.0));
}


/*==============================================================================
    Pass 3 - composite, in linear light
==============================================================================*/

float4 CoatingCompositeInner(float2 uv : TEXCOORD0)
{
    float3 scene = HCColor_BufferToLinear(tex2D(ReShade::BackBuffer, uv).rgb);

    CoatingParams cp = GetCoatingParams();
    if (ThinFilm > 0.0)
        cp.reflTint = lerp(cp.reflTint, CoatingFilmTint(CoatingFieldAngle(uv)), saturate(ThinFilm));
    // A filter on the front is another surface scattering light, so the coating's own veil backs off rather
    // than stacking on top of it.
    const float glassStack = lerp(1.0, 0.60, saturate(HCFilterVeil() * 2.0));

    float3 veil = tex2Dlod(sCoatVeil, float4(uv, 0.0, 0.0)).rgb * cp.reflTint * Amount * glassStack;

    if (DebugView == 1)
        return float4(HCColor_LinearToBuffer(veil), 1.0);

    if (DebugView == 2)
    {
        // How much of this pixel's light the veil now owns. It is a shadow diagnostic: a flat gray frame is a
        // coating that has taken over, and a clean zero in the shadows is what a modern coating should show.
        // The ratio is a linear share of white, so it goes out through the buffer transfer like the veil view
        // above: written raw, an HDR10 buffer would read it as an ST.2084 code and a small veil would go black.
        float sl = max(dot(scene, LUMA), 1e-4);
        float vl = dot(veil, LUMA);

        return float4(HCColor_LinearToBuffer(saturate(vl / (sl + vl)).xxx), 1.0);
    }

    // The glass cast is a transmission, so it multiplies. The veil is light that arrived a second time, so it
    // adds, and the direct path loses a share of the same reflectance, so both scale with the coating.
    float3 trans = lerp(float3(1.0, 1.0, 1.0), cp.transTint, saturate(Amount));
    float  atten = 1.0 - saturate(cp.veil * 0.08 * Amount);

    // Uncoated protector slab: its transmission loss is separate from the coating's internal
    // reflectance and veil. The shared Camera Link protector values drive both this loss and the
    // flat ghost in HC Lens Flare; it is not fed into cp.veil or the scatter pass.
    float slabT = lerp(1.0, HCProt_SlabT(HCCam_GlassIndex()), saturate(HCCam_Protector()));
    float3 outLinear = scene * trans * atten * slabT + veil;

    return float4(HCColor_LinearToBuffer(max(outLinear, 0.0)), 1.0);
}

// SV_Position is not read but must stay first: the input registers are assigned by declaration
// order, and a lone TEXCOORD0 binds to the unwritten position slot, so uv would read (0, 0).
float4 CoatingComposite_PS(float4 vpos : SV_Position, float2 uv : TEXCOORD0) : SV_Target
{
    // Amount 0 hands the frame back untouched, and the warning rides on the same path as every other effect.
    if (Amount <= 0.0)
        return HCWarn(tex2D(ReShade::BackBuffer, uv), uv);

    return HCWarn(CoatingCompositeInner(uv), uv);
}

/*==============================================================================
    Technique
==============================================================================*/

technique HC_LensCoating <
    ui_label = "HC Lens Coating";
    ui_tooltip = "Haze and color cast from the lens coatings, when they are uncoated, single-coated or modern multi-coated.\n\nPlace it before HC Digital Sensor.";
>
{
    pass CoatingDownsample { ComputeShader = CoatingDownsampleCS<8, 8, 1>; DispatchSizeX = (COAT_GRID + 7) / 8; DispatchSizeY = (COAT_GRID + 7) / 8; DispatchSizeZ = 1; }
    pass CoatingScatter    { ComputeShader = CoatingScatterCS<8, 8, 1>;    DispatchSizeX = (COAT_GRID + 7) / 8; DispatchSizeY = (COAT_GRID + 7) / 8; DispatchSizeZ = 1; }
    pass CoatingComposite  { VertexShader = PostProcessVS; PixelShader = CoatingComposite_PS; }
}
