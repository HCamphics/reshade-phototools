/*==============================================================================

    HC Camera - the one copy of the camera and lens state that every effect reads.

    Repo:    https://github.com/HCamphics/reshade-phototools
    License: CC BY-NC 4.0 - see LICENSE in the repository root.

    An effect cannot write to another effect's uniforms, and a slider cannot be moved by any shader at
    all - only an add-on can do that. What effects *can* do is share a texture: ReShade keys effect
    textures by name, so the same declaration in five files is one resource on the GPU, written by
    whoever renders into it and read by everyone else. That is the whole mechanism.

    So the camera and the lens are published once, by HC_CameraLink.fx, into HC_CameraState:

        texel 0     magic     version   frame stamp   mode
        texel 1     focal mm  f-number  max aperture  exit pupil factor
        texel 2     cat eye   clip start   blade count   blade curvature
        texel 3     softness  rim      center        ring
        texel 4     size      pupil mm  distortion k1  distortion k2
        texel 5     field hash  field size  body        -
        texel 6     gate mm w  gate mm h   pitch um    -
        texel 7     coating era  lateral CA  LoCA      anamorphic
        texel 8     groove depth  groove angle  wipe cross  micro roughness
        texel 9     oil thickness  oil fill      groove count  groove seed
        texel 10    protector     glass index   protector tilt  protector angle
        texel 11    glass thickness  protector tint r/g/b
        texel 12    groove width  groove length  groove spread  -

    Reading is one POINT fetch of a 48 x 4 byte texture, and the values do not change within a frame, so
    the compiler folds the fetches in a pixel shader into a handful of registers. Nothing here is
    per-tap: PupilShape takes the aperture block as an argument, loaded once per pixel, because a
    texture read inside a 96-tap gather would be 96 reads for one constant.

    One texture is shared but not published by the link, because it is not the link's number:

        HC_SensorBody   1 x 1 RG32F      the body HC_DigitalSensor has picked, and its frame stamp

    HC_DigitalSensor writes its combo index there and HC_AutoExposure reads it, so the meter can meter
    the way the chosen body meters instead of asking the user to pick the same camera twice. That
    effect runs first, so it reads the value a frame late - the lag exists only on the frame the choice
    changes, and it is the price of a link that costs no control. 0 means Manual, or that the sensor has
    not run, and the meter treats those the same way: no body, so its own preset decides.

    Two things can go wrong, and both are handled rather than assumed:

      The link effect can be missing, disabled, or reloaded. Then the state texture is empty, or holds
      last frame's numbers forever. The magic, the version and the frame stamp catch all three: if the
      stamp is older than one frame, this header reports the link as absent and every accessor falls
      back to the default the control used to have. A stale read is one frame of lag, which is
      invisible for a focal length, and the suite stays correct with no HC_CameraLink.fx installed.

      The link effect can be listed after the effect reading it. Then a consumer sees the previous
      frame's values - again one frame, again invisible, and the stamp check makes it explicit instead
      of accidental.

    The defaults below must stay equal to the defaults those controls had when they lived in each
    effect, so a scene with the link reporting absent renders exactly as it did before the split.

==============================================================================*/

#ifndef _HC_CAMERA_INCLUDED
#define _HC_CAMERA_INCLUDED

#include "ReShade.fxh"

// The declaration is the contract: same name, same size, same format in every effect, or ReShade binds
// whatever was created first and the mismatch is silent. Never repeat this in a .fx - include the header.
texture HC_CameraState { Width = 13; Height = 1; Format = RGBA32F; };

sampler sHC_CameraState
{
    Texture   = HC_CameraState;
    AddressU  = CLAMP;
    AddressV  = CLAMP;
    MagFilter = POINT;
    MinFilter = POINT;
    MipFilter = POINT;
};

// The body HC_DigitalSensor has picked: one number, so the meter can follow it without the user choosing twice. It is
// not part of HC_CameraState on purpose - the link is the only writer of that texture, and this one is the sensor's.
// The sensor runs *after* HC_AutoExposure, so the meter reads the previous frame's value: one frame of lag on the frame
// the body changes, and none at all while it stays put.
// The stamp is masked to 16 bits on both sides, by the publisher and here. An RGBA32F texel holds every
// integer exactly only up to 2^24, so an unmasked frame count would begin rounding after about 39 hours at
// 120 fps and the difference would alternate between 0 and 2 - which flickers the warning banner. Masked, it
// wraps every 18 minutes at 60 fps and the unsigned subtraction wraps with it.
#define HC_CAM_STAMP_MASK 0xFFFFu

