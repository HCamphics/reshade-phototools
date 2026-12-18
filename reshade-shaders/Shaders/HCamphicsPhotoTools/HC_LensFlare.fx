/*==============================================================================

    HC Lens Flare - the two artifacts a bright light leaves inside an anamorphic lens.

    Anamorphic streak. The front element is cylindrical, so a bright point reflects along one axis only:
    a thin line through the light, sharp near it and falling off as 1/(1 + (d/L)^2) rather than a Gaussian,
    and longer in blue than in red because the coating's reflectance peaks there. That is why a real one
    reads as a translucent blue band and not as a glow.

    Aperture ghosts. Light bounces between the rear elements and the film gate, so each ghost is the
    silhouette of the stop, mirrored through the frame center and scaled by where the reflecting surface
    sits. Here the silhouette is PupilShape() from HC_Aperture.fxh - the same blades, curvature, rim and
    ring the bloom bakes - so a hexagonal lens leaves hexagonal ghosts and a ringed pupil leaves rings.

    Both read a thresholded copy of the scene, which is what ties them to lights instead of to bright
    walls, and both are added in linear light.

    Pipeline, quarter resolution unless noted:

        FlareBright    threshold and quarter the scene
        FlareStreakH   separable horizontal pass, per-channel length
        FlareStreakV   three taps, so the line has thickness
        FlareGhost     six scaled, mirrored, aperture-shaped samples
        FlareComposite full: add both to the frame

    Needs no depth and no other effect.

    Author:  HCamphics
    Repo:    https://github.com/HCamphics/reshade-phototools
    License: CC BY-NC 4.0 - see LICENSE in the repository root.

==============================================================================*/

#include "ReShade.fxh"
#include "ReShadeUI.fxh"
#include "HC_Aperture.fxh"
#include "HC_Color.fxh"
#include "HC_Protector.fxh"

#define FLARE_W ((BUFFER_WIDTH  + 3) / 4)
#define FLARE_H ((BUFFER_HEIGHT + 3) / 4)
#define RCP_FLARE_W (1.0 / (float)FLARE_W)
#define RCP_FLARE_H (1.0 / (float)FLARE_H)

// Taps each way for the streak, and the floor on their spacing: STREAK_STEP is a minimum, not the step, because a
// long streak spreads the taps out to cover its kernel.
//
// The step and the profile's length both scale with the frame height, so a bar covers the same fraction of the
// picture at 1080p and at 4K.
#define STREAK_TAPS 12
#define STREAK_STEP 4.0
#define STREAK_RES  (BUFFER_HEIGHT / 1080.0)

// Six elements is what the film-gate reflections read as: enough for a cluster, few enough to place by hand.
#define GHOST_COUNT_MAX 6

// Radius of the cluster that shapes one ghost, in uv. The pupil mask is evaluated over it, so the blur takes
// the stop's silhouette; without a small radius the taps span the frame and the shape is lost.
#define GHOST_BLOB 0.06

uniform float Threshold <
    ui_type = "drag"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01;
    ui_category = "Flare";
    ui_label = "Threshold";
    ui_tooltip = "How bright a pixel must be to flare. 0.8 is near white; above 1 only HDR sources flare.";
> = 0.8;

uniform float Streak <
    ui_type = "drag"; ui_min = 0.0; ui_max = 3.0; ui_step = 0.01;
    ui_category = "Flare";
    ui_label = "Streak";
    ui_tooltip = "Horizontal anamorphic band. 0 is off and is the default, because a 50 mm at f/2.8 shows none. Raise it to put the lens on an anamorphic body.";
> = 0.0;

uniform float StreakLength <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Flare";
    ui_label = "Streak Length";
    ui_tooltip = "How far the streak reaches. Stopping down lengthens it, as diffraction at the iris widens.";
> = 0.5;

uniform float StreakDispersion <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Flare";
    ui_label = "Streak Dispersion";
    ui_tooltip = "How much longer blue runs than red, which is what makes the streak read blue rather than white.";
> = 0.6;

uniform float StreakDirection <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Flare";
    ui_label = "Streak Direction";
    ui_tooltip = "0 and 1 are one-sided, like a single reflection; 0.5 is symmetric.";
> = 0.5;

uniform float3 StreakTint <
    ui_type = "color";
    ui_category = "Flare";
    ui_label = "Streak Tint";
    ui_tooltip = "Artistic. Color of the streak.";
> = float3(0.35, 0.55, 1.0);

