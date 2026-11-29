/*==============================================================================

    HC Camera Link - the camera and the lens, in one place, published for every other effect.

    Repo:    https://github.com/HCamphics/reshade-phototools
    License: CC BY-NC 4.0 - see LICENSE in the repository root.

    Install this one first. It renders four texels into HC_CameraState, a texture the other effects
    declare through HC_Camera.fxh, so a focal length set here is the focal length the bloom bakes with,
    the depth of field gathers with, the vignette falls off with and the flare ghosts through. Before
    this, the same numbers lived in up to four panels at once and had to be kept in agreement by hand.

    Why a texture and not a shared uniform: an effect cannot write to another effect's uniforms, and no
    shader can move a slider - only an add-on can. A texture written by one effect and read by another is
    the only channel the shader language has, and it is how Launchpad hands the METEOR shaders their
    G-buffer.

    What this does not own:

      Focus. The depth of field measures its own plane from the depth buffer and the chromatic
      aberration keeps its own, because a measured plane changes every frame and a published one would
      have to be written after the effect that measured it - a cycle, not a link.

      Depth. HC_CameraState is four texels of numbers, not an image; the depth buffer stays ReShade's.

    Presets are a table compiled into this file. ReShade cannot read a file at runtime, so adding a
    profile means editing the table and reloading - switching between them needs nothing but the combo.
    The numbers are the measured ones from the aperture work: a Helios 44-2 is 61% round at the corner
    at f/2, an RF 85/1.2 is 85%, which is cat eye 0.73 and 1.0 here because the pupil clip scales with
    the square of the pupil size.

    Passes, 1
        Publish   eight by one   the camera state, four texels written every frame

    Performance: eight pixels and a texture fetch. Below the resolution of the probe, which reads
    0.004 ms.

==============================================================================*/

#include "ReShade.fxh"
#include "ReShadeUI.fxh"
#include "HC_Camera.fxh"

/*==============================================================================
    UI uniforms
==============================================================================*/

uniform int LensPreset <
    ui_type = "combo";
    ui_items = "Manual\0Helios 44-2\0RF 85 1.2\0Wide Zoom 18\0";
    ui_category = "Camera";
    ui_label = "Lens Preset";
    ui_tooltip = "Publishes a measured lens instead of the controls below. Anything other than Manual ignores the Lens and Aperture controls.";
> = 0;

uniform float FocalLength <
    ui_type = "drag"; ui_min = 8.0; ui_max = 300.0; ui_step = 1.0;
    ui_category = "Lens";
    ui_label = "Focal Length";
    ui_tooltip = "Millimeters. Longer lenses blur the background harder and lose less light at the corners.";
> = 50.0;

uniform float ApertureNumber <
    ui_type = "drag"; ui_min = 1.0; ui_max = 32.0; ui_step = 0.1;
    ui_category = "Lens";
    ui_label = "Aperture";
    ui_tooltip = "f-number. Smaller means a faster lens, a wider disc of confusion and rounder corners.";
> = 2.8;

uniform float MaxAperture <
    ui_type = "drag"; ui_min = 0.95; ui_max = 8.0; ui_step = 0.05;
    ui_category = "Lens";
    ui_label = "Max Aperture";
    ui_tooltip = "The lens's widest stop: how far the pupil has closed at the current aperture.";
> = 1.4;

uniform float ExitPupilFactor <
    ui_type = "drag"; ui_min = 0.3; ui_max = 1.5; ui_step = 0.01;
    ui_category = "Lens";
    ui_label = "Exit Pupil Factor";
    ui_tooltip = "Scales the chief-ray angle: below 1 flattens a retrofocus wide-angle, as real ones are.";
> = 1.0;

uniform float CatEye <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Lens";
    ui_label = "Cat Eye";
    ui_tooltip = "How strongly the barrel clips the pupil at the frame corners. 1 is about 60% round; stopping down removes it.";
> = 0.5;

uniform float CatEyeStart <
    ui_type = "drag"; ui_min = 0.0; ui_max = 0.9; ui_step = 0.01;
    ui_category = "Lens";
    ui_label = "Cat Eye Start";
    ui_tooltip = "Where the barrel starts clipping, between the frame center (0) and the corner (0.9).";
> = 0.35;

uniform int ApertureSides <
    ui_type = "drag"; ui_min = 3; ui_max = 32; ui_step = 1;
    ui_category = "Aperture";
    ui_label = "Sides";
    ui_tooltip = "Blade count. Fewer sides with 0 curvature give sharp corners and stronger spikes; 32 with curvature 1 is a circle.";
> = 6;

uniform float ApertureBladeCurvature <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Aperture";
    ui_label = "Blade Curvature";
    ui_tooltip = "0 = straight blades with sharp polygon corners, 1 = fully curved and round.";
> = 0.0;

uniform float ApertureSoftness <
    ui_type = "drag"; ui_min = 0.002; ui_max = 0.9; ui_step = 0.002;
    ui_category = "Aperture";
    ui_label = "Edge Softness";
    ui_tooltip = "Softness of the aperture edge. Below about 0.03 the rays stop getting brighter and only the haze grows.";
> = 0.03;

