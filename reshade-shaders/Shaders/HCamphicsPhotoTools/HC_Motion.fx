/*==============================================================================

    HC Motion - the one-frame motion field for HC Shutter.

    Repo:    https://github.com/HCamphics/reshade-phototools
    License: CC BY-NC 4.0 - see LICENSE in the repository root.

    HC Shutter's motion blur and rolling-shutter skew need a per-pixel one-frame motion
    field. Estimating it is real work (a five-level block matcher, a depth/geometry-gated subpixel
    Sophia solver, a confidence-weighted filter, one quarter-resolution luma/flow history texture and
    log2-depth luma pyramids), so it lives in its own
    technique instead of inside the shutter. Like Launchpad, this effect publishes the
    field into shared textures declared in HC_Motion.fxh, and every consumer reads them:

        HC_MotionFlow    quarter-res RGBA16F: flow.xy, confidence, quarter luma (internal field)
        HC_MotionFlowFull full-res RGBA16F: flow.xy, confidence, full-res linear depth (published)
        HC_MotionStamp   1x1 RG32F 36-bit frame stamp (X = frame low 20 bits + 1, Y = frame >> 20);
                        a consumer treats a stale stamp as zero flow

    Enable this effect ABOVE HC Shutter. The technique is disabled on load; with it off
    (or listed after HC Shutter) HC Shutter's motion composite sees zero flow and still
    applies flicker and EFCS shading. The estimate itself is in HC_MotionEstimate.fxh.

    Pipeline, 17 compute passes + 1 full-res upsample pass (+ the debug composite when HC_MOTION_DEBUG=1)
        MotionPrep     1/4    current luma + log2 linearized depth from the backbuffer
        MotionDownL1..4 1/8..1/64 current + previous luma downsampling (8-tap AA) + log2-depth downsample
        MotionCensusL1..4     luma and log-depth ternary Census descriptors (R32U) per level
        MotionMeanL4   1x1    frame-wide L4 mean luma vs the previous frame (scene-cut flag)
        MotionCoarse   1/64   7x7 exhaustive Census search + depth relief/occlusion + temporal seed
        MotionRefineL3 1/32   candidate tournament + checkerboard propagation + error-guided filter
        MotionRefineL2 1/16   candidate tournament + checkerboard propagation + error-guided filter
        MotionRefineL1 1/8    candidate tournament + checkerboard propagation + error-guided filter
        MotionRefineL0 1/4    ZMSAD tournament + propagation + error filter + anchor + Sophia solver
        MotionFilter   1/4    confidence-weighted 3x3 vector median and confidence
        MotionCommit   1/4    persist luma/flow/confidence, previous depth, mean luma and the shared stamp
        MotionUpsample 1/1    depth/normal-guided full-res upsample target (HC_MotionFlowFull)

    Debug views are compiled out unless HC_MOTION_DEBUG=1 is defined (the vendor packs'
    LAUNCHPAD_DEBUG_OUTPUT / DEBUG_KERNEL pattern), so the estimator and benchmarks pay
    nothing for them. When compiled in, a Debug View combo belongs to this effect instead
    of HC Shutter; the debug composite runs last and passes the frame through when Off.

==============================================================================*/

#ifndef HC_NO_LINK_WARNING
#define HC_NO_LINK_WARNING
#endif

#include "ReShade.fxh"
#include "ReShadeUI.fxh"
#include "HC_Camera.fxh"
#include "HC_Color.fxh"
#include "HC_Motion.fxh"
#include "HC_MotionEstimate.fxh"

/*==============================================================================
    UI uniforms
==============================================================================*/

#if HC_MOTION_DEBUG
uniform int DebugView <
    ui_type = "combo";
    ui_items = "Off\0Motion Vectors\0Flow Field\0Motion Confidence\0Warp Check\0Motion Split\0Coarse Field\0";
    ui_category = "Debug";
    ui_category_closed = true;
    ui_label = "Debug View";
    ui_tooltip = "Shows the motion estimate: an arrow grid, flow color field, confidence heat, backward-warp check, a 2x2 split or the coarse 1/64 field. Needs HC_MOTION_DEBUG=1.";
> = 0;
#endif

/*==============================================================================
    Compute entry points
==============================================================================*/

[shader("compute")]
void MotionPrepCS(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x >= HMOTION_W0 || tid.y >= HMOTION_H0)
        return;

    HCMotionPrepare(int2(tid.xy));
}