uniform float Ghosts <
    ui_type = "drag"; ui_min = 0.0; ui_max = 3.0; ui_step = 0.01;
    ui_category = "Flare";
    ui_label = "Ghosts";
    ui_tooltip = "The mirrored aperture shapes. A real reflection is a millionth of the light that made it, and a game frame has already clipped that away, so this is scaled up until it reads.";
> = 0.15;

uniform int GhostCount <
    ui_type = "drag"; ui_min = 1; ui_max = GHOST_COUNT_MAX; ui_step = 1;
    ui_category = "Flare";
    ui_label = "Ghost Count";
    ui_tooltip = "Artistic. How many internal reflections to draw.";
> = 6;

uniform float GhostScale <
    ui_type = "drag"; ui_min = 0.5; ui_max = 2.0; ui_step = 0.01;
    ui_category = "Flare";
    ui_label = "Ghost Scale";
    ui_tooltip = "Spacing of the ghosts. Larger pushes them further across the frame; a wider aperture makes each one bigger and softer.";
> = 1.0;

uniform float3 GhostTint <
    ui_type = "color";
    ui_category = "Flare";
    ui_label = "Ghost Tint";
    ui_tooltip = "Artistic. Color of the reflections, which the coating decides.";
> = float3(0.55, 0.65, 1.0);

uniform int DebugView <
    ui_type = "combo";
    ui_items = "Final\0Streak\0Ghosts\0Bright Pass\0Protector\0";
    ui_category = "Debug";
    ui_category_closed = true;
    ui_label = "Debug View";
    ui_tooltip = "Shows one artifact alone, or what the threshold picked out.";
> = 0;

// Declared last so the Debug section sits at the bottom of the panel, not the top.
#include "HC_Debug.fxh"

/*==============================================================================
    Helpers and resources
==============================================================================*/

// The buffer's encoding is decoded once, in HC_Color.fxh. Running the sRGB curves on a PQ frame bends the
// transfer and flattens the highlights the flare is made of.

// The bright pass: linear scene scaled by how far it sits above the threshold, so color survives and only
// the light itself flares.
float3 BrightAt(float2 uv)
{
    // tex2Dlod, not tex2D: this runs in a compute shader, where an implicit-LOD sample has no
    // derivatives to pick a mip from.
    float3 lin = HCColor_BufferToLinear(tex2Dlod(ReShade::BackBuffer, float4(uv, 0.0, 0.0)).rgb);
    float  l   = dot(lin, float3(0.2126, 0.7152, 0.0722));

    return lin * saturate((l - Threshold) / max(l, 1e-4));
}

texture TexFlareBright { Width = FLARE_W; Height = FLARE_H; Format = RGBA16F; };
texture TexStreakH     { Width = FLARE_W; Height = FLARE_H; Format = RGBA16F; };
texture TexStreakV     { Width = FLARE_W; Height = FLARE_H; Format = RGBA16F; };
texture TexGhosts      { Width = FLARE_W; Height = FLARE_H; Format = RGBA16F; };

sampler sFlareBright { Texture = TexFlareBright; AddressU = CLAMP; AddressV = CLAMP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };
sampler sStreakH     { Texture = TexStreakH;     AddressU = CLAMP; AddressV = CLAMP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };
sampler sStreakV     { Texture = TexStreakV;     AddressU = CLAMP; AddressV = CLAMP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };
sampler sGhosts      { Texture = TexGhosts;      AddressU = CLAMP; AddressV = CLAMP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };

storage2D stFlareBright { Texture = TexFlareBright; };
storage2D stStreakH     { Texture = TexStreakH; };
storage2D stStreakV     { Texture = TexStreakV; };
storage2D stGhosts      { Texture = TexGhosts; };

// Where each element's reflection sits, as a scale about the frame center. Signs alternate, so half the
// ghosts land on the far side of the light, which is what they do in a real lens.
static const float GHOST_SCALE[GHOST_COUNT_MAX] = { 1.55, -1.05, 0.72, -0.48, 0.33, -0.22 };

// The 8-tap golden-angle disk the cluster is sampled over, precomputed: (cos, sin) * sqrt((j + 0.5) / 8).
// Computed at compile time rather than per tap, because this runs 8 times per ghost, 6 ghosts, every pixel.
static const float2 GHOST_DISK[8] =
{
    float2( 0.250000,  0.000000),
    float2(-0.319290,  0.292496),
    float2( 0.048872, -0.556877),
    float2( 0.402444,  0.524918),
    float2(-0.738535, -0.130636),
    float2( 0.699605, -0.445031),
    float2(-0.234004,  0.870484),
    float2(-0.446271, -0.859268)
};

/*==============================================================================
    Passes
==============================================================================*/