uniform float ApertureRim <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Aperture";
    ui_label = "Soap Bubble Rim";
    ui_tooltip = "Soap-bubble bokeh: weights the pupil toward its edge, giving a bright rim around a softer interior. 0 = flat disc.";
> = 0.0;

uniform float ApertureCenter <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Aperture";
    ui_label = "Pupil Center";
    ui_tooltip = "Hot-center bokeh: weights the pupil toward its middle, fading outward. 0 = flat disc.";
> = 0.0;

uniform float ApertureRing <
    ui_type = "drag"; ui_min = 0.0; ui_max = 0.95; ui_step = 0.01;
    ui_category = "Aperture";
    ui_label = "Ring";
    ui_tooltip = "Removes the aperture center, giving the donut bokeh of a catadioptric lens.";
> = 0.0;

uniform float ApertureSize <
    ui_type = "drag"; ui_min = 0.005; ui_max = 0.6; ui_step = 0.001;
    ui_category = "Aperture";
    ui_label = "Size";
    ui_tooltip = "Pupil size on the grid. Smaller means a wider glow, like stopping down; below 0.2 it aliases. 0.35-0.5 is clean.";
> = 0.35;

/*==============================================================================
    Preset table

    Two rows of four, one per profile, because a struct array is a dialect risk and a float4 array is
    not. Profile 0 is Manual and is never read: the controls answer for it.

        A = focal mm, f-number, max aperture, cat eye
        B = clip start, blade count, blade curvature, pupil size
==============================================================================*/

static const float4 HC_PROFILE_A[4] =
{
    float4(50.0, 2.8, 1.4, 0.50),   // Manual: placeholder, never read
    float4(58.0, 2.0, 2.0, 0.73),   // Helios 44-2 58 mm f/2
    float4(85.0, 1.2, 1.2, 1.00),   // RF 85 mm f/1.2
    float4(18.0, 3.5, 3.5, 0.40)    // Wide zoom at its short end
};

static const float4 HC_PROFILE_B[4] =
{
    float4(0.35,  6.0, 0.00, 0.35), // Manual: placeholder, never read
    float4(0.35,  6.0, 0.00, 0.35), // six straight blades
    float4(0.30,  9.0, 0.55, 0.35), // nine rounded blades
    float4(0.50,  7.0, 0.30, 0.35)  // seven blades, partly rounded
};

/*==============================================================================
    Publish
==============================================================================*/

float4 PublishPS(float4 vpos : SV_Position) : SV_Target
{
    int    profile = clamp(LensPreset, 0, 3);
    bool   preset  = (profile > 0);
    float4 a       = HC_PROFILE_A[profile];
    float4 b       = HC_PROFILE_B[profile];

    // The local names are the accessor names in HC_Camera.fxh with the prefix removed, because the test
    // harness matches them: a value read from the wrong component of the wrong texel is then a failing
    // test rather than a wrong picture.
    float focalMm         = preset ? a.x : FocalLength;
    float fNumber         = preset ? a.y : ApertureNumber;
    float maxAperture     = preset ? a.z : MaxAperture;
    float exitPupilFactor = preset ? 1.0 : ExitPupilFactor;
    float catEye          = preset ? a.w : CatEye;
    float catEyeStart     = preset ? b.x : CatEyeStart;
    float sides           = preset ? b.y : (float)ApertureSides;
    float curvature       = preset ? b.z : ApertureBladeCurvature;
    float size            = preset ? b.w : ApertureSize;

    // Apodization is not a lens profile - it is a variant of the same glass, so it stays on the
    // controls under every preset.
    float softness = ApertureSoftness;
    float rim      = ApertureRim;
    float center   = ApertureCenter;
    float ring     = ApertureRing;

    int i = (int)vpos.x;

    if (i == HC_CAM_T_HEAD)
        return float4(HC_CAM_MAGIC, HC_CAM_VERSION, (float)HC_FRAMECOUNT,
                      preset ? HC_CAM_MODE_PRESET : HC_CAM_MODE_MANUAL);

    if (i == HC_CAM_T_LENS)
        return float4(focalMm, max(fNumber, 1.0), max(maxAperture, 0.95), exitPupilFactor);

    if (i == HC_CAM_T_PUPIL)
        return float4(saturate(catEye), min(catEyeStart, 0.89),
                      clamp(sides, 3.0, 32.0), saturate(curvature));

    if (i == HC_CAM_T_APOD)
        return float4(clamp(softness, 0.002, 0.9), saturate(rim), saturate(center), saturate(ring));

    if (i == HC_CAM_T_SIZE)
        return float4(clamp(size, 0.005, 0.6), focalMm / max(fNumber, 1.0), 0.0, 0.0);

    return 0.0;
}

technique HC_CameraLink <
    ui_label = "HC Camera Link";
    ui_tooltip = "Required. This is the only place the lens lives: focal length, aperture, cat's eye, blades, pupil.\n\nThe other HC effects read it from here, so leave it on and keep it above them. Without it they fall back to a 50 mm f/2.8 with six straight blades, with no control anywhere to change that.";
>
{
    pass Publish { VertexShader = PostProcessVS; PixelShader = PublishPS; RenderTarget = HC_CameraState; }
}
