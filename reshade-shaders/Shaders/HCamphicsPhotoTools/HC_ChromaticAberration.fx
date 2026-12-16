/*==============================================================================

    HC Chromatic Aberration - the fringes the depth of field cannot make.

    Lateral is a radial scale per channel: green anchored, zero on axis, independent of depth and
    aperture. Blue moves against red by LateralBlueRatio (default 0.5 for fast glass); the slider is
    red's displacement in pixels at the frame corner. No channel gain is applied, so a flat frame
    stays flat.

    Longitudinal CA defocuses one channel group against the other with a 5-tap cross kernel: in front
    of the focus plane red and blue blur against sharp green, behind it green blurs against sharp red
    and blue. Yellow tint moves green with red. The kernel is isotropic, works at the frame center,
    and follows HC_DoF's live focus plane and Petzval curvature through HC_DoFState. When HC_DoF
    is off or its state is stale, Auto focus runs the same autofocus as HC_AutoFocus in this effect. Longitudinal CA is owned entirely by this effect.

    Coma is an estimated radial flare tail at the frame corners, filtered in linear light and scaled
    by field radius and aperture. Lateral dispersion switches to five spectral taps once the shift
    exceeds 0.75 px to smooth detached color ghosts.

    Pipeline:
        CAAutoFocus  one   built-in focus plane when HC_DoF is not driving it
        CAColor   full   linear-light resample, depth guard, LoCA kernel, optional 5-tap dispersion

    Run after HC DoF and before distortion; the longitudinal modes need compute and the depth buffer.

    Repo:    https://github.com/HCamphics/reshade-phototools
    License: CC BY-NC 4.0 - see in the repository root.

==============================================================================*/

#include "ReShade.fxh"
#include "ReShadeUI.fxh"
#include "HC_Color.fxh"
#include "HC_Camera.fxh"
#include "HC_Lens.fxh"

// LoCA kernel: radius in pixels of the blurred channel group.
static const float LOCA_BASE_PX = 1.5;
static const float LOCA_DEPTH_PX = 1.5;
static const float LOCA_COC_FULL_PX = 8.0;
// Legacy hand-off fade for older HC_DoF builds; current DoF leaves LoCA entirely to this effect.
static const float LOCA_HAND_FULL_PX = 1.2;
static const float LOCA_HAND_ZERO_PX = 3.8;
// Log2 luminance range that counts as a full-contrast edge for Sharp Edges Only.
static const float LOCA_EDGE_LOG_RANGE = 2.0;
// Lateral displacement at which five spectral taps replace a per-channel resample.
static const float LOCA_SPECTRAL_PX = 0.75;
// Below this coma reach the five-tap tail is not visible enough to pay for.
static const float COMA_GATE_PX = 0.05;

// Coma kernel taps in units of radial reach; dyadic weights sum to 1 so flat frames stay flat.
static const float COMA_T1 = 0.35;
static const float COMA_T2 = 0.80;
static const float COMA_T3 = 1.35;
static const float COMA_T4 = 2.00;

// The corner's distance in pixels, inverted: a lateral split quoted in pixels at the corner is that over
// this. Uses the *plane* scale, because a chromatic aberration is a displacement, not a radius.
float CACornerFactor()
{
    return 1.0 / max(CornerMm() * PixelsPerMmPlane(), 1.0);
}

/*==============================================================================
    UI uniforms
==============================================================================*/

uniform bool FollowLens <
    ui_category = "Chromatic Aberration";
    ui_label = "Follow Camera Link Lens";
    ui_tooltip = "When a named HC Camera Link lens is active, take the fringe amounts from it instead of the sliders below.";
> = true;

uniform float Amount <
    ui_type = "drag"; ui_min = 0.0; ui_max = 3.0; ui_step = 0.01;
    ui_category = "Chromatic Aberration";
    ui_label = "Amount";
    ui_tooltip = "Master control. 0 is off, 1 is the physical amount, above 1 is artistic.";
> = 1.0;