[shader("compute")]
void MotionDownL1CS(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x >= HMOTION_W1 || tid.y >= HMOTION_H1)
        return;

    HCMotionDownL1(int2(tid.xy));
}

[shader("compute")]
void MotionDownL2CS(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x >= HMOTION_W2 || tid.y >= HMOTION_H2)
        return;

    HCMotionDownL2(int2(tid.xy));
}

[shader("compute")]
void MotionDownL3CS(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x >= HMOTION_W3 || tid.y >= HMOTION_H3)
        return;

    HCMotionDownL3(int2(tid.xy));
}

[shader("compute")]
void MotionDownL4CS(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x >= HMOTION_W4 || tid.y >= HMOTION_H4)
        return;

    HCMotionDownL4(int2(tid.xy));
}

[shader("compute")]
void MotionCensusL1CS(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x >= HMOTION_W1 || tid.y >= HMOTION_H1)
        return;

    HCMotionCensusL1(int2(tid.xy));
}

[shader("compute")]
void MotionCensusL2CS(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x >= HMOTION_W2 || tid.y >= HMOTION_H2)
        return;

    HCMotionCensusL2(int2(tid.xy));
}

[shader("compute")]
void MotionCensusL3CS(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x >= HMOTION_W3 || tid.y >= HMOTION_H3)
        return;

    HCMotionCensusL3(int2(tid.xy));
}

[shader("compute")]
void MotionCensusL4CS(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x >= HMOTION_W4 || tid.y >= HMOTION_H4)
        return;

    HCMotionCensusL4(int2(tid.xy));
}

[shader("compute")]
void MotionMeanL4CS(uint3 tid : SV_DispatchThreadID)
{
    HCMotionMeanL4(int2(tid.xy));
}

[shader("compute")]
void MotionCoarseCS(uint3 tid : SV_DispatchThreadID, uint3 gtid : SV_GroupThreadID)
{
    HCMotionCoarse(int2(tid.xy), gtid);
}

[shader("compute")]
void MotionRefineL3CS(uint3 tid : SV_DispatchThreadID, uint3 gtid : SV_GroupThreadID)
{
    const float2 flow = HCMotionRefineCensus(int2(tid.xy), gtid, sHMotionCensusCurrL3, sHMotionCensusPrevL3,
                                             sHMotionDepthCensusCurrL3, sHMotionDepthCensusPrevL3,
                                             sHMotionCurrL3, sHMotionPrevL3, sHMotionFlow4,
                                             float2((float)HMOTION_W3, (float)HMOTION_H3),
                                             float2((float)HMOTION_W4, (float)HMOTION_H4));
    if (tid.x < HMOTION_W3 && tid.y < HMOTION_H3)
        tex2Dstore(stHMotionFlow3, int2(tid.xy), float4(flow, 0.0, 0.0));
}

[shader("compute")]
void MotionRefineL2CS(uint3 tid : SV_DispatchThreadID, uint3 gtid : SV_GroupThreadID)
{
    const float2 flow = HCMotionRefineCensus(int2(tid.xy), gtid, sHMotionCensusCurrL2, sHMotionCensusPrevL2,
                                             sHMotionDepthCensusCurrL2, sHMotionDepthCensusPrevL2,
                                             sHMotionCurrL2, sHMotionPrevL2, sHMotionFlow3,
                                             float2((float)HMOTION_W2, (float)HMOTION_H2),
                                             float2((float)HMOTION_W3, (float)HMOTION_H3));
    if (tid.x < HMOTION_W2 && tid.y < HMOTION_H2)
        tex2Dstore(stHMotionFlow2, int2(tid.xy), float4(flow, 0.0, 0.0));
}

[shader("compute")]
void MotionRefineL1CS(uint3 tid : SV_DispatchThreadID, uint3 gtid : SV_GroupThreadID)
{
    const float2 flow = HCMotionRefineCensus(int2(tid.xy), gtid, sHMotionCensusCurrL1, sHMotionCensusPrevL1,
                                             sHMotionDepthCensusCurrL1, sHMotionDepthCensusPrevL1,
                                             sHMotionCurrL1, sHMotionPrevL1, sHMotionFlow2,
                                             float2((float)HMOTION_W1, (float)HMOTION_H1),
                                             float2((float)HMOTION_W2, (float)HMOTION_H2));
    if (tid.x < HMOTION_W1 && tid.y < HMOTION_H1)
        tex2Dstore(stHMotionFlow1, int2(tid.xy), float4(flow, 0.0, 0.0));
}

