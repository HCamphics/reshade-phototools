/*==============================================================================

    HC Motion Estimate - the private estimator behind HC_Motion.fx.

    A hierarchical matcher with geometry-aware propagation and subpixel refinement. Five luma/depth
    levels are built: L4 1/64, L3 1/32, L2 1/16, L1 1/8, L0 1/4. L3..L1 match Weber-adaptive
    ternary Census descriptors (luma, with a second log-depth descriptor blended in dark patches
    that have depth relief); L0 matches continuous ZMSAD on luma plus a log-depth residual. Every
    level includes zero motion (with a noise-floor bonus instead of a hard margin), a depth-gated
    confidence-weighted temporal seed, a checkerboard propagation inside the workgroup tile and an
    error-guided bilateral filter. L0 refines with the trust-clipped diagonal Sophia solver and computes the
    peak-ratio uniqueness used by the final filter.

    Depth is stored as log2(linearized depth) in the pyramid and the L0 depth textures. A frame-wide
    L4 mean-luma shift above 0.15 suppresses temporal seeds for that frame. View-space normals are
    reconstructed from depth using the focal length and sensor gate published by HC Camera Link,
    falling back to a 60-degree vertical FOV when the link is absent; all geometry terms fall back
    to neutral weights when depth is unavailable or sky.

    HC_MotionFlow (flow.xy, confidence, quarter luma) and HC_MotionStamp (36-bit RG32F) are the
    shared contract from HC_Motion.fxh. The final filter writes the next frame's history, previous
    depth, the previous mean-luma and the stamp.

    Debug views are compiled out unless HC_MOTION_DEBUG=1 is defined (see HC_Motion.fx).
==============================================================================*/

#ifndef HC_MOTION_ESTIMATE_INCLUDED
#define HC_MOTION_ESTIMATE_INCLUDED

#include "HC_Motion.fxh"

/*==============================================================================
    Resources (private to HC_Motion.fx)
==============================================================================*/

// Persistent quarter-resolution history: R = luma, GB = previous frame's flow (UV), A = confidence.
texture TexHMotionPrevL0 { Width = HMOTION_W0; Height = HMOTION_H0; Format = RGBA16F; };

// Luma pyramids; L1..L4 pack R = highlight-compressed luma, G = log2 linearized depth.
texture TexHMotionCurrL0 { Width = HMOTION_W0; Height = HMOTION_H0; Format = R16F; };
texture TexHMotionCurrL1 { Width = HMOTION_W1; Height = HMOTION_H1; Format = RG16F; };
texture TexHMotionCurrL2 { Width = HMOTION_W2; Height = HMOTION_H2; Format = RG16F; };
texture TexHMotionCurrL3 { Width = HMOTION_W3; Height = HMOTION_H3; Format = RG16F; };
texture TexHMotionCurrL4 { Width = HMOTION_W4; Height = HMOTION_H4; Format = RG16F; };
texture TexHMotionPrevL1 { Width = HMOTION_W1; Height = HMOTION_H1; Format = RG16F; };
texture TexHMotionPrevL2 { Width = HMOTION_W2; Height = HMOTION_H2; Format = RG16F; };
texture TexHMotionPrevL3 { Width = HMOTION_W3; Height = HMOTION_H3; Format = RG16F; };
texture TexHMotionPrevL4 { Width = HMOTION_W4; Height = HMOTION_H4; Format = RG16F; };

// L0 log2 depth (R32F): -32 = no depth, 0 = sky/far plane.
texture TexHMotionDepthCurrL0 { Width = HMOTION_W0; Height = HMOTION_H0; Format = R32F; };
texture TexHMotionDepthPrevL0 { Width = HMOTION_W0; Height = HMOTION_H0; Format = R32F; };
// Quarter-res current log2 normal (xyz, view space; w = 1 when the depth is valid geometry),
// used by the full-res depth/normal-guided upsample pass.
texture TexHMotionNormalL0 { Width = HMOTION_W0; Height = HMOTION_H0; Format = RGBA16F; };
// Blue-noise jitter for the Sophia sampling stencil (per L0 pixel).
texture TexHMotionBlueNoise < source = "BlueNoiseHC512.png"; > { Width = 512; Height = 512; Format = RGBA8; };

// 1x1 scene-cut state: current L4 mean luma, the previous frame's mean, and the cut flag.
texture TexHMotionMeanL4 { Width = 1; Height = 1; Format = R32F; };
texture TexHMotionMeanL4Prev { Width = 1; Height = 1; Format = R32F; };
texture TexHMotionSceneCut { Width = 1; Height = 1; Format = R32F; };

texture TexHMotionFlow4 { Width = HMOTION_W4; Height = HMOTION_H4; Format = RG16F; };
texture TexHMotionFlow3 { Width = HMOTION_W3; Height = HMOTION_H3; Format = RG16F; };
texture TexHMotionFlow2 { Width = HMOTION_W2; Height = HMOTION_H2; Format = RG16F; };
texture TexHMotionFlow1 { Width = HMOTION_W1; Height = HMOTION_H1; Format = RG16F; };
// Raw L0 flow: XY = flow, Z = total matching cost at the final flow, W = peak-ratio uniqueness.
texture TexHMotionFlow0Raw { Width = HMOTION_W0; Height = HMOTION_H0; Format = RGBA16F; };

// Weber-adaptive ternary Census descriptors (MCT reference), packed (lt << 16) | gt: luma and
// log-depth at L1..L4, current and previous frame.
texture TexHMotionCensusCurrL1 { Width = HMOTION_W1; Height = HMOTION_H1; Format = R32U; };
texture TexHMotionCensusCurrL2 { Width = HMOTION_W2; Height = HMOTION_H2; Format = R32U; };
texture TexHMotionCensusCurrL3 { Width = HMOTION_W3; Height = HMOTION_H3; Format = R32U; };
texture TexHMotionCensusCurrL4 { Width = HMOTION_W4; Height = HMOTION_H4; Format = R32U; };
texture TexHMotionCensusPrevL1 { Width = HMOTION_W1; Height = HMOTION_H1; Format = R32U; };
texture TexHMotionCensusPrevL2 { Width = HMOTION_W2; Height = HMOTION_H2; Format = R32U; };
texture TexHMotionCensusPrevL3 { Width = HMOTION_W3; Height = HMOTION_H3; Format = R32U; };
texture TexHMotionCensusPrevL4 { Width = HMOTION_W4; Height = HMOTION_H4; Format = R32U; };
texture TexHMotionDepthCensusCurrL1 { Width = HMOTION_W1; Height = HMOTION_H1; Format = R32U; };
texture TexHMotionDepthCensusCurrL2 { Width = HMOTION_W2; Height = HMOTION_H2; Format = R32U; };
texture TexHMotionDepthCensusCurrL3 { Width = HMOTION_W3; Height = HMOTION_H3; Format = R32U; };
texture TexHMotionDepthCensusCurrL4 { Width = HMOTION_W4; Height = HMOTION_H4; Format = R32U; };
texture TexHMotionDepthCensusPrevL1 { Width = HMOTION_W1; Height = HMOTION_H1; Format = R32U; };
texture TexHMotionDepthCensusPrevL2 { Width = HMOTION_W2; Height = HMOTION_H2; Format = R32U; };
texture TexHMotionDepthCensusPrevL3 { Width = HMOTION_W3; Height = HMOTION_H3; Format = R32U; };
texture TexHMotionDepthCensusPrevL4 { Width = HMOTION_W4; Height = HMOTION_H4; Format = R32U; };

sampler sHMotionBack
{
    Texture   = ReShade::BackBufferTex;
    AddressU  = CLAMP;
    AddressV  = CLAMP;
    MagFilter = LINEAR;
    MinFilter = LINEAR;
    MipFilter = POINT;
};

// Luma / depth pyramid samplers stay LINEAR (exact teardown uses tex2Dfetch).
sampler sHMotionPrevL0 { Texture = TexHMotionPrevL0; AddressU = CLAMP; AddressV = CLAMP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };
sampler sHMotionCurrL0 { Texture = TexHMotionCurrL0; AddressU = CLAMP; AddressV = CLAMP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };
sampler sHMotionCurrL1 { Texture = TexHMotionCurrL1; AddressU = CLAMP; AddressV = CLAMP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };
sampler sHMotionCurrL2 { Texture = TexHMotionCurrL2; AddressU = CLAMP; AddressV = CLAMP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };
sampler sHMotionCurrL3 { Texture = TexHMotionCurrL3; AddressU = CLAMP; AddressV = CLAMP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };
sampler sHMotionCurrL4 { Texture = TexHMotionCurrL4; AddressU = CLAMP; AddressV = CLAMP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };
sampler sHMotionPrevL1 { Texture = TexHMotionPrevL1; AddressU = CLAMP; AddressV = CLAMP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };
sampler sHMotionPrevL2 { Texture = TexHMotionPrevL2; AddressU = CLAMP; AddressV = CLAMP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };
sampler sHMotionPrevL3 { Texture = TexHMotionPrevL3; AddressU = CLAMP; AddressV = CLAMP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };
sampler sHMotionPrevL4 { Texture = TexHMotionPrevL4; AddressU = CLAMP; AddressV = CLAMP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };

sampler sHMotionPrevL0Point { Texture = TexHMotionPrevL0; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };
sampler sHMotionDepthCurrL0 { Texture = TexHMotionDepthCurrL0; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };
sampler sHMotionDepthPrevL0 { Texture = TexHMotionDepthPrevL0; AddressU = CLAMP; AddressV = CLAMP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };
sampler sHMotionNormalL0 { Texture = TexHMotionNormalL0; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };
sampler sHMotionBlueNoise { Texture = TexHMotionBlueNoise; AddressU = WRAP; AddressV = WRAP; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };

sampler sHMotionMeanL4 { Texture = TexHMotionMeanL4; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };
sampler sHMotionMeanL4Prev { Texture = TexHMotionMeanL4Prev; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };
sampler sHMotionSceneCut { Texture = TexHMotionSceneCut; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };

sampler sHMotionFlow4    { Texture = TexHMotionFlow4;    AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };
sampler sHMotionFlow3    { Texture = TexHMotionFlow3;    AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };
sampler sHMotionFlow2    { Texture = TexHMotionFlow2;    AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };
sampler sHMotionFlow1    { Texture = TexHMotionFlow1;    AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };
sampler sHMotionFlow0Raw { Texture = TexHMotionFlow0Raw; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };

#if HC_MOTION_DEBUG
sampler sHC_MotionFlowSmooth { Texture = HC_MotionFlow; AddressU = CLAMP; AddressV = CLAMP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };
#endif

// Typed samplers are required for integer formats (untyped sampler2D fails X4582).
sampler2D<uint> sHMotionCensusCurrL1 { Texture = TexHMotionCensusCurrL1; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };
sampler2D<uint> sHMotionCensusCurrL2 { Texture = TexHMotionCensusCurrL2; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };
sampler2D<uint> sHMotionCensusCurrL3 { Texture = TexHMotionCensusCurrL3; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };
sampler2D<uint> sHMotionCensusCurrL4 { Texture = TexHMotionCensusCurrL4; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };
sampler2D<uint> sHMotionCensusPrevL1 { Texture = TexHMotionCensusPrevL1; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };
sampler2D<uint> sHMotionCensusPrevL2 { Texture = TexHMotionCensusPrevL2; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };
sampler2D<uint> sHMotionCensusPrevL3 { Texture = TexHMotionCensusPrevL3; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };
sampler2D<uint> sHMotionCensusPrevL4 { Texture = TexHMotionCensusPrevL4; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };
sampler2D<uint> sHMotionDepthCensusCurrL1 { Texture = TexHMotionDepthCensusCurrL1; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };
sampler2D<uint> sHMotionDepthCensusCurrL2 { Texture = TexHMotionDepthCensusCurrL2; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };
sampler2D<uint> sHMotionDepthCensusCurrL3 { Texture = TexHMotionDepthCensusCurrL3; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };
sampler2D<uint> sHMotionDepthCensusCurrL4 { Texture = TexHMotionDepthCensusCurrL4; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };
sampler2D<uint> sHMotionDepthCensusPrevL1 { Texture = TexHMotionDepthCensusPrevL1; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };
sampler2D<uint> sHMotionDepthCensusPrevL2 { Texture = TexHMotionDepthCensusPrevL2; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };
sampler2D<uint> sHMotionDepthCensusPrevL3 { Texture = TexHMotionDepthCensusPrevL3; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };
sampler2D<uint> sHMotionDepthCensusPrevL4 { Texture = TexHMotionDepthCensusPrevL4; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };

storage2D stHC_MotionStamp    { Texture = HC_MotionStamp; };
storage2D stHC_MotionFlow     { Texture = HC_MotionFlow; };
storage2D stHMotionPrevL0     { Texture = TexHMotionPrevL0; };
storage2D stHMotionCurrL0     { Texture = TexHMotionCurrL0; };
storage2D stHMotionCurrL1     { Texture = TexHMotionCurrL1; };
storage2D stHMotionCurrL2     { Texture = TexHMotionCurrL2; };
storage2D stHMotionCurrL3     { Texture = TexHMotionCurrL3; };
storage2D stHMotionCurrL4     { Texture = TexHMotionCurrL4; };
storage2D stHMotionPrevL1     { Texture = TexHMotionPrevL1; };
storage2D stHMotionPrevL2     { Texture = TexHMotionPrevL2; };
storage2D stHMotionPrevL3     { Texture = TexHMotionPrevL3; };
storage2D stHMotionPrevL4     { Texture = TexHMotionPrevL4; };
storage2D stHMotionDepthCurrL0 { Texture = TexHMotionDepthCurrL0; };
storage2D stHMotionDepthPrevL0 { Texture = TexHMotionDepthPrevL0; };
storage2D stHMotionNormalL0 { Texture = TexHMotionNormalL0; };
storage2D stHMotionMeanL4     { Texture = TexHMotionMeanL4; };
storage2D stHMotionMeanL4Prev { Texture = TexHMotionMeanL4Prev; };
storage2D stHMotionSceneCut   { Texture = TexHMotionSceneCut; };
storage2D stHMotionFlow4      { Texture = TexHMotionFlow4; };
storage2D stHMotionFlow3      { Texture = TexHMotionFlow3; };
storage2D stHMotionFlow2      { Texture = TexHMotionFlow2; };
storage2D stHMotionFlow1      { Texture = TexHMotionFlow1; };
storage2D stHMotionFlow0Raw   { Texture = TexHMotionFlow0Raw; };
storage2D<uint> stHMotionCensusCurrL1 { Texture = TexHMotionCensusCurrL1; };
storage2D<uint> stHMotionCensusCurrL2 { Texture = TexHMotionCensusCurrL2; };
storage2D<uint> stHMotionCensusCurrL3 { Texture = TexHMotionCensusCurrL3; };
storage2D<uint> stHMotionCensusCurrL4 { Texture = TexHMotionCensusCurrL4; };
storage2D<uint> stHMotionCensusPrevL1 { Texture = TexHMotionCensusPrevL1; };
storage2D<uint> stHMotionCensusPrevL2 { Texture = TexHMotionCensusPrevL2; };
storage2D<uint> stHMotionCensusPrevL3 { Texture = TexHMotionCensusPrevL3; };
storage2D<uint> stHMotionCensusPrevL4 { Texture = TexHMotionCensusPrevL4; };
storage2D<uint> stHMotionDepthCensusCurrL1 { Texture = TexHMotionDepthCensusCurrL1; };
storage2D<uint> stHMotionDepthCensusCurrL2 { Texture = TexHMotionDepthCensusCurrL2; };
storage2D<uint> stHMotionDepthCensusCurrL3 { Texture = TexHMotionDepthCensusCurrL3; };
storage2D<uint> stHMotionDepthCensusCurrL4 { Texture = TexHMotionDepthCensusCurrL4; };
storage2D<uint> stHMotionDepthCensusPrevL1 { Texture = TexHMotionDepthCensusPrevL1; };
storage2D<uint> stHMotionDepthCensusPrevL2 { Texture = TexHMotionDepthCensusPrevL2; };
storage2D<uint> stHMotionDepthCensusPrevL3 { Texture = TexHMotionDepthCensusPrevL3; };
storage2D<uint> stHMotionDepthCensusPrevL4 { Texture = TexHMotionDepthCensusPrevL4; };