uniform int ManualProfile <
    ui_type = "combo";
    ui_items = "Custom\0Modern Apo\0Vintage Fast Prime\0Uncorrected Glass\0";
    ui_category = "Chromatic Aberration";
    ui_label = "Lens Character";
    ui_tooltip = "Quick fringe preset for a manual lens; Custom uses the sliders, and a named choice overrides the fringe amounts.";
> = 0;

uniform float LateralCA <
    ui_type = "drag"; ui_min = -2.5; ui_max = 2.5; ui_step = 0.01;
    ui_category = "Chromatic Aberration";
    ui_label = "Lateral CA";
    ui_tooltip = "Red's displacement at the frame corner in pixels, and blue moves against it; negative flips it. Ignored on a named HC Camera Link lens while following it.";
> = 0.25;

uniform float LoCA <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Chromatic Aberration";
    ui_label = "Longitudinal CA";
    ui_tooltip = "Adds red and blue defocus against green at the focus plane and swaps them across it. 0 is off. Ignored on a named HC Camera Link lens while following it.";
> = 0.20;

// Secondary optical controls stay out of the open panel.
uniform float LateralFalloff <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Optics - Advanced";
    ui_category_closed = true;
    ui_label = "Lateral Falloff";
    ui_tooltip = "0 grows the fringe steadily from the center, 1 grows it sharply toward the corners; real glass is nearer 1.";
> = 0.75;

uniform float LateralBlueRatio <
    ui_type = "drag"; ui_min = -1.0; ui_max = 2.5; ui_step = 0.01;
    ui_category = "Optics - Advanced";
    ui_category_closed = true;
    ui_label = "Blue / Red Ratio";
    ui_tooltip = "How far blue shifts against red in the lateral fringe; 0.5 matches fast glass, larger values suit simple glass.";
> = 0.5;

uniform int SpectralQuality <
    ui_type = "combo";
    ui_items = "3-Tap Classic\05-Tap Spectral\0";
    ui_category = "Optics - Advanced";
    ui_category_closed = true;
    ui_label = "Dispersion Sampling";
    ui_tooltip = "5-tap spectral sampling smooths separated color ghosts on fine highlights when the fringe exceeds 0.75 px; 3-tap is the classic cheaper path.";
> = 1;

uniform int LoCAMode <
    ui_type = "combo";
    ui_items = "Auto (DoF-Aware)\0Sharp Edges Only\0Full Depth (Standalone)\0";
    ui_category = "Optics - Advanced";
    ui_category_closed = true;
    ui_label = "Longitudinal Mode";
    ui_tooltip = "Auto follows HC DoF focus when active, otherwise uses this effect's own focus; Sharp Edges skips depth; Full Depth ignores HC DoF.";
> = 0;

uniform int LoCATint <
    ui_type = "combo";
    ui_items = "Magenta / green\0Yellow / green\0";
    ui_category = "Optics - Advanced";
    ui_category_closed = true;
    ui_label = "Longitudinal Tint";
    ui_tooltip = "Yellow / green moves green with red for a warmer fringe; Magenta / green keeps red and blue paired.";
> = 0;

uniform int AutoFocus <
    ui_type = "combo";
    ui_items = "Manual\0Auto\0";
    ui_category = "Optics - Advanced";
    ui_category_closed = true;
    ui_label = "Focus Mode";
    ui_tooltip = "Manual uses Focus Distance; Auto follows HC DoF when active, otherwise measures the depth buffer and eases focus.";
> = 1;

uniform float FocusDistance <
    ui_type = "drag"; ui_min = 0.05; ui_max = 100.0; ui_step = 0.01;
    ui_category = "Optics - Advanced";
    ui_category_closed = true;
    ui_label = "Focus Distance";
    ui_tooltip = "Manual focus plane in meters for Focus Mode Manual; ignored in Auto.";
> = 2.0;

uniform float2 AutoFocusCenter <
    ui_type = "drag"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Optics - Advanced";
    ui_category_closed = true;
    ui_label = "Auto Focus Center";
    ui_tooltip = "Where the built-in Auto Focus measures: (0, 0) is the center and (-1, -1) the top left; values run -1 to 1. Only when HC DoF is off.";