[shader("compute")]
void MotionRefineL0CS(uint3 tid : SV_DispatchThreadID, uint3 gtid : SV_GroupThreadID)
{
    float uniq;
    float totalCost;
    const float2 flow = HCMotionRefineL0(int2(tid.xy), gtid, sHMotionCurrL0, sHMotionPrevL0,
                                         sHMotionDepthCurrL0, sHMotionDepthPrevL0, sHMotionFlow1,
                                         float2((float)HMOTION_W0, (float)HMOTION_H0),
                                         float2((float)HMOTION_W1, (float)HMOTION_H1), uniq, totalCost);
    if (tid.x < HMOTION_W0 && tid.y < HMOTION_H0)
        tex2Dstore(stHMotionFlow0Raw, int2(tid.xy), float4(flow, totalCost, uniq));
}

[shader("compute")]
void MotionFilterCS(uint3 tid : SV_DispatchThreadID, uint3 gtid : SV_GroupThreadID)
{
    HCMotionFilter(int2(tid.xy), gtid);
}

[shader("compute")]
void MotionCommitCS(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x >= HMOTION_W0 || tid.y >= HMOTION_H0)
        return;

    HCMotionCommit(int2(tid.xy));
}

// Full-res depth/normal-guided upsample pass target (shared as HC_MotionFlowFull).
float4 MotionUpsamplePS(float4 vpos : SV_Position, float2 uv : TEXCOORD0) : SV_Target
{
    return HCMotionUpsampleFlow(uv);
}

/*==============================================================================
    Debug composite (compiled in only with HC_MOTION_DEBUG=1)
==============================================================================*/

#if HC_MOTION_DEBUG
// SV_Position must stay first: ReShade assigns input registers by declaration order.
float4 HCMotionDebugPS(float4 vpos : SV_Position, float2 uv : TEXCOORD0) : SV_Target
{
    const float4 orig = tex2Dlod(sHMotionBack, float4(uv, 0.0, 0.0));

    if (DebugView == 0)
        return orig;

    const float2 q = uv * 2.0;
    const int2 qi = int2(floor(q));
    const bool split = (DebugView == 5);
    const float2 duv = split ? frac(q) : uv;
    const int mode = !split ? DebugView
                   : (qi.y == 0 && qi.x == 0) ? 1
                   : (qi.y == 0 && qi.x == 1) ? 4
                   : (qi.y == 1 && qi.x == 0) ? 2 : 3;

    const float3 enc = tex2Dlod(sHMotionBack, float4(duv, 0.0, 0.0)).rgb;
    const float3 sceneSrgb = HCColor_LinearToSRGB(saturate(HCColor_BufferToLinear(enc)));
    float3 dbg = HCMotionDebugView(duv, sceneSrgb, HCMotionLuma(enc), mode);

    if (split)
    {
        const float2 fw = fwidth(uv);
        if (abs(uv.x - 0.5) <= fw.x || abs(uv.y - 0.5) <= fw.y)
            dbg = float3(0.0, 0.0, 0.0);
    }

    return float4(HCColor_LinearToBuffer(HCColor_SRGBToLinear(saturate(dbg))), orig.a);
}
#endif

/*==============================================================================
    Technique
==============================================================================*/

// Disabled on load like the other optional effects. Enable it above HC Shutter.
technique HC_Motion <
    enabled = false;
    ui_label = "HC Motion";
    ui_tooltip = "Publishes the one-frame motion field for HC Shutter. Enable it before HC Shutter; a disabled or later HC Motion leaves the shutter with zero flow. Debug views need HC_MOTION_DEBUG=1.";