// 1D flattened groupshared tiles (ReShade FX rejects multi-dimensional arrays). Per entry point only
// one set is live; the largest set (L0 refine) is about 6 KiB, well under the 32 KiB group limit.
groupshared uint   gMotionCoarseCurrCensus[100];      // 10x10 luma census descriptors
groupshared uint   gMotionCoarseCurrDepthCensus[100]; // 10x10 depth census descriptors
groupshared uint   gMotionCoarsePrevCensus[256];      // 16x16 luma census search tile
groupshared uint   gMotionCoarsePrevDepthCensus[256]; // 16x16 depth census search tile
groupshared float  gMotionCoarseCurrLuma[100];        // 10x10 luma values
groupshared float  gMotionCoarseCurrDepth[100];       // 10x10 log-depth values
groupshared float  gMotionCurrTile[144];              // 12x12 current luma
groupshared float  gMotionDepthTile[144];             // 12x12 current log-depth
groupshared uint   gMotionCensusTile[144];            // 12x12 current luma census
groupshared uint   gMotionDepthCensusTile[144];       // 12x12 current depth census
groupshared float2 gMotionFlowTile[144];              // 12x12 flow field
groupshared float  gMotionCostTile[144];              // 12x12 matching cost
groupshared float  gMotionUniqTile[144];              // 12x12 uniqueness (L0/filter)
groupshared float3 gMotionNormTile[100];              // 10x10 cached view-space normals (cells 1..10)
groupshared float  gMotionLkCurr[256];                // 16x16 LK current luma
groupshared float  gMotionLkDepth[256];               // 16x16 LK current log-depth

/*==============================================================================
    Constants and helpers
==============================================================================*/

static const float HC_MOTION_SEED_CONF = 0.35;
static const float HC_CENSUS_EPS_MIN   = 0.005;
static const float HC_CENSUS_EPS_KAPPA = 0.03;
static const float HC_DEPTH_CENSUS_EPS = 0.003;
static const float HC_ZERO_BONUS_ZMSAD  = 0.0035;
static const float HC_ZERO_BONUS_CENSUS = 1.0 / 144.0; // one bit across the 3x3 8-tap patch
static const float HC_ZERO_BONUS_MAD    = 0.025;
static const float HC_PROP_MARGIN_CENSUS = 1.0 / 288.0; // half a normalized Census patch bit
static const float HC_PROP_MARGIN_ZMSAD  = 0.0005;
static const float HC_LUMA_SIGMA        = 0.04;
static const float HC_DEPTH_REL_SIGMA   = 0.08;
static const float HC_DEPTH_DISOCC_TOL  = 0.05;
static const float HC_DEPTH_DISOCC_SIGMA = 0.08;
static const float HC_DEPTH_SHADOW_LUMA_MAD  = 0.015;
static const float HC_DEPTH_SHADOW_DEPTH_MAD = 0.005;
static const float HC_DEPTH_SHADOW_ALPHA     = 0.65;
static const float HC_DEPTH_OCC_START   = 0.08;
static const float HC_DEPTH_OCC_RANGE   = 0.15;
static const float HC_DEPTH_OCC_PENALTY = 0.04;
static const float HC_GEOM_PLANE_SIGMA  = 0.015;
static const float HC_GEOM_NORMAL_POW   = 8.0;
static const float HC_TILE_PENALTY_CENSUS = 0.01;
static const float HC_TILE_PENALTY_ZMSAD  = 0.002;
static const float HC_RESIDUAL_CONF_GAIN = 18.0;
static const float HC_UNIQ_FLOOR        = 0.35;
static const float HC_UNIQ_EPS          = 0.001;
static const float HC_SCENE_CUT_THRESHOLD = 0.15;
static const float HC_NO_DEPTH_LIMIT    = -15.0;
static const float HC_SKY_DEPTH         = -0.007232; // log2(0.995)
static const float HC_DEPTH_SENTINEL    = -32.0;
static const float HC_SOPHIA_SIGMA        = 2.0;
static const float HC_SOPHIA_BORDER       = 2.0;
static const float HC_SOPHIA_PRIOR        = 0.02;
static const float HC_SOPHIA_FLOOR        = 3.5e-5; // above 8-bit LSB variance (~1.5e-5)
static const float HC_SOPHIA_APERTURE     = 0.20;   // damps tangential drift along 1D edges
static const float HC_SOPHIA_TRACE_SHADOW = 2e-4;
static const float HC_SOPHIA_CONTRAST_MAD = 1.0 / 255.0; // low-contrast descent bypass
static const float HC_COHERENCE_MAD       = 0.015;
static const float HC_COHERENCE_WEIGHT    = 0.002;

float HCMotionDepthFromZ(float z)
{
    return (z > 1e-6) ? log2(clamp(z, 1e-5, 1.0)) : HC_DEPTH_SENTINEL;
}

bool HCMotionDepthNoDepth(float D)
{
    return D <= HC_NO_DEPTH_LIMIT;
}

bool HCMotionDepthGeomValid(float D)
{
    return D > HC_NO_DEPTH_LIMIT && D < HC_SKY_DEPTH;
}

// Scale-invariant log-depth similarity; 1.0 when both texels are sky/no-depth, 0.001 at a
// one-sided boundary.
float HCMotionDepthWeight(float Dc, float Dn)
{
    const bool vc = HCMotionDepthGeomValid(Dc);
    const bool vn = HCMotionDepthGeomValid(Dn);
    if (!vc && !vn)
        return 1.0;
    if (vc != vn)
        return 0.001;
    const float dz = Dn - Dc;
    return exp(-(dz * dz) / (2.0 * HC_DEPTH_REL_SIGMA * HC_DEPTH_REL_SIGMA));
}

float HCMotionDepthAt(float2 uv)
{
    const int2 lc = clamp(int2(floor(uv * float2((float)HMOTION_W0, (float)HMOTION_H0))),
                          int2(0, 0), int2(HMOTION_W0 - 1, HMOTION_H0 - 1));
    return tex2Dfetch(sHMotionDepthCurrL0, lc).r;
}

float HCMotionSceneCutFlag()
{
    return tex2Dfetch(sHMotionSceneCut, int2(0, 0)).r;
}

bool HCMotionHistoryValid()
{
    return HCMotionStampIs(HC_FRAMECOUNT - 1u);
}

// View-space reconstruction: ndc = (2uv - 1); tanHalf = (tan(hfov/2), tan(vfov/2)).
// The focal length and sensor gate come from HC Camera Link when it is running; otherwise a
// 60-degree vertical FOV is assumed. P is in units of the normalized linearized depth z.
float2 HCMotionTanHalfFov()
{
    float tanY = 0.577350269; // tan(30 deg)
    if (HCCam_Linked())
    {
        const float focal = max(HCCam_FocalMm(), 0.1);
        tanY = 0.5 * HCCam_GateH() / focal;
    }
    const float aspect = (float)BUFFER_WIDTH * (float)BUFFER_RCP_HEIGHT;
    tanY = clamp(tanY, 0.05, 3.0);
    return float2(tanY * aspect, tanY);
}

float3 HCMotionViewPos(float2 uv, float D, float2 tanHalf)
{
    const float z = exp2(D);
    const float2 ndc = uv * 2.0 - 1.0;
    return float3(ndc.x * tanHalf.x * z, ndc.y * tanHalf.y * z, z);
}

// Minimum-magnitude one-sided difference normal; returns (0, 0, -1) when the center depth is not
// valid geometry. The result always points toward the camera (n.z < 0).
float3 HCMotionDepthNormal(float2 uv, float Dc, float Dl, float Dr, float Du, float Dd, float2 texel, float2 tanHalf)
{
    if (!HCMotionDepthGeomValid(Dc))
        return float3(0.0, 0.0, -1.0);

    const float3 Pc = HCMotionViewPos(uv, Dc, tanHalf);
    const bool vl = HCMotionDepthGeomValid(Dl);
    const bool vr = HCMotionDepthGeomValid(Dr);
    const bool vu = HCMotionDepthGeomValid(Du);
    const bool vd = HCMotionDepthGeomValid(Dd);

    float3 Pdx;
    if (vl || vr)
    {
        if (vl && vr)
        {
            if (abs(Dr - Dc) < abs(Dc - Dl))
                Pdx = HCMotionViewPos(uv + float2(texel.x, 0.0), Dr, tanHalf) - Pc;
            else
                Pdx = Pc - HCMotionViewPos(uv - float2(texel.x, 0.0), Dl, tanHalf);
        }
        else if (vr)
            Pdx = HCMotionViewPos(uv + float2(texel.x, 0.0), Dr, tanHalf) - Pc;
        else
            Pdx = Pc - HCMotionViewPos(uv - float2(texel.x, 0.0), Dl, tanHalf);
    }
    else
        Pdx = HCMotionViewPos(uv + float2(texel.x, 0.0), Dc, tanHalf) - Pc;

    float3 Pdy;
    if (vu || vd)
    {
        if (vu && vd)
        {
            if (abs(Dd - Dc) < abs(Dc - Du))
                Pdy = HCMotionViewPos(uv + float2(0.0, texel.y), Dd, tanHalf) - Pc;
            else
                Pdy = Pc - HCMotionViewPos(uv - float2(0.0, texel.y), Du, tanHalf);
        }
        else if (vd)
            Pdy = HCMotionViewPos(uv + float2(0.0, texel.y), Dd, tanHalf) - Pc;
        else
            Pdy = Pc - HCMotionViewPos(uv - float2(0.0, texel.y), Du, tanHalf);
    }
    else
        Pdy = HCMotionViewPos(uv + float2(0.0, texel.y), Dc, tanHalf) - Pc;

    float3 n = normalize(cross(Pdy, Pdx) + float3(0.0, 0.0, -1e-12));
    if (n.z > 0.0)
        n = -n;
    return n;
}

float HCMotionGeomWeight(float3 Pc, float3 Nc, float Dc, float3 Pn, float3 Nn, float Dn)
{
    if (!HCMotionDepthGeomValid(Dc) || !HCMotionDepthGeomValid(Dn))
        return 1.0;
    const float dn = saturate(dot(Nc, Nn));
    const float dplane = abs(dot(Nc, Pn - Pc)) / max(Pc.z, 1e-4);
    return pow(dn, HC_GEOM_NORMAL_POW) * exp(-(dplane * dplane) / (2.0 * HC_GEOM_PLANE_SIGMA * HC_GEOM_PLANE_SIGMA));
}

float HCMotionOcclusionPenalty(float Dc, float Dp)
{
    if (Dc <= HC_NO_DEPTH_LIMIT || Dp <= HC_NO_DEPTH_LIMIT)
        return 0.0;
    return HC_DEPTH_OCC_PENALTY * saturate((Dc - Dp - HC_DEPTH_OCC_START) / HC_DEPTH_OCC_RANGE);
}

float HCMotionShadowAlpha(float lumaMad, float depthMad, bool depthValid)
{
    if (!depthValid)
        return 0.0;
    return saturate(1.0 - lumaMad / HC_DEPTH_SHADOW_LUMA_MAD)
         * saturate(depthMad / HC_DEPTH_SHADOW_DEPTH_MAD)
         * HC_DEPTH_SHADOW_ALPHA;
}

bool HCMotionInFrame(int2 q, int2 size)
{
    return q.x >= 0 && q.y >= 0 && q.x < size.x && q.y < size.y;
}

// Checkerboard propagation offsets: pass 0 cardinals and pass 1 diagonals (the order is flipped
// on odd frames), so ties cannot crystallise into an axis-aligned + cross.
int2 HCMotionPropOffset(bool diagonal, int q)
{
    if (!diagonal)
    {
        if (q == 0) return int2(-1, 0);
        if (q == 1) return int2(1, 0);
        if (q == 2) return int2(0, -1);
        return int2(0, 1);
    }
    if (q == 0) return int2(-1, -1);
    if (q == 1) return int2(1, -1);
    if (q == 2) return int2(-1, 1);
    return int2(1, 1);
}

// 12x12 tile helpers: tile index t maps to uvCenter + (t - tc) * texel; center cells are 2..9.
float3 HCMotionTilePos(int2 t, float2 uvCenter, int2 tc, float2 texel, float2 tanHalf)
{
    const float D = gMotionDepthTile[t.y * 12 + t.x];
    return HCMotionViewPos(uvCenter + float2(t - tc) * texel, D, tanHalf);
}

float3 HCMotionTileNrm(int2 t, float2 uvCenter, int2 tc, float2 texel, float2 tanHalf)
{
    const int2 a = clamp(t + int2(-1, 0), int2(0, 0), int2(11, 11));
    const int2 b = clamp(t + int2(1, 0), int2(0, 0), int2(11, 11));
    const int2 u = clamp(t + int2(0, -1), int2(0, 0), int2(11, 11));
    const int2 d = clamp(t + int2(0, 1), int2(0, 0), int2(11, 11));
    const float2 uvT = uvCenter + float2(t - tc) * texel;
    return HCMotionDepthNormal(uvT,
                               gMotionDepthTile[t.y * 12 + t.x],
                               gMotionDepthTile[a.y * 12 + a.x],
                               gMotionDepthTile[b.y * 12 + b.x],
                               gMotionDepthTile[u.y * 12 + u.x],
                               gMotionDepthTile[d.y * 12 + d.x],
                               texel, tanHalf);
}

// Normals are reconstructed once per 10x10 tile cell (cells 1..10 of the 12x12 tile) and then read
// from groupshared memory everywhere else; recomputing them inside each 3x3/4x4 loop was the main
// FXC compile-time and L0 runtime cost.
void HCMotionFillTileNormals(uint flat, int2 origin, float2 texel, float2 tanHalf)
{
    for (uint idx = flat; idx < 100u; idx += 64u)
    {
        const int2 t = int2((int)(idx % 10u) + 1, (int)(idx / 10u) + 1);
        const float2 uvT = (float2(origin + (t - int2(2, 2))) + 0.5) * texel;
        gMotionNormTile[idx] = HCMotionTileNrm(t, uvT, t, texel, tanHalf);
    }
}

float3 HCMotionGetTileNrm(int2 t)
{
    const int2 c = clamp(t - int2(1, 1), int2(0, 0), int2(9, 9));
    return gMotionNormTile[c.y * 10 + c.x];
}

float HCMotionDepthMean9(float d[9])
{
    float s = 0.0;
    [unroll]
    for (int i = 0; i < 9; ++i)
        s += d[i];
    return s / 9.0;
}

float HCMotionDepthZMSADFrom(float curr[9], float prev[9])
{
    const float meanC = HCMotionDepthMean9(curr);
    const float meanP = HCMotionDepthMean9(prev);
    float err = 0.0;
    [unroll]
    for (int i = 0; i < 9; ++i)
        err += abs((curr[i] - meanC) - (prev[i] - meanP));
    return err / 9.0;
}

float HCMotionDepthZMSADSample(float curr[9], sampler2D sPrevDepth, float2 uvPrev, float2 texel)
{
    float prev[9];
    [unroll]
    for (int i = 0; i < 9; ++i)
    {
        const int2 o = int2((i % 3) - 1, (i / 3) - 1);
        prev[i] = tex2Dlod(sPrevDepth, float4(uvPrev + float2(o) * texel, 0.0, 0.0)).r;
    }
    return HCMotionDepthZMSADFrom(curr, prev);
}

