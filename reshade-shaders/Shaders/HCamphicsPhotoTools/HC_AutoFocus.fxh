/*==============================================================================

    HC AutoFocus - the stateful focus plane for HC Depth of Field.

    One 16x16 workgroup measures the focus window, reduces it in dioptres, and eases the plane with a Schmitt
    trigger. AutoFocusCarryForward() (called from the CoC pass) moves the previous plane so no pass reads the
    texel it writes.

    Repo:    https://github.com/HCamphics/reshade-phototools
    License: CC BY-NC 4.0 - see LICENSE in the repository root.

==============================================================================*/

#ifndef _HC_AUTOFOCUS_INCLUDED
#define _HC_AUTOFOCUS_INCLUDED

#include "ReShade.fxh"
#include "HC_Lens.fxh"

// Milliseconds per frame, from ReShade. Only the autofocus uses it, to make its smoothing frame-rate
// independent - a per-frame lerp would rack four times faster at 240 fps than at 60.
uniform float FrameTime < source = "frametime"; >;

uniform int AutoFocus <
    ui_type = "combo";
    ui_items = "Manual\0Auto\0";
    ui_category = "Depth of Field";
    ui_label = "Focus Mode";
    ui_tooltip = "Manual uses Focus Distance; Auto measures the depth buffer and eases focus to a new subject.";
> = 1;

uniform float FocusDistance <
    ui_type = "drag"; ui_min = 0.05; ui_max = 100.0; ui_step = 0.01;
    ui_category = "Depth of Field";
    ui_label = "Focus Distance";
    ui_tooltip = "Distance that stays sharp, in the units set by the depth buffer far plane (meters by default). Manual only.";
> = 2.0;

uniform float2 AutoFocusCenter <
    ui_type = "drag"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Depth of Field";
    ui_label = "Auto Focus Center";
    ui_tooltip = "Where Auto Focus measures, in Auto mode only: (0, 0) is the center and (-1, -1) the top left; values run -1 to 1.";
> = float2(0.0, 0.0);

uniform float AutoFocusRadius <
    ui_type = "drag"; ui_min = 0.05; ui_max = 0.5; ui_step = 0.01;
    ui_category = "Depth of Field";
    ui_label = "Auto Focus Radius";
    ui_tooltip = "Auto Focus window half-height as a fraction of the frame; bigger is steadier. Auto mode only.";
> = 0.12;

uniform float AutoFocusSpeed <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Depth of Field";
    ui_label = "Auto Focus Speed";
    ui_tooltip = "How fast Auto Focus follows a subject; 0 freezes it. Auto mode only.";
> = 0.35;

uniform float AutoFocusIgnoreNear <
    ui_type = "drag"; ui_min = 0.0; ui_max = 10.0; ui_step = 0.01;
    ui_category = "Depth of Field";
    ui_label = "Auto Focus Near Limit";
    ui_tooltip = "Auto Focus ignores measurements closer than this, in meters by default, so a held weapon cannot pull focus. Auto mode only.";
> = 0.6;

// Focus state, one texel each. Two of them so the autofocus pass can read last frame's plane and write this
// frame's without ever reading and writing one resource. R32F rather than R16F because the value is meters:
// a half float steps visibly at long focus distances, and a texel costs nothing.
texture TexFocus     { Width = 1; Height = 1; Format = R32F; };
texture TexFocusPrev { Width = 1; Height = 1; Format = R32F; };

sampler sFocus     { Texture = TexFocus;     AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };

sampler sFocusPrev { Texture = TexFocusPrev; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };

storage2D stFocus     { Texture = TexFocus; };

storage2D stFocusPrev { Texture = TexFocusPrev; };

// ReShade returns view distance divided by the linearization far plane, so this is meters.
float LinearDepth(float2 uv)
{
    return ReShade::GetLinearizedDepth(uv) * RESHADE_DEPTH_LINEARIZATION_FAR_PLANE;
}

// The plane the lens is actually focused at, in meters: the smoothed one the autofocus maintains, or the
// slider when it is off. One texel read, broadcast to every pixel.
float FocusPlane()
{
    return (AutoFocus == 1) ? max(tex2Dlod(sFocus, float4(0.5, 0.5, 0.0, 0.0)).r, 1e-3) : max(FocusDistance, 1e-3);
}