uniform uint HC_FRAMECOUNT < source = "framecount"; >;

// DoF's hand-off to HC_ChromaticAberration: x focus plane (m), y 0 when DoF drives blur, negative when not
// driving blur (LoCA is owned by HC_ChromaticAberration), z Petzval curvature, w masked frame stamp. The x > 0 test keeps an unwritten texel from
// reading as frame 0's state; the stamp reverts to standalone CA when HC_DoF is off or removed.
texture HC_DoFState { Width = 1; Height = 1; Format = RGBA32F; };

sampler sHC_DoFState
{
    Texture   = HC_DoFState;
    AddressU  = CLAMP;
    AddressV  = CLAMP;
    MagFilter = POINT;
    MinFilter = POINT;
    MipFilter = POINT;
};

#define HC_DOF_STAMP_MASK 0xFFFFu

float4 HCDoFStateFetch()
{
    return tex2Dfetch(sHC_DoFState, int2(0, 0));
}

bool HCDoFStateLive(float4 s)
{
    if (s.x <= 0.0)
        return false;
    const uint stamp = (uint)max(s.w, 0.0);
    const uint age   = (HC_FRAMECOUNT - stamp) & HC_DOF_STAMP_MASK;
    return age <= 1u;
}

bool HCDoFStateActive(float4 s)
{
    return HCDoFStateLive(s) && s.y >= 0.0;
}

texture HC_SensorBody { Width = 1; Height = 1; Format = RG32F; };

sampler sHC_SensorBody
{
    Texture   = HC_SensorBody;
    AddressU  = CLAMP;
    AddressV  = CLAMP;
    MagFilter = POINT;
    MinFilter = POINT;
    MipFilter = POINT;
};

// The pre-look scene for HC_Scopes' scene-referred false color: the frame with the exposure applied and before the
// sensor's tone, in linear SDR-white units (1.0 is the pack's linear unit, 100 nits / SDR white). HC Auto Exposure
// writes it from the ungraded backbuffer, so it is scene light only as far as the game's own tone map allows - not
// radiance from before the game's display transform. HC_SceneTapStamp is the masked frame stamp (the same 16-bit
// convention as HC_CameraState): readers ignore the tap when it is more than one frame old, which is what "HC Auto
// Exposure is off, or runs after this effect" looks like. The 256x144 RGBA16F tap costs 0.28 MiB, fixed.
texture HC_SceneTap { Width = 256; Height = 144; Format = RGBA16F; };

sampler sHC_SceneTap
{
    Texture   = HC_SceneTap;
    AddressU  = CLAMP;
    AddressV  = CLAMP;
    MagFilter = LINEAR;
    MinFilter = LINEAR;
    MipFilter = POINT;
};

texture HC_SceneTapStamp { Width = 1; Height = 1; Format = R32F; };

sampler sHC_SceneTapStamp
{
    Texture   = HC_SceneTapStamp;
    AddressU  = CLAMP;
    AddressV  = CLAMP;
    MagFilter = POINT;
    MinFilter = POINT;
    MipFilter = POINT;
};

// The combo index, or 0 for Manual and for "the sensor has not run yet". One texel carries both meanings because the
// meter treats them the same way: no body, so its own preset decides.
//
// The second channel is the same masked frame stamp HC_CameraState uses, and for the same reason: without it a
// disabled sensor left its last body in place for the rest of the session, and the only fix was a checkbox the
// user had to remember to clear. The sensor runs *after* this shader, so a live sensor is always one frame old -
// two frames of slack is what separates "alive" from "not running".
// Two FFT blooms in one chain halve the frame rate and double-count the highlight energy, and neither effect can
// see the other from inside itself. Each of the two bloom shaders owns one of these texels and stamps it every
// frame; each reads the other, and a stamp from the current frame means the other one is running too.
//
// One slot per effect rather than one shared counter: a counter would need an atomic across two dispatches and
// would never be able to say *which* one was the duplicate.
texture HC_BloomSlot0 { Width = 1; Height = 1; Format = RG32F; };
texture HC_BloomSlot1 { Width = 1; Height = 1; Format = RG32F; };

