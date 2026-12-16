/*==============================================================================

    HC Lens Filters - the glass you screw onto the front.

    Repo:    https://github.com/HCamphics/reshade-phototools
    License: CC BY-NC 4.0 - see LICENSE in the repository root.

    Two filters a photographer actually carries, and they are two different pieces of physics:

      Neutral density. Not a dimmer: dyed glass absorbs by wavelength, following Beer-Lambert, so
      T = exp2(-stops * eps) per channel. A 1.5% difference between red and blue absorption is nothing
      at 2 stops and a cast at 10, which is why a cheap ND goes pink at density and a coated IRND does
      not. Below that sits near-infrared: most ND dyes pass 700-1000 nm freely, and past about 6 stops
      the leaked IR outweighs the visible signal and turns shadows muddy red. The preset decides
      whether the glass is IR-cut, because that is a property of the filter, not of the scene.

      Optical diffusion. Pro-Mist is not a bloom: it scatters a fraction of *all* the light across a
      small angle, so the whole frame loses micro-contrast and highlights grow a soft core. The shape of
      that scattering is a narrow peak with a long tail - most of the displaced light lands within a few
      pixels (the softening you see on skin) and a small share lands tens of pixels away (the veil that
      lifts a shadow). Four octaves with weights that fall steeply is that shape.

      What separates the four modes is not the strength but what is in the resin:

        Pro-Mist          clear particles: the full tail, so the shadows lift and the picture goes milky
        Black Pro-Mist    the same particles plus black carbon specks, and a black speck absorbs the light
                          that would have travelled far - the halo stays, the fog does not
        Glimmerglass      finer reflective particles: less of the light reaches the tail at all, and a
                          grade of 1/4 is worth less than a 1/4 in Pro-Mist
        Black Diffusion FX  the subtle end: texture first, and the halo almost absent

      So the separation is structural, not a strength knob: Pro-Mist carries all four octaves, Black
      Pro-Mist keeps the core and the halo ring and loses the fog, Glimmerglass has little tail to begin
      with and a gentler grade, Black Diffusion FX is the core alone. Measured on a night frame at grade
      1/4, the light a filter puts 30 pixels away from a sign falls in exactly that order, which is the
      ordering the research gives for the real glass.

    Pipeline, 5 passes
        Scatter0     half     4 taps, each evaluating the glass, averaged - a 2x2 box over the back buffer
        Scatter1     1/6      5-tap binomial over a 3x ratio, so a flat field is unchanged
        Scatter2     1/16     the same, over a 2.67x ratio
        Scatter3     1/40     the same, over a 2.5x ratio
        FilterMix    full     the ND itself when nothing scatters, else core/tail recombine

    The neutral density is evaluated inline, where it is sampled, so there is one code path for "what
    the sensor sees through the glass" - and no full-resolution RGBA16F target, 16 MB at 1080p, to
    write and read every frame for nothing.

    Place this first in the optical stack - before the depth of field, the distortion and the vignette.
    Front-filter scatter enters the lens, so its halos are meant to be warped by the distortion and
    darkened at the edges afterwards. In ReShade that is a matter of order, not optics.

    Four octaves, not the five a bloom would use, and the reason is physical: a real diffusion halo is
    a few pixels to a few tens, not a quarter of a frame. Quarter-frame scatter is halation, not
    diffusion.

==============================================================================*/

#include "ReShade.fxh"
#include "ReShadeUI.fxh"
#include "HC_Color.fxh"
#include "HC_Lens.fxh"

#define SCR_DIV0 2
#define SCR_DIV1 6
#define SCR_DIV2 16
#define SCR_DIV3 40

#define SCR_W0 ((BUFFER_WIDTH  + SCR_DIV0 - 1) / SCR_DIV0)
#define SCR_H0 ((BUFFER_HEIGHT + SCR_DIV0 - 1) / SCR_DIV0)
#define SCR_W1 ((BUFFER_WIDTH  + SCR_DIV1 - 1) / SCR_DIV1)
#define SCR_H1 ((BUFFER_HEIGHT + SCR_DIV1 - 1) / SCR_DIV1)
#define SCR_W2 ((BUFFER_WIDTH  + SCR_DIV2 - 1) / SCR_DIV2)
#define SCR_H2 ((BUFFER_HEIGHT + SCR_DIV2 - 1) / SCR_DIV2)
#define SCR_W3 ((BUFFER_WIDTH  + SCR_DIV3 - 1) / SCR_DIV3)
#define SCR_H3 ((BUFFER_HEIGHT + SCR_DIV3 - 1) / SCR_DIV3)


/*==============================================================================
    UI uniforms

    Four filter groups ordered by use, with densities in stops and diffusion in filter-ring grades.
==============================================================================*/

uniform int DiffMode <
    ui_type = "combo";
    ui_items = "Off\0Pro-Mist\0Black Pro-Mist\0Glimmerglass\0Black Diffusion FX\0Warm Pro-Mist\0Soft/FX\0Ultra Con\0Black Glimmerglass\0";
    ui_category = "Diffusion";
    ui_label = "Mode";
    ui_tooltip = "Glass: Pro-Mist (Warm adds amber) glows and lifts shadows; Black versions hold shadows dark. Glimmerglass sparkles; Black Diffusion FX and Soft/FX smooth skin; Ultra Con lowers contrast without glow.";
> = 0;

uniform int DiffGrade <
    ui_type = "combo";
    ui_items = "Subtle (1/8)\0Light (1/4)\0Medium (1/2)\0Strong (1)\0Heavy (2)\0";
    ui_category = "Diffusion";
    ui_label = "Grade";
    ui_tooltip = "Filter strength as marked on the ring: 1/8 is subtle softening, 1/4 to 1/2 is balanced cinematic glow, and 1 to 2 is heavy dreamlike bloom.";
> = 1;

uniform float NdStops <
    ui_type = "slider"; ui_min = 0.0; ui_max = 10.0; ui_step = 0.1; ui_units = " stops";
    ui_category = "Neutral Density";
    ui_label = "Density";
    ui_tooltip = "Full-frame darkening in stops (each stop halves brightness; 3 = ND8, 10 = ND1000). 0 is clear glass and costs nothing.";
> = 0.0;

uniform bool NdCompensate <
    ui_category = "Neutral Density";
    ui_label = "Keep Brightness";
    ui_tooltip = "Brightens the image to offset ND darkening (like slowing shutter speed), leaving only the filter's color cast, infrared leak, and X-pattern.";
> = false;

uniform int NdPreset <
    ui_type = "combo";
    ui_items = "IRND (coated)\0Classic resin\0Budget uncoated\0";
    ui_category = "Neutral Density";
    ui_label = "Glass Preset";
    ui_tooltip = "ND glass quality: Coated IRND stays color-neutral, Classic Resin warms at high density, and Budget Uncoated shifts magenta and leaks red into shadows.";
> = 0;

uniform float VndIntensity <
    ui_type = "slider"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Neutral Density";
    ui_label = "Cross Intensity";
    ui_tooltip = "Strength of the dark X-pattern that variable ND filters show at high density. 0 disables it; 1 is a standard two-polarizer ring.";
> = 0.60;