> = float2(0.0, 0.0);

uniform float AutoFocusRadius <
    ui_type = "drag"; ui_min = 0.05; ui_max = 0.5; ui_step = 0.01;
    ui_category = "Optics - Advanced";
    ui_category_closed = true;
    ui_label = "Auto Focus Radius";
    ui_tooltip = "Built-in Auto Focus window half-height as a fraction of the frame; bigger is steadier. Only when HC DoF is off.";
> = 0.12;

uniform float AutoFocusSpeed <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Optics - Advanced";
    ui_category_closed = true;
    ui_label = "Auto Focus Speed";
    ui_tooltip = "How fast the built-in Auto Focus follows a subject; 0 freezes it. Only when HC DoF is off.";
> = 0.35;

uniform float AutoFocusIgnoreNear <
    ui_type = "drag"; ui_min = 0.0; ui_max = 10.0; ui_step = 0.01;
    ui_category = "Optics - Advanced";
    ui_category_closed = true;
    ui_label = "Auto Focus Near Limit";
    ui_tooltip = "Built-in Auto Focus ignores measurements closer than this, in meters by default, so a held weapon cannot pull focus. Only when HC DoF is off.";
> = 0.6;

uniform float Anamorphic <
    ui_type = "drag"; ui_min = 0.25; ui_max = 4.0; ui_step = 0.01;
    ui_category = "Optics - Advanced"; ui_category_closed = true;
    ui_label = "Anamorphic Stretch";
    ui_tooltip = "Matches the depth of field's anamorphic oval for LoCA and Coma. Ignored with a named HC Camera Link lens; use the same value as HC DoF in Manual mode.";
> = 1.0;

uniform float Coma <
    ui_type = "drag"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.01;
    ui_category = "Optics - Advanced";
    ui_category_closed = true;
    ui_label = "Coma";
    ui_tooltip = "Estimated in-focus flare tail at the frame corners in pixels at wide open, fading with aperture and field radius; 0 is off.";
> = 0.0;

uniform int DebugView <
    ui_type = "combo";
    ui_items = "Final\0Lateral only\0Longitudinal only\0Coma only\0Shift Map\0LoCA Depth / CoC Map\0";
    ui_category = "Debug";
    ui_category_closed = true;
    ui_label = "Debug View";
    ui_tooltip = "Leave at Final. Coma only isolates the flare tail, Shift Map shows largest channel displacement, and LoCA Map shows focus blur, plane and depth.";
> = 0;

// Declared last so the Debug section sits at the bottom of the panel, not the top.
#include "HC_Debug.fxh"

uniform float FrameTime < source = "frametime"; >;

// Built-in autofocus state for when HC_DoF is not driving the focus plane. Two texels ping-pong by
// frame parity so the measurement reads last frame's plane without reading the one it writes.
texture TexCAFocusA { Width = 1; Height = 1; Format = R32F; };
texture TexCAFocusB { Width = 1; Height = 1; Format = R32F; };

sampler sCAFocusA { Texture = TexCAFocusA; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };
sampler sCAFocusB { Texture = TexCAFocusB; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };

storage2D stCAFocusA { Texture = TexCAFocusA; };
storage2D stCAFocusB { Texture = TexCAFocusB; };

// Same constants and smoothing as HC_AutoFocus.fxh; ca_check.py pins them together.
#define CA_AF_GRID  16
#define CA_AF_CELLS (CA_AF_GRID * CA_AF_GRID)
static const float CA_AF_GO_PX    = 1.0;
static const float CA_AF_HOLD_PX  = 0.25;
static const float CA_AF_MIN_BIAS = 0.15;
static const float CA_AF_TAU_SLOW = 0.35;
static const float CA_AF_TAU_FAST = 0.12;

groupshared float gCAfdDepth[CA_AF_CELLS];
groupshared float gCAfdWeight[CA_AF_CELLS];


/*==============================================================================
    Helpers
==============================================================================*/