sampler sHC_BloomSlot0 { Texture = HC_BloomSlot0; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };
sampler sHC_BloomSlot1 { Texture = HC_BloomSlot1; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };

#define HC_BLOOM_STAMP_MASK 0xFFFFu

// True when the *other* bloom effect stamped this frame. Slot 0 is HC_FFTBloom, slot 1 is HC_FFTBloom_Aperture.
bool HCBloomTwice(int own)
{
    const float2 peer = (own == 0) ? tex2Dfetch(sHC_BloomSlot1, int2(0, 0)).xy
                                   : tex2Dfetch(sHC_BloomSlot0, int2(0, 0)).xy;

    const uint stamp = (uint)max(peer.x, 0.0);
    const uint age   = (HC_FRAMECOUNT - stamp) & HC_BLOOM_STAMP_MASK;

    return peer.y > 0.5 && age == 0u;
}

// What glass HC Lens Filters has fitted, so the glow effects can stop double-counting a veil the front glass already put
// in the frame. Same contract as the two bloom slots above: declared once here, a masked frame stamp, and a reader that
// reports "no glass" rather than a stale value. It is a texture and not a uniform on purpose - Performance Mode bakes
// uniforms into constants per effect, so a uniform could never carry another effect's state.
//
//   texel 0   ndStops   scatterAmount   veilWeight   stamp
//   texel 1   gndStops  spotStops       glassType    diffusion mode
//
texture HC_FilterState { Width = 2; Height = 1; Format = RGBA32F; };

sampler sHC_FilterState
{
    Texture   = HC_FilterState;
    AddressU  = CLAMP;
    AddressV  = CLAMP;
    MagFilter = POINT;
    MinFilter = POINT;
    MipFilter = POINT;
};

#define HC_FILTER_STAMP_MASK 0xFFFFu

// Far-field veil the front glass is already adding, or 0 when it is not running. One frame of slack, like the sensor's
// body: Camera Link and the sensor both run after the lens filters in the recommended order.
float HCFilterVeil()
{
    const float4 s = tex2Dfetch(sHC_FilterState, int2(0, 0));

    const uint stamp = (uint)max(s.w, 0.0);
    const uint age   = (HC_FRAMECOUNT - stamp) & HC_FILTER_STAMP_MASK;

    return (age <= 1u) ? saturate(s.z) : 0.0;
}

// The body HC Digital Sensor is rendering, or -1 when it is not rendering one.
//
// The published value is the body row plus one, so an unwritten texel - (0, 0, 0, 0) - means "no sensor", not "body
// row 0". Both matter: row 0 is ARRI, which a suite can genuinely choose, and -1 is Manual. With a plain row in .x a
// technique that had never run was indistinguishable from ARRI, and a reader metered with ARRI's headroom or took
// ARRI's gate without saying so.
//
// The stamp window is one frame rather than none because this effect and HC Auto Exposure run *before* HC Digital
// Sensor: on frame N they read what it wrote on N - 1. One frame of slack is the normal case; a technique that has
// been switched off stops advancing the stamp and drops to -1 immediately after, which is the point - ReShade does
// not clear a shared texture on disable, so the texel otherwise keeps the last body it saw for ever.
float HC_SensorBodyIndex()
{
    const float2 v = tex2Dfetch(sHC_SensorBody, int2(0, 0)).xy;

    const uint stamp = (uint)max(v.y, 0.0);
    const uint age   = (HC_FRAMECOUNT - stamp) & HC_CAM_STAMP_MASK;

    return (v.x > 0.5 && age <= 1u) ? (v.x - 1.0) : -1.0;
}

// 18499, not a 32-bit magic: an RGBA32F texel holds integers exactly only up to 2^24, so a "proper"
// constant like 0x48434331 would come back rounded and never compare equal.
#define HC_CAM_MAGIC    18499.0
#define HC_CAM_VERSION  2.1
#define HC_CAM_TEXEL_W  (1.0 / 13.0)