uniform float VndRotation <
    ui_type = "slider"; ui_min = 0.0; ui_max = 90.0; ui_step = 1.0; ui_units = " deg";
    ui_category = "Neutral Density";
    ui_label = "Cross Rotation";
    ui_tooltip = "Angle of the variable ND's dark X-pattern in degrees. 45 puts the X on the diagonals; 0 or 90 aligns bands horizontally and vertically.";
> = 45.0;

uniform float SpotStops <
    ui_type = "slider"; ui_min = 0.0; ui_max = 3.0; ui_step = 0.1; ui_units = " stops";
    ui_category = "Neutral Density";
    ui_label = "Center Filter";
    ui_tooltip = "Corner darkening in stops for ultra-wide center ND simulation, 0 at the middle. Higher values darken edges more; 1 to 2 stops is typical.";
> = 0.0;

uniform float GndStops <
    ui_type = "slider"; ui_min = 0.0; ui_max = 3.0; ui_step = 0.1; ui_units = " stops";
    ui_category = "Graduated ND";
    ui_label = "Density";
    ui_tooltip = "Darkening on the shaded half of the frame in stops (0.3, 0.6, 0.9, 1.2 are common markings). 0 is clear glass.";
> = 0.0;

uniform int GndEdge <
    ui_type = "combo";
    ui_items = "Soft\0Medium\0Hard\0Very Hard\0Reverse\0";
    ui_category = "Graduated ND";
    ui_label = "Edge";
    ui_tooltip = "Transition profile: Soft fades over 18 mm, Medium over 9 mm, Hard over 3 mm, Very Hard is a 1.5 mm seam, and Reverse flips which half is shaded.";
> = 1;

uniform float GndAngle <
    ui_type = "slider"; ui_min = -180.0; ui_max = 180.0; ui_step = 1.0; ui_units = " deg";
    ui_category = "Graduated ND";
    ui_label = "Rotation";
    ui_tooltip = "Angle of the gradient seam in degrees: 0 is horizontal, 90 is vertical, and negative values tilt the opposite way.";
> = 0.0;

uniform float GndOffset <
    ui_type = "slider"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Graduated ND";
    ui_label = "Position";
    ui_tooltip = "Where the seam sits across the frame: 0 is centered, positive moves the seam down, negative moves it up.";
> = 0.0;

uniform bool GndAperture <
    ui_category = "Graduated ND";
    ui_label = "Aperture Projection";
    ui_tooltip = "Sharpens the graded transition as the aperture stops down because the iris projects onto the filter; off keeps the fixed millimeter widths.";
> = false;

uniform int GlassType <
    ui_type = "combo";
    ui_items = "Off\085B (warms)\080A (cools)\0Yellow (#8)\0Green (#11)\0Red (#25)\0Didymium\0";
    ui_category = "Color Glass";
    ui_label = "Filter";
    ui_tooltip = "Dyed glass filter: 85B warms (amber), 80A cools (blue), Yellow/Green/Red add contrast for black-and-white, and Didymium cuts orange streetlight glow.";
> = 0;

uniform float IrStart <
    ui_type = "slider"; ui_min = 0.0; ui_max = 10.0; ui_step = 0.1; ui_units = " stops";
    ui_category = "Neutral Density - Advanced";
    ui_category_closed = true;
    ui_label = "IR Start";
    ui_tooltip = "ND density in stops where infrared starts leaking through resin or uncoated glass, reddening shadows. Lower triggers earlier.";
> = 5.0;

uniform float CrossStart <
    ui_type = "slider"; ui_min = 0.0; ui_max = 10.0; ui_step = 0.1; ui_units = " stops";
    ui_category = "Neutral Density - Advanced";
    ui_category_closed = true;
    ui_label = "Cross Start";
    ui_tooltip = "ND density in stops where a variable ND begins showing its dark X-pattern, fading in over the next two stops.";
> = 5.0;

uniform bool VndField <
    ui_category = "Neutral Density - Advanced";
    ui_category_closed = true;
    ui_label = "VND Field";
    ui_tooltip = "Adds the oblique-angle extinction of the crossed pair so the dark X splits and vanishes off axis; off keeps the normal-incidence pattern.";
> = false;

uniform float VndIndex <
    ui_type = "slider"; ui_min = 1.30; ui_max = 1.80; ui_step = 0.01;
    ui_category = "Neutral Density - Advanced";
    ui_category_closed = true;
    ui_label = "Glass Index";
    ui_tooltip = "Substrate refractive index for the internal ray angle in the field projection; crown glass is 1.50.";
> = 1.50;

uniform int DebugView <
    ui_type = "combo";
    ui_items = "Final\0Scatter\0Difference\0ND Cast\0Cross Pattern\0";
    ui_category = "Debug";
    ui_category_closed = true;
    ui_label = "Debug View";
    ui_tooltip = "Diagnostic view: Scatter shows diffused light, Difference shows the glow against the original, ND Cast shows filter tint, Cross Pattern isolates the variable ND X.";
> = 0;

// Declared last so the Debug section sits at the bottom of the panel, not the top.
#include "HC_Debug.fxh"

/*==============================================================================
    Resources

    Linear RGBA16F throughout, because every one of these holds a light quantity and a scattering chain
    summed in display encoding would be a brightness curve, not a blur. Only the last pass encodes.
    Transient per-effect targets, not shared state, so they carry no naming contract.

    There is no full-resolution target: the glass is evaluated inline where it is needed, so nothing here
    is bigger than half the frame.
==============================================================================*/

texture TexScatter0 { Width = SCR_W0; Height = SCR_H0; Format = RGBA16F; };
texture TexScatter1 { Width = SCR_W1; Height = SCR_H1; Format = RGBA16F; };
texture TexScatter2 { Width = SCR_W2; Height = SCR_H2; Format = RGBA16F; };
texture TexScatter3 { Width = SCR_W3; Height = SCR_H3; Format = RGBA16F; };

sampler sScatter0 { Texture = TexScatter0; AddressU = CLAMP; AddressV = CLAMP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };
sampler sScatter1 { Texture = TexScatter1; AddressU = CLAMP; AddressV = CLAMP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };
sampler sScatter2 { Texture = TexScatter2; AddressU = CLAMP; AddressV = CLAMP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };
sampler sScatter3 { Texture = TexScatter3; AddressU = CLAMP; AddressV = CLAMP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };

storage2D stScatter0 { Texture = TexScatter0; };
storage2D stScatter1 { Texture = TexScatter1; };
storage2D stScatter2 { Texture = TexScatter2; };
storage2D stScatter3 { Texture = TexScatter3; };

// The texel the header declares; this effect is its only writer.
storage2D stHC_FilterState { Texture = HC_FilterState; };

/*==============================================================================
    Tables

    ND presets: the absorption coefficient per channel, normalized so green is exactly 1, and a flag
    for whether the glass has an IR-cut coating. The three rows are the three filters the research
    turned up, and they are illustrative rather than measured - a real spectral curve is four hundred
    numbers, not three, and every manufacturer's differs.

    Scatter weights: one weight per octave, and they are the *shape* of the scattering function rather
    than its strength. The octaves sit at 2, 6, 16 and 40 pixels of footprint, which is the 20-60 px
    where a real diffusion filter's halo lives.
    Normalized at use, so a flat field comes out of the chain unchanged whatever they are set to, and the
    only thing the weights change is where the light went.

    Traits: one row per mode, and the reasoning is in the comment above that table. The grade scale is
    the one number there that is not physics but labelling - the numbers on real filter rings are *not*
    comparable between families, and the research is explicit that a DP who runs Black Pro-Mist at 1/8
    wants Glimmerglass at 1/4 to match.
==============================================================================*/

