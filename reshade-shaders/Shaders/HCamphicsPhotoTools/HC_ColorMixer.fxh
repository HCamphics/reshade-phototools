/*==============================================================================

    HC Color Mixer - the shared state bridge from HC Mastering to HC Scopes.

    HC Mastering owns the eight Color Mixer swatches. An effect cannot read another effect's uniforms, so
    Mastering publishes the swatches into a tiny shared texture and HC Scopes reads the same texture by name
    to draw the mixer targets on the vectorscope. The stamp keeps a stale Mastering target set from showing
    when Mastering is disabled; the defaults here mirror Mastering's own defaults.

    Repo:    https://github.com/HCamphics/reshade-phototools
    License: CC BY-NC 4.0 - see LICENSE in the repository root.

==============================================================================*/

#ifndef _HC_COLORMIXER_INCLUDED
#define _HC_COLORMIXER_INCLUDED

#define HC_COLOR_MIXER_COUNT       8
#define HC_COLOR_MIXER_STAMP_MASK  0xFFFFu

texture HC_ColorMixerState { Width = 8; Height = 1; Format = RGBA32F; };
sampler sHC_ColorMixerState
{
    Texture  = HC_ColorMixerState;
    AddressU = CLAMP;
    AddressV = CLAMP;
    MagFilter = POINT;
    MinFilter = POINT;
    MipFilter = POINT;
};

texture HC_ColorMixerStamp { Width = 1; Height = 1; Format = R32F; };
sampler sHC_ColorMixerStamp
{
    Texture  = HC_ColorMixerStamp;
    AddressU = CLAMP;
    AddressV = CLAMP;
    MagFilter = POINT;
    MinFilter = POINT;
    MipFilter = POINT;
};

float3 HCMixerDefaultTarget(int index)
{
    if (index == 0) return float3(0.75, 0.25, 0.25);
    if (index == 1) return float3(0.75, 0.50, 0.25);
    if (index == 2) return float3(0.75, 0.75, 0.25);
    if (index == 3) return float3(0.25, 0.75, 0.25);
    if (index == 4) return float3(0.25, 0.75, 0.75);
    if (index == 5) return float3(0.25, 0.25, 0.75);
    if (index == 6) return float3(0.50, 0.25, 0.75);
    return float3(0.75, 0.25, 0.75);
}

bool HC_ColorMixerLive(uint frame)
{
    uint stamp = (uint)tex2Dlod(sHC_ColorMixerStamp, float4(0.0, 0.0, 0.0, 0.0)).r;
    return ((frame - stamp) & HC_COLOR_MIXER_STAMP_MASK) <= 1u;
}

float3 HCMixerTarget(int index, uint frame)
{
    if (!HC_ColorMixerLive(frame))
        return HCMixerDefaultTarget(index);
    float2 uv = float2(((float)index + 0.5) / (float)HC_COLOR_MIXER_COUNT, 0.5);
    return tex2Dlod(sHC_ColorMixerState, float4(uv, 0.0, 0.0)).rgb;
}

#endif // _HC_COLORMIXER_INCLUDED