// Fraction of the field radius: 0 on axis, 1 at a frame corner, in aspect-corrected space.
float CARadiusNorm(float2 uv)
{
    float2 d = (uv - 0.5) * float2(ReShade::AspectRatio, 1.0);
    float2 c = float2(ReShade::AspectRatio, 1.0) * 0.5;
    return length(d) / length(c);
}

float CALumaLinear(float3 c)
{
    return dot(c, float3(0.2126, 0.7152, 0.0722));
}

// The lens's own amounts when the link is publishing a lens preset, the sliders otherwise. Manual is a
// real choice here: a lens with no preset keeps what the user dialled in.
bool CALensDriven()
{
    return FollowLens && HCCam_Linked() && HCCam_Mode() == HC_CAM_MODE_PRESET;
}

bool CAProfileActive()
{
    return !CALensDriven() && ManualProfile != 0;
}

float CALateral()
{
    if (CALensDriven())
        return HCCam_LateralCA();
    if (CAProfileActive())
    {
        if (ManualProfile == 1) return 0.05;
        if (ManualProfile == 2) return 0.60;
        if (ManualProfile == 3) return 1.30;
    }
    return LateralCA;
}

float CALongitudinal()
{
    if (CALensDriven())
        return HCCam_LoCA();
    if (CAProfileActive())
    {
        if (ManualProfile == 1) return 0.0;
        if (ManualProfile == 2) return 0.35;
        if (ManualProfile == 3) return 0.80;
    }
    return LoCA;
}

float CAComaAmount()
{
    if (CAProfileActive())
    {
        if (ManualProfile == 1) return 0.0;
        if (ManualProfile == 2) return 0.40;
        if (ManualProfile == 3) return 1.20;
    }
    return Coma;
}

float CABlueRatio()
{
    if (CAProfileActive())
    {
        if (ManualProfile == 1) return 0.5;
        if (ManualProfile == 2) return 0.5;
        if (ManualProfile == 3) return 2.0;
    }
    return LateralBlueRatio;
}

float CADepth(float2 uv)
{
    return ReShade::GetLinearizedDepth(uv) * RESHADE_DEPTH_LINEARIZATION_FAR_PLANE;
}

float4 CAAutoFocusPrev()
{
    return tex2Dlod(sCAFocusA, float4(0.5, 0.5, 0.0, 0.0));
}

void CAAutoFocusStore(float4 v)
{
    tex2Dstore(stCAFocusB, int2(0, 0), v);
}

// Separate carry pass keeps each texture either read or written in a pass; binding one texture
// as both SRV and UAV was undefined on D3D11 even when parity picked opposite ends at runtime.
[shader("compute")]
void CACarry_CS(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x == 0 && tid.y == 0)
        tex2Dstore(stCAFocusA, int2(0, 0), tex2Dlod(sCAFocusB, float4(0.5, 0.5, 0.0, 0.0)));
}

float CAAutoFocusPlane()
{
    float v = tex2Dlod(sCAFocusB, float4(0.5, 0.5, 0.0, 0.0)).r;
    return max(v, 1e-3);
}

float CAOwnFocus()
{
    return (AutoFocus == 1) ? CAAutoFocusPlane() : max(FocusDistance, 1e-3);
}

float CAFocusPlane(bool useDof, float4 dofState)
{
    return useDof ? max(dofState.x, 1e-3) : CAOwnFocus();
}

// Signed CoC in pixels, matching HC_DoF's focus, lens and Petzval curvature terms.
float CACoC(float depth, float2 uv, float focusM, float petzval)
{
    float S1 = max(focusM, 1e-3);
    float k  = LensCoCSlopeK(S1, HCCam_FocalMm(), HCCam_FNumber());
    float signedPx = LensSignedCoCPixels(depth, k, S1);
    if (petzval != 0.0)
    {
        float2 field = FieldMm(uv);
        float q = dot(field, field) / max(CornerMm() * CornerMm(), 1e-6);
        signedPx -= k * S1 * (petzval * q) / max(HCCam_FocalMm(), 1.0);
    }
    return signedPx;
}