// Confidence-weighted, depth-gated 2x2 temporal seed from the L0 history.
float2 HCMotionPrevFlowSmooth(float2 uv, float currDepth, out float conf)
{
    const float2 size = float2((float)HMOTION_W0, (float)HMOTION_H0);
    const float2 coord = uv * size - 0.5;
    const float2 base = floor(coord);
    const float2 f = coord - base;
    const int2 b = int2(base);
    const int2 lim = int2(HMOTION_W0 - 1, HMOTION_H0 - 1);

    float2 sum = 0.0;
    float wsum = 0.0;
    float csum = 0.0;
    [unroll]
    for (int j = 0; j < 2; ++j)
    [unroll]
    for (int i = 0; i < 2; ++i)
    {
        const int2 cell = clamp(b + int2(i, j), int2(0, 0), lim);
        const float4 h = tex2Dfetch(sHMotionPrevL0Point, cell);
        const float pz = tex2Dfetch(sHMotionDepthPrevL0, cell).r;
        const float bil = ((i == 0) ? (1.0 - f.x) : f.x) * ((j == 0) ? (1.0 - f.y) : f.y);
        const float dw = HCMotionDepthWeight(currDepth, pz);
        const float c = saturate(h.a) * dw;
        csum += bil * c;
        const float w = bil * c;
        sum += h.gb * w;
        wsum += w;
    }

    conf = saturate(csum);
    return (wsum > 1e-5) ? sum / wsum : float2(0.0, 0.0);
}

// 8-tap MCT ternary Census descriptors for luma (.r) and log-depth (.g), sharing one fetch pass
// over the source texels. The Weber deadband only applies to luma; depth uses a fixed log2
// deadband. gt bits are low, lt bits are high; each field is 8 bits, so a descriptor is 16 bits
// and the 3x3 Hamming cost is normalized by 9 * 16 = 144.
uint2 HCMotionCensusPair(sampler2D sData, int2 p, int2 size)
{
    static const int2 taps[8] = {
        int2(-1, -1), int2( 0, -1), int2( 1, -1),
        int2(-1,  0),               int2( 1,  0),
        int2(-1,  1), int2( 0,  1), int2( 1,  1)
    };
    const int2 lim = size - 1;

    const float4 c4 = tex2Dfetch(sData, clamp(p, int2(0, 0), lim));
    float vL[8];
    float vD[8];
    [unroll]
    for (int i = 0; i < 8; ++i)
    {
        const float4 t4 = tex2Dfetch(sData, clamp(p + taps[i], int2(0, 0), lim));
        vL[i] = t4.r;
        vD[i] = t4.g;
    }

    const float refL = (c4.r + vL[0] + vL[1] + vL[2] + vL[3] + vL[4] + vL[5] + vL[6] + vL[7]) / 9.0;
    const float refD = (c4.g + vD[0] + vD[1] + vD[2] + vD[3] + vD[4] + vD[5] + vD[6] + vD[7]) / 9.0;
    const float epsL = max(HC_CENSUS_EPS_MIN, HC_CENSUS_EPS_KAPPA * refL);
    const float epsD = HC_DEPTH_CENSUS_EPS;

    uint gtL = 0u;
    uint ltL = 0u;
    uint gtD = 0u;
    uint ltD = 0u;
    [unroll]
    for (int i = 0; i < 8; ++i)
    {
        if (vL[i] > refL + epsL)
            gtL |= (1u << i);
        if (vL[i] < refL - epsL)
            ltL |= (1u << i);
        if (vD[i] > refD + epsD)
            gtD |= (1u << i);
        if (vD[i] < refD - epsD)
            ltD |= (1u << i);
    }
    return uint2((ltL << 8) | gtL, (ltD << 8) | gtD);
}

// Normalized ternary Hamming cost (bits per descriptor / 32, 0..1) against the other frame's
// census patch at integer base p.
float HCMotionCensusCostN(uint cur[9], sampler2D<uint> sOtherCensus, int2 base, int2 size)
{
    const int2 lim = size - 1;
    float sum = 0.0;
    [unroll]
    for (int i = 0; i < 9; ++i)
    {
        const int2 o = int2((i % 3) - 1, (i / 3) - 1);
        sum += (float)countbits(cur[i] ^ tex2Dfetch(sOtherCensus, clamp(base + o, int2(0, 0), lim)));
    }
    return sum / (9.0 * 16.0);
}

float HCMotionCensusCostFromN(uint cur[9], uint prev[9])
{
    float sum = 0.0;
    [unroll]
    for (int i = 0; i < 9; ++i)
        sum += (float)countbits(cur[i] ^ prev[i]);
    return sum / (9.0 * 16.0);
}

// Bart Wronski's 8-tap anti-aliasing luma downsample.
float HCMotionDUSample(sampler2D s, float2 uv, float2 srcSize)
{
    const float2 texel = 1.0 / srcSize;
    const float2 hp = 0.75777 * texel;
    const float2 fp = 2.907 * texel;

    float acc = 0.0;
    acc += 0.37487566 * (tex2Dlod(s, float4(uv + float2( hp.x,  hp.y), 0.0, 0.0)).r
                       + tex2Dlod(s, float4(uv + float2( hp.x, -hp.y), 0.0, 0.0)).r
                       + tex2Dlod(s, float4(uv + float2(-hp.x,  hp.y), 0.0, 0.0)).r
                       + tex2Dlod(s, float4(uv + float2(-hp.x, -hp.y), 0.0, 0.0)).r);
    acc -= 0.12487566 * (tex2Dlod(s, float4(uv + float2(0.0,  fp.y), 0.0, 0.0)).r
                       + tex2Dlod(s, float4(uv + float2(0.0, -fp.y), 0.0, 0.0)).r
                       + tex2Dlod(s, float4(uv + float2( fp.x, 0.0), 0.0, 0.0)).r
                       + tex2Dlod(s, float4(uv + float2(-fp.x, 0.0), 0.0, 0.0)).r);
    return saturate(acc);
}

float HCMotionMean9(float v[9])
{
    float s = 0.0;
    [unroll]
    for (int i = 0; i < 9; ++i)
        s += v[i];
    return s / 9.0;
}

float HCMotionZMSADFrom(float curr[9], float meanA, float prev[9])
{
    const float meanB = HCMotionMean9(prev);
    float err = 0.0;
    [unroll]
    for (int i = 0; i < 9; ++i)
        err += abs((curr[i] - meanA) - (prev[i] - meanB));
    return err / 9.0;
}

float HCMotionZMSADSample(float curr[9], float meanA, sampler2D sPrev, float2 uvPrev, float2 texel)
{
    float prev[9];
    [unroll]
    for (int i = 0; i < 9; ++i)
    {
        const int2 o = int2((i % 3) - 1, (i / 3) - 1);
        prev[i] = tex2Dlod(sPrev, float4(uvPrev + float2(o) * texel, 0.0, 0.0)).r;
    }
    return HCMotionZMSADFrom(curr, meanA, prev);
}

float HCMotionLKInside(float coordinate, float margin)
{
    return abs(coordinate - 0.5) <= 0.5 - margin ? 1.0 : 0.0;
}

float HCMotionSampleLkTile(float2 c)
{
    const float2 i0 = floor(c);
    const float2 f = c - i0;
    const int2 a = clamp(int2(i0), int2(0, 0), int2(15, 15));
    const int2 b = clamp(a + int2(1, 1), int2(0, 0), int2(15, 15));
    const float v00 = gMotionLkCurr[a.y * 16 + a.x];
    const float v10 = gMotionLkCurr[a.y * 16 + b.x];
    const float v01 = gMotionLkCurr[b.y * 16 + a.x];
    const float v11 = gMotionLkCurr[b.y * 16 + b.x];
    return lerp(lerp(v00, v10, f.x), lerp(v01, v11, f.x), f.y);
}

float HCMotionSampleLkDepth(float2 c)
{
    const float2 i0 = floor(c);
    const float2 f = c - i0;
    const int2 a = clamp(int2(i0), int2(0, 0), int2(15, 15));
    const int2 b = clamp(a + int2(1, 1), int2(0, 0), int2(15, 15));
    const float v00 = gMotionLkDepth[a.y * 16 + a.x];
    const float v10 = gMotionLkDepth[a.y * 16 + b.x];
    const float v01 = gMotionLkDepth[b.y * 16 + a.x];
    const float v11 = gMotionLkDepth[b.y * 16 + b.x];
    return lerp(lerp(v00, v10, f.x), lerp(v01, v11, f.x), f.y);
}

// Inverse-compositional Sophia solver at L0: decoupled diagonal Gauss-Newton curvature
// preconditioning, zero-mean photometric + shadow log-depth residuals, geometry-gated window,
// 3x3 local search seed and element-wise trust-region clipping (0.75 -> 0.45 -> 0.25 L0 texels).
// The 6x6 template and 4x4 window are rotated per pixel by the blue-noise stencil (0..60 degrees)
// so axis-aligned edges do not lock the gradient to one image axis. Outputs diagonal curvature for
// the uniqueness probe; the old 2x2 eigendecomposition is gone.
float2 HCMotionSophiaStepL0(sampler2D sPrevLuma, sampler2D sPrevDepthTex, float2 uv, float2 texel,
                            float2 flow, float2 anchor, int2 tileCenter, float2 tanHalf,
                            out float2 outCurvature)
{
    const int window = 4;
    const int size = 6;
    const float middle = 0.5 * float(window + 1);
    const float2 texels = flow / texel;
    const float2 shift = -0.5 * (texels - round(texels)) * texel;
    const float2 shiftTex = shift / texel;

    // Per-L0-pixel blue-noise angle in the 6-fold symmetric range [0, 60 degrees).
    const int2 bpix = int2(floor(uv * float2((float)HMOTION_W0, (float)HMOTION_H0)));
    const float randphi = tex2Dfetch(sHMotionBlueNoise, bpix & 511).r;
    float sinP;
    float cosP;
    sincos(randphi * 6.28318530718 / 6.0, sinP, cosP);
    const float2 axisU = float2(cosP, -sinP);
    const float2 axisV = float2(sinP, cosP);

    float values[36];
    float depths[36];
    [unroll]
    for (int k = 0; k < 36; ++k)
    {
        const float2 off = float2((float)(k % size), (float)(k / size)) - 0.5 * float(size - 1);
        const float2 tc = float2(tileCenter) + shiftTex + off.x * axisU + off.y * axisV;
        values[k] = HCMotionSampleLkTile(tc);
        depths[k] = HCMotionSampleLkDepth(tc);
    }
    const float centerLuma = HCMotionSampleLkTile(float2(tileCenter) + shiftTex);
    const float centerDepth = HCMotionSampleLkDepth(float2(tileCenter) + shiftTex);

    // Patch contrast over the 4x4 window (Launchpad's MAD gate): near-flat dark patches skip the
    // multi-step descent and let the spatial filter inpaint them from textured neighbours.
    float meanPreset = 0.0;
    [unroll]
    for (int j = 1; j <= window; ++j)
    [unroll]
    for (int i = 1; i <= window; ++i)
        meanPreset += values[j * size + i];
    meanPreset /= 16.0;
    float madPreset = 0.0;
    [unroll]
    for (int j = 1; j <= window; ++j)
    [unroll]
    for (int i = 1; i <= window; ++i)
        madPreset += abs(values[j * size + i] - meanPreset);
    madPreset /= 16.0;

    const float3 Pc = HCMotionViewPos(uv, centerDepth, tanHalf);
    const float3 Nc = HCMotionGetTileNrm(tileCenter - int2(2, 2));

    float sampleWeight[16];
    [unroll]
    for (int j = 1; j <= window; ++j)
    [unroll]
    for (int i = 1; i <= window; ++i)
    {
        const float2 off = float2((float)i, (float)j) - middle;
        const float2 imgOff = off.x * axisU + off.y * axisV;
        const float l = values[j * size + i];
        const float dSample = depths[j * size + i];
        const float dl = l - centerLuma;
        const int2 ts = int2(round(float2(tileCenter) + shiftTex + imgOff));
        const float2 uvS = uv + shift + imgOff * texel;
        const float3 Ps = HCMotionViewPos(uvS, dSample, tanHalf);
        const float3 Ns = HCMotionGetTileNrm(ts - int2(2, 2));
        const float wGeom = HCMotionGeomWeight(Pc, Nc, centerDepth, Ps, Ns, dSample);
        const float wDepth = HCMotionDepthWeight(centerDepth, dSample);
        sampleWeight[(j - 1) * window + i - 1] = exp(-dot(off, off) / (2.0 * HC_SOPHIA_SIGMA * HC_SOPHIA_SIGMA))
                                               * exp(-(dl * dl) / (2.0 * HC_LUMA_SIGMA * HC_LUMA_SIGMA))
                                               * wGeom * wDepth;
    }

    const float2 position0 = flow / texel;
    float inside0[16];
    [unroll]
    for (int j = 1; j <= window; ++j)
    [unroll]
    for (int i = 1; i <= window; ++i)
    {
        const float2 off = float2((float)i, (float)j) - middle;
        const float2 imgOff = off.x * axisU + off.y * axisV;
        const float2 at = uv + shift + (position0 + imgOff) * texel;
        inside0[(j - 1) * window + i - 1] = HCMotionLKInside(at.x, texel.x * HC_SOPHIA_BORDER)
                                          * HCMotionLKInside(at.y, texel.y * HC_SOPHIA_BORDER);
    }

    float weightSum = 0.0;
    float2 gradientMean = 0.0;
    float2 curvLuma = 0.0;
    float curvXY = 0.0;
    [unroll]
    for (int j = 1; j <= window; ++j)
    [unroll]
    for (int i = 1; i <= window; ++i)
    {
        const int idx = (j - 1) * window + i - 1;
        const float w = sampleWeight[idx] * inside0[idx];
        const float gU = 0.5 * (values[j * size + i + 1] - values[j * size + i - 1]);
        const float gV = 0.5 * (values[(j + 1) * size + i] - values[(j - 1) * size + i]);
        const float2 g = gU * axisU + gV * axisV;
        weightSum += w;
        gradientMean += w * g;
        curvLuma += w * (g * g);
        curvXY += w * (g.x * g.y);
    }

    outCurvature = float2(0.0, 0.0);
    if (weightSum < 1e-5)
        return position0 * texel;
    gradientMean /= weightSum;
    curvLuma = max(curvLuma / weightSum - gradientMean * gradientMean, 0.0);
    curvXY = curvXY / weightSum - gradientMean.x * gradientMean.y;

    float2 curv = curvLuma;
    const bool useDepthGrad = HCMotionDepthGeomValid(centerDepth) && ((curvLuma.x + curvLuma.y) < HC_SOPHIA_TRACE_SHADOW);
    if (useDepthGrad)
    {
        float2 curvDepth = 0.0;
        float curvDepthXY = 0.0;
        [unroll]
        for (int j = 1; j <= window; ++j)
        [unroll]
        for (int i = 1; i <= window; ++i)
        {
            const int idx = (j - 1) * window + i - 1;
            const float w = sampleWeight[idx] * inside0[idx];
            const float gdU = 0.125 * (depths[j * size + i + 1] - depths[j * size + i - 1]);
            const float gdV = 0.125 * (depths[(j + 1) * size + i] - depths[(j - 1) * size + i]);
            const float2 gd = gdU * axisU + gdV * axisV;
            curvDepth += w * (gd * gd);
            curvDepthXY += w * (gd.x * gd.y);
        }
        curv += curvDepth / weightSum;
        curvXY += curvDepthXY / weightSum;
    }

    outCurvature = curv;
    if (max(curv.x, curv.y) < 1e-12)
        return position0 * texel;

    const float trace = curv.x + curv.y;
    const float det = max(curv.x * curv.y - curvXY * curvXY, 0.0);
    const float cornerness = (4.0 * det) / max(trace * trace, 1e-12);
    const float aperture = HC_SOPHIA_APERTURE * (1.0 - cornerness) * trace;
    const float2 prior = HC_SOPHIA_PRIOR * curv + aperture + HC_SOPHIA_FLOOR;
    const float2 denom = max(curv + prior, 1e-8);
    const float2 target = anchor / texel;
    float2 position = position0;

    static const float trustRadius[3] = { 0.75, 0.45, 0.25 };
    const int numSteps = (madPreset < HC_SOPHIA_CONTRAST_MAD) ? 1 : 3;

    [loop]
    for (int n = 0; n < numSteps; ++n)
    {
        float inside[16];
        [unroll]
        for (int j = 1; j <= window; ++j)
        [unroll]
        for (int i = 1; i <= window; ++i)
        {
            const float2 off = float2((float)i, (float)j) - middle;
            const float2 imgOff = off.x * axisU + off.y * axisV;
            const float2 at = uv + shift + (position + imgOff) * texel;
            inside[(j - 1) * window + i - 1] = HCMotionLKInside(at.x, texel.x * HC_SOPHIA_BORDER)
                                             * HCMotionLKInside(at.y, texel.y * HC_SOPHIA_BORDER);
        }

        float errL[16];
        float errD[16];
        float meanE = 0.0;
        float meanEd = 0.0;
        float ssum = 0.0;
        [unroll]
        for (int j = 1; j <= window; ++j)
        [unroll]
        for (int i = 1; i <= window; ++i)
        {
            const int idx = (j - 1) * window + i - 1;
            const float2 off = float2((float)i, (float)j) - middle;
            const float2 imgOff = off.x * axisU + off.y * axisV;
            const float2 prevUV = uv + shift + (position + imgOff) * texel;
            const float w = sampleWeight[idx] * inside[idx];
            const float e = tex2Dlod(sPrevLuma, float4(prevUV, 0.0, 0.0)).r - values[j * size + i];
            errL[idx] = e;
            meanE += w * e;
            if (useDepthGrad)
            {
                const float ed = 0.25 * (tex2Dlod(sPrevDepthTex, float4(prevUV, 0.0, 0.0)).r - depths[j * size + i]);
                errD[idx] = ed;
                meanEd += w * ed;
            }
            else
                errD[idx] = 0.0;
            ssum += w;
        }
        if (ssum < 1e-5)
            return position * texel;
        meanE /= ssum;
        meanEd /= ssum;

        float2 gradObj = 0.0;
        [unroll]
        for (int j = 1; j <= window; ++j)
        [unroll]
        for (int i = 1; i <= window; ++i)
        {
            const int idx = (j - 1) * window + i - 1;
            const float w = sampleWeight[idx] * inside[idx];
            const float gU = 0.5 * (values[j * size + i + 1] - values[j * size + i - 1]);
            const float gV = 0.5 * (values[(j + 1) * size + i] - values[(j - 1) * size + i]);
            const float2 g = gU * axisU + gV * axisV - gradientMean;
            gradObj += w * g * (errL[idx] - meanE);
            if (useDepthGrad)
            {
                const float gdU = 0.125 * (depths[j * size + i + 1] - depths[j * size + i - 1]);
                const float gdV = 0.125 * (depths[(j + 1) * size + i] - depths[(j - 1) * size + i]);
                const float2 gd = gdU * axisU + gdV * axisV;
                gradObj += w * gd * (errD[idx] - meanEd);
            }
        }
        gradObj /= ssum;

        const float2 totalGrad = gradObj + prior * (position - target);
        const float2 step = clamp(totalGrad / denom, -trustRadius[n], trustRadius[n]);
        position -= step;
    }

    return position * texel;
}

