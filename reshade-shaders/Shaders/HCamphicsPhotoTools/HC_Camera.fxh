/*==============================================================================

    HC Camera - the one copy of the camera and lens state that every effect reads.

    Repo:    https://github.com/HCamphics/reshade-phototools
    License: CC BY-NC 4.0 - see LICENSE in the repository root.

    An effect cannot write to another effect's uniforms, and a slider cannot be moved by any shader at
    all - only an add-on can do that. What effects *can* do is share a texture: ReShade keys effect
    textures by name, so the same declaration in five files is one resource on the GPU, written by
    whoever renders into it and read by everyone else. That is the whole mechanism, and it is the same
    one Launchpad uses for the G-buffer it hands to the METEOR shaders.

    So the camera and the lens are published once, by HC_CameraLink.fx, into HC_CameraState:

        texel 0     magic     version   frame stamp   mode
        texel 1     focal mm  f-number  max aperture  exit pupil factor
        texel 2     cat eye   clip start   blade count   blade curvature
        texel 3     softness  rim      center        ring
        texel 4     size      pupil mm  -             -

    Reading is one POINT fetch of a 32 x 4 byte texture, and the values do not change within a frame, so
    the compiler folds the fetches in a pixel shader into a handful of registers. Nothing here is
    per-tap: PupilShape takes the aperture block as an argument, loaded once per pixel, because a
    texture read inside a 96-tap gather would be 96 reads for one constant.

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

#ifndef HC_CAMERA_INCLUDED
#define HC_CAMERA_INCLUDED

#include "ReShade.fxh"

// The declaration is the contract: same name, same size, same format in every effect, or ReShade binds
// whatever was created first and the mismatch is silent. Never repeat this in a .fx - include the header.
texture HC_CameraState { Width = 8; Height = 1; Format = RGBA32F; };

sampler sHC_CameraState
{
    Texture   = HC_CameraState;
    AddressU  = CLAMP;
    AddressV  = CLAMP;
    MagFilter = POINT;
    MinFilter = POINT;
    MipFilter = POINT;
};

uniform uint HC_FRAMECOUNT < source = "framecount"; >;

// 18499, not a 32-bit magic: an RGBA32F texel holds integers exactly only up to 2^24, so a "proper"
// constant like 0x48434331 would come back rounded and never compare equal.
#define HC_CAM_MAGIC    18499.0
#define HC_CAM_VERSION  1.0
#define HC_CAM_TEXEL_W  (1.0 / 8.0)

#define HC_CAM_T_HEAD   0
#define HC_CAM_T_LENS   1
#define HC_CAM_T_PUPIL  2
#define HC_CAM_T_APOD   3
#define HC_CAM_T_SIZE   4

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
        && head.y >= HC_CAM_VERSION
        && ((float)HC_FRAMECOUNT - head.z) <= 1.0;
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

/*==============================================================================
    The "camera link is not running" warning

    Every effect draws this over its own final pass, so a user who never enabled HC_CameraLink.fx finds out
    from the picture instead of wondering where the lens sliders went. Full-frame UV, so the banner stretches
    to any aspect ratio; the PNG is opaque, so the transparency is ours. Off the moment the link reports in.
==============================================================================*/

texture TexWarning < source = "RequirementWarning.png"; > { Width = 1920; Height = 1080; Format = RGBA8; };

sampler sWarning
{
    Texture   = TexWarning;
    AddressU  = CLAMP;
    AddressV  = CLAMP;
    MagFilter = LINEAR;
    MinFilter = LINEAR;
    MipFilter = POINT;
};

#define HC_WARN_OPACITY 0.75

float4 HCWarn(float4 color, float2 uv)
{
    if (HCCam_Linked())
        return color;

    return float4(lerp(color.rgb, tex2D(sWarning, uv).rgb, HC_WARN_OPACITY), color.a);
}

#endif // HC_CAMERA_INCLUDED
