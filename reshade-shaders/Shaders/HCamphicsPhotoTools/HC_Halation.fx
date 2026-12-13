/*==============================================================================

    HC Halation - light that came back.

    Repo:    https://github.com/HCamphics/reshade-phototools
    License: CC BY-NC 4.0 - see LICENSE in the repository root.

    Halation is not bloom. Bloom is light scattered on its way *in*; halation is light that passed through the
    emulsion or the sensor stack, reflected off the backing, and exposed the image again from behind. Two
    consequences follow, and both are modelled here:

      It is wide and soft. The reflected path is long and unfocused, so the halo is much broader than the glow
      around the same highlight - a quarter-frame blur, not the PSF of the lens.

      It is coloured. A film base passes red and absorbs blue, and an IR-cut filter on a digital body behaves the
      same way, so the halo comes back red-orange regardless of the source colour. That is why a sunset halo and
      a streetlight halo are both warm.

    Pipeline, 4 passes
        HaloBright   quarter  threshold the scene in linear light, soft knee
        HaloBlurH    quarter  horizontal gaussian
        HaloBlurV    quarter  vertical gaussian, into the other buffer
        HaloMix      full     add the halo, tinted, in linear light

    Needs no depth, no history and no other effect. Place it after anything that creates highlights.

==============================================================================*/

#include "ReShade.fxh"
#include "ReShadeUI.fxh"
#include "HC_Camera.fxh"
#include "HC_Color.fxh"

#define HALO_DIV 4
#define HALO_W ((BUFFER_WIDTH  + HALO_DIV - 1) / HALO_DIV)
#define HALO_H ((BUFFER_HEIGHT + HALO_DIV - 1) / HALO_DIV)
#define RCP_HALO_W (1.0 / (float)HALO_W)
#define RCP_HALO_H (1.0 / (float)HALO_H)

/*==============================================================================
    UI uniforms
==============================================================================*/

uniform float Amount <
    ui_type = "drag"; ui_min = 0.0; ui_max = 3.0; ui_step = 0.01;
    ui_category = "Halation";
    ui_label = "Amount";
    ui_tooltip = "How strong the red glow is: light from a bright edge bouncing back off the medium behind it. A film stock has it and a digital sensor has almost none, so this is a film look.";
> = 0.15;

uniform float Threshold <
    ui_type = "drag"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01;
    ui_category = "Halation";
    ui_label = "Threshold";
    ui_tooltip = "Brightness a pixel needs before it glows. The glow reaches full strength at twice this, so keep it under 0.5 or nothing glows.";
> = 0.35;

uniform float Radius <
    ui_type = "drag"; ui_min = 0.1; ui_max = 4.0; ui_step = 0.01;
    ui_category = "Halation";
    ui_label = "Radius";
    ui_tooltip = "How far the glow spreads. Real halation is much wider than bloom.";
> = 1.0;

uniform float3 HaloTint <
    ui_type = "color";
    ui_category = "Halation";
    ui_label = "Tint";
    ui_tooltip = "Artistic. Color of the glow. Red-orange is what film and its IR filter give.";
> = float3(1.0, 0.32, 0.16);

uniform int DebugView <
    ui_type = "combo";
    ui_items = "Final\0Halation Only\0Bright Pass\0";
    ui_category = "Debug";
    ui_category_closed = true;
    ui_label = "Debug View";
    ui_tooltip = "Halation Only shows the glow on black; Bright Pass shows what was picked out to make it.";
> = 0;

// Declared last so the Debug section sits at the bottom of the panel, not the top.
#include "HC_Debug.fxh"

/*==============================================================================
    Resources
==============================================================================*/

texture TexHaloA { Width = HALO_W; Height = HALO_H; Format = RGBA16F; };
texture TexHaloB { Width = HALO_W; Height = HALO_H; Format = RGBA16F; };

sampler sHaloA { Texture = TexHaloA; AddressU = CLAMP; AddressV = CLAMP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };
sampler sHaloB { Texture = TexHaloB; AddressU = CLAMP; AddressV = CLAMP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };

storage2D stHaloA { Texture = TexHaloA; };
storage2D stHaloB { Texture = TexHaloB; };