#define HC_CAM_T_HEAD   0
#define HC_CAM_T_LENS   1
#define HC_CAM_T_PUPIL  2
#define HC_CAM_T_APOD   3
#define HC_CAM_T_SIZE   4
#define HC_CAM_T_FIELD  5
#define HC_CAM_T_GATE   6
#define HC_CAM_T_ABERR  7
#define HC_CAM_T_SURFACE 8
#define HC_CAM_T_OIL     9
#define HC_CAM_T_PROTECT 10
#define HC_CAM_T_TINT    11
#define HC_CAM_T_GROOVE  12

// Link modes, as the link effect writes them into texel 0's w.
#define HC_CAM_MODE_OFF     0.0
#define HC_CAM_MODE_MANUAL  1.0
#define HC_CAM_MODE_PRESET  2.0

// Defaults: the values these controls defaulted to in each effect before they moved here. A focal
// length, an f-number and a pupil that do not agree are worse than a documented fallback.
#define HC_CAM_DEF_FOCAL        50.0
#define HC_CAM_DEF_FNUMBER       2.8
#define HC_CAM_DEF_MAX_APERTURE  1.4
#define HC_CAM_DEF_EXIT_PUPIL    1.0
#define HC_CAM_DEF_CATEYE        0.5
#define HC_CAM_DEF_CATEYE_START  0.35
#define HC_CAM_DEF_SIDES         6.0
#define HC_CAM_DEF_CURVATURE     0.0
#define HC_CAM_DEF_SOFTNESS      0.03
#define HC_CAM_DEF_RIM           0.0
#define HC_CAM_DEF_CENTER        0.0
#define HC_CAM_DEF_RING          0.0
#define HC_CAM_DEF_SIZE          0.35
// The body an unlinked suite renders as: Manual, no body. HC Digital Sensor's own default follows the link, so it
// lands on the manual sliders too, whose defaults reproduce the reference look.
#define HC_CAM_DEF_BODY          -1.0
// Shared surface and protector priors. Manual lens row 0 and the Camera Link sliders use the same values,
// so a suite without the link renders the same clean glass the old per-effect defaults did.
#define HC_CAM_DEF_GROOVE_DEPTH  0.0
#define HC_CAM_DEF_GROOVE_ANGLE  35.0
#define HC_CAM_DEF_WIPE_CROSS    0.0
#define HC_CAM_DEF_MICRO_ROUGHNESS 0.0
#define HC_CAM_DEF_GROOVE_COUNT  4.0
#define HC_CAM_DEF_GROOVE_WIDTH  1.0
#define HC_CAM_DEF_GROOVE_LENGTH 1.0
#define HC_CAM_DEF_GROOVE_SPREAD 1.0
#define HC_CAM_DEF_GROOVE_SEED   7.0
#define HC_CAM_DEF_OIL_THICKNESS 0.0
#define HC_CAM_DEF_OIL_FILL      0.0
#define HC_CAM_DEF_PROTECTOR     0.0
#define HC_CAM_DEF_GLASS_INDEX   1.52
#define HC_CAM_DEF_PROTECTOR_TILT 0.0
#define HC_CAM_DEF_PROTECTOR_ANGLE 0.0
#define HC_CAM_DEF_GLASS_THICKNESS 0.5
#define HC_CAM_DEF_PROTECTOR_TINT float3(1.0, 1.0, 1.0)

// One texel, by index. The +0.5 is the texel center: sampling exactly on a boundary with POINT
// filtering rounds in whichever direction the driver feels like.
float4 HCCam_Texel(int index)
{
    return tex2Dlod(sHC_CameraState, float4(((float)index + 0.5) * HC_CAM_TEXEL_W, 0.5, 0.0, 0.0));
}


// False when the link effect has not written this texture for at least two frames - not installed,
// disabled, or reloading. Every accessor below falls through to its default on false.
bool HCCam_Linked()
{
    float4 head = HCCam_Texel(HC_CAM_T_HEAD);

    return head.x == HC_CAM_MAGIC
        && head.y == HC_CAM_VERSION
        && ((HC_FRAMECOUNT - (uint)head.z) & HC_CAM_STAMP_MASK) <= 1u;
}