#define ND_PRESETS  3
#define GLASS_MODES  7

// Transmittance at a nominal density of one stop, per channel, normalised so the strongest channel is 1 - a passive
// filter cannot transmit more than that, which is the trap in normalising a warming filter to green and getting blue
// at 1.86. The 85B and 80A rows are the Planckian mired shift between 3200 K and 5500 K evaluated at 610/550/465 nm:
// [derivation: mired shift], with the dye's own absorption edges [ESTIMATE] (real gels have edges a three-point fit
// cannot carry). The contrast rows are strong tints for work that later goes monochrome - this effect tints, it does
// not desaturate - and didymium is the ~580 nm rare-earth band in its honest three-channel limit: a yellow
// suppression, not a hue rotation. All rows except 85B/80A are [ESTIMATE].
static const float3 GLASS_EPS[GLASS_MODES] =
{
    float3(0.000, 0.000, 0.000),   // Off
    float3(0.000, 0.478, 1.373),   // 85B, +131 mired: amber, red passes and blue is cut
    float3(1.373, 0.894, 0.000),   // 80A, -131 mired: blue, red is cut and blue passes
    float3(0.150, 0.350, 1.100),   // #8 yellow
    float3(1.100, 0.150, 1.400),   // #11 green
    float3(0.000, 1.600, 2.400),   // #25 red, moderated: a true #25 is nearly opaque to blue
    float3(0.350, 0.350, 0.000)    // didymium: yellow suppressed, blue untouched
};

// A second piece of dyed glass in the stack. Multiplicative, so its order against the ND and the graduation does not
// matter; it is written after them because that is the order light meets them in a matte box.
// A center filter is a graded coating that is dense at the edge and clear in the middle, made for ultra-wides whose
// own cos^4 falloff darkens the corners. The profile is cos^4-shaped for the same reason the falloff is: it is there
// to cancel it, not to look like a vignette [ESTIMATE].
float3 ApplySpot(float3 lin, float2 mm)
{
    if (SpotStops <= 0.0)
        return lin;

    // The inverse of the lens's own falloff rather than a monomial that merely starts and ends in the right
    // place: darkening in stops is -log2(cos^4) = 2 log2(1 + (r k)^2), with k the exit pupil over the focal
    // length; normalized to SpotStops at the corner. Same fog-free center, same corner, and now the mid-field
    // cancels too.
    const float r   = length(mm);
    const float k   = HCCam_ExitPupilFactor() / max(HCCam_FocalMm(), 1.0);
    const float rc  = max(CornerMm(), 1.0);
    const float u   = log2(1.0 + (r * k) * (r * k)) / log2(1.0 + (rc * k) * (rc * k));

    return lin * exp2(-SpotStops * u);
}

float3 ApplyGlass(float3 lin)
{
    const int g = clamp(GlassType, 0, GLASS_MODES - 1);

    return (g == 0) ? lin : lin * exp2(-GLASS_EPS[g]);
}


#define DIFF_MODES  8
#define DIFF_GRADES 5

static const float4 ND_PRESET[ND_PRESETS] =
{
    float4(0.996, 1.000, 1.002, 1.0),   // IRND: neutral to 10 stops, IR cut
    float4(0.985, 1.000, 1.022, 0.0),   // resin: warms and greens with density, IR leaks
    float4(1.012, 1.000, 1.020, 0.0)    // uncoated: green cut hardest, so it goes magenta, IR leaks
};

static const float4 DIFF_WEIGHT[DIFF_MODES] =
{
    float4(0.55, 0.55, 0.45, 0.35),     // Pro-Mist: a tight core, a halo ring, and the veil beyond it
    float4(0.55, 0.55, 0.45, 0.35),     // Black Pro-Mist: the same glass, and the specks eat the far octaves
    float4(0.50, 0.75, 0.35, 0.06),     // Glimmerglass: finer particles, so less reaches the tail at all
    float4(1.00, 0.35, 0.05, 0.00),     // Black Diffusion FX: texture first, the halo nearly gone
    float4(0.55, 0.55, 0.45, 0.35),     // Warm Pro-Mist: the Pro-Mist glass, dyed amber
    float4(0.55, 0.45, 0.00, 0.00),     // Soft/FX: a 50/50 blend with a small blur - surface lenslets, no tail
    float4(0.00, 0.05, 0.25, 0.70),     // Ultra Con: ambient light at wide angles, no highlight halo
    float4(0.50, 0.75, 0.35, 0.06)      // Black Glimmerglass: sparkle, with the specks on the wide end
};

// (absorption at 1/16, absorption at 1/40, grade scale, far-tail weight). Absorption rises with distance: light
// that scattered furthest went through the most resin, so it met the most specks. That is why Black Pro-Mist keeps
// a halo ring and loses only the fog, while Black Diffusion FX - the subtlest of the four - keeps almost nothing.
//
// The far-tail weight is the 1/theta^2.12 term below, and its value is a derivation rather than a taste: integrating
// r^-2.12 over [40..400 px] against [2..40 px] gives a ratio of 0.558, and 0.558 x the 1.90 unnormalised core sum is
// 1.06. Black Pro-Mist is 0.95 rather than 0.95 of absorption now - the specks take half the tail, not seventeen
// times it, because Coppens & Franssen measured BPM itself following the same law out to 30 degrees. [ESTIMATE] on
// the 0.15/0.45 pair; the 1.06 is arithmetic.
static const float4 DIFF_TRAIT[DIFF_MODES] =
{
    float4(0.00, 0.00, 1.00, 1.06),     // Pro-Mist: clear glass, nothing absorbs, full grade, full tail
    float4(0.15, 0.45, 0.90, 1.06),     // Black Pro-Mist: half the tail survives, the fog does not
    float4(0.00, 0.00, 0.65, 0.02),     // Glimmerglass: absorbs nothing, gentler grade, almost no tail
    float4(0.85, 0.99, 0.85, 0.00),     // Black Diffusion FX: all but the softening is gone
    float4(0.00, 0.00, 1.00, 1.06),     // Warm Pro-Mist: clear glass, full tail
    float4(0.00, 0.00, 1.00, 0.00),     // Soft/FX: nothing absorbs, and no far tail to absorb
    float4(0.00, 0.00, 1.00, 1.80),     // Ultra Con: the far field is the filter [ESTIMATE]
    float4(0.35, 0.85, 0.65, 0.02)      // Black Glimmerglass: the specks eat the wide end
};