// The iris is what makes these artifacts, so both scale with the aperture the link publishes. Referenced to
// f/2.8, which is what an unlinked suite falls back to.
float FlareApertureGain()
{
    return clamp(HCCam_FNumber() / 2.8, 0.25, 4.0);
}

// The flat protector's reflected ghost is a uniform angular shift from tilt, never the curved-element
// 1 - uv mirror used by FlareGhostCS. Thickness contributes only the small field-dependent lateral
// back-surface offset of a tilted plate in converging light; plane-parallel glass alone shifts no image.
float2 ProtectorTiltUv()
{
    float tilt = radians(max(HCCam_ProtectorTilt(), 0.0));
    float ang = radians(HCCam_ProtectorAngle());
    float focal = max(HCCam_FocalMm(), 12.0);
    float2 gate = float2(max(HCCam_GateW(), 1.0), max(HCCam_GateH(), 1.0));
    float2 dir = float2(cos(ang), sin(ang));
    return focal * tan(2.0 * tilt) * dir / gate;
}

float2 ProtectorThicknessUv(float2 uv)
{
    float focal = max(HCCam_FocalMm(), 12.0);
    float2 gate = float2(max(HCCam_GateW(), 1.0), max(HCCam_GateH(), 1.0));
    float2 relMm = (uv - 0.5) * gate;
    float r = length(relMm);
    float sinTi = r / sqrt(r * r + focal * focal);
    float sinTt = sinTi / max(HC_PROTECTOR_INDEX, 1.01);
    float tanTt = sinTt / sqrt(max(1.0 - sinTt * sinTt, 1e-4));
    float2 dir = (r > 1e-5) ? (relMm / r) : float2(0.0, 0.0);
    float2 shiftMm = 2.0 * HCCam_GlassThickness() * tanTt * dir;
    return shiftMm / gate;
}

float3 ProtectorGhostAt(float2 uv)
{
    float amount = HCCam_Protector();
    if (amount <= 0.0)
        return 0.0;
    float2 srcUv = saturate(uv - ProtectorTiltUv() - ProtectorThicknessUv(uv));
    float3 bright = tex2Dlod(sFlareBright, float4(srcUv, 0.0, 0.0)).rgb;
    return bright * (HCProt_TwoBounce(HC_PROTECTOR_INDEX) * amount);
}

[shader("compute")]
void FlareBrightCS(uint3 tid : SV_DispatchThreadID)
{
    // Not in front of the debug view: Bright Pass has to keep showing what the threshold let through, and
    // returning here would leave it showing whatever the last frame with a flare on wrote.
    if (Streak <= 0.0 && Ghosts <= 0.0 && HCCam_Protector() <= 0.0 && DebugView != 3)
        return;
    if (tid.x >= FLARE_W || tid.y >= FLARE_H)
        return;

    float2 uv = (float2(tid.xy) + 0.5) * float2(RCP_FLARE_W, RCP_FLARE_H);
    float2 t  = float2(BUFFER_RCP_WIDTH, BUFFER_RCP_HEIGHT) * 2.0;

    float3 c = BrightAt(uv + float2(-0.5, -0.5) * t) + BrightAt(uv + float2(0.5, -0.5) * t)
             + BrightAt(uv + float2(-0.5,  0.5) * t) + BrightAt(uv + float2(0.5,  0.5) * t);

    tex2Dstore(stFlareBright, int2(tid.xy), float4(c * 0.25, 1.0));
}