float HCCam_Mode()
{
    return HCCam_Linked() ? HCCam_Texel(HC_CAM_T_HEAD).w : HC_CAM_MODE_OFF;
}

/*==============================================================================
    The lens
==============================================================================*/

float HCCam_FocalMm()
{
    return HCCam_Linked() ? HCCam_Texel(HC_CAM_T_LENS).x : HC_CAM_DEF_FOCAL;
}

float HCCam_FNumber()
{
    return HCCam_Linked() ? HCCam_Texel(HC_CAM_T_LENS).y : HC_CAM_DEF_FNUMBER;
}

float HCCam_MaxAperture()
{
    return HCCam_Linked() ? HCCam_Texel(HC_CAM_T_LENS).z : HC_CAM_DEF_MAX_APERTURE;
}

float HCCam_ExitPupilFactor()
{
    return HCCam_Linked() ? HCCam_Texel(HC_CAM_T_LENS).w : HC_CAM_DEF_EXIT_PUPIL;
}

// Entrance pupil diameter in millimeters: the aperture a vignette, a flare ghost or a grain model would
// otherwise have to divide out for itself.
float HCCam_PupilMm()
{
    return HCCam_Linked() ? HCCam_Texel(HC_CAM_T_SIZE).y
                          : HC_CAM_DEF_FOCAL / HC_CAM_DEF_FNUMBER;
}

/*==============================================================================
    The pupil
==============================================================================*/

float HCCam_CatEye()
{
    return HCCam_Linked() ? HCCam_Texel(HC_CAM_T_PUPIL).x : HC_CAM_DEF_CATEYE;
}

float HCCam_CatEyeStart()
{
    return HCCam_Linked() ? HCCam_Texel(HC_CAM_T_PUPIL).y : HC_CAM_DEF_CATEYE_START;
}

float HCCam_Sides()
{
    return HCCam_Linked() ? HCCam_Texel(HC_CAM_T_PUPIL).z : HC_CAM_DEF_SIDES;
}

float HCCam_Curvature()
{
    return HCCam_Linked() ? HCCam_Texel(HC_CAM_T_PUPIL).w : HC_CAM_DEF_CURVATURE;
}

float HCCam_Softness()
{
    return HCCam_Linked() ? HCCam_Texel(HC_CAM_T_APOD).x : HC_CAM_DEF_SOFTNESS;
}

float HCCam_Rim()
{
    return HCCam_Linked() ? HCCam_Texel(HC_CAM_T_APOD).y : HC_CAM_DEF_RIM;
}

float HCCam_Center()
{
    return HCCam_Linked() ? HCCam_Texel(HC_CAM_T_APOD).z : HC_CAM_DEF_CENTER;
}

float HCCam_Ring()
{
    return HCCam_Linked() ? HCCam_Texel(HC_CAM_T_APOD).w : HC_CAM_DEF_RING;
}

float HCCam_Size()
{
    return HCCam_Linked() ? HCCam_Texel(HC_CAM_T_SIZE).x : HC_CAM_DEF_SIZE;
}

// The sensor gate the lens maths is built on: width, height, pixel pitch. HC_Lens.fxh reads these instead of
// assuming 36x24, so the CoC, the cos^4 falloff and the chromatic aberration's corner all follow the same gate.
float HCCam_GateW()
{
    return HCCam_Linked() ? HCCam_Texel(HC_CAM_T_GATE).x : 36.0;
}

float HCCam_GateH()
{
    return HCCam_Linked() ? HCCam_Texel(HC_CAM_T_GATE).y : 24.0;
}

float HCCam_PitchUm()
{
    return HCCam_Linked() ? HCCam_Texel(HC_CAM_T_GATE).z : 8.4;
}

// Brown-Conrady radial coefficients for the active lens, so HC_LensDistortion can follow the preset instead of
// asking for them twice. Zero is a valid value (rectilinear), so the shader decides between link and manual.
float HCCam_DistortionK1()
{
    return HCCam_Linked() ? HCCam_Texel(HC_CAM_T_SIZE).z : 0.0;
}

float HCCam_DistortionK2()
{
    return HCCam_Linked() ? HCCam_Texel(HC_CAM_T_SIZE).w : 0.0;
}