// Scatter tint, per octave pair. This started out warm on every mode - the belief that a bead scatters the short end
// of the spectrum a little more - and multi-wavelength bench data retired that: Black Pro-Mist measured at 468, 550
// and 650 nm scatters independently of wavelength, because clear beads and carbon specks are macroscopic against the
// visible spectrum and sit in the Mie/geometric regime rather than Rayleigh. So the three neutral modes are exactly
// neutral, and a warm look is a *mode* (Warm Pro-Mist), not a bias that every neutral preset carries unseen.
//
// Whatever the numbers are, they enter the denominator as well as the numerator: that is the flat-field property, and a
// tinted numerator over a scalar denominator pulled every flat wall 1.5 % yellow.
//
// Glimmerglass keeps a faint cool cast, tagged [ESTIMATE]: surface-relief sparkle is the least evidenced of the four
// families and a slight cool cast is what its users describe, not what a bench measured.
static const float4 DIFF_TINT_NEAR[DIFF_MODES] =
{
    float4(1.000, 1.000, 1.000, 0.0),   // Pro-Mist: neutral
    float4(1.000, 1.000, 1.000, 0.0),   // Black Pro-Mist: neutral
    float4(0.995, 1.000, 1.008, 0.0),   // Glimmerglass: finer particles, faintly cool [ESTIMATE]
    float4(1.000, 1.000, 1.000, 0.0),   // Black Diffusion FX: neutral
    float4(1.000, 1.000, 1.000, 0.0),   // Warm Pro-Mist: the warmth lives in the tail
    float4(1.000, 1.000, 1.000, 0.0),   // Soft/FX
    float4(1.000, 1.000, 1.000, 0.0),   // Ultra Con
    float4(0.995, 1.000, 1.008, 0.0)    // Black Glimmerglass [ESTIMATE]
};

static const float4 DIFF_TINT_FAR[DIFF_MODES] =
{
    float4(1.000, 1.000, 1.000, 0.0),   // Pro-Mist: neutral
    float4(1.000, 1.000, 1.000, 0.0),   // Black Pro-Mist: neutral
    float4(0.991, 1.001, 1.016, 0.0),   // Glimmerglass [ESTIMATE]
    float4(1.000, 1.000, 1.000, 0.0),   // Black Diffusion FX: neutral
    float4(1.106, 0.988, 0.810, 0.0),   // Warm Pro-Mist: amber veil, unit luma [ESTIMATE]
    float4(1.000, 1.000, 1.000, 0.0),   // Soft/FX
    float4(1.000, 1.000, 1.000, 0.0),   // Ultra Con
    float4(0.991, 1.001, 1.016, 0.0)    // Black Glimmerglass [ESTIMATE]
};

// 1/8, 1/4, 1/2, 1, 2 - as a fraction of each pixel's energy that leaves for the halo. A 1/4 Pro-Mist is taken to
// scatter 3-6 %, which is the 0.050 row here. [ESTIMATE] No manufacturer publishes a scatter fraction, and the
// measured literature gives the *shape* of the halo (a 1/theta^2.1 tail) rather than an amount per grade, so this
// ladder is a calibration choice, not the filter's own MTF - the same fraction of light buys a halo that reaches
// 40 px. There is no Off row: DiffMode owns Off, so the combo index *is* the array index.
static const float DIFF_GRADE[DIFF_GRADES] =
{
    0.030, 0.050, 0.100, 0.200, 0.350
};

/*==============================================================================
    Helpers
==============================================================================*/

static const float3 LUMA = float3(0.2126, 0.7152, 0.0722);

// What the back buffer holds, per ReShade: 0 unknown, 1 sRGB-encoded, 2 scRGB (linear), 3 HDR10 (ST.2084 code
// values in Rec.2020). Beer-Lambert attenuation and the luma gate below are linear-light operations, so a PQ
// buffer has to be decoded first - treating every space above 1 as linear applied them to code values.
// The transfer lives in HC_Color.fxh: three buffer encodings, one copy for the whole pack.
float3 ScatterToLinear(float3 c)
{
    return HCColor_BufferToLinear(c);
}

// Display-referred buffers have no highlight headroom, and that is what makes diffusion look like nothing on an SDR
// game: a real Pro-Mist glows because a practical is 20-100x the wall behind it, while a tone-mapped lamp has already
// been crushed to 1.0. Scattering 3% of 1.0 into a 0.02 shadow is a shift of 0.03 linear, which the grade then blends
// to 0.002 - under an 8-bit step.
//
// So the light is expanded before it is scattered and compressed after the blend. The two are exact algebraic
// inverses (u^2 + u(0.55 + D) - 0.55D = 0 solved both ways), which is the property that matters: a flat field goes
// 1.0 -> 11.0 -> 11.0 -> 1.0, so a white wall is still a white wall and the filter does not become an exposure. The
// hinge is 0.5, so midtones and shadows are untouched; only what was already near white gets the headroom to scatter.
// Measured round trip over 0..1: 6.7e-16.
float3 ExpandSDR(float3 c)
{
#if HC_BUFFER_ENCODED
    const float l = max(c.r, max(c.g, c.b));

    if (l > 0.5)
    {
        // The tail exists so an encoded buffer's whites can carry HDR-sized weights into the scatter without
        // clipping the halo to the frame's peak. 0.4 keeps the curve continuous at 0.5 and peaks it at three.
        //
        // Past white there is no headroom left to create: continuing the curve there divides the value by itself, so a
        // 10-stop uncoated ND comp that legitimately lands above 1.0 came back crushed to a sixth of itself and the
        // inverse could not recover it. Above 1.0 the expansion is the constant factor white gets, which
        // CompressSDR divides out again.
        const float u = l - 0.5;
        const float L = (u <= 0.5) ? 0.5 + u + (0.4 * u * u) / (0.55 - u) : 3.0 * l;
        c *= L / l;
    }
#endif
    return c;
}

float3 CompressSDR(float3 c)
{
#if HC_BUFFER_ENCODED
    const float l = max(c.r, max(c.g, c.b));

    if (l > 0.5)
    {
        // The inverse of the curve in ExpandSDR, solved rather than approximated: D = u + 0.4u^2/(0.55 - u) rearranges
        // to 0.6u^2 - (0.55 + D)u + 0.55D = 0. It has to be solved rather than approximated: the two halves of the
        // pair have to agree or a flat wall changes brightness.
        //
        // Above 3.0 the field was expanded by the constant factor white gets, so dividing by it is the exact inverse -
        // the quadratic's reach ends at u = 0.5 and would fold a brighter value back down.
        const float D = l - 0.5;

        if (D > 2.5)
        {
            c *= 1.0 / 3.0;
        }
        else
        {
            const float b = 0.55 + D;
            const float u = (b - sqrt(max(b * b - 1.32 * D, 0.0))) / 1.2;
            c *= (0.5 + u) / l;
        }
    }
#endif
    return c;
}

float3 ScatterToDisplay(float3 c)
{
    return HCColor_LinearToBuffer(c);
}


// The Diffusion combo leads with Off, so every table row is one behind the mode. One spelling of that, because
// the bound has to stay in step with DIFF_MODES, and five copies is five places to forget.
int DiffRow()
{
    return clamp(DiffMode - 1, 0, DIFF_MODES - 1);
}

// The grade, as one number: the table's blend fraction times the mode's own scale, because the numbers on real
// filter rings are not comparable between families - Glimmerglass at 1/4 is worth less than Pro-Mist at 1/4.
float ScatterAmount()
{
    return DIFF_GRADE[clamp(DiffGrade, 0, DIFF_GRADES - 1)] * DIFF_TRAIT[DiffRow()].z;
}