// A scene pixel sampling a baked HUD texel falls back to its own position; HUD pixels keep their color.
float2 CAUV(float2 fallbackUV, float2 sampleUV, float2 inset, bool scenePixel)
{
    float2 u = clamp(sampleUV, inset, 1.0 - inset);
    bool moved = abs(sampleUV.x - fallbackUV.x) > 1e-7 || abs(sampleUV.y - fallbackUV.y) > 1e-7;
    if (scenePixel && moved)
    {
        float d = ReShade::GetLinearizedDepth(u) * RESHADE_DEPTH_LINEARIZATION_FAR_PLANE;
        if (d <= 5e-4)
            u = clamp(fallbackUV, inset, 1.0 - inset);
    }
    return u;
}

float3 CASampleLinear(float2 fallbackUV, float2 sampleUV, float2 inset, bool scenePixel)
{
    return HCColor_BufferToLinear(tex2D(ReShade::BackBuffer, CAUV(fallbackUV, sampleUV, inset, scenePixel)).rgb);
}

// Sample toward the axis so a point's marginal-ray tail extends outward toward the corner.
float3 CAComaLinear(float2 fallbackUV, float2 sampleUV, float2 radial, float reachPx,
                    float anam, float2 inset, bool scenePixel)
{
    float2 t = float2(BUFFER_RCP_WIDTH, BUFFER_RCP_HEIGHT);
    float2 stepUV = radial * float2(1.0, anam) * reachPx * t;
    float3 c = CASampleLinear(fallbackUV, sampleUV, inset, scenePixel) * 0.375;
    c += CASampleLinear(fallbackUV, sampleUV - stepUV * COMA_T1, inset, scenePixel) * 0.25;
    c += CASampleLinear(fallbackUV, sampleUV - stepUV * COMA_T2, inset, scenePixel) * 0.1875;
    c += CASampleLinear(fallbackUV, sampleUV - stepUV * COMA_T3, inset, scenePixel) * 0.125;
    c += CASampleLinear(fallbackUV, sampleUV - stepUV * COMA_T4, inset, scenePixel) * 0.0625;
    return c;
}

float3 CASampleTap(float2 fallbackUV, float2 sampleUV, float2 radial, float comaReach,
                   float anam, bool comaOn, float2 inset, bool scenePixel)
{
    if (comaOn)
        return CAComaLinear(fallbackUV, sampleUV, radial, comaReach, anam, inset, scenePixel);
    return CASampleLinear(fallbackUV, sampleUV, inset, scenePixel);
}

// Lateral color at source position p, optionally smoothed with five spectral taps along the split.
float3 CATapRGB(float2 p, float2 fallbackUV, float2 inset, bool scenePixel, float2 radial, float comaReach,
                float anam, bool comaOn, float sR, float sB, bool spectral)
{
    if (spectral)
    {
        float t0 = sB;
        float t1 = 0.5 * (sB + 1.0);
        float t2 = 1.0;
        float t3 = 0.5 * (1.0 + sR);
        float t4 = sR;
        float3 c0 = CASampleTap(fallbackUV, 0.5 + (p - 0.5) * t0, radial, comaReach, anam, comaOn, inset, scenePixel);
        float3 c1 = CASampleTap(fallbackUV, 0.5 + (p - 0.5) * t1, radial, comaReach, anam, comaOn, inset, scenePixel);
        float3 c2 = CASampleTap(fallbackUV, 0.5 + (p - 0.5) * t2, radial, comaReach, anam, comaOn, inset, scenePixel);
        float3 c3 = CASampleTap(fallbackUV, 0.5 + (p - 0.5) * t3, radial, comaReach, anam, comaOn, inset, scenePixel);
        float3 c4 = CASampleTap(fallbackUV, 0.5 + (p - 0.5) * t4, radial, comaReach, anam, comaOn, inset, scenePixel);
        return float3(0.25 * c3.r + 0.75 * c4.r,
                      0.25 * c1.g + 0.50 * c2.g + 0.25 * c3.g,
                      0.75 * c0.b + 0.25 * c1.b);
    }
    if (abs(sR - 1.0) < 1e-6 && abs(sB - 1.0) < 1e-6)
        return CASampleTap(fallbackUV, p, radial, comaReach, anam, comaOn, inset, scenePixel);
    float3 cR = CASampleTap(fallbackUV, 0.5 + (p - 0.5) * sR, radial, comaReach, anam, comaOn, inset, scenePixel);
    float3 cG = CASampleTap(fallbackUV, p, radial, comaReach, anam, comaOn, inset, scenePixel);
    float3 cB = CASampleTap(fallbackUV, 0.5 + (p - 0.5) * sB, radial, comaReach, anam, comaOn, inset, scenePixel);
    return float3(cR.r, cG.g, cB.b);
}