/*==============================================================================
    Matching cost helpers (shared by the coarse and refine passes)
==============================================================================*/

float HCMotionCensusCandidateCost(uint curL[9], uint curD[9],
                                  sampler2D<uint> sPrevL, sampler2D<uint> sPrevD,
                                  sampler2D sPrevLumaDepth, int2 p, int2 cs, int2 off,
                                  float alpha, float Dc, float zeroBonus)
{
    float c = HCMotionCensusCostN(curL, sPrevL, p + off, cs);
    if (alpha > 0.0)
        c += alpha * HCMotionCensusCostN(curD, sPrevD, p + off, cs);
    if (Dc > HC_NO_DEPTH_LIMIT)
    {
        const float Dp = tex2Dfetch(sPrevLumaDepth, clamp(p + off, int2(0, 0), cs - 1)).g;
        c += HCMotionOcclusionPenalty(Dc, Dp);
    }
    if (off.x == 0 && off.y == 0)
        c = max(c - zeroBonus, 0.0);
    return c;
}

float HCMotionL0CandidateCost(float curLuma[9], float meanLuma, float curDepth[9],
                              sampler2D sPrevLuma, sampler2D sPrevDepth,
                              float2 uv, float2 cand, float2 texel,
                              float alpha, float Dc, float zeroBonus)
{
    float c = HCMotionZMSADSample(curLuma, meanLuma, sPrevLuma, uv + cand, texel);
    if (alpha > 0.0)
        c += alpha * HCMotionDepthZMSADSample(curDepth, sPrevDepth, uv + cand, texel);
    if (Dc > HC_NO_DEPTH_LIMIT)
    {
        const float Dp = tex2Dlod(sPrevDepth, float4(uv + cand, 0.0, 0.0)).r;
        c += HCMotionOcclusionPenalty(Dc, Dp);
    }
    if (dot(cand, cand) < 1e-12)
        c = max(c - zeroBonus, 0.0);
    return c;
}

/*==============================================================================
    Stages
==============================================================================*/

void HCMotionPrepare(int2 p)
{
    const float2 size = float2((float)HMOTION_W0, (float)HMOTION_H0);
    const float2 uv   = (float2(p) + 0.5) / size;
    const float2 tex  = float2(BUFFER_RCP_WIDTH, BUFFER_RCP_HEIGHT);
    const float3 c    = 0.25 * (tex2Dlod(sHMotionBack, float4(uv + float2(-tex.x, -tex.y), 0.0, 0.0)).rgb
                              + tex2Dlod(sHMotionBack, float4(uv + float2( tex.x, -tex.y), 0.0, 0.0)).rgb
                              + tex2Dlod(sHMotionBack, float4(uv + float2(-tex.x,  tex.y), 0.0, 0.0)).rgb
                              + tex2Dlod(sHMotionBack, float4(uv + float2( tex.x,  tex.y), 0.0, 0.0)).rgb);

    tex2Dstore(stHMotionCurrL0, p, float4(HCMotionLuma(c), 0.0, 0.0, 0.0));
    const float z = ReShade::GetLinearizedDepth(uv);
    tex2Dstore(stHMotionDepthCurrL0, p, float4(HCMotionDepthFromZ(z), 0.0, 0.0, 0.0));
}

float HCMotionDepthAverage4(float a, float b, float c, float d)
{
    float sum = 0.0;
    float n = 0.0;
    if (a > HC_NO_DEPTH_LIMIT) { sum += a; n += 1.0; }
    if (b > HC_NO_DEPTH_LIMIT) { sum += b; n += 1.0; }
    if (c > HC_NO_DEPTH_LIMIT) { sum += c; n += 1.0; }
    if (d > HC_NO_DEPTH_LIMIT) { sum += d; n += 1.0; }
    return (n > 0.0) ? sum / n : HC_DEPTH_SENTINEL;
}

void HCMotionDownL1(int2 p)
{
    const float2 src = float2((float)HMOTION_W0, (float)HMOTION_H0);
    const float2 uv  = (float2(p) * 2.0 + 1.0) / src;
    const int2 srcI  = int2(HMOTION_W0, HMOTION_H0);
    const int2 lim   = srcI - 1;
    const int2 b0    = clamp(p * 2, int2(0, 0), lim);
    const int2 b1    = clamp(p * 2 + int2(1, 1), int2(0, 0), lim);
    const int2 b10   = int2(b1.x, b0.y);
    const int2 b01   = int2(b0.x, b1.y);
    const float dc = HCMotionDepthAverage4(tex2Dfetch(sHMotionDepthCurrL0, b0).r, tex2Dfetch(sHMotionDepthCurrL0, b10).r,
                                           tex2Dfetch(sHMotionDepthCurrL0, b01).r, tex2Dfetch(sHMotionDepthCurrL0, b1).r);
    const float dp = HCMotionDepthAverage4(tex2Dfetch(sHMotionDepthPrevL0, b0).r, tex2Dfetch(sHMotionDepthPrevL0, b10).r,
                                           tex2Dfetch(sHMotionDepthPrevL0, b01).r, tex2Dfetch(sHMotionDepthPrevL0, b1).r);
    tex2Dstore(stHMotionCurrL1, p, float4(HCMotionDUSample(sHMotionCurrL0, uv, src), dc, 0.0, 0.0));
    tex2Dstore(stHMotionPrevL1, p, float4(HCMotionDUSample(sHMotionPrevL0, uv, src), dp, 0.0, 0.0));
}

void HCMotionDownL2(int2 p)
{
    const float2 src = float2((float)HMOTION_W1, (float)HMOTION_H1);
    const float2 uv  = (float2(p) * 2.0 + 1.0) / src;
    const int2 lim   = int2(HMOTION_W1 - 1, HMOTION_H1 - 1);
    const int2 b0    = clamp(p * 2, int2(0, 0), lim);
    const int2 b1    = clamp(p * 2 + int2(1, 1), int2(0, 0), lim);
    const int2 b10   = int2(b1.x, b0.y);
    const int2 b01   = int2(b0.x, b1.y);
    const float dc = HCMotionDepthAverage4(tex2Dfetch(sHMotionCurrL1, b0).g, tex2Dfetch(sHMotionCurrL1, b10).g,
                                           tex2Dfetch(sHMotionCurrL1, b01).g, tex2Dfetch(sHMotionCurrL1, b1).g);
    const float dp = HCMotionDepthAverage4(tex2Dfetch(sHMotionPrevL1, b0).g, tex2Dfetch(sHMotionPrevL1, b10).g,
                                           tex2Dfetch(sHMotionPrevL1, b01).g, tex2Dfetch(sHMotionPrevL1, b1).g);
    tex2Dstore(stHMotionCurrL2, p, float4(HCMotionDUSample(sHMotionCurrL1, uv, src), dc, 0.0, 0.0));
    tex2Dstore(stHMotionPrevL2, p, float4(HCMotionDUSample(sHMotionPrevL1, uv, src), dp, 0.0, 0.0));
}

void HCMotionDownL3(int2 p)
{
    const float2 src = float2((float)HMOTION_W2, (float)HMOTION_H2);
    const float2 uv  = (float2(p) * 2.0 + 1.0) / src;
    const int2 lim   = int2(HMOTION_W2 - 1, HMOTION_H2 - 1);
    const int2 b0    = clamp(p * 2, int2(0, 0), lim);
    const int2 b1    = clamp(p * 2 + int2(1, 1), int2(0, 0), lim);
    const int2 b10   = int2(b1.x, b0.y);
    const int2 b01   = int2(b0.x, b1.y);
    const float dc = HCMotionDepthAverage4(tex2Dfetch(sHMotionCurrL2, b0).g, tex2Dfetch(sHMotionCurrL2, b10).g,
                                           tex2Dfetch(sHMotionCurrL2, b01).g, tex2Dfetch(sHMotionCurrL2, b1).g);
    const float dp = HCMotionDepthAverage4(tex2Dfetch(sHMotionPrevL2, b0).g, tex2Dfetch(sHMotionPrevL2, b10).g,
                                           tex2Dfetch(sHMotionPrevL2, b01).g, tex2Dfetch(sHMotionPrevL2, b1).g);
    tex2Dstore(stHMotionCurrL3, p, float4(HCMotionDUSample(sHMotionCurrL2, uv, src), dc, 0.0, 0.0));
    tex2Dstore(stHMotionPrevL3, p, float4(HCMotionDUSample(sHMotionPrevL2, uv, src), dp, 0.0, 0.0));
}

void HCMotionDownL4(int2 p)
{
    const float2 src = float2((float)HMOTION_W3, (float)HMOTION_H3);
    const float2 uv  = (float2(p) * 2.0 + 1.0) / src;
    const int2 lim   = int2(HMOTION_W3 - 1, HMOTION_H3 - 1);
    const int2 b0    = clamp(p * 2, int2(0, 0), lim);
    const int2 b1    = clamp(p * 2 + int2(1, 1), int2(0, 0), lim);
    const int2 b10   = int2(b1.x, b0.y);
    const int2 b01   = int2(b0.x, b1.y);
    const float dc = HCMotionDepthAverage4(tex2Dfetch(sHMotionCurrL3, b0).g, tex2Dfetch(sHMotionCurrL3, b10).g,
                                           tex2Dfetch(sHMotionCurrL3, b01).g, tex2Dfetch(sHMotionCurrL3, b1).g);
    const float dp = HCMotionDepthAverage4(tex2Dfetch(sHMotionPrevL3, b0).g, tex2Dfetch(sHMotionPrevL3, b10).g,
                                           tex2Dfetch(sHMotionPrevL3, b01).g, tex2Dfetch(sHMotionPrevL3, b1).g);
    tex2Dstore(stHMotionCurrL4, p, float4(HCMotionDUSample(sHMotionCurrL3, uv, src), dc, 0.0, 0.0));
    tex2Dstore(stHMotionPrevL4, p, float4(HCMotionDUSample(sHMotionPrevL3, uv, src), dp, 0.0, 0.0));
}

void HCMotionCensusL1(int2 p)
{
    const int2 size = int2(HMOTION_W1, HMOTION_H1);
    const uint2 c = HCMotionCensusPair(sHMotionCurrL1, p, size);
    const uint2 pr = HCMotionCensusPair(sHMotionPrevL1, p, size);
    tex2Dstore(stHMotionCensusCurrL1, p, c.x);
    tex2Dstore(stHMotionCensusPrevL1, p, pr.x);
    tex2Dstore(stHMotionDepthCensusCurrL1, p, c.y);
    tex2Dstore(stHMotionDepthCensusPrevL1, p, pr.y);
}

void HCMotionCensusL2(int2 p)
{
    const int2 size = int2(HMOTION_W2, HMOTION_H2);
    const uint2 c = HCMotionCensusPair(sHMotionCurrL2, p, size);
    const uint2 pr = HCMotionCensusPair(sHMotionPrevL2, p, size);
    tex2Dstore(stHMotionCensusCurrL2, p, c.x);
    tex2Dstore(stHMotionCensusPrevL2, p, pr.x);
    tex2Dstore(stHMotionDepthCensusCurrL2, p, c.y);
    tex2Dstore(stHMotionDepthCensusPrevL2, p, pr.y);
}

void HCMotionCensusL3(int2 p)
{
    const int2 size = int2(HMOTION_W3, HMOTION_H3);
    const uint2 c = HCMotionCensusPair(sHMotionCurrL3, p, size);
    const uint2 pr = HCMotionCensusPair(sHMotionPrevL3, p, size);
    tex2Dstore(stHMotionCensusCurrL3, p, c.x);
    tex2Dstore(stHMotionCensusPrevL3, p, pr.x);
    tex2Dstore(stHMotionDepthCensusCurrL3, p, c.y);
    tex2Dstore(stHMotionDepthCensusPrevL3, p, pr.y);
}

void HCMotionCensusL4(int2 p)
{
    const int2 size = int2(HMOTION_W4, HMOTION_H4);
    const uint2 c = HCMotionCensusPair(sHMotionCurrL4, p, size);
    const uint2 pr = HCMotionCensusPair(sHMotionPrevL4, p, size);
    tex2Dstore(stHMotionCensusCurrL4, p, c.x);
    tex2Dstore(stHMotionCensusPrevL4, p, pr.x);
    tex2Dstore(stHMotionDepthCensusCurrL4, p, c.y);
    tex2Dstore(stHMotionDepthCensusPrevL4, p, pr.y);
}

void HCMotionMeanL4(int2 p)
{
    if (p.x != 0 || p.y != 0)
        return;
    float sum = 0.0;
    [loop]
    for (int y = 0; y < (int)HMOTION_H4; ++y)
    [loop]
    for (int x = 0; x < (int)HMOTION_W4; ++x)
        sum += tex2Dfetch(sHMotionCurrL4, int2(x, y)).r;
    const float mean = sum / ((float)HMOTION_W4 * (float)HMOTION_H4);
    const float prevMean = tex2Dfetch(sHMotionMeanL4Prev, int2(0, 0)).r;
    tex2Dstore(stHMotionMeanL4, int2(0, 0), float4(mean, 0.0, 0.0, 0.0));
    tex2Dstore(stHMotionSceneCut, int2(0, 0), float4(abs(mean - prevMean) > HC_SCENE_CUT_THRESHOLD ? 1.0 : 0.0, 0.0, 0.0, 0.0));
}