// Per-lens aberrations the effects used to keep their own copies of. The coating era is the one the newer
// shaders needed: a single-coated Helios and a nano-coated RF should not look the same at the same focal length.
float HCCam_CoatingEra()
{
    return HCCam_Linked() ? HCCam_Texel(HC_CAM_T_ABERR).x : 0.0;
}

float HCCam_LateralCA()
{
    return HCCam_Linked() ? HCCam_Texel(HC_CAM_T_ABERR).y : 0.5;
}

float HCCam_LoCA()
{
    return HCCam_Linked() ? HCCam_Texel(HC_CAM_T_ABERR).z : 0.0;
}

float HCCam_Anamorphic()
{
    return HCCam_Linked() ? HCCam_Texel(HC_CAM_T_ABERR).w : 1.0;
}

// Shared front-surface condition and protector glass. These moved out of the FFT bloom, lens coating and
// lens flare because they describe the glass in front of the camera, not one effect's look.
float HCCam_GrooveDepth()
{
    return HCCam_Linked() ? HCCam_Texel(HC_CAM_T_SURFACE).x : HC_CAM_DEF_GROOVE_DEPTH;
}

float HCCam_GrooveAngle()
{
    return HCCam_Linked() ? HCCam_Texel(HC_CAM_T_SURFACE).y : HC_CAM_DEF_GROOVE_ANGLE;
}

float HCCam_WipeCross()
{
    return HCCam_Linked() ? HCCam_Texel(HC_CAM_T_SURFACE).z : HC_CAM_DEF_WIPE_CROSS;
}

float HCCam_MicroRoughness()
{
    return HCCam_Linked() ? HCCam_Texel(HC_CAM_T_SURFACE).w : HC_CAM_DEF_MICRO_ROUGHNESS;
}

float HCCam_GrooveCount()
{
    return HCCam_Linked() ? HCCam_Texel(HC_CAM_T_OIL).z : HC_CAM_DEF_GROOVE_COUNT;
}

float HCCam_GrooveSeed()
{
    return HCCam_Linked() ? HCCam_Texel(HC_CAM_T_OIL).w : HC_CAM_DEF_GROOVE_SEED;
}

float HCCam_GrooveWidth()
{
    return HCCam_Linked() ? HCCam_Texel(HC_CAM_T_GROOVE).x : HC_CAM_DEF_GROOVE_WIDTH;
}

float HCCam_GrooveLength()
{
    return HCCam_Linked() ? HCCam_Texel(HC_CAM_T_GROOVE).y : HC_CAM_DEF_GROOVE_LENGTH;
}

float HCCam_GrooveSpread()
{
    return HCCam_Linked() ? HCCam_Texel(HC_CAM_T_GROOVE).z : HC_CAM_DEF_GROOVE_SPREAD;
}

float HCCam_OilThickness()
{
    return HCCam_Linked() ? HCCam_Texel(HC_CAM_T_OIL).x : HC_CAM_DEF_OIL_THICKNESS;
}

float HCCam_OilFill()
{
    return HCCam_Linked() ? HCCam_Texel(HC_CAM_T_OIL).y : HC_CAM_DEF_OIL_FILL;
}

float HCCam_Protector()
{
    return HCCam_Linked() ? HCCam_Texel(HC_CAM_T_PROTECT).x : HC_CAM_DEF_PROTECTOR;
}

float HCCam_GlassIndex()
{
    return HCCam_Linked() ? HCCam_Texel(HC_CAM_T_PROTECT).y : HC_CAM_DEF_GLASS_INDEX;
}

float HCCam_ProtectorTilt()
{
    return HCCam_Linked() ? HCCam_Texel(HC_CAM_T_PROTECT).z : HC_CAM_DEF_PROTECTOR_TILT;
}

float HCCam_ProtectorAngle()
{
    return HCCam_Linked() ? HCCam_Texel(HC_CAM_T_PROTECT).w : HC_CAM_DEF_PROTECTOR_ANGLE;
}

float HCCam_GlassThickness()
{
    return HCCam_Linked() ? HCCam_Texel(HC_CAM_T_TINT).x : HC_CAM_DEF_GLASS_THICKNESS;
}