/*==============================================================================
    Passes
==============================================================================*/

[shader("compute")]
void CAAutoFocus_CS(uint3 gtid : SV_GroupThreadID)
{
    if (AutoFocus != 1)
    {
        if (gtid.x == 0 && gtid.y == 0)
            CAAutoFocusStore(float4(max(FocusDistance, 1e-3), 0.0, 0.0, 0.0));
        return;
    }

    uint i = gtid.y * CA_AF_GRID + gtid.x;

    float2 g = (float2(gtid.xy) + 0.5) / (float)CA_AF_GRID;
    float2 r = g * 2.0 - 1.0;

    // Square on screen: one UV x-unit is the frame width, one y-unit its height.
    float2 center  = saturate(AutoFocusCenter * 0.5 + 0.5);
    float2 winHalf = float2(AutoFocusRadius / ReShade::AspectRatio, AutoFocusRadius);
    float2 suv     = saturate(center + r * winHalf);

    float z = max(CADepth(suv), 1e-3);
    float w = rcp(z * z) * exp2(-dot(r, r) * 4.0);

    if (z <= AutoFocusIgnoreNear)
        w = 0.0;
    if (z >= RESHADE_DEPTH_LINEARIZATION_FAR_PLANE * 0.999)
        w = 0.0;

    gCAfdDepth[i]  = z;
    gCAfdWeight[i] = w;

    barrier();

    if (i != 0)
        return;

    float4 st    = CAAutoFocusPrev();
    float  prev  = st.r;
    float  track = st.w;
    float  plane = max(prev, 1e-3);
    float  slope = LensCoCSlopeK(plane, HCCam_FocalMm(), HCCam_FNumber());

    float sumW = 0.0, sumD = 0.0, minZ = 1e9;
    [loop]
    for (int k = 0; k < CA_AF_CELLS; ++k)
    {
        float wk = gCAfdWeight[k];
        if (wk > 0.0)
        {
            float zk = gCAfdDepth[k];
            sumW += wk;
            sumD += wk / zk;
            minZ  = min(minZ, zk);
        }
    }

    if (sumW <= 1e-6)
    {
        float keep = (prev > 1e-4) ? prev : max(FocusDistance, 1e-3);
        CAAutoFocusStore(float4(keep, 0.0, 0.0, track));
        return;
    }

    float dMean   = sumD / sumW;
    float dMin    = 1.0 / max(minZ, 1e-3);
    float dTarget = lerp(dMean, dMin, CA_AF_MIN_BIAS);
    float dPlane  = 1.0 / plane;

    float errPx = abs(LensSignedCoCPixels(1.0 / max(dTarget, 1e-6), slope, plane));
    track = (errPx > ((track > 0.5) ? CA_AF_HOLD_PX : CA_AF_GO_PX)) ? 1.0 : 0.0;

    float speed = saturate(AutoFocusSpeed);
    float tau   = lerp(CA_AF_TAU_SLOW, CA_AF_TAU_FAST, speed * speed);
    if (dTarget > dPlane)
        tau *= 0.5;

    float dt    = max(FrameTime * 0.001, 0.0);
    float blend = (speed <= 0.0) ? 0.0 : 1.0 - exp(-dt / max(tau, 1e-4));
    float dOut  = lerp(dPlane, dTarget, saturate(blend));

    if (track < 0.5)
        dOut = dPlane;
    if (prev <= 1e-4)
        dOut = dTarget;

    float planeOut = 1.0 / max(dOut, 1e-6);
    CAAutoFocusStore(float4(planeOut, 0.0, 0.0, track));
}