// Horizontal streak with a Lorentzian profile and per-channel length. A Gaussian reads as a smear; the
// 1/(1 + (d/L)^2) tail is what reads as a line with a bright core.
[shader("compute")]
void FlareStreakHCS(uint3 tid : SV_DispatchThreadID)
{
    if (Streak <= 0.0)
        return;
    if (tid.x >= FLARE_W || tid.y >= FLARE_H)
        return;

    float2 uv = (float2(tid.xy) + 0.5) * float2(RCP_FLARE_W, RCP_FLARE_H);

    // The coating reflects blue most, so blue runs longest: that is the whole reason a real band is blue.
    // The length follows the aperture: a smaller pupil diffracts wider, so stopping down lengthens the line.
    float  L  = max(StreakLength, 0.004) * 120.0 * FlareApertureGain() * STREAK_RES;
    float3 Lc = L * float3(1.0, 1.0 + 0.18 * StreakDispersion, 1.0 + 0.42 * StreakDispersion);

    // Direction slides the sampled window and clips the far side, so the ends trail one way and 0.5 keeps both.
    // The clip ramps over one tap so the dropped side fades rather than tearing.
    float bias = (StreakDirection - 0.5) * L;
    float cut  = abs(2.0 * StreakDirection - 1.0);
    float side = (StreakDirection < 0.5) ? -1.0 : 1.0;

    // The taps have to cover the kernel: 2.5 half-widths (L) either side, never tighter than STREAK_STEP, so a
    // short streak stays cheap and a long one is actually long.
    float  stride = max(2.5 * L / (float)STREAK_TAPS, STREAK_STEP * STREAK_RES);

    float3 sum  = 0.0;
    float3 wsum = 0.0;

    [loop]
    for (int i = -STREAK_TAPS; i <= STREAK_TAPS; ++i)
    {
        float  d   = (float)i * stride;
        float  x   = d + bias;
        float  sx  = uv.x + x * BUFFER_RCP_WIDTH;
        float2 suv = float2(saturate(sx), uv.y);
        float3 s   = tex2Dlod(sFlareBright, float4(suv, 0.0, 0.0)).rgb;

        // A tap that leaves the frame fades over the outer 2.5% instead of piling onto the border texel,
        // which is what drew a bright line down the edge of the frame.
        float  edge = saturate((0.5 - abs(sx - 0.5)) * 40.0);
        float  win  = 1.0 - cut * (1.0 - smoothstep(-0.5 * stride, 0.5 * stride, x * side));
        float3 w    = rcp(1.0 + (d * d) * rcp(Lc * Lc)) * edge * win;
        sum  += s * w;
        wsum += w;
    }

    tex2Dstore(stStreakH, int2(tid.xy), float4(sum / max(wsum, 1e-6), 1.0));
}

// Three taps of vertical softening, so the line has thickness rather than being one texel tall.
[shader("compute")]
void FlareStreakVCS(uint3 tid : SV_DispatchThreadID)
{
    if (Streak <= 0.0)
        return;
    if (tid.x >= FLARE_W || tid.y >= FLARE_H)
        return;

    float2 uv = (float2(tid.xy) + 0.5) * float2(RCP_FLARE_W, RCP_FLARE_H);
    float  ty = RCP_FLARE_H;

    float3 c = tex2Dlod(sStreakH, float4(uv.x, uv.y - ty, 0.0, 0.0)).rgb * 0.25
             + tex2Dlod(sStreakH, float4(uv.x, uv.y,      0.0, 0.0)).rgb * 0.50
             + tex2Dlod(sStreakH, float4(uv.x, uv.y + ty, 0.0, 0.0)).rgb * 0.25;

    tex2Dstore(stStreakV, int2(tid.xy), float4(c, 1.0));
}

// Six scaled, mirrored samples of the bright pass, each blurred inside the aperture silhouette so the blob
// carries the stop's shape: blades, curvature, rim and ring apply exactly as they do in the bloom.
[shader("compute")]
void FlareGhostCS(uint3 tid : SV_DispatchThreadID)
{
    if (Ghosts <= 0.0)
        return;
    if (tid.x >= FLARE_W || tid.y >= FLARE_H)
        return;

    float2 uv = (float2(tid.xy) + 0.5) * float2(RCP_FLARE_W, RCP_FLARE_H);
    float2 d0 = uv - 0.5;

    float  soft = 0.6 * rsqrt(8.0);
    float3 sum  = 0.0;

    // One read for the whole cluster: the pupil cannot change between taps, and this loop is 8 taps per
    // ghost.
    ApertureState pupil = LoadAperture();

    // The blob's shape in screen space: a circle needs x divided by the aspect ratio, and an anamorphic lens stretches
    // it vertically. The stop magnifies the pupil's image, so the aperture gain scales the blob.
    const float2 blobShape = float2(1.0 / ReShade::AspectRatio, max(HCCam_Anamorphic(), 1e-3))
                           * (GHOST_BLOB / FlareApertureGain());

    // Glass disperses a magnification, so the three channels see three slightly different ghosts, which fringes a real
    // ghost's rim. Applied to the whole offset, so a centred light's ghost fringes too.
    const float3 dispersion = float3(0.97, 1.0, 1.03);

    // Element spacing sets where a ghost lands: GHOST_SCALE is a divisor, so raising Ghost Scale pushes a ghost
    // further out.
    const int ghosts = clamp(GhostCount, 1, GHOST_COUNT_MAX);

    [loop]
    for (int k = 0; k < ghosts; ++k)
    {
        const float s    = GHOST_SCALE[k] / max(GhostScale, 1e-3);
        const float flip = (s < 0.0) ? -1.0 : 1.0;   // an odd reflection mirrors the pupil as well as moving it

        float3 blob = 0.0;
        float  wsum = 0.0;

        [unroll]
        for (int j = 0; j < 8; ++j)
        {
            const float2 dir  = GHOST_DISK[j];
            const float2 qp   = dir * (pupil.size * 0.5) * float2(1.0, flip);
            const float2 quv  = dir * blobShape;
            const float  ap   = PupilShape(qp, 0.0, 0.0, soft, pupil);
            const float2 off  = quv + d0 * s;

            blob.r += tex2Dlod(sFlareBright, float4(saturate(0.5 + off * dispersion.r), 0.0, 0.0)).r * ap;
            blob.g += tex2Dlod(sFlareBright, float4(saturate(0.5 + off * dispersion.g), 0.0, 0.0)).g * ap;
            blob.b += tex2Dlod(sFlareBright, float4(saturate(0.5 + off * dispersion.b), 0.0, 0.0)).b * ap;

            wsum += ap;
        }

        // Later elements reflect less, and sit further out where the frame edge cuts them. The count is the loop
        // bound, so a two-ghost flare costs two ghosts' work.
        const float weight = 1.0 / (1.0 + 0.6 * (float)k);
        sum += blob / max(wsum, 1e-6) * (weight * saturate(1.0 - 0.5 * dot(d0, d0)));
    }

    tex2Dstore(stGhosts, int2(tid.xy), float4(sum, 1.0));
}

