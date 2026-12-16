/*==============================================================================

    HC Debug - the controls that belong at the *bottom* of every effect's panel.

    ReShade lays categories out in the order their first control is declared, so a control declared
    from a shared header that every effect includes first (HC_Camera.fxh) puts the Debug section above
    the effect's own settings. That is where HC_IgnoreWarnings used to live.

    Everything here is therefore declared in this file, and every effect includes it *after* its own
    uniforms. The banner helper moved with the toggle because it reads it.

    Author:  HCamphics
    Repo:    https://github.com/HCamphics/reshade-phototools
    License: CC BY-NC 4.0 - see LICENSE in the repository root.

==============================================================================*/

#ifndef _HC_DEBUG_INCLUDED
#define _HC_DEBUG_INCLUDED

// sWarning, HCCam_Linked() and HC_WARN_OPACITY. The guard makes a repeated include free.
#include "HC_Camera.fxh"

#ifndef HC_NO_LINK_WARNING

// One toggle for every effect, because the situation it silences is the same in all of them: a shader used on its
// own, with no camera link behind it, is a legitimate way to run these and does not need a banner over the frame.
uniform bool HC_IgnoreWarnings <
    ui_category = "Debug";
    ui_category_closed = true;
    ui_label = "Ignore Warnings";
    ui_tooltip = "Hides the requirement banner. Use it when running a single effect without HC Camera Link.";
> = false;

// The banner texture carries one grayscale warning per channel - R the camera link, G two FFT blooms at once, B
// unused - and the highest-priority one that is active is the one drawn, which is a select rather than a
// composite. Blending is by the icon's own coverage: the art is an icon on black, so a constant blend would dim the
// picture instead of drawing on it.
float4 HCWarn(float4 color, float2 uv, bool bloomTwice = false)
{
    const bool linkWarn = !HCCam_Linked();

    if (!linkWarn && !bloomTwice)
        return color;

    if (HC_IgnoreWarnings)
        return color;

    const float3 w    = tex2D(sWarning, uv).rgb;
    const float  mask = linkWarn ? w.r : w.g;

    return float4(lerp(color.rgb, mask.xxx, mask * HC_WARN_OPACITY), color.a);
}

#else // HC_NO_LINK_WARNING

// The opt-out is normally taken per effect, by effects that never call HCWarn, before this header is
// included. A preset-level PreprocessorDefinitions entry applies to every effect instead; keep every
// call site compiling by making HCWarn a pass-through - the banner has no texture now, so the link
// warning is simply never drawn.
float4 HCWarn(float4 color, float2 uv, bool bloomTwice = false)
{
    return color;
}

#endif // HC_NO_LINK_WARNING

#endif // _HC_DEBUG_INCLUDED