float3 HCCam_ProtectorTint()
{
    return HCCam_Linked() ? HCCam_Texel(HC_CAM_T_TINT).yzw : HC_CAM_DEF_PROTECTOR_TINT;
}

// Which body HC Camera Link is emulating, as a *table row*: -1 for Manual, 0..12 for the bodies in
// HC_SensorProfiles.fxh. HC Digital Sensor resolves its own body from this when its Camera Preset is on
// "From Camera Link", which is what makes one selector own the whole camera rather than two combos that
// have to be kept in step by hand.
float HCCam_BodyIndex()
{
    return HCCam_Linked() ? HCCam_Texel(HC_CAM_T_FIELD).z : HC_CAM_DEF_BODY;
}

// The hash the link's pupil bake keys on. Reading it rather than recomputing it means a consumer re-bakes
// its own kernel exactly when the pupil changes, without knowing which control changed.
float HCCam_FieldSignature()
{
    return HCCam_Linked() ? HCCam_Texel(HC_CAM_T_FIELD).x : -1.0;
}

/*==============================================================================
    The pupil field

    The procedural aperture, evaluated once by HC_CameraLink.fx and shared: R is rn, the normalized radial
    distance with 1.0 at the iris edge, and G is the dust multiplier. d runs over [-0.5, 0.5] in pupil
    units - the edge sits at |d| = size / 2 - so the texture coordinate is d + 0.5.

    Why a distance field rather than a baked mask: a mask would bake the edge softness too, and the consumers
    need different ones. The bloom bakes a razor edge; the depth of field widens it to its own tap spacing or
    the disc rim aliases as the spiral rotates. rn is the one thing the polygon maths produces, so each
    consumer keeps its own smoothstep and only the atan2, the cos and the sector fold are memoized.
==============================================================================*/

// 1024, not 512: rn would be fine at 512 (about 0.003 pupil radii of error at the default size), but the
// dust in G inherits the resolution, and the iris only spans ~360 of these texels at size 0.35.
#define HC_PUPIL_SIZE 1024

texture HC_PupilField { Width = HC_PUPIL_SIZE; Height = HC_PUPIL_SIZE; Format = RG16F; };

sampler sHC_PupilField
{
    Texture   = HC_PupilField;
    AddressU  = CLAMP;
    AddressV  = CLAMP;
    MagFilter = LINEAR;
    MinFilter = LINEAR;
    MipFilter = POINT;
};

float2 HCCam_PupilFetch(float2 d)
{
    return tex2Dlod(sHC_PupilField, float4(d + 0.5, 0.0, 0.0)).xy;
}

// A box-downsampled copy for the gather, which evaluates the pupil once per tap: 48-96 taps across an iris
// that spans ~360 of the 1024 texels means a tap looks at 4-8 texels, so a full-resolution fetch costs an
// 8x cache line to read something it then averages anyway - and a point sample of a map that fine makes a
// thin scratch appear and vanish as the spiral rotates. 128 puts the iris on ~45 texels, which is the
// spacing the taps actually have.
#define HC_PUPIL_LOW 128

texture HC_PupilFieldLow { Width = HC_PUPIL_LOW; Height = HC_PUPIL_LOW; Format = RG16F; };

sampler sHC_PupilFieldLow
{
    Texture   = HC_PupilFieldLow;
    AddressU  = CLAMP;
    AddressV  = CLAMP;
    MagFilter = LINEAR;
    MinFilter = LINEAR;
    MipFilter = POINT;
};

float2 HCCam_PupilFetchLow(float2 d)
{
    return tex2Dlod(sHC_PupilFieldLow, float4(d + 0.5, 0.0, 0.0)).xy;
}

/*==============================================================================
    Cache hashing, shared by the link's field bake and the bloom's kernel bake
==============================================================================*/

// A slider step must move the result by far more than float noise: the smallest step contributes ~2e-4,
// while a difference in FMA contraction between two entry points is ~1e-7. The comparison is tolerant, so
// exact bit reproducibility is not needed.
float HashStep(float s, float v)
{
    return frac(s * 3.17 + v * 0.7331);
}