float4 CAColorInner(float4 vpos : SV_Position, float2 uv : TEXCOORD0) : SV_Target
{
    float2 t     = float2(BUFFER_RCP_WIDTH, BUFFER_RCP_HEIGHT);
    float2 inset = t * 0.5;
    float3 rawCenter = tex2D(ReShade::BackBuffer, clamp(uv, inset, 1.0 - inset)).rgb;

    if (Amount <= 0.0 && DebugView <= 3)
        return float4(rawCenter, 1.0);

    float4 dofState = HCDoFStateFetch();
    bool dofActive = HCDoFStateActive(dofState);

    float rn = CARadiusNorm(uv);
    // Clamped here because a preset value bypasses the slider limits.
    float falloff = saturate(LateralFalloff);
    float shape = lerp(rn, rn * rn * rn, falloff);

    bool latView = (DebugView == 0 || DebugView == 1 || DebugView == 4);
    bool locaView = (DebugView == 0 || DebugView == 2 || DebugView == 4);
    bool comaView = (DebugView == 0 || DebugView == 3 || DebugView == 4);

    float eLat = latView ? CALateral() * CACornerFactor() * shape * Amount : 0.0;
    float sR = 1.0 + eLat;
    float sB = 1.0 - eLat * CABlueRatio();

    float amountScale = max(Amount, 0.0);
    float loca = CALongitudinal();
    float comaAmount = CAComaAmount();

    float2 field = FieldMm(uv);
    float corner = max(CornerMm(), 1e-6);
    float q = dot(field, field) / (corner * corner);
    float2 radial = field / max(length(field), 1e-6);
    float anam = max(((HCCam_Mode() == HC_CAM_MODE_PRESET) ? HCCam_Anamorphic() : Anamorphic), 0.01);

    float comaReach = max(comaAmount, 0.0) * amountScale * LensLoCAAperture() * sqrt(saturate(q));
    bool comaOn = comaView && comaReach > COMA_GATE_PX;

    float centerDepth = CADepth(uv);
    bool scenePixel = centerDepth > 5e-4;

    float locaRadiusPx = 0.0;
    float locaStrength = 0.0;
    float3 locaMask = float3(0.0, 0.0, 0.0);
    if (locaView && loca > 0.0 && Amount > 0.0)
    {
        if (LoCAMode == 1)
        {
            locaRadiusPx = LOCA_BASE_PX * sqrt(amountScale);
            locaStrength = saturate(loca * LensLoCAAperture() * amountScale);
            locaMask = (LoCATint == 1) ? float3(1.0, 1.0, 0.0) : float3(1.0, 0.0, 1.0);
        }
        else if (scenePixel)
        {
            bool useDof = (LoCAMode == 0) && dofActive && AutoFocus == 1;
            float focusM = CAFocusPlane(useDof, dofState);
            float petzval = useDof ? dofState.z : 0.0;
            float coc = CACoC(centerDepth, uv, focusM, petzval);
            float hand = 1.0;

            bool front = coc >= 0.0;
            if (LoCATint == 1)
                locaMask = front ? float3(1.0, 1.0, 0.0) : float3(0.0, 0.0, 1.0);
            else
                locaMask = front ? float3(1.0, 0.0, 1.0) : float3(0.0, 1.0, 0.0);

            locaRadiusPx = (LOCA_BASE_PX + LOCA_DEPTH_PX * saturate(abs(coc) / LOCA_COC_FULL_PX))
                         * sqrt(amountScale);
            locaStrength = saturate(loca * LensLoCAAperture() * amountScale * hand);
        }
    }

    float2 pix = float2(BUFFER_WIDTH, BUFFER_HEIGHT);
    float latShiftPx = max(length((uv - 0.5) * (sR - 1.0) * pix),
                           length((uv - 0.5) * (sB - 1.0) * pix));

    if (DebugView == 4)
    {
        float maxShift = max(latShiftPx, max(locaRadiusPx * locaStrength, comaOn ? comaReach : 0.0));
        return float4((maxShift / 4.0).xxx, 1.0);
    }

    if (DebugView == 5)
    {
        bool useDof = (LoCAMode == 0) && dofActive && AutoFocus == 1;
        float focusM = CAFocusPlane(useDof, dofState);
        float petzval = useDof ? dofState.z : 0.0;
        float coc = CACoC(centerDepth, uv, focusM, petzval);
        float valid = scenePixel ? 1.0 : 0.0;
        float cocMap = saturate(0.5 + coc / 16.0);
        float focusMap = saturate(1.0 - abs(coc) / 2.0);
        float depthMap = saturate(focusM / max(centerDepth, 1e-3));
        return float4(cocMap * valid, focusMap * valid, depthMap * valid, 1.0);
    }

    bool spectral = (SpectralQuality == 1) && (latShiftPx > LOCA_SPECTRAL_PX);
    float3 centerLin = CATapRGB(uv, uv, inset, scenePixel, radial, comaReach, anam, comaOn, sR, sB, spectral);
    float3 colorLin = centerLin;

    if (locaRadiusPx > 1e-4 && locaStrength > 1e-4)
    {
        float2 stepX = float2(BUFFER_RCP_WIDTH, 0.0) * locaRadiusPx;
        float2 stepY = float2(0.0, BUFFER_RCP_HEIGHT) * (locaRadiusPx * anam);
        float3 sE = CATapRGB(uv + stepX, uv, inset, scenePixel, radial, comaReach, anam, comaOn, sR, sB, spectral);
        float3 sW = CATapRGB(uv - stepX, uv, inset, scenePixel, radial, comaReach, anam, comaOn, sR, sB, spectral);
        float3 sN = CATapRGB(uv + stepY, uv, inset, scenePixel, radial, comaReach, anam, comaOn, sR, sB, spectral);
        float3 sS = CATapRGB(uv - stepY, uv, inset, scenePixel, radial, comaReach, anam, comaOn, sR, sB, spectral);
        float3 blurred = centerLin * 0.36 + (sE + sW + sN + sS) * 0.16;

        float3 mixW = locaMask * locaStrength;
        if (LoCAMode == 1)
        {
            float l0 = log2(max(CALumaLinear(centerLin), 1e-4));
            float l1 = log2(max(CALumaLinear(sE), 1e-4));
            float l2 = log2(max(CALumaLinear(sW), 1e-4));
            float l3 = log2(max(CALumaLinear(sN), 1e-4));
            float l4 = log2(max(CALumaLinear(sS), 1e-4));
            float lMax = max(max(max(l0, l1), max(l2, l3)), l4);
            float lMin = min(min(min(l0, l1), min(l2, l3)), l4);
            mixW *= saturate((lMax - lMin) / LOCA_EDGE_LOG_RANGE);
        }
        colorLin = lerp(centerLin, blurred, mixW);
    }

    return float4(HCColor_LinearToBuffer(max(colorLin, 0.0)), 1.0);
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
    ui_tooltip = "Colored fringing toward the frame corners, plus the axial fringe that depth of field cannot make. Run after HC DoF and before distortion; needs compute and the depth buffer for the longitudinal modes.";
>
{
    pass CAAutoFocus { ComputeShader = CAAutoFocus_CS<16, 16, 1>; DispatchSizeX = 1; DispatchSizeY = 1; DispatchSizeZ = 1; }
    pass CACarry { ComputeShader = CACarry_CS<1, 1, 1>; DispatchSizeX = 1; DispatchSizeY = 1; DispatchSizeZ = 1; }
    pass CAColor { VertexShader = PostProcessVS; PixelShader = CAColor_PS; }
}