float4 FlareCompositeInner(float2 uv : TEXCOORD0)
{
    float3 streak = (Streak > 0.0) ? tex2Dlod(sStreakV, float4(uv, 0.0, 0.0)).rgb : 0.0;
    float3 ghosts = (Ghosts > 0.0) ? tex2Dlod(sGhosts,  float4(uv, 0.0, 0.0)).rgb : 0.0;
    float3 protector = ProtectorGhostAt(uv);
    float3 protectorTint = HCCam_ProtectorTint();

    float3 outc;

    if (DebugView == 1)
        outc = streak;
    else if (DebugView == 2)
        outc = ghosts;
    else if (DebugView == 3)
        outc = tex2Dlod(sFlareBright, float4(uv, 0.0, 0.0)).rgb;
    else if (DebugView == 4)
        outc = protectorTint * protector;
    else if (Streak <= 0.0 && Ghosts <= 0.0 && HCCam_Protector() <= 0.0)
        return tex2D(ReShade::BackBuffer, uv);          // nothing to add: hand the frame back untouched
    else
        outc = HCColor_BufferToLinear(tex2D(ReShade::BackBuffer, uv).rgb)
             + StreakTint * (streak * Streak) + GhostTint * (ghosts * Ghosts)
             + protectorTint * protector;

    return float4(HCColor_LinearToBuffer(outc), 1.0);
}

/*==============================================================================
    Technique
==============================================================================*/

// SV_Position is not read but must stay first: the input registers are assigned by declaration
// order, and a lone TEXCOORD0 binds to the unwritten position slot, so uv would read (0, 0).
float4 FlareCompositePS(float4 vpos : SV_Position, float2 uv : TEXCOORD0) : SV_Target
{
    return HCWarn(FlareCompositeInner(uv), uv);
}

technique HC_LensFlare <
    ui_label = "HC Lens Flare";
    ui_tooltip = "Anamorphic streaks and aperture ghosts from the brightest lights, shaped by the same aperture as the bloom.";
>
{
    pass FlareBright    { ComputeShader = FlareBrightCS<8, 8, 1>;  DispatchSizeX = (FLARE_W + 7) / 8; DispatchSizeY = (FLARE_H + 7) / 8; DispatchSizeZ = 1; }
    pass FlareStreakH   { ComputeShader = FlareStreakHCS<8, 8, 1>; DispatchSizeX = (FLARE_W + 7) / 8; DispatchSizeY = (FLARE_H + 7) / 8; DispatchSizeZ = 1; }
    pass FlareStreakV   { ComputeShader = FlareStreakVCS<8, 8, 1>; DispatchSizeX = (FLARE_W + 7) / 8; DispatchSizeY = (FLARE_H + 7) / 8; DispatchSizeZ = 1; }
    pass FlareGhost     { ComputeShader = FlareGhostCS<8, 8, 1>;   DispatchSizeX = (FLARE_W + 7) / 8; DispatchSizeY = (FLARE_H + 7) / 8; DispatchSizeZ = 1; }
    pass FlareComposite { VertexShader = PostProcessVS; PixelShader = FlareCompositePS; }
}