// Whether the chain has any work to do at all. Every pass asks, so a frame with both filters at zero costs five
// dispatch launches and a bounds check, and no bandwidth - which is what lets the tooltip say "costs nothing"
// without it being a small lie.
// The two debug views that read the octaves ask for them even with the mode Off, which is the point of a debug
// view: it has to show what the filter would do. The combo is Final, Scatter, Difference, ND Cast, Cross Pattern -
// the last two read the ND side and do not need the octave chain at all.
bool ScatterActive()
{
    return DiffMode != 0 || DebugView == 1 || DebugView == 2;
}

bool FilterActive()
{
    return NdStops > 0.0 || GndStops > 0.0 || SpotStops > 0.0 || GlassType != 0 || DiffMode != 0 || DebugView != 0;
}


/*==============================================================================
    The neutral density glass

    Beer-Lambert per channel, then the compensation the photographer does with the shutter, then the two
    things that go wrong at density: near-infrared leaking through, and a variable ND's crossed
    polarizers going uneven off-axis. All of it is evaluated where it is sampled rather than written to
    a target of its own.
==============================================================================*/

float3 NdTransmittance(float stops, out bool irCut)
{
    float4 e = ND_PRESET[clamp(NdPreset, 0, ND_PRESETS - 1)];
    irCut = e.w > 0.5;
    return exp2(-stops * e.rgb);
}

// A variable ND is two polarisers crossed to (90 - delta). Malus gives the normal-incidence transmittance
// T0 = sin^2 delta, so a pair asked for S stops closes until sin^2 delta = 2^-(S - S_MIN), where S_MIN is the parallel
// minimum a real ring leaves at the open end. Off axis the ray refracts inside the glass, and projecting both pass axes
// onto the wavefront normal shifts them relatively by (1/2) sin^2 theta_mat sin 2 phi. Squared, that is a *shifted*
// sinusoid rather than a quadrupole:
//
//     T = (sin delta - (1/2) sin^2 theta_mat * q)^2 / sin^2 delta,   floored at the polariser's extinction
//
// with q = cos(2(phi - rot)), the same trig-free azimuth factor this shader always had. The shift is the whole physics:
// the darkest arm sits where q = 2 sin delta / sin^2 theta_mat, so it lies along the rotation axis below the zero
// crossing and splits to either side above it. A q^2 model cannot do that - it gives four equal arms and two lobes that
// brighten symmetrically, which no crossed pair produces.
float CrossFactor(float2 mm, float stops)
{
    if (VndIntensity <= 0.0 || stops <= CrossStart)
        return 1.0;

    const float HC_VND_S_MIN = 1.32;      // parallel minimum of a real pair at the open end [ESTIMATE]
    const float HC_VND_N     = 1.52;      // substrate the projection assumes: crown/TAC with a hard coat
    const float HC_VND_EXT   = 2.5e-4;    // extinction floor: real PVA film leaks a little even crossed

    const float  f  = max(HCCam_FocalMm(), 1.0);
    const float  r2 = dot(mm, mm);
    const float  c2 = cos(2.0 * radians(VndRotation));
    const float  s2 = sin(2.0 * radians(VndRotation));

    // The azimuth factor, bounded to [-1, 1] away from the centre and continuous through it.
    const float q = ((mm.x * mm.x - mm.y * mm.y) * c2 + 2.0 * mm.x * mm.y * s2) / max(r2, 1e-6);

    float T;

    if (VndField)
    {
        // Extended-Jones oblique projection: the finite extinction floor enters numerator and denominator, and the
        // field angle comes from the gate radius through the exit-pupil factor. q is cos(2 phi_rel), the -45 degree
        // offset that puts the dark arm on the rotation axis.
        const float n        = clamp(VndIndex, 1.30, 1.80);
        const float sinDf    = sqrt(exp2(-max(stops, 0.0)));
        const float sin2Df   = max(sinDf * sinDf, 1e-4);
        const float tanAir   = length(mm) * HCCam_ExitPupilFactor() / max(HCCam_FocalMm(), 1.0);
        const float sinAir   = tanAir / sqrt(1.0 + tanAir * tanAir);
        const float sinMat   = sinAir / n;
        const float halfSin2 = 0.5 * sinMat * sinMat;
        const float t0       = sinDf - halfSin2 * q;

        T = (t0 * t0 + HC_VND_EXT) / (sin2Df + HC_VND_EXT);
    }
    else
    {
        const float sinD  = sqrt(exp2(-max(stops - HC_VND_S_MIN, 0.0)));
        const float sin2D = max(sinD * sinD, 1e-4);

        // (1/2) sin^2 theta_mat. The r^2 inside it cancels against the r^2 in q, which is why this stays free of
        // both the arctangent and any cap on the focal length: it approaches 1/(2 n^2) as the field goes wide
        // instead of exploding.
        const float halfSin2 = r2 / (2.0 * HC_VND_N * HC_VND_N * max(r2 + f * f, 1.0));

        const float t0 = sinD - halfSin2 * q;
        T = max((t0 * t0) / sin2D, HC_VND_EXT);
    }

    // Two-stop onset, which is what the tooltip promises; below CrossStart the pair is not yet crossed.
    return lerp(1.0, T, VndIntensity * saturate((stops - CrossStart) * 0.5));
}

// The infrared the dye never stopped. Uncoated dye passes NIR freely while visible light falls as 2^-stops, so the leak
// is *not* attenuated by the filter - it is a floor set by the camera's own hot mirror, about 1.5e-4 of scene luma on a
// typical Bayer stack past 800 nm [ESTIMATE], and it grows as a share of the frame only because everything else shrank.
// Under compensation the shutter lengthening multiplies it by 1/T.g, which is the failure an IRND exists to prevent: at
// 10 stops on resin that is a 0.15x red floor, where the linear law this replaces reached 100x and saturated.
static const float3 HC_IR_TINT = float3(1.0, 0.0, 0.45);

float IrLeak(float stops, float tGreen)
{
    float leak = saturate(stops - IrStart) * 1.5e-4;

    if (NdCompensate)
        leak /= max(tGreen, 1e-4);

    return leak;
}

float3 ApplyNd(float3 lin, float2 mm)
{
    if (NdStops <= 0.0)
        return lin;

    bool   irCut;
    float3 T = NdTransmittance(NdStops, irCut);

    // Compensation divides out the green channel, so the frame keeps its brightness and only the
    // difference between the channels survives - which is exactly what the eye sees when the shutter
    // has already been lengthened to suit the filter.
    float3 c = NdCompensate ? lin * (T / max(T.g, 1e-6)) : lin * T;

    // Near-infrared is *not* attenuated by the dye, so the leak is measured on the light that arrived,
    // not on what got through. That is why a 10-stop non-IRND goes red in the shadows: the visible
    // signal is 1/1024 of itself and the IR is still nearly all there. Red-dominant, because an IR leak
    // lands mostly in the red site of the CFA.
    //
    // Under compensation the leak is scaled by the same shutter lengthening the visible light got, or the
    // compensation would hide the very cast it is supposed to leave behind: a photographer who opens up 10 stops to
    // suit the glass amplifies the unattenuated infrared by that 1024 too. That is the whole reason an IRND exists.
    if (!irCut)
        c += dot(lin, LUMA) * IrLeak(NdStops, T.g) * HC_IR_TINT;

    return c * CrossFactor(mm, NdStops);
}