// L4: 7x7 exhaustive Census search (luma + depth relief) with zero motion and a depth-gated,
// confidence-weighted temporal seed; a frame-wide scene-cut flag suppresses the seed. The cost
// includes an occlusion-ordering penalty and a noise-floor zero bonus; there is no acceptance
// margin (the per-level propagation/filter and the final confidence handle coherence).
void HCMotionCoarse(int2 p, uint3 gtid)
{
    const int2 isize = int2(HMOTION_W4, HMOTION_H4);
    const float2 size = float2(isize);
    const float2 texel = 1.0 / size;
    const float2 uv = (float2(p) + 0.5) * texel;
    const uint flat = gtid.y * 8u + gtid.x;
    const int2 origin = p - int2(gtid.xy);
    const bool inRange = HCMotionInFrame(p, isize);

    if (!HCMotionHistoryValid())
    {
        if (inRange)
            tex2Dstore(stHMotionFlow4, p, float4(0.0, 0.0, 0.0, 0.0));
        return;
    }

    for (uint i = flat; i < 100u; i += 64u)
    {
        const int2 local = int2((int)(i % 10u), (int)(i / 10u)) - 1;
        const int2 c = clamp(origin + local, int2(0, 0), isize - 1);
        gMotionCoarseCurrCensus[i] = tex2Dfetch(sHMotionCensusCurrL4, c);
        gMotionCoarseCurrDepthCensus[i] = tex2Dfetch(sHMotionDepthCensusCurrL4, c);
        const float4 ld = tex2Dfetch(sHMotionCurrL4, c);
        gMotionCoarseCurrLuma[i] = ld.r;
        gMotionCoarseCurrDepth[i] = ld.g;
    }
    for (uint j = flat; j < 256u; j += 64u)
    {
        const int2 local = int2((int)(j % 16u), (int)(j / 16u)) - 4;
        const int2 c = clamp(origin + local, int2(0, 0), isize - 1);
        gMotionCoarsePrevCensus[j] = tex2Dfetch(sHMotionCensusPrevL4, c);
        gMotionCoarsePrevDepthCensus[j] = tex2Dfetch(sHMotionDepthCensusPrevL4, c);
    }

    barrier();

    if (!inRange)
        return;

    const float lumaC = gMotionCoarseCurrLuma[(gtid.y + 1) * 10 + (gtid.x + 1)];
    const float depthC = gMotionCoarseCurrDepth[(gtid.y + 1) * 10 + (gtid.x + 1)];
    float curLuma[9];
    float curDepth[9];
    uint curL[9];
    uint curD[9];
    [unroll]
    for (int dy = -1; dy <= 1; ++dy)
    [unroll]
    for (int dx = -1; dx <= 1; ++dx)
    {
        const int idx = (gtid.y + 1 + dy) * 10 + (gtid.x + 1 + dx);
        const int k = (dy + 1) * 3 + (dx + 1);
        curLuma[k] = gMotionCoarseCurrLuma[idx];
        curDepth[k] = gMotionCoarseCurrDepth[idx];
        curL[k] = gMotionCoarseCurrCensus[idx];
        curD[k] = gMotionCoarseCurrDepthCensus[idx];
    }
    const float meanLuma = HCMotionMean9(curLuma);
    float lumaMad = 0.0;
    [unroll]
    for (int q = 0; q < 9; ++q)
    {
        lumaMad += abs(curLuma[q] - meanLuma);
    }
    lumaMad /= 9.0;
    const float meanDepth = HCMotionDepthMean9(curDepth);
    float depthMad = 0.0;
    [unroll]
    for (int q = 0; q < 9; ++q)
    {
        depthMad += abs(curDepth[q] - meanDepth);
    }
    depthMad /= 9.0;

    const bool depthValid = HCMotionDepthGeomValid(depthC);
    const float alpha = HCMotionShadowAlpha(lumaMad, depthMad, depthValid);
    float zeroBonus = HC_ZERO_BONUS_CENSUS * saturate(1.0 - lumaMad / HC_ZERO_BONUS_MAD);
    const bool isSky = (depthC >= HC_SKY_DEPTH);
    if (isSky)
        zeroBonus = max(zeroBonus, 0.35 * HC_ZERO_BONUS_CENSUS);

    int2 bestOff = int2(0, 0);
    float bestCost = 1e9;

    [loop]
    for (int oy = -3; oy <= 3; ++oy)
    {
        [loop]
        for (int ox = -3; ox <= 3; ++ox)
        {
            if (isSky && (abs(ox) > 1 || abs(oy) > 1))
                continue;
            const int2 off = int2(ox, oy);
            uint prevL[9];
            uint prevD[9];
            [unroll]
            for (int py = -1; py <= 1; ++py)
            [unroll]
            for (int px = -1; px <= 1; ++px)
            {
                const int k = (py + 1) * 3 + (px + 1);
                const int2 idx = int2(gtid.xy) + int2(4, 4) + off + int2(px, py);
                prevL[k] = gMotionCoarsePrevCensus[idx.y * 16 + idx.x];
                prevD[k] = gMotionCoarsePrevDepthCensus[idx.y * 16 + idx.x];
            }
            float cost = HCMotionCensusCostFromN(curL, prevL);
            if (alpha > 0.0)
                cost += alpha * HCMotionCensusCostFromN(curD, prevD);
            if (depthC > HC_NO_DEPTH_LIMIT)
            {
                const float Dp = tex2Dfetch(sHMotionPrevL4, clamp(p + off, int2(0, 0), isize - 1)).g;
                cost += HCMotionOcclusionPenalty(depthC, Dp);
            }
            if (off.x == 0 && off.y == 0)
                cost = max(cost - zeroBonus, 0.0);
            if (cost < bestCost)
            {
                bestCost = cost;
                bestOff = off;
            }
        }
    }

    if (HCMotionSceneCutFlag() < 0.5)
    {
        float pfConf;
        const float2 pf = HCMotionPrevFlowSmooth(uv, HCMotionDepthAt(uv), pfConf);
        if (pfConf >= HC_MOTION_SEED_CONF)
        {
            const int2 po = int2(round(pf * size));
            // Offsets inside the 7x7 window were already scored from the shared tile; only a seed
            // beyond +-3 L4 texels needs the global previous descriptors.
            if (abs(po.x) > 3 || abs(po.y) > 3)
            {
                const float cost = HCMotionCensusCandidateCost(curL, curD, sHMotionCensusPrevL4, sHMotionDepthCensusPrevL4,
                                                               sHMotionPrevL4, p, isize, po, alpha, depthC, zeroBonus);
                if (cost < bestCost)
                {
                    bestCost = cost;
                    bestOff = po;
                }
            }
        }
    }

    tex2Dstore(stHMotionFlow4, p, float4(float2(bestOff) * texel, 0.0, 0.0));
}

// L3..L1: initial candidate tournament (zero, parent centre, four parent cardinals, depth-gated
// temporal seed), cooperative 10x10 tile fill, two checkerboard propagation iterations over the
// four immediate spatial neighbours (perspective-scaled on the same surface), then an error-guided
// 3x3 bilateral filter. Depth relief is blended in for low-luma-contrast patches with valid depth.
float2 HCMotionRefineCensus(int2 p, uint3 gtid,
                            sampler2D<uint> sCurrCensus, sampler2D<uint> sPrevCensus,
                            sampler2D<uint> sCurrDepthCensus, sampler2D<uint> sPrevDepthCensus,
                            sampler2D sCurrLumaDepth, sampler2D sPrevLumaDepth,
                            sampler2D sParent, float2 childSize, float2 parentSize)
{
    if (!HCMotionHistoryValid())
        return 0.0;

    const float2 texel = 1.0 / childSize;
    const float2 uv = (float2(p) + 0.5) * texel;
    const int2 cs = int2(childSize);
    const int2 ps = int2(parentSize);
    const uint flat = gtid.y * 8u + gtid.x;
    const int2 origin = p - int2(gtid.xy);
    const bool inRange = HCMotionInFrame(p, cs);
    const int2 tc = int2(gtid.xy) + 2;
    const int tcIdx = tc.y * 12 + tc.x;
    const float2 tanHalf = HCMotionTanHalfFov();

    for (uint i = flat; i < 144u; i += 64u)
    {
        const int2 local = int2((int)(i % 12u), (int)(i / 12u)) - 2;
        const int2 c = clamp(origin + local, int2(0, 0), cs - 1);
        const float4 ld = tex2Dfetch(sCurrLumaDepth, c);
        gMotionCurrTile[i] = ld.r;
        gMotionDepthTile[i] = ld.g;
        gMotionCensusTile[i] = tex2Dfetch(sCurrCensus, c);
        gMotionDepthCensusTile[i] = tex2Dfetch(sCurrDepthCensus, c);
    }

    barrier();
    HCMotionFillTileNormals(flat, origin, texel, tanHalf);

    uint curL[9];
    uint curD[9];
    float curLuma[9];
    float curDepth[9];
    float lumaC = 0.0;
    float depthC = HC_DEPTH_SENTINEL;
    float meanLuma = 0.0;
    float alpha = 0.0;
    float zeroBonus = 0.0;
    const float sceneCut = HCMotionSceneCutFlag();

    if (inRange)
    {
        lumaC = gMotionCurrTile[tcIdx];
        depthC = gMotionDepthTile[tcIdx];
        [unroll]
        for (int dy = -1; dy <= 1; ++dy)
        [unroll]
        for (int dx = -1; dx <= 1; ++dx)
        {
            const int t = (tc.y + dy) * 12 + (tc.x + dx);
            const int k = (dy + 1) * 3 + (dx + 1);
            curLuma[k] = gMotionCurrTile[t];
            curDepth[k] = gMotionDepthTile[t];
            curL[k] = gMotionCensusTile[t];
            curD[k] = gMotionDepthCensusTile[t];
        }
        meanLuma = HCMotionMean9(curLuma);
        float lumaMad = 0.0;
        [unroll]
        for (int q = 0; q < 9; ++q)
            lumaMad += abs(curLuma[q] - meanLuma);
        lumaMad /= 9.0;
        const float meanDepth = HCMotionDepthMean9(curDepth);
        float depthMad = 0.0;
        [unroll]
        for (int q = 0; q < 9; ++q)
            depthMad += abs(curDepth[q] - meanDepth);
        depthMad /= 9.0;
        alpha = HCMotionShadowAlpha(lumaMad, depthMad, HCMotionDepthGeomValid(depthC));
        zeroBonus = HC_ZERO_BONUS_CENSUS * saturate(1.0 - lumaMad / HC_ZERO_BONUS_MAD);
        if (depthC >= HC_SKY_DEPTH)
            zeroBonus = max(zeroBonus, 0.35 * HC_ZERO_BONUS_CENSUS);

        const int2 pc = clamp(int2(floor(uv * parentSize)), int2(0, 0), ps - 1);

        // Deduplicated initial candidates: zero, parent centre, four parent cardinals, temporal seed.
        int2 candOff[8];
        float2 candFlow[8];
        int candCount = 1;
        candOff[0] = int2(0, 0);
        candFlow[0] = float2(0.0, 0.0);

        const float2 centerFlow = tex2Dfetch(sParent, pc).xy;
        const int2 centerOff = int2(round(centerFlow * childSize));
        if (any(centerOff != int2(0, 0)))
        {
            candOff[candCount] = centerOff;
            candFlow[candCount] = centerFlow;
            candCount++;
        }

        [unroll]
        for (int n = 0; n < 4; ++n)
        {
            int2 o = int2(1, 0);
            if (n == 1) o = int2(-1, 0);
            else if (n == 2) o = int2(0, 1);
            else if (n == 3) o = int2(0, -1);
            const float2 cf = tex2Dfetch(sParent, clamp(pc + o, int2(0, 0), ps - 1)).xy;
            const int2 co = int2(round(cf * childSize));
            bool dup = false;
            [loop]
            for (int q = 0; q < candCount; ++q)
                if (any(co == candOff[q]))
                    dup = true;
            if (!dup)
            {
                candOff[candCount] = co;
                candFlow[candCount] = cf;
                candCount++;
            }
        }

        if (sceneCut < 0.5)
        {
            float pfConf;
            const float2 pf = HCMotionPrevFlowSmooth(uv, HCMotionDepthAt(uv), pfConf);
            if (pfConf >= HC_MOTION_SEED_CONF)
            {
                const int2 po = int2(round(pf * childSize));
                bool dup = false;
                [loop]
                for (int q = 0; q < candCount; ++q)
                    if (any(po == candOff[q]))
                        dup = true;
                if (!dup)
                {
                    candOff[candCount] = po;
                    candFlow[candCount] = pf;
                    candCount++;
                }
            }
        }

        float2 bestFlow = float2(0.0, 0.0);
        int2 bestOff = int2(0, 0);
        float bestCost = 1e9;
        [loop]
        for (int ci = 0; ci < candCount; ++ci)
        {
            const float cost = HCMotionCensusCandidateCost(curL, curD, sPrevCensus, sPrevDepthCensus, sPrevLumaDepth,
                                                           p, cs, candOff[ci], alpha, depthC, zeroBonus);
            if (cost < bestCost)
            {
                bestCost = cost;
                bestFlow = candFlow[ci];
                bestOff = candOff[ci];
            }
        }

        // Local 3x3 child-texel search around the winning seed: turns the coarse integer seed into
        // the finer capture step (L3 32 px, L2 16 px, L1 8 px at 1080p).
        const int2 seedOff = bestOff;
        [loop]
        for (int ly = -1; ly <= 1; ++ly)
        {
            [loop]
            for (int lx = -1; lx <= 1; ++lx)
            {
                if (lx == 0 && ly == 0)
                    continue;
                const int2 lo = seedOff + int2(lx, ly);
                bool dup = false;
                [loop]
                for (int q = 0; q < candCount; ++q)
                    if (any(lo == candOff[q]))
                        dup = true;
                if (dup)
                    continue;
                const float cost = HCMotionCensusCandidateCost(curL, curD, sPrevCensus, sPrevDepthCensus, sPrevLumaDepth,
                                                               p, cs, lo, alpha, depthC, zeroBonus);
                if (cost < bestCost)
                {
                    bestCost = cost;
                    bestFlow = float2(lo) * texel;
                    bestOff = lo;
                }
            }
        }

        gMotionFlowTile[tcIdx] = bestFlow;
        gMotionCostTile[tcIdx] = bestCost;
    }
    else
    {
        gMotionFlowTile[tcIdx] = float2(0.0, 0.0);
        gMotionCostTile[tcIdx] = 1e9;
    }

    // Cooperative fill of the 10x10 ring (cells 1..10 that are not the 8x8 centers) with the parent
    // flow and its evaluated cost; out-of-frame cells get a sentinel cost.
    for (uint idx = flat; idx < 100u; idx += 64u)
    {
        const int2 t = int2((int)(idx % 10u) + 1, (int)(idx / 10u) + 1);
        if (t.x >= 2 && t.x <= 9 && t.y >= 2 && t.y <= 9)
            continue;
        const int tIdx = t.y * 12 + t.x;
        const int2 cellPos = origin + (t - int2(2, 2));
        if (!HCMotionInFrame(cellPos, cs))
        {
            gMotionFlowTile[tIdx] = float2(0.0, 0.0);
            gMotionCostTile[tIdx] = 1e9;
            continue;
        }
        const float2 cellUv = (float2(cellPos) + 0.5) * texel;
        const int2 pc = clamp(int2(floor(cellUv * parentSize)), int2(0, 0), ps - 1);
        const float2 pFlow = tex2Dfetch(sParent, pc).xy;
        const int2 pOff = int2(round(pFlow * childSize));
        float pLuma[9];
        float pDepth[9];
        uint pL[9];
        uint pD[9];
        [unroll]
        for (int dy = -1; dy <= 1; ++dy)
        [unroll]
        for (int dx = -1; dx <= 1; ++dx)
        {
            const int tt = (t.y + dy) * 12 + (t.x + dx);
            const int k = (dy + 1) * 3 + (dx + 1);
            pLuma[k] = gMotionCurrTile[tt];
            pDepth[k] = gMotionDepthTile[tt];
            pL[k] = gMotionCensusTile[tt];
            pD[k] = gMotionDepthCensusTile[tt];
        }
        const float pMean = HCMotionMean9(pLuma);
        float pLumaMad = 0.0;
        [unroll]
        for (int q = 0; q < 9; ++q)
        {
            pLumaMad += abs(pLuma[q] - pMean);
        }
        pLumaMad /= 9.0;
        const float pMeanD = HCMotionDepthMean9(pDepth);
        float pDepthMad = 0.0;
        [unroll]
        for (int q = 0; q < 9; ++q)
        {
            pDepthMad += abs(pDepth[q] - pMeanD);
        }
        pDepthMad /= 9.0;
        const float pAlpha = HCMotionShadowAlpha(pLumaMad, pDepthMad, HCMotionDepthGeomValid(pDepth[4]));
        float pBonus = HC_ZERO_BONUS_CENSUS * saturate(1.0 - pLumaMad / HC_ZERO_BONUS_MAD);
        if (pDepth[4] >= HC_SKY_DEPTH)
            pBonus = max(pBonus, 0.35 * HC_ZERO_BONUS_CENSUS);
        const float pCost = HCMotionCensusCandidateCost(pL, pD, sPrevCensus, sPrevDepthCensus, sPrevLumaDepth,
                                                        cellPos, cs, pOff, pAlpha, pDepth[4], pBonus);
        const float zCost = HCMotionCensusCandidateCost(pL, pD, sPrevCensus, sPrevDepthCensus, sPrevLumaDepth,
                                                        cellPos, cs, int2(0, 0), pAlpha, pDepth[4], pBonus);
        gMotionFlowTile[tIdx] = (zCost <= pCost) ? float2(0.0, 0.0) : pFlow;
        gMotionCostTile[tIdx] = min(pCost, zCost);
    }

    barrier();

    // Two checkerboard propagation iterations. Every thread (in range or not) reaches the barriers.
    const int frameFlip = int(HC_FRAMECOUNT & 1u);
    for (int it = 0; it < 2; ++it)
    {
        for (int phase = 0; phase < 2; ++phase)
        {
            if (inRange && (((gtid.x + gtid.y) & 1u) == (((uint)phase) ^ ((uint)frameFlip))))
            {
                float bestCost = gMotionCostTile[tcIdx];
                float2 bestFlow = gMotionFlowTile[tcIdx];
                const float3 Pc = HCMotionTilePos(tc, uv, tc, texel, tanHalf);
                const float3 Nc = HCMotionGetTileNrm(tc);
                [loop]
                for (int q = 0; q < 4; ++q)
                {
                    const int2 o = HCMotionPropOffset(((it + frameFlip) & 1) != 0, q);
                    const int2 np = p + o;
                    const bool neighborValid = HCMotionInFrame(np, cs);
                    const int2 tn = tc + o;
                    const int nIdx = tn.y * 12 + tn.x;
                    const float lumaN = gMotionCurrTile[nIdx];
                    const float depthN = gMotionDepthTile[nIdx];
                    const float lumaW = exp(-(lumaC - lumaN) * (lumaC - lumaN) / (2.0 * HC_LUMA_SIGMA * HC_LUMA_SIGMA));
                    const float depthW = HCMotionDepthWeight(depthC, depthN);
                    const float3 Pn = HCMotionTilePos(tn, uv, tc, texel, tanHalf);
                    const float3 Nn = HCMotionGetTileNrm(tn);
                    const float geomW = HCMotionGeomWeight(Pc, Nc, depthC, Pn, Nn, depthN);
                    float2 fN = gMotionFlowTile[nIdx];
                    if (HCMotionDepthGeomValid(depthC) && HCMotionDepthGeomValid(depthN) && geomW > 0.5)
                        fN *= clamp(exp2(depthN - depthC), 0.75, 1.35);
                    const int2 offN = int2(round(fN * childSize));
                    const float costN = neighborValid
                        ? HCMotionCensusCandidateCost(curL, curD, sPrevCensus, sPrevDepthCensus, sPrevLumaDepth,
                                                      p, cs, offN, alpha, depthC, zeroBonus)
                        : 1e9;
                    const float penalty = HC_TILE_PENALTY_CENSUS * (1.0 - lumaW * depthW * geomW);
                    if (neighborValid && costN + penalty + HC_PROP_MARGIN_CENSUS < bestCost)
                    {
                        bestCost = costN;
                        bestFlow = fN;
                    }
                }
                gMotionFlowTile[tcIdx] = bestFlow;
                gMotionCostTile[tcIdx] = bestCost;
            }
            barrier();
        }
    }

    if (!inRange)
        return 0.0;

    // Error-guided 3x3 bilateral filter over the propagated tile.
    const float3 Pc = HCMotionTilePos(tc, uv, tc, texel, tanHalf);
    const float3 Nc = HCMotionGetTileNrm(tc);
    const float errC = max(gMotionCostTile[tcIdx], 0.0);
    float2 sum = 0.0;
    float wsum = 0.0;
    [unroll]
    for (int dy = -1; dy <= 1; ++dy)
    [unroll]
    for (int dx = -1; dx <= 1; ++dx)
    {
        const int2 cellPos = p + int2(dx, dy);
        const int2 t = tc + int2(dx, dy);
        const int tIdx = t.y * 12 + t.x;
        const float lj = gMotionCurrTile[tIdx];
        const float dj = gMotionDepthTile[tIdx];
        const float lumaW = exp(-(lumaC - lj) * (lumaC - lj) / (2.0 * HC_LUMA_SIGMA * HC_LUMA_SIGMA));
        const float depthW = HCMotionDepthWeight(depthC, dj);
        const float3 Pj = HCMotionTilePos(t, uv, tc, texel, tanHalf);
        const float3 Nj = HCMotionGetTileNrm(t);
        const float geomW = HCMotionGeomWeight(Pc, Nc, depthC, Pj, Nj, dj);
        const float errJ = max(gMotionCostTile[tIdx], 0.0);
        const float errRatio = 1.0 + log2(1.0 + max(0.0, errC / (errJ + 1e-5) - 0.5));
        const float w = lumaW * depthW * geomW * errRatio * (HCMotionInFrame(cellPos, cs) ? 1.0 : 0.0);
        sum += gMotionFlowTile[tIdx] * w;
        wsum += w;
    }
    return (wsum > 1e-6) ? sum / wsum : gMotionFlowTile[tcIdx];
}