/*==============================================================================
    Helpers
==============================================================================*/

static const float3 LUMA = float3(0.2126, 0.7152, 0.0722);

// Nine taps, gaussian weights, spacing scaled by Radius. Separable, so the halo costs two passes rather than 81.
#define HALO_TAPS 9

float HaloWeight(float i, float sigma)
{
    return exp(-(i * i) / (2.0 * sigma * sigma));
}

/*==============================================================================
    Pass 1 - what is bright enough to reflect
==============================================================================*/

[shader("compute")]
void HaloBrightCS(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x >= HALO_W || tid.y >= HALO_H)
        return;

    float2 uv = (float2(tid.xy) + 0.5) * float2(RCP_HALO_W, RCP_HALO_H);

    // Four taps of the full-resolution frame: the halo is a low-frequency thing, so there is nothing to lose.
    float2 t = float2(BUFFER_RCP_WIDTH, BUFFER_RCP_HEIGHT) * 2.0;
    // The buffer transfer, not the sRGB curve: on an HDR10 or scRGB frame the raw pair reads a PQ or linear signal
    // as sRGB codes and the threshold then fires on the wrong numbers entirely.
    float3 c = HCColor_BufferToLinear(tex2Dlod(ReShade::BackBuffer, float4(uv + float2(-0.5, -0.5) * t, 0, 0)).rgb)
             + HCColor_BufferToLinear(tex2Dlod(ReShade::BackBuffer, float4(uv + float2( 0.5, -0.5) * t, 0, 0)).rgb)
             + HCColor_BufferToLinear(tex2Dlod(ReShade::BackBuffer, float4(uv + float2(-0.5,  0.5) * t, 0, 0)).rgb)
             + HCColor_BufferToLinear(tex2Dlod(ReShade::BackBuffer, float4(uv + float2( 0.5,  0.5) * t, 0, 0)).rgb);
    c *= 0.25;

    // Soft knee above the threshold, so a highlight does not switch the halo on at an edge: the weight reaches 1 at
    // twice the threshold and ramps from zero at it.
    float l = dot(c, LUMA);
    float w = saturate((l - Threshold) / max(Threshold, 1e-3));

    tex2Dstore(stHaloA, int2(tid.xy), float4(c * w, 1.0));
}

/*==============================================================================
    Pass 2 and 3 - the separable blur
==============================================================================*/

[shader("compute")]
void HaloBlurHCS(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x >= HALO_W || tid.y >= HALO_H)
        return;

    float2 uv = (float2(tid.xy) + 0.5) * float2(RCP_HALO_W, RCP_HALO_H);
    // The weights are a Gaussian over tap *index*, so sigma belongs in index units and only the spacing scales with
    // Radius. Scaling both collapsed the halo to its centre tap at Radius 0.2 and flattened it into a box at 4.0.
    float  sigma = 1.6;
    float  sum = 0.0;
    float3 acc = 0.0;

    [unroll]
    for (int i = 0; i < HALO_TAPS; ++i)
    {
        float k = (float)(i - HALO_TAPS / 2);
        float w = HaloWeight(k, sigma);

        acc += tex2Dlod(sHaloA, float4(uv + float2(k * RCP_HALO_W * max(Radius, 0.1), 0.0), 0.0, 0.0)).rgb * w;
        sum += w;
    }

    tex2Dstore(stHaloB, int2(tid.xy), float4(acc / max(sum, 1e-5), 1.0));
}

[shader("compute")]
void HaloBlurVCS(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x >= HALO_W || tid.y >= HALO_H)
        return;

    float2 uv = (float2(tid.xy) + 0.5) * float2(RCP_HALO_W, RCP_HALO_H);
    // Same weights and reasoning as the horizontal pass: sigma is in tap indices, Radius scales the spacing.
    float  sigma = 1.6;
    float  sum = 0.0;
    float3 acc = 0.0;

    [unroll]
    for (int i = 0; i < HALO_TAPS; ++i)
    {
        float k = (float)(i - HALO_TAPS / 2);
        float w = HaloWeight(k, sigma);

        acc += tex2Dlod(sHaloB, float4(uv + float2(0.0, k * RCP_HALO_H * max(Radius, 0.1)), 0.0, 0.0)).rgb * w;
        sum += w;
    }

    tex2Dstore(stHaloA, int2(tid.xy), float4(acc / max(sum, 1e-5), 1.0));
}