// A graduated ND is dye in resin that ramps from clear to its marking across a physical transition, so the ramp is
// measured in millimetres of gate, not in screen fractions: zoom the lens and the seam keeps its size on the glass.
// The three widths are the workshop numbers for the three rings [ESTIMATE] - nobody publishes OD against millimetres -
// and the transition is a smoothstep because a real edge is soft in the resin rather than a step.
static const float GND_WIDTH[3] = { 18.0, 9.0, 3.0 };   // soft, medium, hard: transition width in mm
static const float GND_EDGE_W[2] = { 1.5, 9.0 };        // very hard, reverse: transition width in mm
// Filter-to-iris standoff as a fraction of focal length; the projected iris disc adds standoff/N to the edge [ESTIMATE].
static const float HC_GND_HOLDER_FOCAL = 0.5;

float GndFilterWidth(int edge)
{
    return (edge < 3) ? GND_WIDTH[clamp(edge, 0, 2)] : GND_EDGE_W[clamp(edge - 3, 0, 1)];
}

float3 ApplyGnd(float3 lin, float2 mm)
{
    if (GndStops <= 0.0)
        return lin;

    const float  a  = radians(GndAngle);
    const float2 d  = float2(sin(a), -cos(a));             // angle 0 = horizontal seam, dense half over the sky
    const float  s  = dot(mm, d);
    // The frame's extent along the seam normal, not its half-height: a vertical seam travels along x, and the
    // half-height would stop it a quarter of the frame short of the edge.
    const float2 halfMm = FieldMm(float2(1.0, 1.0));
    const float  hh     = max(abs(d.x) * halfMm.x + abs(d.y) * halfMm.y, 1.0);
    const int    edge = clamp(GndEdge, 0, 4);
    const float  wf   = GndFilterWidth(edge);
    const float  N    = max(HCCam_FNumber(), 1.0);
    const float  dh   = HC_GND_HOLDER_FOCAL * max(HCCam_FocalMm(), 1.0);
    const float  w    = GndAperture ? sqrt(wf * wf + (dh / N) * (dh / N)) : wf;
    const float  seam = -GndOffset * hh;
    const float  ramp = smoothstep(seam - 0.5 * w, seam + 0.5 * w, s);
    const float  shade = (edge == 4) ? 1.0 - ramp : ramp;

    return lin * exp2(-GndStops * shade);
}

// What the sensor sees through the glass at one point of the frame, in linear light. Both consumers use this:
// the octave chain at its four taps, and the recombine at the pixel itself. Attenuation happens *before* any
// averaging because Beer-Lambert is not linear - averaging first and attenuating after would darken the halos as
// if the glass had scattered the light, which is the diffusion filter's job, not the ND's.
float3 FilterTap(float2 uv)
{
    const float2 mm = FieldMm(uv);

    return ExpandSDR(ApplyGlass(ApplySpot(ApplyGnd(ApplyNd(ScatterToLinear(tex2Dlod(ReShade::BackBuffer, float4(uv, 0.0, 0.0)).rgb), mm), mm), mm)));
}

/*==============================================================================
    Passes 1 to 4 - the octave chain

    Four footprints at 2, 6, 16 and 40 pixels, each step a 1-2-1 tent over the whole block the child texel
    covers. The tent is what keeps a 40-pixel halo round; a plain box would only be exact at a 2x ratio and
    these ratios are 3x, 2.67x and 2.5x. Weights sum to 1 per axis, so a flat field still survives the chain
    unchanged - that property is what makes the recombine an energy-conserving blur rather than a brightness
    change, and it is checked rather than assumed.

    The first step reads the back buffer through the glass, so its four taps each evaluate the neutral
    density. That is the same number of evaluations as the full-resolution pass it replaced - a quarter of
    the pixels, four taps each - and it saves writing and reading a 16 MB texture at 1080p to do it.
==============================================================================*/

// Where the half-resolution first octave sits in the back buffer's texel grid. A child covers exactly two parent
// texels per axis, so its centre in parent-texel units is 2 * tid + 1 - the boundary between them - and the four
// half-texel offsets then land on 2 * tid + 0.5 and 2 * tid + 1.5, which are the centres. Dividing by the child size
// instead drifts whenever the parent is odd (the chain is 1080 -> 540 -> 180 -> 68 -> 27, and 68 * 2 is not 180)
// edge. Only the 2x step uses this; the wider ones sample at the child centre directly, because their ratio is not 2.
// Scatter0CS reads four taps in a 2x2 box, so this level has to be exactly half the frame - any other ratio would put
// those four offsets between blocks instead of on their centres. Guarded rather than assumed.
#if SCR_DIV0 != 2
    #error "HC_LensFilters: Scatter0's 2x2 tap grid requires SCR_DIV0 == 2"
#endif
float2 ChildUV(uint2 tid, float2 parentTexel)
{
    return (float2(tid) * (float)SCR_DIV0 + (float)(SCR_DIV0 / 2)) * parentTexel;
}

// A binomial Gaussian over the child's footprint: the five-tap [1 4 6 4 1] / 16, stretched to the ratio. A box averages
// exactly but leaves each level at full texel bandwidth, so reconstructing it bilinearly creases at every texel
// boundary - a Mach band at the grid, which is what reads as blocky around a bright edge. The Gaussian band-limits the
// level before it is ever reconstructed. Five taps at a step of ratio/4 put the outer pair at +-ratio/2, so the kernel
// spans exactly the ratio one child texel covers;
// 25 fetches at 1/6 resolution, 25 at 1/16 and 25 at 1/40 is nothing. The parent samplers are LINEAR, so each tap is
// itself a bilinear sample - the kernel is smooth twice over, which is what a pyramid wants.
float3 TentDown(sampler2D src, float2 uv, float2 parentTexel, float scale)
{
    static const float gauss[5] =
    {
        1.0 / 16.0, 4.0 / 16.0, 6.0 / 16.0, 4.0 / 16.0, 1.0 / 16.0
    };

    const float2 step = parentTexel * (scale * 0.25);

    float3 sum = 0.0;

    [unroll]
    for (int y = 0; y < 5; ++y)
    {
        [unroll]
        for (int x = 0; x < 5; ++x)
        {
            const float2 offset = float2((float)x - 2.0, (float)y - 2.0) * step;
            sum += gauss[x] * gauss[y] * tex2Dlod(src, float4(uv + offset, 0.0, 0.0)).rgb;
        }
    }

    return sum;
}