// L0: initial tournament on ZMSAD (luma + log-depth relief) and occlusion ordering, cooperative
// 12x12 tile fill, two checkerboard propagation iterations, a geometry-weighted 3x3 anchor, the
// bilateral depth-geometry Sophia solver (with a shadow log-depth tensor), peak-ratio uniqueness and a
// final total cost stored for the filter's confidence and neighbour weights.
float2 HCMotionRefineL0(int2 p, uint3 gtid, sampler2D sCurrLuma, sampler2D sPrevLuma,
                        sampler2D sCurrDepth, sampler2D sPrevDepth, sampler2D sParent,
                        float2 childSize, float2 parentSize, out float uniq, out float totalCost)
{
    uniq = 1.0;
    totalCost = 0.0;
    if (!HCMotionHistoryValid())
        return 0.0;

    const float2 texel = 1.0 / childSize;
    const float2 uv = (float2(p) + 0.5) * texel;
    const int2 cs = int2(childSize);
    const int2 ps = int2(parentSize);
    const uint flat = gtid.y * 8u + gtid.x;
    const int2 origin = p - int2(gtid.xy);
    const bool inRange = HCMotionInFrame(p, cs);
    const int2 tc = int2(gtid.xy) + 2;
    const int tcIdx = tc.y * 12 + tc.x;
    const int2 lkTc = int2(gtid.xy) + 4;
    const float2 tanHalf = HCMotionTanHalfFov();

    for (uint i = flat; i < 144u; i += 64u)
    {
        const int2 local = int2((int)(i % 12u), (int)(i / 12u)) - 2;
        const int2 c = clamp(origin + local, int2(0, 0), cs - 1);
        gMotionCurrTile[i] = tex2Dfetch(sCurrLuma, c).r;
        gMotionDepthTile[i] = tex2Dfetch(sCurrDepth, c).r;
    }
    for (uint j = flat; j < 256u; j += 64u)
    {
        const int2 local = int2((int)(j % 16u), (int)(j / 16u)) - 4;
        const int2 c = clamp(origin + local, int2(0, 0), cs - 1);
        gMotionLkCurr[j] = tex2Dfetch(sCurrLuma, c).r;
        gMotionLkDepth[j] = tex2Dfetch(sCurrDepth, c).r;
    }

    barrier();
    HCMotionFillTileNormals(flat, origin, texel, tanHalf);

    float curLuma[9];
    float curDepth[9];
    float lumaC = 0.0;
    float depthC = HC_DEPTH_SENTINEL;
    float meanC = 0.0;
    float alpha = 0.0;
    float zeroBonus = 0.0;
    float lumaMadC = 0.0;
    float2 candFlow[24];
    float candCost[24];
    int candCount = 0;
    const float sceneCut = HCMotionSceneCutFlag();

    if (inRange)
    {
        lumaC = gMotionCurrTile[tcIdx];
        depthC = gMotionDepthTile[tcIdx];
        [unroll]
        for (int dy = -1; dy <= 1; ++dy)
        [unroll]
        for (int dx = -1; dx <= 1; ++dx)
        {
            const int t = (tc.y + dy) * 12 + (tc.x + dx);
            const int k = (dy + 1) * 3 + (dx + 1);
            curLuma[k] = gMotionCurrTile[t];
            curDepth[k] = gMotionDepthTile[t];
        }
        meanC = HCMotionMean9(curLuma);
        lumaMadC = 0.0;
        [unroll]
        for (int q = 0; q < 9; ++q)
        {
            lumaMadC += abs(curLuma[q] - meanC);
        }
        lumaMadC /= 9.0;
        const float meanD = HCMotionDepthMean9(curDepth);
        float depthMad = 0.0;
        [unroll]
        for (int q = 0; q < 9; ++q)
            depthMad += abs(curDepth[q] - meanD);
        depthMad /= 9.0;
        alpha = HCMotionShadowAlpha(lumaMadC, depthMad, HCMotionDepthGeomValid(depthC));
        zeroBonus = HC_ZERO_BONUS_ZMSAD * saturate(1.0 - lumaMadC / HC_ZERO_BONUS_MAD);
        if (depthC >= HC_SKY_DEPTH)
            zeroBonus = max(zeroBonus, 0.35 * HC_ZERO_BONUS_ZMSAD);

        // Deduplicated candidates: zero, parent centre, four parent cardinals, temporal seed.
        candFlow[candCount] = float2(0.0, 0.0);
        candCost[candCount] = 0.0;
        candCount++;

        float2 cohSum = 0.0;
        int cohCount = 1;
        const int2 pc = clamp(int2(floor(uv * parentSize)), int2(0, 0), ps - 1);
        const float2 centerFlow = tex2Dfetch(sParent, pc).xy;
        if (dot(centerFlow, centerFlow) > 1e-12)
        {
            // The first candidate is zero, and centerFlow is non-zero here, so it is unique.
            candFlow[candCount] = centerFlow;
            candCost[candCount] = 0.0;
            candCount++;
            cohSum += centerFlow;
            cohCount++;
        }

        [unroll]
        for (int n = 0; n < 4; ++n)
        {
            int2 o = int2(1, 0);
            if (n == 1) o = int2(-1, 0);
            else if (n == 2) o = int2(0, 1);
            else if (n == 3) o = int2(0, -1);
            const float2 cf = tex2Dfetch(sParent, clamp(pc + o, int2(0, 0), ps - 1)).xy;
            bool dup = false;
            [loop]
            for (int q = 0; q < candCount; ++q)
                if (dot(cf - candFlow[q], cf - candFlow[q]) < 1e-10)
                    dup = true;
            if (!dup)
            {
                candFlow[candCount] = cf;
                candCost[candCount] = 0.0;
                candCount++;
                cohSum += cf;
                cohCount++;
            }
        }

        if (sceneCut < 0.5)
        {
            float pfConf;
            const float2 pf = HCMotionPrevFlowSmooth(uv, HCMotionDepthAt(uv), pfConf);
            if (pfConf >= HC_MOTION_SEED_CONF)
            {
                bool dup = false;
                [loop]
                for (int q = 0; q < candCount; ++q)
                    if (dot(pf - candFlow[q], pf - candFlow[q]) < 1e-10)
                        dup = true;
                if (!dup)
                {
                    candFlow[candCount] = pf;
                    candCost[candCount] = 0.0;
                    candCount++;
                }
            }
        }

        const float2 neighborAvg = (cohCount > 0) ? cohSum / (float)cohCount : float2(0.0, 0.0);
        const float cohWeight = (lumaMadC < HC_COHERENCE_MAD) ? HC_COHERENCE_WEIGHT : 0.0;
        float2 bestFlow = float2(0.0, 0.0);
        float bestCost = 1e9;
        float bestAdj = 1e9;
        [loop]
        for (int ci = 0; ci < candCount; ++ci)
        {
            const float cost = HCMotionL0CandidateCost(curLuma, meanC, curDepth, sPrevLuma, sPrevDepth, uv,
                                                       candFlow[ci], texel, alpha, depthC, zeroBonus);
            candCost[ci] = cost;
            const float adj = cost + cohWeight * length((candFlow[ci] - neighborAvg) / texel);
            if (adj < bestAdj)
            {
                bestAdj = adj;
                bestCost = cost;
                bestFlow = candFlow[ci];
            }
        }

        // Local 3x3 L0-texel search around the winning seed, so Sophia starts within half an L0
        // texel of the true motion even when the coarse cascade is several pixels off.
        const float2 seedFlow = bestFlow;
        [loop]
        for (int ly = -1; ly <= 1; ++ly)
        {
            [loop]
            for (int lx = -1; lx <= 1; ++lx)
            {
                if (lx == 0 && ly == 0)
                    continue;
                const float2 cf = seedFlow + float2((float)lx, (float)ly) * texel;
                bool dup = false;
                [loop]
                for (int q = 0; q < candCount; ++q)
                    if (dot(cf - candFlow[q], cf - candFlow[q]) < 1e-10)
                        dup = true;
                if (dup)
                    continue;
                const float cost = HCMotionL0CandidateCost(curLuma, meanC, curDepth, sPrevLuma, sPrevDepth, uv,
                                                           cf, texel, alpha, depthC, zeroBonus);
                if (candCount < 24)
                {
                    candFlow[candCount] = cf;
                    candCost[candCount] = cost;
                    candCount++;
                }
                const float adj = cost + cohWeight * length((cf - neighborAvg) / texel);
                if (adj < bestAdj)
                {
                    bestAdj = adj;
                    bestCost = cost;
                    bestFlow = cf;
                }
            }
        }

        gMotionFlowTile[tcIdx] = bestFlow;
        gMotionCostTile[tcIdx] = bestCost;
    }
    else
    {
        gMotionFlowTile[tcIdx] = float2(0.0, 0.0);
        gMotionCostTile[tcIdx] = 1e9;
    }

    for (uint idx = flat; idx < 100u; idx += 64u)
    {
        const int2 t = int2((int)(idx % 10u) + 1, (int)(idx / 10u) + 1);
        if (t.x >= 2 && t.x <= 9 && t.y >= 2 && t.y <= 9)
            continue;
        const int tIdx = t.y * 12 + t.x;
        const int2 cellPos = origin + (t - int2(2, 2));
        if (!HCMotionInFrame(cellPos, cs))
        {
            gMotionFlowTile[tIdx] = float2(0.0, 0.0);
            gMotionCostTile[tIdx] = 1e9;
            continue;
        }
        float pLuma[9];
        float pDepth[9];
        [unroll]
        for (int dy = -1; dy <= 1; ++dy)
        [unroll]
        for (int dx = -1; dx <= 1; ++dx)
        {
            const int tt = (t.y + dy) * 12 + (t.x + dx);
            const int k = (dy + 1) * 3 + (dx + 1);
            pLuma[k] = gMotionCurrTile[tt];
            pDepth[k] = gMotionDepthTile[tt];
        }
        const float pMean = HCMotionMean9(pLuma);
        float pLumaMad = 0.0;
        [unroll]
        for (int q = 0; q < 9; ++q)
        {
            pLumaMad += abs(pLuma[q] - pMean);
        }
        pLumaMad /= 9.0;
        const float pMeanD = HCMotionDepthMean9(pDepth);
        float pDepthMad = 0.0;
        [unroll]
        for (int q = 0; q < 9; ++q)
        {
            pDepthMad += abs(pDepth[q] - pMeanD);
        }
        pDepthMad /= 9.0;
        const float pAlpha = HCMotionShadowAlpha(pLumaMad, pDepthMad, HCMotionDepthGeomValid(pDepth[4]));
        float pBonus = HC_ZERO_BONUS_ZMSAD * saturate(1.0 - pLumaMad / HC_ZERO_BONUS_MAD);
        if (pDepth[4] >= HC_SKY_DEPTH)
            pBonus = max(pBonus, 0.35 * HC_ZERO_BONUS_ZMSAD);
        const float2 cellUv = (float2(cellPos) + 0.5) * texel;
        const int2 pc = clamp(int2(floor(cellUv * parentSize)), int2(0, 0), ps - 1);
        const float2 pFlow = tex2Dfetch(sParent, pc).xy;
        const float pCost = HCMotionL0CandidateCost(pLuma, pMean, pDepth, sPrevLuma, sPrevDepth, cellUv,
                                                    pFlow, texel, pAlpha, pDepth[4], pBonus);
        const float zCost = HCMotionL0CandidateCost(pLuma, pMean, pDepth, sPrevLuma, sPrevDepth, cellUv,
                                                    float2(0.0, 0.0), texel, pAlpha, pDepth[4], pBonus);
        gMotionFlowTile[tIdx] = (zCost <= pCost) ? float2(0.0, 0.0) : pFlow;
        gMotionCostTile[tIdx] = min(pCost, zCost);
    }

    barrier();

    const int frameFlip = int(HC_FRAMECOUNT & 1u);
    for (int it = 0; it < 2; ++it)
    {
        for (int phase = 0; phase < 2; ++phase)
        {
            if (inRange && (((gtid.x + gtid.y) & 1u) == (((uint)phase) ^ ((uint)frameFlip))))
            {
                float bestCost = gMotionCostTile[tcIdx];
                float2 bestFlow = gMotionFlowTile[tcIdx];
                const float3 Pc = HCMotionTilePos(tc, uv, tc, texel, tanHalf);
                const float3 Nc = HCMotionGetTileNrm(tc);
                const bool diagonalPass = ((it + frameFlip) & 1) != 0;
                float2 nbSum = 0.0;
                int nbN = 0;
                [loop]
                for (int q = 0; q < 4; ++q)
                {
                    const int2 o = HCMotionPropOffset(diagonalPass, q);
                    if (HCMotionInFrame(p + o, cs))
                    {
                        const int2 tn = tc + o;
                        nbSum += gMotionFlowTile[tn.y * 12 + tn.x];
                        nbN++;
                    }
                }
                const float2 nbAvg = (nbN > 0) ? nbSum / (float)nbN : bestFlow;
                const float cohWeight = (lumaMadC < HC_COHERENCE_MAD) ? HC_COHERENCE_WEIGHT : 0.0;
                float bestAdj = bestCost + cohWeight * length((bestFlow - nbAvg) / texel);
                [loop]
                for (int q = 0; q < 4; ++q)
                {
                    const int2 o = HCMotionPropOffset(diagonalPass, q);
                    const int2 np = p + o;
                    const bool neighborValid = HCMotionInFrame(np, cs);
                    const int2 tn = tc + o;
                    const int nIdx = tn.y * 12 + tn.x;
                    const float lumaN = gMotionCurrTile[nIdx];
                    const float depthN = gMotionDepthTile[nIdx];
                    const float lumaW = exp(-(lumaC - lumaN) * (lumaC - lumaN) / (2.0 * HC_LUMA_SIGMA * HC_LUMA_SIGMA));
                    const float depthW = HCMotionDepthWeight(depthC, depthN);
                    const float3 Pn = HCMotionTilePos(tn, uv, tc, texel, tanHalf);
                    const float3 Nn = HCMotionGetTileNrm(tn);
                    const float geomW = HCMotionGeomWeight(Pc, Nc, depthC, Pn, Nn, depthN);
                    float2 fN = gMotionFlowTile[nIdx];
                    if (HCMotionDepthGeomValid(depthC) && HCMotionDepthGeomValid(depthN) && geomW > 0.5)
                        fN *= clamp(exp2(depthN - depthC), 0.75, 1.35);
                    const float costN = neighborValid
                        ? HCMotionL0CandidateCost(curLuma, meanC, curDepth, sPrevLuma, sPrevDepth, uv,
                                                  fN, texel, alpha, depthC, zeroBonus)
                        : 1e9;
                    const float penalty = HC_TILE_PENALTY_ZMSAD * (1.0 - lumaW * depthW * geomW);
                    const float cohN = cohWeight * length((fN - nbAvg) / texel);
                    if (neighborValid && costN + penalty + HC_PROP_MARGIN_ZMSAD + cohN < bestAdj)
                    {
                        bestCost = costN;
                        bestFlow = fN;
                        bestAdj = costN + cohN;
                    }
                }
                gMotionFlowTile[tcIdx] = bestFlow;
                gMotionCostTile[tcIdx] = bestCost;
            }
            barrier();
        }
    }

    if (!inRange)
        return 0.0;

    // Error-guided 3x3 bilateral filter (dark floor/arch denoise) and geometry-weighted anchor for
    // the tangential LK prior, computed from the same tile weights.
    const float3 Pc = HCMotionTilePos(tc, uv, tc, texel, tanHalf);
    const float3 Nc = HCMotionGetTileNrm(tc);
    const float errC = max(gMotionCostTile[tcIdx], 0.0);
    float2 anchorSum = 0.0;
    float anchorW = 0.0;
    float2 filtSum = 0.0;
    float filtW = 0.0;
    [unroll]
    for (int dy = -1; dy <= 1; ++dy)
    [unroll]
    for (int dx = -1; dx <= 1; ++dx)
    {
        const int2 cellPos = p + int2(dx, dy);
        const int2 t = tc + int2(dx, dy);
        const int tIdx = t.y * 12 + t.x;
        const float lj = gMotionCurrTile[tIdx];
        const float dj = gMotionDepthTile[tIdx];
        const float lumaW = exp(-(lumaC - lj) * (lumaC - lj) / (2.0 * HC_LUMA_SIGMA * HC_LUMA_SIGMA));
        const float depthW = HCMotionDepthWeight(depthC, dj);
        const float3 Pj = HCMotionTilePos(t, uv, tc, texel, tanHalf);
        const float3 Nj = HCMotionGetTileNrm(t);
        const float geomW = HCMotionGeomWeight(Pc, Nc, depthC, Pj, Nj, dj);
        const float w = lumaW * depthW * geomW * (HCMotionInFrame(cellPos, cs) ? 1.0 : 0.0);
        anchorSum += gMotionFlowTile[tIdx] * w;
        anchorW += w;
        const float errJ = max(gMotionCostTile[tIdx], 0.0);
        const float errRatio = 1.0 + log2(1.0 + max(0.0, errC / (errJ + 1e-5) - 0.5));
        filtSum += gMotionFlowTile[tIdx] * w * errRatio;
        filtW += w * errRatio;
    }
    const float2 anchorFlow = (anchorW > 1e-6) ? anchorSum / anchorW : gMotionFlowTile[tcIdx];
    const float2 filteredFlow = (filtW > 1e-6) ? filtSum / filtW : gMotionFlowTile[tcIdx];

    float2 flow = filteredFlow;
    float2 curv;
    flow = HCMotionSophiaStepL0(sPrevLuma, sPrevDepth, uv, texel, flow, anchorFlow, lkTc, tanHalf, curv);

    totalCost = HCMotionL0CandidateCost(curLuma, meanC, curDepth, sPrevLuma, sPrevDepth, uv,
                                        flow, texel, alpha, depthC, zeroBonus);

    float farCost = 1e9;
    {
        [loop]
        for (int ci = 0; ci < candCount; ++ci)
            if (length((candFlow[ci] - flow) * childSize) >= 0.9)
                farCost = min(farCost, candCost[ci]);

        if (farCost > 1e8 && max(curv.x, curv.y) > 1e-6)
        {
            const float2 probeAxis = (curv.x >= curv.y) ? float2(1.0, 0.0) : float2(0.0, 1.0);
            const float2 cPosFlow = flow + 2.0 * probeAxis * texel;
            const float2 cNegFlow = flow - 2.0 * probeAxis * texel;
            const float cPos = HCMotionL0CandidateCost(curLuma, meanC, curDepth, sPrevLuma, sPrevDepth, uv,
                                                       cPosFlow, texel, alpha, depthC, zeroBonus);
            const float cNeg = HCMotionL0CandidateCost(curLuma, meanC, curDepth, sPrevLuma, sPrevDepth, uv,
                                                       cNegFlow, texel, alpha, depthC, zeroBonus);
            farCost = min(cPos, cNeg);
        }
    }
    uniq = (farCost > 1e8) ? 1.0 : saturate((farCost - totalCost) / (farCost + HC_UNIQ_EPS));

    return flow;
}