/*==============================================================================
    Autofocus

    One workgroup of 16x16 does the whole job: every thread measures one point of the window, then thread
    zero reduces the 256 values and moves the plane. It is a 1x1 dispatch, so the serial reduce costs
    nothing worth optimizing and it keeps the tuning in one place.

    The measurement weights each sample by 1/z^2, because the CoC
    moves as 1/(S1 z) with the focus distance, so a near surface is what a focus pull is actually about -
    and that also makes sky and infinity harmless by construction, since their weight vanishes instead of
    needing a far-plane special case. Then lean 15% toward the nearest sample so a subject in front of a
    wall wins, which is the same intent as a foreground percentile at a fraction of the effort.

    Everything after that is in diopters, because a lens's blur is linear in 1/z and nothing else here is:
    the mean, the lean and the easing.

    Two things are added on top, both from watching what a naive version does:

      * a deadband - hold the plane while it is already where it should be, measured as the CoC the
        target has at the plane rather than as the window's own sharpness. Without this the weighted mean
        of a wall drifts as the camera pans and the focus breathes continuously. It is a Schmitt trigger:
        engage at 1 px, hold until within 0.25.

      * a zero-state snap - the first frame, or the frame after switching it on, starts at the measurement
        instead of racking in from nothing.
==============================================================================*/

#define AF_GRID  16
#define AF_CELLS (AF_GRID * AF_GRID)

static const float AF_GO_PX      = 1.0;    // start tracking once the target is this far off the plane
static const float AF_HOLD_PX    = 0.25;   // stop once it is this close: the residual the plane settles on
static const float AF_MIN_BIAS   = 0.15;   // lean toward the nearest sample
static const float AF_TAU_SLOW    = 0.35;   // seconds, easing out
static const float AF_TAU_FAST    = 0.12;   // seconds, pulling in

groupshared float gAfDepth[AF_CELLS];
groupshared float gAfWeight[AF_CELLS];

[shader("compute")]
void AutoFocusCarryForward()
{
    tex2Dstore(stFocusPrev, int2(0, 0), tex2Dlod(sFocus, float4(0.5, 0.5, 0.0, 0.0)));
}