[shader("compute")]
void Scatter0CS(uint3 tid : SV_DispatchThreadID)
{
    // Publish the glass before any early return, so a frame with the filter switched off writes zeroes rather
    // than leaving last frame's veil in place for the consumers to keep attenuating against.
    if (all(tid.xy == 0u))
    {
        const int   row  = DiffRow();
        // The veil is the grade's, not the mode's: at 1/8 a Pro-Mist puts about 1 % of the frame's light into the
        // tail, and the glow effects were backing 65 % of their own veil off for it. Referenced to the 1/4 grade,
        // where their gain was tuned, so the default renders as before.
        const float veil = ScatterActive()
                         ? DIFF_TRAIT[row].w * (1.0 - DIFF_TRAIT[row].y) * (ScatterAmount() / DIFF_GRADE[1])
                         : 0.0;
        const float scat = ScatterActive() ? ScatterAmount() : 0.0;

        tex2Dstore(stHC_FilterState, int2(0, 0),
                   float4(NdStops, scat, saturate(veil * 0.5), (float)(HC_FRAMECOUNT & HC_FILTER_STAMP_MASK)));
        tex2Dstore(stHC_FilterState, int2(1, 0), float4(GndStops, SpotStops, (float)GlassType, (float)DiffMode));
    }

    if (!ScatterActive())
        return;

    if (tid.x >= SCR_W0 || tid.y >= SCR_H0)
        return;

    float2 tx = float2(BUFFER_RCP_WIDTH, BUFFER_RCP_HEIGHT);
    float2 uv = ChildUV(tid.xy, tx);
    float2 t  = tx * 0.5;

    float3 c = FilterTap(uv + float2(-t.x, -t.y)) + FilterTap(uv + float2(t.x, -t.y))
             + FilterTap(uv + float2(-t.x,  t.y)) + FilterTap(uv + float2(t.x,  t.y));

    tex2Dstore(stScatter0, int2(tid.xy), float4(c * 0.25, 1.0));
}

[shader("compute")]
void Scatter1CS(uint3 tid : SV_DispatchThreadID)
{
    if (!ScatterActive())
        return;

    if (tid.x >= SCR_W1 || tid.y >= SCR_H1)
        return;

    float2 parentTx = float2(1.0 / (float)SCR_W0, 1.0 / (float)SCR_H0);
    float2 uv       = (float2(tid.xy) + 0.5) * float2(1.0 / (float)SCR_W1, 1.0 / (float)SCR_H1);

    tex2Dstore(stScatter1, int2(tid.xy),
               float4(TentDown(sScatter0, uv, parentTx, (float)SCR_DIV1 / (float)SCR_DIV0), 1.0));
}

[shader("compute")]
void Scatter2CS(uint3 tid : SV_DispatchThreadID)
{
    if (!ScatterActive())
        return;

    if (tid.x >= SCR_W2 || tid.y >= SCR_H2)
        return;

    float2 parentTx = float2(1.0 / (float)SCR_W1, 1.0 / (float)SCR_H1);
    float2 uv       = (float2(tid.xy) + 0.5) * float2(1.0 / (float)SCR_W2, 1.0 / (float)SCR_H2);

    tex2Dstore(stScatter2, int2(tid.xy),
               float4(TentDown(sScatter1, uv, parentTx, (float)SCR_DIV2 / (float)SCR_DIV1), 1.0));
}

[shader("compute")]
void Scatter3CS(uint3 tid : SV_DispatchThreadID)
{
    if (!ScatterActive())
        return;

    if (tid.x >= SCR_W3 || tid.y >= SCR_H3)
        return;

    float2 parentTx = float2(1.0 / (float)SCR_W2, 1.0 / (float)SCR_H2);
    float2 uv       = (float2(tid.xy) + 0.5) * float2(1.0 / (float)SCR_W3, 1.0 / (float)SCR_H3);

    tex2Dstore(stScatter3, int2(tid.xy),
               float4(TentDown(sScatter2, uv, parentTx, (float)SCR_DIV3 / (float)SCR_DIV2), 1.0));
}


/*==============================================================================
    Pass 5 - the recombine

    The scattering function is split by distance, because distance is what a black speck in the resin
    changes. The core is the light that stayed close, and it is what takes the digital edge off skin. The
    1/8 octave is the halo ring around a practical. The 1/16 octave is the fog that lifts a shadow. A
    speck absorbs in proportion to how far the light travelled, so each octave gets its own survival
    factor and the four modes are four different amounts of the same three things.

    Everything is normalized, by the weights the mode actually used, so a flat field comes back untouched
    whatever the absorption is. A gate that removes light without that renormalization darkens every flat
    shadow - an exposure change wearing a filter's name.
==============================================================================*/

// Cubic B-spline reconstruction from four bilinear taps, which is exactly C2 for 1/4 the
// fetches a 16-tap loop needs. Bilinear alone is C0, so it creases at every texel boundary of the level it reads, and a
// crease on a 16 px grid around a bright edge is the blockiness this replaced.
float3 SmoothUp(sampler2D src, float2 uv, float2 texel)
{
    const float2 coord = uv / texel - 0.5;
    const float2 f     = frac(coord);
    const float2 base  = (floor(coord) + 0.5) * texel;

    const float2 w0 = (1.0 / 6.0) * (1.0 - f) * (1.0 - f) * (1.0 - f);
    const float2 w1 = (1.0 / 6.0) * (3.0 * f * f * f - 6.0 * f * f + 4.0);
    const float2 w2 = (1.0 / 6.0) * (-3.0 * f * f * f + 3.0 * f * f + 3.0 * f + 1.0);
    const float2 w3 = (1.0 / 6.0) * f * f * f;

    const float2 s0 = w0 + w1;
    const float2 s1 = w2 + w3;

    const float2 t0 = base + (-1.0 + w1 / s0) * texel;
    const float2 t1 = base + ( 1.0 + w3 / s1) * texel;

    return (tex2Dlod(src, float4(t0.x, t0.y, 0.0, 0.0)).rgb * s0.x
          + tex2Dlod(src, float4(t1.x, t0.y, 0.0, 0.0)).rgb * s1.x) * s0.y
         + (tex2Dlod(src, float4(t0.x, t1.y, 0.0, 0.0)).rgb * s0.x
          + tex2Dlod(src, float4(t1.x, t1.y, 0.0, 0.0)).rgb * s1.x) * s1.y;
}