// Final L0 filter: confidence-weighted soft 3x3 vector median (luma, log-depth and view-space
// geometry weights), confidence from the residual cost, floored uniqueness and the warped log-depth
// occlusion gate (with a flow-jump fallback when depth is unavailable), then history/depth/stamp
// updates for the next frame.
void HCMotionFilter(int2 p, uint3 gtid)
{
    const int2 isize = int2(HMOTION_W0, HMOTION_H0);
    const float2 size = float2(isize);
    const float2 texel = 1.0 / size;
    const float2 uv = (float2(p) + 0.5) * texel;
    const uint flat = gtid.y * 8u + gtid.x;
    const int2 origin = p - int2(gtid.xy);
    const bool inRange = HCMotionInFrame(p, isize);

    if (!HCMotionHistoryValid())
    {
        if (inRange)
        {
            const float luma = tex2Dfetch(sHMotionCurrL0, p).r;
            tex2Dstore(stHC_MotionFlow, p, float4(0.0, 0.0, 0.0, luma));
            tex2Dstore(stHMotionNormalL0, p, float4(0.0, 0.0, -1.0, 0.0));
        }
        return;
    }

    const float2 tanHalf = HCMotionTanHalfFov();

    for (uint i = flat; i < 144u; i += 64u)
    {
        const int2 local = int2((int)(i % 12u), (int)(i / 12u)) - 2;
        const int2 c = clamp(origin + local, int2(0, 0), isize - 1);
        gMotionCurrTile[i] = tex2Dfetch(sHMotionCurrL0, c).r;
        gMotionDepthTile[i] = tex2Dfetch(sHMotionDepthCurrL0, c).r;
        const float4 f = tex2Dfetch(sHMotionFlow0Raw, c);
        gMotionFlowTile[i] = f.xy;
        gMotionCostTile[i] = f.z;
        gMotionUniqTile[i] = f.w;
    }

    barrier();
    HCMotionFillTileNormals(flat, origin, texel, tanHalf);
    barrier();

    if (!inRange)
        return;

    const int2 tc = int2(gtid.xy) + 2;
    const int tcIdx = tc.y * 12 + tc.x;
    const float lumaC = gMotionCurrTile[tcIdx];
    const float depthC = gMotionDepthTile[tcIdx];
    const float2 pxScale = float2((float)BUFFER_WIDTH, (float)BUFFER_HEIGHT);
    const float3 Pc = HCMotionTilePos(tc, uv, tc, texel, tanHalf);
    const float3 Nc = HCMotionGetTileNrm(tc);

    float2 medFlow[9];
    float medW[9];
    int medValid[9];
    [unroll]
    for (int dy = -1; dy <= 1; ++dy)
    [unroll]
    for (int dx = -1; dx <= 1; ++dx)
    {
        const int j = (dy + 1) * 3 + (dx + 1);
        const int2 cellPos = p + int2(dx, dy);
        const int2 t = tc + int2(dx, dy);
        const int tIdx = t.y * 12 + t.x;
        medValid[j] = HCMotionInFrame(cellPos, isize) ? 1 : 0;
        if (medValid[j])
        {
            const float lj = gMotionCurrTile[tIdx];
            const float dj = gMotionDepthTile[tIdx];
            const float lumaW = exp(-(lumaC - lj) * (lumaC - lj) / (2.0 * HC_LUMA_SIGMA * HC_LUMA_SIGMA));
            const float depthW = HCMotionDepthWeight(depthC, dj);
            const float3 Pj = HCMotionTilePos(t, uv, tc, texel, tanHalf);
            const float3 Nj = HCMotionGetTileNrm(t);
            const float geomW = HCMotionGeomWeight(Pc, Nc, depthC, Pj, Nj, dj);
            const float preConf = exp(-HC_RESIDUAL_CONF_GAIN * max(gMotionCostTile[tIdx], 0.0))
                                * lerp(HC_UNIQ_FLOOR, 1.0, saturate(gMotionUniqTile[tIdx]));
            medW[j] = lumaW * depthW * geomW * (0.1 + preConf);
            medFlow[j] = gMotionFlowTile[tIdx];
        }
        else
        {
            medW[j] = 0.0;
            medFlow[j] = float2(0.0, 0.0);
        }
    }

    float bestScore = 1e9;
    float2 flow = gMotionFlowTile[tcIdx];
    [loop]
    for (int i = 0; i < 9; ++i)
    {
        if (!medValid[i])
            continue;
        const float2 vi = medFlow[i];
        float score = 0.0;
        [unroll]
        for (int j = 0; j < 9; ++j)
            score += medW[j] * length((vi - medFlow[j]) * pxScale);
        if (score < bestScore)
        {
            bestScore = score;
            flow = vi;
        }
    }

    float currL[9];
    float currD[9];
    [unroll]
    for (int dy = -1; dy <= 1; ++dy)
    [unroll]
    for (int dx = -1; dx <= 1; ++dx)
    {
        const int t = (tc.y + dy) * 12 + (tc.x + dx);
        const int k = (dy + 1) * 3 + (dx + 1);
        currL[k] = gMotionCurrTile[t];
        currD[k] = gMotionDepthTile[t];
    }
    const float meanL = HCMotionMean9(currL);
    const float meanD = HCMotionDepthMean9(currD);
    float lumaMad = 0.0;
    float depthMad = 0.0;
    [unroll]
    for (int q = 0; q < 9; ++q)
    {
        lumaMad += abs(currL[q] - meanL);
        depthMad += abs(currD[q] - meanD);
    }
    lumaMad /= 9.0;
    depthMad /= 9.0;
    const float alpha = HCMotionShadowAlpha(lumaMad, depthMad, HCMotionDepthGeomValid(depthC));

    float prevL[9];
    [unroll]
    for (int py = -1; py <= 1; ++py)
    [unroll]
    for (int px = -1; px <= 1; ++px)
    {
        const int k = (py + 1) * 3 + (px + 1);
        const float2 at = uv + flow + float2((float)px, (float)py) * texel;
        prevL[k] = tex2Dlod(sHMotionPrevL0, float4(at, 0.0, 0.0)).r;
    }
    const float residual = HCMotionZMSADFrom(currL, meanL, prevL);
    float totalC = residual;
    if (alpha > 0.0)
    {
        float prevD[9];
        [unroll]
        for (int py = -1; py <= 1; ++py)
        [unroll]
        for (int px = -1; px <= 1; ++px)
        {
            const int k = (py + 1) * 3 + (px + 1);
            const float2 at = uv + flow + float2((float)px, (float)py) * texel;
            prevD[k] = tex2Dlod(sHMotionDepthPrevL0, float4(at, 0.0, 0.0)).r;
        }
        totalC += alpha * HCMotionDepthZMSADFrom(currD, prevD);
    }

    const float resFactor = exp(-HC_RESIDUAL_CONF_GAIN * max(totalC, 0.0));
    const float cUniq = lerp(HC_UNIQ_FLOOR, 1.0, saturate(gMotionUniqTile[tcIdx]));

    float cOcc = 1.0;
    const float depthWarp = tex2Dlod(sHMotionDepthPrevL0, float4(uv + flow, 0.0, 0.0)).r;
    if (depthC > HC_NO_DEPTH_LIMIT && depthWarp > HC_NO_DEPTH_LIMIT)
    {
        const float dOcc = max(0.0, depthC - depthWarp - HC_DEPTH_DISOCC_TOL);
        cOcc = exp(-(dOcc * dOcc) / (2.0 * HC_DEPTH_DISOCC_SIGMA * HC_DEPTH_DISOCC_SIGMA));
    }
    else
    {
        float jumpPx = 0.0;
        [unroll]
        for (int q = 0; q < 4; ++q)
        {
            int2 o = int2(-1, 0);
            if (q == 1) o = int2(1, 0);
            else if (q == 2) o = int2(0, -1);
            else if (q == 3) o = int2(0, 1);
            const int2 t = tc + o;
            if (HCMotionInFrame(p + o, isize))
                jumpPx = max(jumpPx, length((flow - gMotionFlowTile[t.y * 12 + t.x]) * pxScale));
        }
        cOcc = saturate(1.0 - max(0.0, jumpPx - 4.0) / 16.0);
    }

    const float confidence = saturate(resFactor * cUniq * cOcc);

    tex2Dstore(stHC_MotionFlow, p, float4(flow, confidence, lumaC));
    tex2Dstore(stHMotionNormalL0, p, float4(Nc, HCMotionDepthGeomValid(depthC) ? 1.0 : 0.0));
}

