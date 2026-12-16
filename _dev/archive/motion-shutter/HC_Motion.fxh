/*==============================================================================

    HC Motion - the one-frame motion field HC Motion publishes for HC Shutter.

    Repo:    https://github.com/HCamphics/reshade-phototools
    License: CC BY-NC 4.0 - see LICENSE in the repository root.

    ReShade keys effect textures by name, so the declarations below are one resource on the GPU:
    HC_Motion.fx writes them, HC Shutter (and the debug view, and anything else) reads them - the
    same mechanism HC_CameraState uses. The estimator, its history and its debug views live in
    HC_Motion.fx / HC_MotionEstimate.fxh; this header is the contract both effects include.

        HC_MotionFlow    quarter resolution RGBA16F
                         XY = backward flow (UV displacement from the current pixel to its previous
                              position, valid at any level)
                         Z  = confidence (0..1)
                         A  = quarter-resolution luma for the joint-bilateral upsample
        HC_MotionStamp   1x1 RG32F, a 36-bit frame stamp of the last frame HC Motion ran:
                         X = (HC_FRAMECOUNT & 0xFFFFF) + 1, Y = (HC_FRAMECOUNT >> 20) & 0xFFFF;
                         0/0 = never written. A consumer treats a stale stamp (the estimator is
                         disabled, absent or listed after it) as zero flow instead of reusing
                         last frame's vectors, and the 16 high bits keep a 2^20-frame pause from
                         aliasing into a false "fresh" frame.

    Both effects include this header, so the names, sizes and formats stay identical; never repeat
    these declarations in a .fx. The level sizes run from 1/4 to 1/64; the consumer samples the
    quarter-resolution field with a 2x2 joint-bilateral upsample.
==============================================================================*/

#ifndef _HC_MOTION_INCLUDED
#define _HC_MOTION_INCLUDED

#ifndef HC_MOTION_DEBUG
    #define HC_MOTION_DEBUG 0
#endif

#include "ReShade.fxh"
#include "HC_Camera.fxh"

/*==============================================================================
    Resolution levels (shared with the estimator)

    Ceil sizes keep every level at least one texel on tiny windows; the downsample reads explicit
    stride-locked coordinates (2p + 1) / srcSize, so ceil sizes no longer add the half-cell shift
    the old (p + 0.5) / dstSize sampling had at odd resolutions.
==============================================================================*/

#define HMOTION_W0 ((BUFFER_WIDTH  + 3)  / 4)
#define HMOTION_H0 ((BUFFER_HEIGHT + 3)  / 4)
#define HMOTION_W1 ((BUFFER_WIDTH  + 7)  / 8)
#define HMOTION_H1 ((BUFFER_HEIGHT + 7)  / 8)
#define HMOTION_W2 ((BUFFER_WIDTH  + 15) / 16)
#define HMOTION_H2 ((BUFFER_HEIGHT + 15) / 16)
#define HMOTION_W3 ((BUFFER_WIDTH  + 31) / 32)
#define HMOTION_H3 ((BUFFER_HEIGHT + 31) / 32)
#define HMOTION_W4 ((BUFFER_WIDTH  + 63) / 64)
#define HMOTION_H4 ((BUFFER_HEIGHT + 63) / 64)

/*==============================================================================
    Shared textures
==============================================================================*/

// Filtered motion field published by HC Motion: XY = flow (UV), Z = confidence, A = quarter luma.
texture HC_MotionFlow { Width = HMOTION_W0; Height = HMOTION_H0; Format = RGBA16F; };

sampler sHC_MotionFlow
{
    Texture   = HC_MotionFlow;
    AddressU  = CLAMP;
    AddressV  = CLAMP;
    MagFilter = POINT;
    MinFilter = POINT;
    MipFilter = POINT;
};

// Full-resolution, depth/normal-guided upsample of the quarter-res field, written by HC Motion's
// final pixel pass. XY = flow, Z = confidence, W = full-res linearized depth.
texture HC_MotionFlowFull { Width = BUFFER_WIDTH; Height = BUFFER_HEIGHT; Format = RGBA16F; };

sampler sHC_MotionFlowFull
{
    Texture   = HC_MotionFlowFull;
    AddressU  = CLAMP;
    AddressV  = CLAMP;
    MagFilter = POINT;
    MinFilter = POINT;
    MipFilter = POINT;
};

// Frame stamp of the last frame HC Motion published; 0/0 means "never written". Both channels are
// exact integers in RG32F (2^24 limit per channel); the 36-bit pair wraps after ~36 years at 60 fps.
texture HC_MotionStamp { Width = 1; Height = 1; Format = RG32F; };

sampler sHC_MotionStamp
{
    Texture   = HC_MotionStamp;
    AddressU  = CLAMP;
    AddressV  = CLAMP;
    MagFilter = POINT;
    MinFilter = POINT;
    MipFilter = POINT;
};

/*==============================================================================
    Helpers
==============================================================================*/

// Perceptual luma in the buffer's own encoding; the bright-end compression keeps HDR highlights
// from dominating the match cost. A small pedestal keeps near-black 8-bit banding from dominating
// the relative contrast tests. The estimator, the consumer and the debug warp check all use the
// same value, so the bilateral luma comparisons stay consistent.
static const float HC_MOTION_LUMA_PEDESTAL = 0.05;

float HCMotionLuma(float3 c)
{
    const float l = max(dot(c, float3(0.2126, 0.7152, 0.0722)), 0.0);

    return l / (1.0 + l) + HC_MOTION_LUMA_PEDESTAL;
}

// True when the shared stamp carries `frame`. Two channels: 20 bits + 16 bits.
bool HCMotionStampIs(uint frame)
{
    const float2 s = tex2Dfetch(sHC_MotionStamp, int2(0, 0)).rg;

    return (uint)(s.x + 0.5) == ((frame & 0xFFFFFu) + 1u)
        && (uint)(s.y + 0.5) == ((frame >> 20) & 0xFFFFu);
}

// True when HC Motion wrote the field (and its stamp) this frame. A disabled, absent or
// later-listed estimator leaves the stamp older; consumers then use zero flow instead of stale
// vectors, and the shutter still applies flicker and EFCS.
bool HCMotionFlowFresh()
{
    return HCMotionStampIs(HC_FRAMECOUNT);
}

// The published field is already upsampled to full resolution by HC Motion's depth/normal-guided
// pass, so consumers only need a stale-stamp gate and one fetch. fullLuma remains in the signature
// for consumer compatibility.
float2 HCMotionSampleFlow(float2 uv, float fullLuma)
{
    if (!HCMotionFlowFresh())
        return float2(0.0, 0.0);

    const int2 c = clamp(int2(floor(uv * float2((float)BUFFER_WIDTH, (float)BUFFER_HEIGHT))),
                         int2(0, 0), int2(BUFFER_WIDTH - 1, BUFFER_HEIGHT - 1));
    return tex2Dfetch(sHC_MotionFlowFull, c).xy;
}

#endif // _HC_MOTION_INCLUDED