// NaN-safe on purpose: abs(NaN - fresh) > eps is false, so the obvious form reports "unchanged" for a stored
// value that came back non-finite, and the cache then never rebakes - a bloom stuck on an old kernel with no
// error anywhere. Negating an ordered comparison can only be true where the comparison itself is ordered, so a
// NaN reads as "changed", the bake runs once, and the fresh signature repairs the state.
bool SignatureChanged(float stored, float fresh)
{
    return !(abs(stored - fresh) <= 1e-5);
}

// Hash of the resolved shared surface values that affect a PSF bake. HC_CameraLink computes it once
// from the active lens row and publishes it in the groove texel's spare component; consumers hash this
// one float instead of re-fetching every surface field per bake thread.
float HCCam_SurfaceSignatureValues(float depth, float angle, float wipe, float count, float width,
                                   float length, float spread, float seed, float oilThick, float oilFill)
{
    float s = 0.5;
    s = HashStep(s, depth / 400.0);
    s = HashStep(s, angle / 180.0);
    s = HashStep(s, wipe);
    s = HashStep(s, count / 16.0);
    s = HashStep(s, width / 2.0);
    s = HashStep(s, length / 2.0);
    s = HashStep(s, spread / 2.0);
    s = HashStep(s, seed / 999.0);
    s = HashStep(s, oilThick / 2500.0);
    s = HashStep(s, oilFill);
    return 0.5 + 0.5 * s;
}

float HCCam_SurfaceSignature()
{
    return HCCam_Linked() ? HCCam_Texel(HC_CAM_T_GROOVE).w
                          : HCCam_SurfaceSignatureValues(HC_CAM_DEF_GROOVE_DEPTH, HC_CAM_DEF_GROOVE_ANGLE,
                                                         HC_CAM_DEF_WIPE_CROSS, HC_CAM_DEF_GROOVE_COUNT,
                                                         HC_CAM_DEF_GROOVE_WIDTH, HC_CAM_DEF_GROOVE_LENGTH,
                                                         HC_CAM_DEF_GROOVE_SPREAD, HC_CAM_DEF_GROOVE_SEED,
                                                         HC_CAM_DEF_OIL_THICKNESS, HC_CAM_DEF_OIL_FILL);
}

/*==============================================================================
    The "camera link is not running" warning

    Every effect draws this over its own final pass, so a user who never enabled HC_CameraLink.fx finds out
    from the picture instead of wondering where the lens sliders went. Full-frame UV, so the banner stretches
    to any aspect ratio; the PNG is opaque, so the transparency is ours. Off the moment the link reports in.
==============================================================================*/

// 1280x720, not the PNG's native 1920x1080: a source texture is created at the annotated size and the image
// is resized to it, and this one is only ever sampled stretched across the frame - so the extra megapixels
// were 8.3 MB of VRAM in every effect for no legibility anyone could see.
//
// An effect that never calls HCWarn (HC AutoExposure, Camera Link, Mastering and Scopes) defines
// HC_NO_LINK_WARNING before including this header and does not pay the 3.7 MB for a banner it would never
// draw. It is opt-out rather than opt-in so a new effect cannot forget the warning by accident. The same
// name may also be set in a preset's PreprocessorDefinitions, which applies it to every effect: the banner
// texture is omitted and HC_Debug.fxh's HCWarn becomes a pass-through, so every call site still compiles.
#ifndef HC_NO_LINK_WARNING
texture TexWarning < source = "RequirementWarning.png"; > { Width = 1280; Height = 720; Format = RGBA8; };

sampler sWarning
{
    Texture     = TexWarning;
    AddressU    = CLAMP;
    AddressV    = CLAMP;
    MagFilter   = LINEAR;
    MinFilter   = LINEAR;
    MipFilter   = POINT;
    // The art is a hard-edged grayscale icon, so a gamma decode would bend its anti-aliased edges and the mask
    // below reads it as coverage rather than as a color.
    SRGBTexture = FALSE;
};

#define HC_WARN_OPACITY 0.75

// HC_IgnoreWarnings and HCWarn() used to live here, which put the "Debug" category above every effect's own
// settings: ReShade orders categories by the first control declared in each, and this header is included first.
// They are declared in HC_Debug.fxh instead, which every effect includes after its own uniforms.
#endif // HC_NO_LINK_WARNING

#endif // _HC_CAMERA_INCLUDED