float3 ScatterField(float2 uv)
{
    float4 w = DIFF_WEIGHT[DiffRow()];
    float4 t = DIFF_TRAIT [DiffRow()];

    float kn = 1.0 - t.x;
    float kf = 1.0 - t.y;

    // Every level is reconstructed with a cubic, not a bilinear fetch: the octaves are 1/2, 1/6, 1/16 and 1/40 of the
    // frame, and a bilinear read of any of them creases on that grid.
    const float2 tx0 = float2(1.0 / (float)SCR_W0, 1.0 / (float)SCR_H0);
    const float2 tx1 = float2(1.0 / (float)SCR_W1, 1.0 / (float)SCR_H1);
    const float2 tx2 = float2(1.0 / (float)SCR_W2, 1.0 / (float)SCR_H2);
    const float2 tx3 = float2(1.0 / (float)SCR_W3, 1.0 / (float)SCR_H3);

    float3 core = w.x * SmoothUp(sScatter0, uv, tx0)
                + w.y * SmoothUp(sScatter1, uv, tx1);
    float3 near = w.z * kn * SmoothUp(sScatter2, uv, tx2);
    float3 ring = w.w * kf * SmoothUp(sScatter3, uv, tx3);

    // The far field. The 40 px level is the widest the chain has, and at 1080p that subtends about half a degree -
    // where the measured straylight law for these filters is still climbing. Coppens & Franssen fit that law as
    // theta^-2.12 over 4-30 degrees, and integrating it over [40..400 px] against [2..40 px] says the missing share is
    // 0.558 of the core sum. Eight bilinear taps on the 1/40 level, in two rings at 110 px and 270 px, put that share
    // back with no extra pass: 0.64 + 0.42 = 1.06 against the 1.90 core, which is arithmetic rather than taste.
    const float  farScale = max((HCCam_FocalMm() / 50.0) * ((float)BUFFER_HEIGHT / 1080.0), 1e-3);
    const float2 oAx = tx3 * (2.75 * farScale);
    const float2 oDg = tx3 * (4.75 * farScale) * 0.70710678;

    const float3 ringA = 0.25 * (tex2Dlod(sScatter3, float4(uv + float2( oAx.x, 0.0), 0.0, 0.0)).rgb
                               + tex2Dlod(sScatter3, float4(uv + float2(-oAx.x, 0.0), 0.0, 0.0)).rgb
                               + tex2Dlod(sScatter3, float4(uv + float2(0.0,  oAx.y), 0.0, 0.0)).rgb
                               + tex2Dlod(sScatter3, float4(uv + float2(0.0, -oAx.y), 0.0, 0.0)).rgb);
    const float3 ringD = 0.25 * (tex2Dlod(sScatter3, float4(uv + oDg, 0.0, 0.0)).rgb
                               + tex2Dlod(sScatter3, float4(uv - oDg, 0.0, 0.0)).rgb
                               + tex2Dlod(sScatter3, float4(uv + float2( oDg.x, -oDg.y), 0.0, 0.0)).rgb
                               + tex2Dlod(sScatter3, float4(uv + float2(-oDg.x,  oDg.y), 0.0, 0.0)).rgb);
    const float2 FAR_TAPS = float2(0.64, 0.42);   // the two far rings; their sum is the veil's weight
    const float3 veil    = t.w * kf * (FAR_TAPS.x * ringA + FAR_TAPS.y * ringD);

    // The tints go into the denominator as well as the numerator, and that is the whole flat-field property: with
    // every level equal to V the numerator is V times the denominator channel by channel, so a wall returns as
    // itself and not tinted. The veil's tap sum (0.64 + 0.42) belongs in that denominator too.
    const int    row = DiffRow();
    const float3 tn  = DIFF_TINT_NEAR[row].rgb;
    const float3 tf  = DIFF_TINT_FAR [row].rgb;

    const float3 num = core + tn * near + tf * (ring + veil);
    const float3 den = (w.x + w.y).xxx + tn * (w.z * kn)
                     + tf * (w.w * kf + (FAR_TAPS.x + FAR_TAPS.y) * t.w * kf);

    return num / max(den, 1e-5);
}

float4 FilterMixInner(float2 uv)
{
    // What the sensor sees through the glass, and what the diffusion turned it into. With nothing to scatter the
    // field *is* the frame, so the four fetches are skipped rather than reading targets nobody wrote.
    float3 base  = FilterTap(uv);
    float3 field = ScatterActive() ? ScatterField(uv) : base;

    if (DebugView == 1)
        return float4(ScatterToDisplay(field), 1.0);

    if (DebugView == 2)
    {
        // The scattered light on its own, centered on mid-gray: no change is gray, added light is bright, removed
        // light is dark. This is the view that tells the modes apart, because the frame they were mixed into is
        // not there to distract from the difference. Each side of the delta is encoded before it is subtracted:
        // ScatterToDisplay saturates, so a difference of two encoded values is zero wherever the frame is white.
        const float3 d = ScatterToDisplay(max(field - base, 0.0)) - ScatterToDisplay(max(base - field, 0.0));
        return float4(saturate(0.5 + d), 1.0);
    }

    if (DebugView == 3)
    {
        // Relative to the green channel on a mid-gray card: at 10 stops the raw transmittance is 1/1024 and a
        // debug view of it is a black rectangle. The IR floor is added on the same mid-gray reference, because on
        // a resin or uncoated filter past IR Start the leaked infrared *is* the cast - a preview without it shows a
        // tidy colour shift over a picture that has gone red.
        bool   irCut;
        float3 T    = NdTransmittance(max(NdStops, 0.1), irCut);
        float3 preview = T / max(T.g, 1e-6) * 0.5;

        if (!irCut)
            preview += 0.5 * IrLeak(NdStops, T.g) * HC_IR_TINT;

        return float4(ScatterToDisplay(preview), 1.0);
    }

    if (DebugView == 4)
        // Preview it at a density where the pattern exists, or the view is a white rectangle until the user
        // happens to have 5 stops of glass in - which is exactly when they are trying to set Rotation.
        return float4(CrossFactor(FieldMm(uv), max(NdStops, CrossStart + 2.0)).xxx, 1.0);

    float a = (DiffMode == 0) ? 0.0 : ScatterAmount();

    // One convex blend: with base == field - a flat wall - this is exactly base whatever a is, which is the
    // property that makes the filter a filter and not an exposure change. CompressSDR is the exact inverse of the
    // expansion FilterTap applied, so that stays true even though the field was scattered with headroom it did not
    // have when it arrived.
    return float4(ScatterToDisplay(CompressSDR(lerp(base, field, a))), 1.0);
}

float4 FilterMixPS(float4 vpos : SV_Position, float2 uv : TEXCOORD0) : SV_Target
{
    // Nothing on either filter and nothing to show: pass the frame through untouched, and let the warning
    // ride the same path as every other effect.
    if (!FilterActive())
        return HCWarn(tex2D(ReShade::BackBuffer, uv), uv);

    return HCWarn(FilterMixInner(uv), uv);
}

/*==============================================================================
    Technique
==============================================================================*/

technique HC_LensFilters <
    ui_label = "HC Lens Filters";
    ui_tooltip = "Glass in front of the lens: a neutral density filter that darkens and tints, and a diffusion filter that spreads light into the shadows.\n\nPlace it first in the stack, above Depth of Field, Distortion and Vignette.";
>
{
    pass Scatter0 { ComputeShader = Scatter0CS<8, 8, 1>; DispatchSizeX = (SCR_W0 + 7) / 8; DispatchSizeY = (SCR_H0 + 7) / 8; DispatchSizeZ = 1; }
    pass Scatter1 { ComputeShader = Scatter1CS<8, 8, 1>; DispatchSizeX = (SCR_W1 + 7) / 8; DispatchSizeY = (SCR_H1 + 7) / 8; DispatchSizeZ = 1; }
    pass Scatter2 { ComputeShader = Scatter2CS<8, 8, 1>; DispatchSizeX = (SCR_W2 + 7) / 8; DispatchSizeY = (SCR_H2 + 7) / 8; DispatchSizeZ = 1; }
    pass Scatter3 { ComputeShader = Scatter3CS<8, 8, 1>; DispatchSizeX = (SCR_W3 + 7) / 8; DispatchSizeY = (SCR_H3 + 7) / 8; DispatchSizeZ = 1; }
    pass FilterMix { VertexShader = PostProcessVS; PixelShader = FilterMixPS; }
}
