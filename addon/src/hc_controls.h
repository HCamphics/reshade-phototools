/*==============================================================================

    hc_controls.h - the uniforms this add-on is allowed to touch.

    One table, not a scan. The blueprint suggested discovering controls by a source = "hc_..." annotation,
    which is the better long-term design; it is not the better design *yet*, because it needs a second
    annotation vocabulary in every shader before it can find anything. Until then the list lives here, and
    run_tests.py section 16 reads this file and checks every pair against the shipped .fx sources - so a
    renamed uniform breaks the harness rather than silently doing nothing at runtime.

    "effect" is the file name ReShade knows the effect by, which is the name a preset section uses too.

==============================================================================*/

#pragma once

#include <cstddef>

namespace hc {

enum class type
{
    f32,        // drag / slider, stored as a float
    i32,        // combo / drag-on-an-int, stored as an int
    boolean     // checkbox
};

struct control
{
    const char *effect;
    const char *uniform;
    type        kind;
};

// Everything that makes up "a lens", in the order the panel shows it. LensPreset comes first because a
// custom lens is only in effect while the link is on Manual: applying a preset writes 0 there, which is what
// stops the built-in table from overriding the sliders the user just set.
inline constexpr control kLensControls[] =
{
    { "HC_CameraLink.fx", "LensPreset",            type::i32 },
    { "HC_CameraLink.fx", "SensorGate",            type::i32 },
    { "HC_CameraLink.fx", "FocalLength",           type::f32 },
    { "HC_CameraLink.fx", "ApertureNumber",        type::f32 },
    { "HC_CameraLink.fx", "MaxAperture",           type::f32 },
    { "HC_CameraLink.fx", "ExitPupilFactor",       type::f32 },
    { "HC_CameraLink.fx", "CatEye",                type::f32 },
    { "HC_CameraLink.fx", "CatEyeStart",           type::f32 },
    { "HC_CameraLink.fx", "ApertureSides",         type::i32 },
    { "HC_CameraLink.fx", "ApertureBladeCurvature", type::f32 },
    { "HC_CameraLink.fx", "ApertureSoftness",      type::f32 },
    { "HC_CameraLink.fx", "ApertureRim",           type::f32 },
    { "HC_CameraLink.fx", "ApertureCenter",        type::f32 },
    { "HC_CameraLink.fx", "ApertureRing",          type::f32 },
    { "HC_CameraLink.fx", "ApertureSize",          type::f32 },
    { "HC_CameraLink.fx", "LensDirtStrength",      type::f32 },
    { "HC_CameraLink.fx", "LensDirtGain",          type::f32 },
    { "HC_CameraLink.fx", "LensDirtTiling",        type::f32 },
    // The procedural dirt layers. They live in HC_LensDirt.fxh and are declared by HC_CameraLink.fx, which is the
    // effect ReShade knows them by - a preset section and SetUniformValue both name the .fx, not the header.
    { "HC_CameraLink.fx", "LensDirtDensity",       type::f32 },
    { "HC_CameraLink.fx", "LensDirtScratches",     type::f32 },
    { "HC_CameraLink.fx", "LensDirtSmudge",        type::f32 },
    { "HC_CameraLink.fx", "LensDirtFibers",        type::f32 },
    { "HC_CameraLink.fx", "LensDirtSpots",         type::f32 },
    { "HC_CameraLink.fx", "LensDirtWipe",          type::f32 },
    { "HC_CameraLink.fx", "LensDirtSeed",          type::i32 }
};

inline constexpr std::size_t kLensControlCount = sizeof(kLensControls) / sizeof(kLensControls[0]);

// The dirt controls, in the order the panel shows them: what the glass does with the map first, then the layers
// that make it. They are covered by kLensControls as well - dirt is part of a lens, so a lens file carries it -
// but a table per job reads better in the panel than a name filter over another table, and run_tests.py section
// 16 checks every table in this header the same way, so a rename still breaks the harness rather than the panel.
inline constexpr control kDirtControls[] =
{
    { "HC_CameraLink.fx", "LensDirtStrength",  type::f32 },
    { "HC_CameraLink.fx", "LensDirtGain",      type::f32 },
    { "HC_CameraLink.fx", "LensDirtTiling",    type::f32 },
    { "HC_CameraLink.fx", "LensDirtDensity",   type::f32 },
    { "HC_CameraLink.fx", "LensDirtSmudge",    type::f32 },
    { "HC_CameraLink.fx", "LensDirtSpots",     type::f32 },
    { "HC_CameraLink.fx", "LensDirtFibers",    type::f32 },
    { "HC_CameraLink.fx", "LensDirtScratches", type::f32 },
    { "HC_CameraLink.fx", "LensDirtWipe",      type::f32 },
    { "HC_CameraLink.fx", "LensDirtSeed",      type::i32 }
};

inline constexpr std::size_t kDirtControlCount = sizeof(kDirtControls) / sizeof(kDirtControls[0]);

// The panel previews the map the shaders actually sample, not a second implementation of it. The link bakes this
// texture and the bloom, the depth of field and the flare all read it, so a picture built anywhere else would be a
// copy of the generator that drifts from the real one - and one that cannot show what a bake went wrong. R is the
// pupil's radial distance and G is the dirt's transmission; the panel's channel selector tints one of them away.
inline constexpr const char *kDirtFieldEffect  = "HC_CameraLink.fx";
inline constexpr const char *kDirtFieldTexture = "HC_PupilField";

// Read to report, never written: whether the downstream effects are obeying the lens preset or their own
// sliders. A user who moves a slider in the chromatic aberration and sees nothing happen deserves a line
// that tells them why.
inline constexpr control kStatusControls[] =
{
    { "HC_ChromaticAberration.fx", "FollowLens",  type::boolean },
    { "HC_LensCoating.fx",         "CoatingEra",  type::i32 }
};

inline constexpr std::size_t kStatusControlCount = sizeof(kStatusControls) / sizeof(kStatusControls[0]);

// The pack's own recommended order, which is also what HC_CameraLink's `Recommended Order` list says. Only
// the technique names are needed: the add-on matches them against what is actually loaded, so a partially
// installed pack still sorts correctly instead of failing on a name it cannot find.
inline constexpr const char *kRecommendedOrder[] =
{
    "HC_CameraLink",
    "HC_LensFilters",
    "HC_DoF",
    "HC_ChromaticAberration",
    "HC_LensVignette",
    "HC_LensCoating",
    "HC_FFTBloom_Aperture",
    "HC_FFTBloom",
    "HC_LensFlare",
    "HC_LensDistortion",
    "HC_Motion",
    "HC_Shutter",
    "HC_AutoExposure",
    "HC_DigitalSensor",
    "HC_Mastering",
    "HC_Scopes"
};

inline constexpr std::size_t kRecommendedCount = sizeof(kRecommendedOrder) / sizeof(kRecommendedOrder[0]);

} // namespace hc