>
{
    pass MotionPrep     { ComputeShader = MotionPrepCS<8, 8, 1>;     DispatchSizeX = (HMOTION_W0 + 7) / 8; DispatchSizeY = (HMOTION_H0 + 7) / 8; DispatchSizeZ = 1; }
    pass MotionDownL1   { ComputeShader = MotionDownL1CS<8, 8, 1>;   DispatchSizeX = (HMOTION_W1 + 7) / 8; DispatchSizeY = (HMOTION_H1 + 7) / 8; DispatchSizeZ = 1; }
    pass MotionCensusL1 { ComputeShader = MotionCensusL1CS<8, 8, 1>; DispatchSizeX = (HMOTION_W1 + 7) / 8; DispatchSizeY = (HMOTION_H1 + 7) / 8; DispatchSizeZ = 1; }
    pass MotionDownL2   { ComputeShader = MotionDownL2CS<8, 8, 1>;   DispatchSizeX = (HMOTION_W2 + 7) / 8; DispatchSizeY = (HMOTION_H2 + 7) / 8; DispatchSizeZ = 1; }
    pass MotionCensusL2 { ComputeShader = MotionCensusL2CS<8, 8, 1>; DispatchSizeX = (HMOTION_W2 + 7) / 8; DispatchSizeY = (HMOTION_H2 + 7) / 8; DispatchSizeZ = 1; }
    pass MotionDownL3   { ComputeShader = MotionDownL3CS<8, 8, 1>;   DispatchSizeX = (HMOTION_W3 + 7) / 8; DispatchSizeY = (HMOTION_H3 + 7) / 8; DispatchSizeZ = 1; }
    pass MotionCensusL3 { ComputeShader = MotionCensusL3CS<8, 8, 1>; DispatchSizeX = (HMOTION_W3 + 7) / 8; DispatchSizeY = (HMOTION_H3 + 7) / 8; DispatchSizeZ = 1; }
    pass MotionDownL4   { ComputeShader = MotionDownL4CS<8, 8, 1>;   DispatchSizeX = (HMOTION_W4 + 7) / 8; DispatchSizeY = (HMOTION_H4 + 7) / 8; DispatchSizeZ = 1; }
    pass MotionCensusL4 { ComputeShader = MotionCensusL4CS<8, 8, 1>; DispatchSizeX = (HMOTION_W4 + 7) / 8; DispatchSizeY = (HMOTION_H4 + 7) / 8; DispatchSizeZ = 1; }
    pass MotionMeanL4   { ComputeShader = MotionMeanL4CS<8, 8, 1>;   DispatchSizeX = 1; DispatchSizeY = 1; DispatchSizeZ = 1; }
    pass MotionCoarse   { ComputeShader = MotionCoarseCS<8, 8, 1>;   DispatchSizeX = (HMOTION_W4 + 7) / 8; DispatchSizeY = (HMOTION_H4 + 7) / 8; DispatchSizeZ = 1; }
    pass MotionRefineL3 { ComputeShader = MotionRefineL3CS<8, 8, 1>; DispatchSizeX = (HMOTION_W3 + 7) / 8; DispatchSizeY = (HMOTION_H3 + 7) / 8; DispatchSizeZ = 1; }
    pass MotionRefineL2 { ComputeShader = MotionRefineL2CS<8, 8, 1>; DispatchSizeX = (HMOTION_W2 + 7) / 8; DispatchSizeY = (HMOTION_H2 + 7) / 8; DispatchSizeZ = 1; }
    pass MotionRefineL1 { ComputeShader = MotionRefineL1CS<8, 8, 1>; DispatchSizeX = (HMOTION_W1 + 7) / 8; DispatchSizeY = (HMOTION_H1 + 7) / 8; DispatchSizeZ = 1; }
    pass MotionRefineL0 { ComputeShader = MotionRefineL0CS<8, 8, 1>; DispatchSizeX = (HMOTION_W0 + 7) / 8; DispatchSizeY = (HMOTION_H0 + 7) / 8; DispatchSizeZ = 1; }
    pass MotionFilter   { ComputeShader = MotionFilterCS<8, 8, 1>;   DispatchSizeX = (HMOTION_W0 + 7) / 8; DispatchSizeY = (HMOTION_H0 + 7) / 8; DispatchSizeZ = 1; }
    pass MotionCommit   { ComputeShader = MotionCommitCS<8, 8, 1>;   DispatchSizeX = (HMOTION_W0 + 7) / 8; DispatchSizeY = (HMOTION_H0 + 7) / 8; DispatchSizeZ = 1; }
    pass MotionUpsample { VertexShader = PostProcessVS; PixelShader = MotionUpsamplePS; RenderTarget = HC_MotionFlowFull; }
#if HC_MOTION_DEBUG
    // After the commit/upsample so the stamp and full-res field are current for the debug view.
    pass DebugComposite { VertexShader = PostProcessVS; PixelShader = HCMotionDebugPS; }
#endif
}