void DoFFocus_CS(uint3 gtid : SV_GroupThreadID)
{
    // Manual focus does not need the 256-sample measurement. A uniform branch before the barrier is
    // convergent; thread zero still writes the slider's plane so the state stays warm and FocusPlane stays valid.
    if (AutoFocus != 1)
    {
        if (gtid.x == 0 && gtid.y == 0)
            tex2Dstore(stFocus, int2(0, 0), float4(max(FocusDistance, 1e-3), 0.0, 0.0, 0.0));
        return;
    }

    uint i = gtid.y * AF_GRID + gtid.x;

    float2 g = (float2(gtid.xy) + 0.5) / (float)AF_GRID;
    float2 r = g * 2.0 - 1.0;

    // The window is square on screen. In UV, one unit of y is the frame height and one unit of x is the frame width,
    // so a radius that is square in pixels has to be *divided* by the aspect on x - multiplying made the window
    // aspect^2 wider than it was tall, 3.16:1 at 16:9, and the autofocus read a strip across the frame.
    float2 center  = saturate(AutoFocusCenter * 0.5 + 0.5);
    float2 winHalf = float2(AutoFocusRadius / ReShade::AspectRatio, AutoFocusRadius);
    float2 suv     = saturate(center + r * winHalf);

    float z = max(LinearDepth(suv), 1e-3);
    float w = rcp(z * z) * exp2(-dot(r, r) * 4.0);

    // A first-person weapon or a foreground prop sits closer than any subject will.
    if (z <= AutoFocusIgnoreNear)
        w = 0.0;

    // A sample at the far plane is sky, and 1/z^2 alone does not make it harmless: 256 of them still sum
    // to something, and panning onto sky would rack the plane to infinity and back. Reject them outright,
    // so a window with nothing but sky in it reports no usable data at all and the plane holds where it is.
    if (z >= RESHADE_DEPTH_LINEARIZATION_FAR_PLANE * 0.999)
        w = 0.0;

    gAfDepth[i]  = z;
    gAfWeight[i] = w;

    barrier();

    if (i != 0)
        return;

    float4 st   = tex2Dlod(sFocusPrev, float4(0.5, 0.5, 0.0, 0.0));
    float  prev = st.r;
    float  track = st.w;      // hysteresis state: 1 while it is following the target, 0 while it holds
    float plane = max(prev, 1e-3);
    float slope = LensCoCSlopeK(plane, HCCam_FocalMm(), HCCam_FNumber());

    float sumW = 0.0, sumD = 0.0, minZ = 1e9;

    [loop]
    for (int k = 0; k < AF_CELLS; ++k)
    {
        float wk = gAfWeight[k];
        if (wk > 0.0)
        {
            float zk = gAfDepth[k];
            sumW += wk;
            sumD += wk / zk;      // diopters, because the blur is linear in them
            minZ  = min(minZ, zk);
        }
    }

    // Nothing usable in the window: all sky, or every sample rejected. Write a valid plane rather than leaving
    // the texel alone: on the first such frame TexFocus holds zero, so FocusPlane() clamps to 1e-3 - one
    // millimetre - and the whole screen blurs.
    if (sumW <= 1e-6)
    {
        float keep = (prev > 1e-4) ? prev : max(FocusDistance, 1e-3);

        tex2Dstore(stFocus, int2(0, 0), float4(keep, 0.0, 0.0, track));
        return;
    }

    // Diopters, not meters, for the mean, the bias and the easing alike. The blur is linear in 1/z -
    // LensSignedCoCPixels is k*S1*(1/depth - 1/focus) - so a plane that eases in meters crosses the far part of a
    // rack almost instantly and then slams through the near part: measured on a 40 m to 2 m pull at tau 0.12 s,
    // easing in meters leaves 77 % of the blur still to go after a tenth of a second and spends the rest of the
    // time in the last two meters, while easing in diopters takes it down at one rate throughout. The weighted mean
    // in diopters is also the focus that minimises the window's rms blur, which is the quantity this is trying to
    // find, and the 15 % lean toward the nearest sample is then a lean in blur rather than in distance.
    float dMean   = sumD / sumW;
    float dMin    = 1.0 / max(minZ, 1e-3);
    float dTarget = lerp(dMean, dMin, AF_MIN_BIAS);
    float dPlane  = 1.0 / plane;

    // Is the plane where it should be? Measured as the CoC the *target* has at the plane, not as the window's
    // average sharpness. The average answers a different question - how sharp is the window here - and it decides
    // the same way for a subject against a busy background as for a flat wall, so it freezes the pull a whole
    // threshold short of the measurement and flips on and off at the boundary. The error to the target is the
    // quantity a focus servo actually regulates, and it is the only one that goes to zero when the plane is right.
    //
    // Schmitt, not a single threshold: engage at AF_GO_PX, hold until within AF_HOLD_PX. The residual is
    // AF_HOLD_PX whatever the engage threshold is - GO only decides when it is worth moving - so a wide engage
    // band costs no accuracy and removes the chatter a single threshold has at its own edge.
    float errPx = abs(LensSignedCoCPixels(1.0 / max(dTarget, 1e-6), slope, plane));
    track = (errPx > ((track > 0.5) ? AF_HOLD_PX : AF_GO_PX)) ? 1.0 : 0.0;

    float speed = saturate(AutoFocusSpeed);
    float tau   = lerp(AF_TAU_SLOW, AF_TAU_FAST, speed * speed);
    if (dTarget > dPlane)
        tau *= 0.5;                                   // pulling in is quicker than easing out

    float dt    = max(FrameTime * 0.001, 0.0);
    float blend = (speed <= 0.0) ? 0.0 : 1.0 - exp(-dt / max(tau, 1e-4));
    float dOut  = lerp(dPlane, dTarget, saturate(blend));

    if (track < 0.5)
        dOut = dPlane;                                // holding: the target is close enough to leave it
    if (prev <= 1e-4)
        dOut = dTarget;                               // first frame: start at the measurement

    float planeOut = 1.0 / max(dOut, 1e-6);

    tex2Dstore(stFocus, int2(0, 0), float4(planeOut, 0.0, 0.0, track));
}


#endif // _HC_AUTOFOCUS_INCLUDED