/*==============================================================================
    Pass 4 - composite, in linear light
==============================================================================*/

float4 HaloCompositeInner(float4 vpos : SV_Position, float2 uv : TEXCOORD0) : SV_Target
{
    float3 scene = HCColor_BufferToLinear(tex2D(ReShade::BackBuffer, uv).rgb);
    float3 tight = tex2Dlod(sHaloA, float4(uv, 0.0, 0.0)).rgb;

    // Two lobes, because a stock that strikes the film base throws a tight rim and a wide spill from the pressure
    // plate, and one Gaussian cannot be both. Four taps of the resolved halo cost less than a second blur pair;
    // Vision3 500T keeps its carbon backing and shows the tight one alone.
    float2 wuv = float2(RCP_HALO_W, RCP_HALO_H) * Radius * 3.2;
    float3 spill = (tex2Dlod(sHaloA, float4(uv + float2(wuv.x, 0.0), 0.0, 0.0)).rgb
                  + tex2Dlod(sHaloA, float4(uv - float2(wuv.x, 0.0), 0.0, 0.0)).rgb
                  + tex2Dlod(sHaloA, float4(uv + float2(0.0, wuv.y), 0.0, 0.0)).rgb
                  + tex2Dlod(sHaloA, float4(uv - float2(0.0, wuv.y), 0.0, 0.0)).rgb) * 0.25;

    float3 halo = tight + spill * 0.28;

    if (DebugView == 1)
        return float4(HCColor_LinearToBuffer(halo * Amount), 1.0);

    if (DebugView == 2)
        return float4(HCColor_LinearToBuffer(halo), 1.0);

    // Additive, because it is light that arrived at the sensor a second time. The tint is applied here rather
    // than to the blur so the threshold stays a luminance decision.
    // A diffusion filter in front of the lens already scatters a wide veil; leaving halation at full strength
    // on top of it reads as a second fog. The red core stays - halation happens at the emulsion, behind
    // everything in front of the glass - so only the broad tail backs off.
    const float glassTail = lerp(1.0, 0.40, saturate(HCFilterVeil() * 2.0));

    scene += halo * HaloTint * Amount * glassTail;

    return float4(HCColor_LinearToBuffer(max(scene, 0.0)), 1.0);
}

float4 HaloComposite_PS(float4 vpos : SV_Position, float2 uv : TEXCOORD0) : SV_Target
{
    // Amount 0 leaves the frame untouched, and the warning rides on the same path as every other effect.
    if (Amount <= 0.0)
        return HCWarn(tex2D(ReShade::BackBuffer, uv), uv);

    return HCWarn(HaloCompositeInner(vpos, uv), uv);
}

/*==============================================================================
    Technique
==============================================================================*/

technique HC_Halation <
    ui_label = "HC Halation";
    ui_tooltip = "Warm red glow around highlights, from light bouncing inside the film.\n\nWider than a bloom and always warm. Needs no depth.";
>
{
    pass HaloBright { ComputeShader = HaloBrightCS<8, 8, 1>; DispatchSizeX = (HALO_W + 7) / 8; DispatchSizeY = (HALO_H + 7) / 8; DispatchSizeZ = 1; }
    pass HaloBlurH  { ComputeShader = HaloBlurHCS<8, 8, 1>; DispatchSizeX = (HALO_W + 7) / 8; DispatchSizeY = (HALO_H + 7) / 8; DispatchSizeZ = 1; }
    pass HaloBlurV  { ComputeShader = HaloBlurVCS<8, 8, 1>; DispatchSizeX = (HALO_W + 7) / 8; DispatchSizeY = (HALO_H + 7) / 8; DispatchSizeZ = 1; }
    pass HaloMix    { VertexShader = PostProcessVS; PixelShader = HaloComposite_PS; }
}