// History is written in its own pass, after the filter has finished reading the previous frame's
// luma/depth (the filter samples those at uv + flow). Merging this into the filter would bind the
// same history texture as an SRV and a UAV in one dispatch and race writes against neighbour reads.
void HCMotionCommit(int2 p)
{
    const float4 f = tex2Dfetch(sHC_MotionFlow, p);
    const float luma = tex2Dfetch(sHMotionCurrL0, p).r;
    const float depth = tex2Dfetch(sHMotionDepthCurrL0, p).r;

    tex2Dstore(stHMotionPrevL0, p, float4(luma, f.x, f.y, f.z));
    tex2Dstore(stHMotionDepthPrevL0, p, float4(depth, 0.0, 0.0, 0.0));

    if (p.x == 0 && p.y == 0)
    {
        tex2Dstore(stHC_MotionStamp, int2(0, 0), float4((float)((HC_FRAMECOUNT & 0xFFFFFu) + 1u),
                                                        (float)((HC_FRAMECOUNT >> 20) & 0xFFFFu), 0.0, 0.0));
        tex2Dstore(stHMotionMeanL4Prev, int2(0, 0), float4(tex2Dfetch(sHMotionMeanL4, int2(0, 0)).r, 0.0, 0.0, 0.0));
    }
}

// Full-resolution view-space normal from the game's depth buffer (center plus four one-texel
// neighbours). Uses the same camera/FOV reconstruction as the estimator.
float3 HCMotionReconstructNormalFull(float2 uv, float zFull)
{
    const float2 texel = float2(BUFFER_RCP_WIDTH, BUFFER_RCP_HEIGHT);
    const float Dc = HCMotionDepthFromZ(zFull);
    const float Dl = HCMotionDepthFromZ(ReShade::GetLinearizedDepth(uv - float2(texel.x, 0.0)));
    const float Dr = HCMotionDepthFromZ(ReShade::GetLinearizedDepth(uv + float2(texel.x, 0.0)));
    const float Du = HCMotionDepthFromZ(ReShade::GetLinearizedDepth(uv - float2(0.0, texel.y)));
    const float Dd = HCMotionDepthFromZ(ReShade::GetLinearizedDepth(uv + float2(0.0, texel.y)));
    return HCMotionDepthNormal(uv, Dc, Dl, Dr, Du, Dd, texel, HCMotionTanHalfFov());
}

// Full-res depth/normal-guided upsample of the quarter-res field (the final pixel pass). It uses a
// 2x2 L0 footprint, a 2x2 local linear regression of the flow on the depth guide (clamped to the
// footprint's flow range), a low-contrast loss factor on the confidence weight, a 3x3 nearest-depth
// fallback for thin silhouettes, and the current-frame depth key. HMOTION_W0/H0 is 1/4 res in this
// pipeline, so the footprint is 8x8 full-res pixels.
float4 HCMotionUpsampleFlow(float2 uv)
{
    const float2 screen = float2((float)BUFFER_WIDTH, (float)BUFFER_HEIGHT);
    const float zFull = ReShade::GetLinearizedDepth(uv);
    const float Dfull = HCMotionDepthFromZ(zFull);
    const bool fullValid = HCMotionDepthGeomValid(Dfull);
    const float3 nFull = HCMotionReconstructNormalFull(uv, zFull);
    const float3 enc = tex2Dlod(sHMotionBack, float4(uv, 0.0, 0.0)).rgb;
    const float fullLuma = HCMotionLuma(enc);

    const float2 l0Size = float2((float)HMOTION_W0, (float)HMOTION_H0);
    const float2 l0Coord = uv * l0Size - 0.5;
    const int2 baseTc = int2(floor(l0Coord));
    const float2 f = l0Coord - float2(baseTc);
    const int2 lim = int2(HMOTION_W0 - 1, HMOTION_H0 - 1);

    float4 data[4];
    float D[4];
    float3 nrm[4];
    float wBil[4];
    [unroll]
    for (int j = 0; j <= 1; ++j)
    [unroll]
    for (int i = 0; i <= 1; ++i)
    {
        const int k = j * 2 + i;
        const int2 tc = clamp(baseTc + int2(i, j), int2(0, 0), lim);
        data[k] = tex2Dfetch(sHC_MotionFlow, tc);
        D[k] = tex2Dfetch(sHMotionDepthCurrL0, tc).r;
        nrm[k] = tex2Dfetch(sHMotionNormalL0, tc).xyz;
        wBil[k] = ((i == 0) ? (1.0 - f.x) : f.x) * ((j == 0) ? (1.0 - f.y) : f.y);
    }

    const float meanL = 0.25 * (data[0].w + data[1].w + data[2].w + data[3].w);
    const float madL = 0.25 * (abs(data[0].w - meanL) + abs(data[1].w - meanL)
                             + abs(data[2].w - meanL) + abs(data[3].w - meanL));
    // Launchpad's low-contrast loss penalty, expressed as the equivalent 0.25 confidence-weight
    // factor at full low contrast (its +0.5 loss enters exp2(-4*loss)).
    const float lowFactor = lerp(1.0, 0.25, saturate(1.0 - madL * 255.0));

    float2 m0 = 0.0;
    float2 m1 = 0.0;
    float g0 = 0.0;
    float g1 = 0.0;
    float wsum = 0.0;
    float confSum = 0.0;
    float2 minFlow = float2(1e9, 1e9);
    float2 maxFlow = float2(-1e9, -1e9);

    [unroll]
    for (int k = 0; k < 4; ++k)
    {
        const float wLuma = exp2(-16.0 * abs(fullLuma - data[k].w));
        float wGeom = 1.0;
        const bool l0Valid = HCMotionDepthGeomValid(D[k]);
        if (!fullValid && !l0Valid)
            wGeom = 1.0;
        else if (fullValid != l0Valid)
            wGeom = 0.001;
        else
        {
            const float zL0 = exp2(D[k]);
            const float wZ = exp(-abs(zFull - zL0) / (0.01 * zFull + 1e-4));
            const float wN = pow(saturate(dot(nFull, nrm[k])), 4.0);
            wGeom = wZ * wN;
        }
        const float wConf = max(data[k].z * lowFactor, 0.05);
        const float w = wBil[k] * wLuma * wGeom * wConf;
        const float g = exp2(D[k]);
        m0 += data[k].xy * w;
        m1 += data[k].xy * (g * w);
        g0 += g * w;
        g1 += (g * g) * w;
        wsum += w;
        confSum += data[k].z * w;
        minFlow = min(minFlow, data[k].xy);
        maxFlow = max(maxFlow, data[k].xy);
    }

    if (wsum > 1e-4)
    {
        m0 /= wsum;
        m1 /= wsum;
        g0 /= wsum;
        g1 /= wsum;
        const float a00 = 1.0 + 1e-5;
        const float a01 = g0;
        const float a11 = g1 + 1e-5;
        const float det = a00 * a11 - a01 * a01;
        if (abs(det) > 1e-8)
        {
            const float2 a = (a11 * m0 - a01 * m1) / det;
            const float2 b = (a00 * m1 - a01 * m0) / det;
            const float2 flowOut = clamp(a + b * zFull, minFlow, maxFlow);
            return float4(flowOut, saturate(confSum / wsum), zFull);
        }
        return float4(m0, saturate(confSum / wsum), zFull);
    }

    // Thin silhouette: pick the nearest L0 cell by depth error.
    float bestErr = 1e9;
    float2 flow = float2(0.0, 0.0);
    float conf = 0.0;
    [unroll]
    for (int dy = -1; dy <= 1; ++dy)
    [unroll]
    for (int dx = -1; dx <= 1; ++dx)
    {
        const int2 tc = clamp(baseTc + int2(dx, dy), int2(0, 0), lim);
        const float4 d = tex2Dfetch(sHC_MotionFlow, tc);
        const float dl0 = tex2Dfetch(sHMotionDepthCurrL0, tc).r;
        const float err = abs(zFull - exp2(dl0));
        if (err < bestErr)
        {
            bestErr = err;
            flow = d.xy;
            conf = d.z;
        }
    }
    return float4(flow, conf, zFull);
}

#if HC_MOTION_DEBUG
/*==============================================================================
    Debug helpers (compiled out unless HC_MOTION_DEBUG=1)

    Waterfall of the debug menu: 1 Motion Vectors (arrows over the scene), 2 Flow Field
    (direction/magnitude color field), 3 Motion Confidence (heat), 4 Warp Check (backward
    warp of the previous luma with residual tint), 5 Motion Split (2x2: arrows / warp / field /
    confidence), 6 Coarse Field (L4 1/64). All values are display sRGB; the caller encodes them.
==============================================================================*/

float3 HCMotionToColor(float2 flowUv)
{
    const float2 px = flowUv * float2((float)BUFFER_WIDTH, (float)BUFFER_HEIGHT);
    const float angle = atan2(-px.y, -px.x) / 6.28318530718 + 0.5;   // forward motion = -backward flow
    const float raw = length(px) / 15.0;
    const float compressed = raw / (1.0 + raw * 1.4);
    const float boosted = pow(max(compressed, 0.0), 0.5);
    const float mag = saturate(lerp(compressed, boosted, saturate(raw * 3.0)));

    const float4 K = float4(1.0, 2.0 / 3.0, 1.0 / 3.0, 3.0);
    const float3 hsv = float3(angle, 1.0, mag);
    const float3 p = abs(frac(hsv.xxx + K.xyz) * 6.0 - K.www);
    return hsv.z * lerp(K.xxx, clamp(p - K.xxx, 0.0, 1.0), hsv.y) + 0.1;
}

float3 HCMotionConfidenceColor(float conf)
{
    const float c = saturate(conf);
    return (c < 0.5)
        ? lerp(float3(1.0, 0.0, 0.0), float3(1.0, 1.0, 0.0), c * 2.0)
        : lerp(float3(1.0, 1.0, 0.0), float3(0.0, 1.0, 0.0), (c - 0.5) * 2.0);
}

// Sparse anti-aliased arrow grid over the scene (the Lumenite DrawMotionVectors shape), 16 px
// lattice nodes, 5x5 nodes considered per pixel, arrows from the full-res upsampled field at the
// node. Only nodes with at least 0.35 px of motion draw; static geometry draws nothing, so the
// overlay has no stationary dot lattice.
float3 HCMotionDebugArrows(float2 uv, float3 sceneSrgb)
{
    const float2 screen = float2((float)BUFFER_WIDTH, (float)BUFFER_HEIGHT);
    const float2 pixelPos = uv * screen;

    const float  gridSpacing = 16.0;
    const float2 g = pixelPos / gridSpacing;

    float  bestCov = 0.0;
    float3 bestColor = float3(0.0, 0.0, 0.0);

    const float2 baseNode = round(g);
    [loop]
    for (int ny = -2; ny <= 2; ++ny)
    [loop]
    for (int nx = -2; nx <= 2; ++nx)
    {
        const float2 rootPx = (baseNode + float2((float)nx, (float)ny)) * gridSpacing;
        const float2 rootUV = rootPx / screen;
        const float2 motion = HCMotionSampleFlow(rootUV, 0.0);
        const float2 motionPx = motion * screen;
        const float  magPx = length(motionPx);
        const bool   valid = magPx >= 0.35;

        const float  len = clamp(magPx * 2.5, 7.0, 30.0);
        const float2 fwd = -motionPx / (magPx + 1e-6);          // forward for the picture
        const float2 tip = rootPx + fwd * len;
        const float2 perp = float2(-fwd.y, fwd.x);
        const float2 shaftEnd = rootPx + fwd * max(len - 6.0, 0.0);

        const float2 pa = pixelPos - rootPx;
        const float2 ba = shaftEnd - rootPx;
        const float  h = saturate(dot(pa, ba) / (dot(ba, ba) + 1e-6));
        const float  dShaft = length(pa - ba * h);
        const float  covShaft = 1.0 - smoothstep(1.5 - 0.9, 1.5 + 0.9, dShaft);

        const float2 toTip = pixelPos - tip;
        const float  along = dot(toTip, -fwd);
        const float  side = abs(dot(toTip, perp));
        const float  halfW = 4.0 * saturate(along / 6.0);
        const float  covAlong = smoothstep(-0.9, 0.9, along) * (1.0 - smoothstep(6.0 - 0.9, 6.0 + 0.9, along));
        const float  covHead = covAlong * (1.0 - smoothstep(halfW - 0.9, halfW + 0.9, side));

        const float cov = max(covShaft, covHead) * (valid ? 1.0 : 0.0);
        if (cov > bestCov)
        {
            bestCov = cov;
            bestColor = HCMotionToColor(motion);
        }
    }

    return lerp(sceneSrgb, bestColor, bestCov);
}

float3 HCMotionDebugView(float2 uv, float3 sceneSrgb, float fullLuma, int view)
{
    float3 outColor = sceneSrgb;

    if (view == 1)
        outColor = HCMotionDebugArrows(uv, sceneSrgb);
    else if (view == 2)
        outColor = HCMotionToColor(HCMotionSampleFlow(uv, fullLuma));
    else if (view == 3)
    {
        const float2 screen = float2((float)BUFFER_WIDTH, (float)BUFFER_HEIGHT);
        const int2 c = clamp(int2(floor(uv * screen)), int2(0, 0), int2(BUFFER_WIDTH - 1, BUFFER_HEIGHT - 1));
        const float conf = HCMotionFlowFresh()
            ? tex2Dfetch(sHC_MotionFlowFull, c).z
            : tex2Dlod(sHC_MotionFlowSmooth, float4(uv, 0.0, 0.0)).z;
        outColor = lerp(sceneSrgb, HCMotionConfidenceColor(conf), 0.9);
    }
    else if (view == 4)
    {
        // Backward-warp check: previous luma at uv + flow against the current luma. Large red
        // residuals mean the flow's sign, scale, or subpixel step is off at that edge.
        const float2 flowUv = HCMotionSampleFlow(uv, fullLuma);
        const float warped = tex2Dlod(sHMotionPrevL0, float4(uv + flowUv, 0.0, 0.0)).r;
        const float current = tex2Dlod(sHMotionCurrL0, float4(uv, 0.0, 0.0)).r;
        const float err = abs(warped - current);
        outColor = lerp(warped.xxx, float3(1.0, 0.0, 0.0), saturate((err - 0.02) * 16.0));
    }
    else if (view == 6)
    {
        const float2 coarseFlow = tex2Dlod(sHMotionFlow4, float4(uv, 0.0, 0.0)).xy;
        outColor = HCMotionToColor(coarseFlow);
    }

    return outColor;
}
#endif // HC_MOTION_DEBUG

#endif // HC_MOTION_ESTIMATE_INCLUDED
