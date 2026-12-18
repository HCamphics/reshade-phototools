/*==============================================================================

    HC Camera Link - the camera and the lens, in one place, published for every other effect.

    Repo:    https://github.com/HCamphics/reshade-phototools
    License: CC BY-NC 4.0 - see LICENSE in the repository root.

    Install this one first. It renders thirteen texels into HC_CameraState, a texture the other effects
    declare through HC_Camera.fxh, so a focal length set here is the focal length the bloom bakes with,
    the depth of field gathers with, the vignette falls off with and the flare ghosts through. Before
    this, the same numbers lived in up to four panels at once and had to be kept in agreement by hand.

    Why a texture and not a shared uniform, and how the sharing works: HC_Camera.fxh's header. What this
    does not own:

      Focus. The depth of field measures its own plane from the depth buffer and the chromatic
      aberration keeps its own, because a measured plane changes every frame and a published one would
      have to be written after the effect that measured it - a cycle, not a link.

      Depth. HC_CameraState is thirteen texels of numbers, not an image; the depth buffer stays ReShade's.

    Presets are a table compiled into this file. ReShade cannot read a file at runtime, so adding a
    profile means editing the table and reloading - switching between them needs nothing but the combo.

    Passes, 7 - the publish, the five that keep the dirt map and pupil field current, and the debug map:

        Publish       13 x 1       the camera state, thirteen texels written every frame
        BakeDirt      256 x 256    the 1024^2 dust map, rebuilt when a dirt control moves
        CommitDirt    1 x 1        the dust signature
        BakeField     256 x 256    the 1024^2 pupil field, rebuilt when the aperture or dirt moves
        BakeFieldLow  128 x 128    the 128^2 downsampled copy the depth of field gathers from
        CommitField   1 x 1        the field signature
        CameraDebug   full screen  debug maps (aperture/dust/grooves); discards when Debug View is Off

    Performance: thirteen published pixels and no fetch. An idle frame runs the three gated passes, where each
    thread reads one texel of signature and returns, and only a frame where a control moved pays for a bake.
    The debug pass is a full-screen dispatch that discards with Debug View Off, so the map is the only
    cost when it is enabled.

==============================================================================*/

#include "ReShade.fxh"
#include "ReShadeUI.fxh"
// This effect publishes the link, so it is the last one that should warn that the link is
// missing - and it draws nothing of its own, so it skips the banner texture entirely.
#ifndef HC_NO_LINK_WARNING
#define HC_NO_LINK_WARNING
#endif
#include "HC_Camera.fxh"
// For the analytic fold and ApertureState: the link bakes what the other effects then read.
#include "HC_Aperture.fxh"
// For HC_CAM_GATE and HC_CAM_PROFILE_COUNT: the gate can follow the body HC Digital Sensor publishes, and the lens
// table is indexed by the body for the bundled-glass mapping below.
#include "HC_SensorProfiles.fxh"
#include "HC_Color.fxh"
#include "HC_Surface.fxh"

// Lens Preset's second item, right after Manual: it resolves through HC_BODY_LENS to the glass the selected body is
// sold with. Sitting there means every lens row below it is one more than its table row, which is what
// HC_LENS_ROW_FROM_ITEM takes care of.
#define HC_LENS_FROM_CAMERA 1
// Lens row for a combo item: 0 is Manual (row 0, the sliders), 1 is From Camera, 2..12 are rows 1..11.
#define HC_LENS_ROW_FROM_ITEM(i) ((i) - 1)

/*==============================================================================
    UI uniforms
==============================================================================*/

// The camera itself. One selector for the whole body: its colour matrix, its tone, its sensor figures and its
// own glass, because a body and the lens it is sold with are one object on a real camera. HC Digital Sensor
// resolves its own body from this.
//
// Manual leaves everything to the controls below and is the default; its slider defaults reproduce the
// reference body (a modern full-frame hybrid) with the manual lens.
uniform int CameraModel <
    ui_type = "combo";
    ui_items = "Manual\0ARRI\0Canon C300\0Sony Venice\0Panasonic\0RED\0BMD 12K\0Hasselblad\0Fuji X-H2S\0Sigma Foveon\0Bolex D16\0Sony VX1000\0Google Pixel 9\0Sony FX3\0";
    ui_category = "Camera";
    ui_label = "Camera Model";
    ui_tooltip = "Emulates a whole camera: color, tone, sensor and the glass it is sold with. Manual leaves it to the controls and defaults to the reference look.";
> = 0;

uniform int LensPreset <
    ui_type = "combo";
    ui_items = "Manual\0From Camera\0Helios 44-2\0Summilux 35\0Noct 58\0Planar 50\0RF 50 1.2\0RF 85 1.2\0Triplet 40\0Wide Zoom 18\0Phone 7.1\0Camcorder 5.9\0Cine 32\0";
    ui_category = "Camera";
    ui_label = "Lens Preset";
    ui_tooltip = "From Camera is the glass the selected body is sold with. Picking a named lens puts it on this body; Manual uses the sliders below.";
> = HC_LENS_FROM_CAMERA;

// The gate is the sensor the lens is drawn on. Everything downstream that measures in millimetres - the CoC, the
// natural falloff, the chromatic aberration's corner - reads it, so a Super35 body crops and falls off like one
// instead of like a full-frame camera with a longer lens.
//
// The last item follows HC Digital Sensor, because a body already knows its own gate. Appended rather than
// inserted, so every index already saved in a preset still means what it meant.
uniform int SensorGate <
    ui_type = "combo";
    ui_items = "Full Frame 36x24\0Super 35\0APS-C\0Micro Four Thirds\0Medium Format\0Super 16\0From Sensor Body\0";
    ui_category = "Lens";
    ui_label = "Sensor Gate";
    ui_tooltip = "The sensor size the lens is computed for. From Sensor Body follows HC Digital Sensor, so a body uses its own real gate; the fixed sizes override it.";
> = 6;

uniform float FocalLength <
    ui_type = "drag"; ui_min = 8.0; ui_max = 300.0; ui_step = 1.0;
    ui_category = "Lens";
    ui_label = "Focal Length";
    ui_tooltip = "Millimeters. Longer lenses blur the background more and lose less light at the corners.";
> = 50.0;

uniform float ApertureNumber <
    ui_type = "drag"; ui_min = 1.0; ui_max = 32.0; ui_step = 0.1;
    ui_category = "Lens";
    ui_label = "Aperture";
    ui_tooltip = "f-number. Smaller is a wider aperture: a bigger blur disc, with more cat-eye at the corners.";
> = 2.8;

uniform float MaxAperture <
    ui_type = "drag"; ui_min = 0.95; ui_max = 8.0; ui_step = 0.05;
    ui_category = "Lens";
    ui_label = "Max Aperture";
    ui_tooltip = "The lens's widest aperture, used to work out how far the pupil has already closed.";
> = 1.4;

uniform float ExitPupilFactor <
    ui_type = "drag"; ui_min = 0.3; ui_max = 1.5; ui_step = 0.01;
    ui_category = "Lens";
    ui_label = "Exit Pupil Factor";
    ui_tooltip = "Scales the angle at which light leaves the lens, which sets the natural corner falloff. Below 1 flattens a wide-angle lens, as retrofocus designs do; 1 is neutral.";
> = 1.0;

uniform float CatEye <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Lens";
    ui_label = "Cat Eye";
    ui_tooltip = "How strongly the lens barrel clips the pupil at the frame corners, making the bokeh cat-eye shaped. 0 is round; stopping down removes it.";
> = 0.35;

uniform float CatEyeStart <
    ui_type = "drag"; ui_min = 0.0; ui_max = 0.9; ui_step = 0.01;
    ui_category = "Lens";
    ui_label = "Cat Eye Start";
    ui_tooltip = "Where the barrel starts clipping, from the frame center at 0 to the corner at 0.9.";
> = 0.45;

uniform int ApertureSides <
    ui_type = "drag"; ui_min = 3; ui_max = 32; ui_step = 1;
    ui_category = "Aperture";
    ui_label = "Sides";
    ui_tooltip = "Blade count. Fewer blades give sharper corners and stronger starbursts; 32 with full curvature is a circle.";
> = 9;

uniform float ApertureBladeCurvature <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Aperture";
    ui_label = "Blade Curvature";
    ui_tooltip = "0 is straight blades with sharp corners, 1 is fully curved and round.";
> = 0.35;

uniform float ApertureSoftness <
    ui_type = "drag"; ui_min = 0.002; ui_max = 0.9; ui_step = 0.002;
    ui_category = "Aperture";
    ui_label = "Edge Softness";
    ui_tooltip = "How soft the aperture edge is. Below about 0.03 the diffraction rays stop getting brighter and only the haze grows.";
> = 0.15;

uniform float ApertureRim <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Aperture";
    ui_label = "Soap Bubble Rim";
    ui_tooltip = "Soap-bubble bokeh: a bright rim around a softer middle. 0 is an even disc.";
> = 0.10;

uniform float ApertureCenter <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Aperture";
    ui_label = "Pupil Center";
    ui_tooltip = "Hot-center bokeh: brighter in the middle and fading outward. 0 is an even disc.";
> = 0.0;

uniform float ApertureRing <
    ui_type = "drag"; ui_min = 0.0; ui_max = 0.95; ui_step = 0.01;
    ui_category = "Aperture";
    ui_label = "Ring";
    ui_tooltip = "Removes the middle of the pupil, giving the donut bokeh of a mirror lens. 0 leaves the disc solid.";
> = 0.0;

uniform float ApertureSize <
    ui_type = "drag"; ui_min = 0.005; ui_max = 0.6; ui_step = 0.001;
    ui_category = "Aperture";
    ui_label = "Size";
    ui_tooltip = "How large the pupil is on its grid. Smaller spreads the glow wider; below 0.2 the disc edge breaks into steps, and 0.35 to 0.5 is clean.";
> = 0.35;

// Dust lives here because it is part of the pupil: baked into the shared field, it dims the bloom's PSF, the
// depth of field's bokeh and the flare's ghosts together.
uniform float LensDirtStrength <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Lens Dirt";
    ui_label = "Amount";
    ui_tooltip = "How much dirt dims the pupil. Full strength is a filthy lens at 5 percent blocked; 0.1 is clean glass with visible specks.";
> = 0.10;

uniform float LensDirtGain <
    ui_type = "drag"; ui_min = 0.25; ui_max = 4.0; ui_step = 0.05;
    ui_category = "Lens Dirt";
    ui_label = "Dust Gain";
    ui_tooltip = "How strongly each speck blocks light. 1 is the dirt as generated; 4 is a lens nobody has cleaned in a year.";
> = 1.0;

uniform float LensDirtTiling <
    ui_type = "drag"; ui_min = 0.25; ui_max = 4.0; ui_step = 0.05;
    ui_category = "Lens Dirt";
    ui_label = "Dust Tiling";
    ui_tooltip = "Repeats the dirt. Above 1 each repeat is shuffled so the pattern does not obviously tile.";
> = 1.0;

// The procedurally baked dirt map. Included rather than made a technique of its own: the pupil field is baked here and
// consumed by the bloom, the depth of field and the flare, so dirt has to be inside that bake or it has to be
// multiplied into a texture those effects have already read. Included here, after Dust Tiling, so its controls land in
// the Lens Dirt category rather than at the top of the panel.
#include "HC_LensDirt.fxh"

// Shared front-surface condition and protector glass. These live here because they describe the glass
// in front of the camera; the FFT bloom, lens coating and lens flare all read the published values.
uniform float GrooveDepth <
    ui_type = "drag"; ui_min = 0.0; ui_max = 400.0; ui_step = 1.0;
    ui_category = "Surface";
    ui_category_closed = true;
    ui_label = "Groove Depth";
    ui_tooltip = "Depth of the phase-relief grooves in nanometers; 0 keeps the glass clean. Shared by the FFT bloom and future surface shading.";
> = 0.0;

uniform float GrooveAngle <
    ui_type = "drag"; ui_min = 0.0; ui_max = 180.0; ui_step = 1.0;
    ui_category = "Surface";
    ui_category_closed = true;
    ui_label = "Groove Angle";
    ui_tooltip = "Angle of the phase grooves in degrees. The diffraction streak runs 90 degrees away from the groove.";
> = 35.0;

uniform int GrooveCount <
    ui_type = "slider"; ui_min = 1; ui_max = 16; ui_step = 1;
    ui_category = "Surface";
    ui_category_closed = true;
    ui_label = "Groove Count";
    ui_tooltip = "Number of scratches in the base groove family; more makes a denser cluster.";
> = 4;

uniform float GrooveWidth <
    ui_type = "drag"; ui_min = 0.5; ui_max = 2.0; ui_step = 0.01;
    ui_category = "Surface";
    ui_category_closed = true;
    ui_label = "Groove Width";
    ui_tooltip = "Width scale of the scratches; 1 is the reference groove width.";
> = 1.0;

uniform float GrooveLength <
    ui_type = "drag"; ui_min = 0.25; ui_max = 2.0; ui_step = 0.01;
    ui_category = "Surface";
    ui_category_closed = true;
    ui_label = "Groove Length";
    ui_tooltip = "Length scale of the scratches; 1 matches the reference cluster.";
> = 1.0;

uniform float GrooveSpread <
    ui_type = "drag"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01;
    ui_category = "Surface";
    ui_category_closed = true;
    ui_label = "Groove Spread";
    ui_tooltip = "Spread of scratch positions and directions around the base angle; 0 keeps them on one axis in a tight cluster.";
> = 1.0;

uniform int GrooveSeed <
    ui_type = "slider"; ui_min = 1; ui_max = 999; ui_step = 1;
    ui_category = "Surface";
    ui_category_closed = true;
    ui_label = "Groove Seed";
    ui_tooltip = "Which groove pattern to generate; change it for a different pattern with the other controls fixed.";
> = 7;

uniform float WipeCross <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Surface";
    ui_category_closed = true;
    ui_label = "Wipe Cross";
    ui_tooltip = "Strength of a perpendicular groove family; 1 gives a four-point wipe cross and 0 leaves it off.";
> = 0.0;

uniform float MicroRoughness <
    ui_type = "drag"; ui_min = 0.0; ui_max = 150.0; ui_step = 0.5;
    ui_category = "Surface";
    ui_category_closed = true;
    ui_label = "Micro Roughness";
    ui_tooltip = "RMS glass roughness in nanometers; it scatters light into a veiling halo. 0 leaves the glass polished.";
> = 0.0;

uniform float OilThickness <
    ui_type = "drag"; ui_min = 0.0; ui_max = 2500.0; ui_step = 10.0;
    ui_category = "Surface";
    ui_category_closed = true;
    ui_label = "Oil Thickness";
    ui_tooltip = "Peak oil-film thickness in nanometers; 0 is dry. Used by the spectral bloom tier and shared surface shading.";
> = 0.0;

uniform float OilFill <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Surface";
    ui_category_closed = true;
    ui_label = "Oil Fill";
    ui_tooltip = "How much oil fills the phase grooves; 1 replaces the glass-air groove contrast with glass-oil.";
> = 0.0;

uniform float Protector <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Protector";
    ui_category_closed = true;
    ui_label = "Protector";
    ui_tooltip = "Uncoated protector-glass amount; 0 is off. Shared by coating transmission loss and the flat ghost in Lens Flare.";
> = 0.0;

uniform float GlassIndex <
    ui_type = "drag"; ui_min = 1.30; ui_max = 1.90; ui_step = 0.01;
    ui_category = "Protector";
    ui_category_closed = true;
    ui_label = "Glass Index";
    ui_tooltip = "Refractive index of the uncoated protector glass; N-BK7 crown is about 1.52.";
> = 1.52;

uniform float ProtectorTilt <
    ui_type = "drag"; ui_min = 0.0; ui_max = 5.0; ui_step = 0.01;
    ui_category = "Protector";
    ui_category_closed = true;
    ui_label = "Protector Tilt";
    ui_tooltip = "Uniform tilt of the flat protector in degrees; this is what creates the reflected ghost offset.";
> = 0.0;

uniform float ProtectorAngle <
    ui_type = "drag"; ui_min = 0.0; ui_max = 360.0; ui_step = 1.0;
    ui_category = "Protector";
    ui_category_closed = true;
    ui_label = "Protector Angle";
    ui_tooltip = "Direction of the protector tilt offset in degrees; 0 moves the ghost to the right.";
> = 0.0;

uniform float GlassThickness <
    ui_type = "drag"; ui_min = 0.2; ui_max = 1.5; ui_step = 0.01;
    ui_category = "Protector";
    ui_category_closed = true;
    ui_label = "Glass Thickness";
    ui_tooltip = "Cover-glass thickness in millimeters for the small back-surface lateral offset, not the main ghost shift.";
> = 0.5;

uniform float3 ProtectorTint <
    ui_type = "color";
    ui_category = "Protector";
    ui_category_closed = true;
    ui_label = "Protector Tint";
    ui_tooltip = "Artistic. Color of the flat protector reflection; white is uncoated glass.";
> = float3(1.0, 1.0, 1.0);

uniform int DebugView <
    ui_type = "combo";
    ui_items = "Off\0Baked Aperture\0Dust Map\0Groove Map\0";
    ui_category = "Debug";
    ui_category_closed = true;
    ui_label = "Debug View";
    ui_tooltip = "Shows the shared baked pupil aperture, dust transmission map, or groove height map; Off leaves the frame untouched.";
> = 0;

/*==============================================================================
    Ordering reference

    The suite follows the optical path: the lens first, the sampling device second to last, and the grade last of
    all, and every effect that reads depth or analyses the field before anything that moves a pixel. This is a list
    widget rather than a control - the value is never read - because the order is a preset decision and ReShade has
    no dependency graph to state it in. The reasoning, and the swaps that are safe, are in _dev/SHADER-ORDER.md.
==============================================================================*/

uniform int RecommendedOrder <
    ui_type = "list";
    ui_items = " 1  HC Camera Link\0 2  HC Lens Filters\0 3  HC Depth of Field\0 4  HC Chromatic Aberration\0 5  HC Lens Vignette\0 6  HC Lens Coating\0 7  HC FFT Bloom  (one mode only)\0 8  HC Lens Flare\0 9  HC Lens Distortion\0 10  HC Auto Exposure\0 11  HC Digital Sensor\0 12  HC Mastering\0 13  HC Scopes  (monitoring)\0";
    ui_category = "Ordering";
    ui_category_closed = true;
    ui_label = "Recommended Order";
    ui_tooltip = "Reference only, nothing reads it: the order to place the effects in the ReShade list.";
> = 0;

// HC_Debug.fxh is not included: HC_NO_LINK_WARNING above makes it declare nothing here.

/*==============================================================================
    Preset table

    Five rows of four, one column set per profile, because a struct array is a dialect risk and a float4
    array is not. Profile 0 is Manual and is never read: the controls answer for it.

        A = focal mm, f-number, max aperture, cat eye
        B = clip start, blade count, blade curvature, pupil size
==============================================================================*/

// Lens presets. [PATENT] where the review cites a prescription, [SPEC] where the figure comes from the
// mechanical datasheet, and the cat-eye amounts are the ones fitted to the traced corners earlier: 0.62 is a
// Helios 44-2 at f/2 and 0.85 an RF 85/1.2, which is Cat Eye 0.73 and 1.0 here because HC_Aperture scales that
// offset by 0.85 at the default pupil size. Row 0 is Manual and is never read.
static const int HC_PROFILE_ROWS = 12;

// width, height, pixel pitch, spare. [SPEC] - manufacturer gate dimensions.
#define HC_GATE_COUNT 6

// The extra Sensor Gate item that means "ask the body". One past the fixed sizes, so the six saved indices keep their
// meaning and a preset written before this existed still selects the same format.
#define HC_GATE_FROM_BODY 6

static const float4 HC_GATES[HC_GATE_COUNT] =
{
    float4(36.00, 24.00, 6.00, 0.0),   // Full Frame, the Manual reference's pitch
    float4(24.89, 18.66, 6.40, 0.0),   // Super 35
    float4(23.50, 15.60, 3.76, 0.0),   // APS-C
    float4(17.30, 13.00, 3.30, 0.0),   // Micro Four Thirds
    float4(43.80, 32.90, 3.76, 0.0),   // Medium Format
    float4(12.52,  7.41, 5.50, 0.0)    // Super 16
};

// k1, k2, spare, spare. Class-typical Brown-Conrady figures [EMPIRICAL]: a double-Gauss is near-rectilinear, a
// retrofocus wide-angle barrels through the mid-field and reverses at the corner, a fast 85 sits slightly on the
// pincushion side. Negative is barrel in the sampling convention HC_LensDistortion uses.
static const float4 HC_PROFILE_D[HC_PROFILE_ROWS] =
{
    float4( 0.000, 0.000, 0.0, 0.0), // Manual
    float4(-0.028, 0.004, 0.0, 0.0), // Helios 44-2
    float4(-0.045, 0.008, 0.0, 0.0), // Summilux 35
    float4(-0.030, 0.005, 0.0, 0.0), // Noct 58
    float4(-0.025, 0.003, 0.0, 0.0), // Planar 50
    float4(-0.020, 0.002, 0.0, 0.0), // RF 50/1.2L
    float4( 0.010, 0.002, 0.0, 0.0), // RF 85/1.2, a touch of pincushion
    float4(-0.060, 0.012, 0.0, 0.0), // Cooke Triplet, simple and weakest corrected
    float4(-0.140, 0.055, 0.0, 0.0), // Wide zoom 18, the mustache case
    float4(-0.050, 0.020, 0.0, 0.0), // phone: after the ISP's own correction, what is left
    float4(-0.100, 0.030, 0.0, 0.0), // camcorder: a cheap wide zoom barrels
    float4(-0.005, 0.000, 0.0, 0.0)  // cine prime: near-rectilinear
};

// coating era (1 uncoated, 2 single MgF2, 3 early multi, 4 modern nano), lateral CA in pixels at the corner,
// longitudinal CA weight, anamorphic squeeze. [EMPIRICAL] class-typical values: the CA figures follow the glass
// and the coating history, not a measurement, and the suite's own tooltip already quotes 0.5 px for a Helios.
static const float4 HC_PROFILE_E[HC_PROFILE_ROWS] =
{
    float4(0.0, 0.50, 0.00, 1.00), // Manual: no opinion, the effects use their own controls
    float4(2.0, 0.50, 0.35, 1.00), // Helios 44-2      single-coated, the quoted 0.5 px, moderate LoCA at f/2
    float4(3.0, 0.25, 0.15, 1.00), // Summilux 35      early multi, aspheric, well corrected
    float4(3.0, 0.35, 0.55, 1.00), // Noct 58          NIC multi, but heavy wide-open LoCA
    float4(3.0, 0.20, 0.45, 1.00), // Planar 50        T*, strong LoCA wide open, little lateral
    float4(4.0, 0.15, 0.30, 1.00), // RF 50/1.2L       nano, both small
    float4(4.0, 0.10, 0.25, 1.00), // RF 85/1.2        nano, smallest of the set
    float4(1.0, 1.20, 0.60, 1.00), // Cooke Triplet    uncoated, no ED glass, worst of everything
    float4(3.0, 0.60, 0.20, 1.00), // Wide zoom 18     multi, lateral grows at the wide end
    float4(4.0, 0.10, 0.05, 1.00), // phone: nano multicoat, and the ISP has already pulled the fringes in
    float4(2.0, 0.90, 0.40, 1.00), // camcorder: single-coated 1995 glass, CA everywhere
    float4(4.0, 0.10, 0.08, 1.00)  // cine prime: modern multicoat, well corrected
};

// The lens each body brings, as a HC_PROFILE row. Two of these are facts rather than choices: the Pixel's main
// camera is a fixed 7.1 mm f/1.68 (Google publish f/1.68 and an 82 degree field on a 1/1.31in sensor, which is
// 7.05 mm, and 25 mm equivalent confirms it), and the VX1000 is bolted to a 10x 5.9-59 mm f/1.6 zoom. The rest
// are interchangeable-mount bodies, so their row is *a likely pairing* - the glass such a camera is usually
// reviewed on - and swapping it in Lens Preset is the expected thing to do.
//
// Manual has no body and uses the manual lens row. Bodies follow the emulation table's order.
static const int HC_BODY_LENS[HC_CAM_PROFILE_COUNT] =
{
    11,   // ARRI         Cine 32/1.9: PL mount, so this is a pairing - a cine body on a cine prime
    11,   // Canon C300   Cine 32/1.9
    3,    // Sony Venice  Noct 58/1.2: fast prime, heavy wide-open character
    4,    // Panasonic    Planar 50/1.4: the double-Gauss the L-mount primes descend from
    11,   // RED          Cine 32/1.9
    11,   // BMD 12K      Cine 32/1.9: a cinema body on a cine prime
    4,    // Hasselblad   Planar 50/1.4: Hasselblad *is* Zeiss Planar
    4,    // Fuji X-H2S   Planar 50/1.4: the standard double-Gauss on a modern body
    4,    // Sigma Foveon Planar 50/1.4: a neutral standard prime; the Foveon look is not tied to an old lens
    7,    // Bolex D16    Triplet 40/3.5: the D16 is C-mount standard (PL and EF are separate mounts), so its
          //              glass is C-mount-era 16 mm, which is exactly the Cooke-Triplet era
    10,   // Sony VX1000  Camcorder 5.9/1.6: the zoom it is bolted to, not a full-frame wide
    9,    // Pixel 9      Phone 7.1/1.68: its own optic, on its own gate
    2     // Sony FX3     Summilux 35/1.4: the run-and-gun fast prime
};

static const float4 HC_PROFILE_A[HC_PROFILE_ROWS] =
{
    float4(50.0, 2.8, 1.4, 0.35),   // Manual: the slider defaults, so the two encodings agree
    float4(58.0, 2.0, 2.0, 0.73),   // Helios 44-2 58/2      double-Gauss, 8 straight blades
    float4(35.0, 1.4, 1.4, 0.55),   // Summilux-M 35/1.4     short flange, heavy off-axis clipping
    float4(58.0, 1.2, 1.2, 0.85),   // Noct-Nikkor 58/1.2    wide-open barrel bite, coma-corrected field
    float4(50.0, 1.4, 1.4, 0.60),   // Planar 50/1.4         double-Gauss, strong wide-open LoCA
    float4(50.0, 1.2, 1.2, 0.80),   // RF 50/1.2L            eight to ten curved blades
    float4(85.0, 1.2, 1.2, 1.00),   // RF 85/1.2             the other traced corner
    float4(40.0, 3.5, 3.5, 0.45),   // Cooke Triplet 40/3.5  three elements, strong field curvature
    float4(18.0, 3.5, 3.5, 0.40),   // Wide zoom, short end
    // Three lenses the fixed-lens bodies need. A 25 mm-equivalent phone optic on the 9.79 x 7.37 gate is 7.1 mm,
    // not a 35 mm prime squeezed onto it; a 1995 camcorder's zoom starts at 5.9 mm; and a cine body wants a cine
    // prime, not a stills Planar. Figures are class-typical [EMPIRICAL], like every other row here.
    float4( 7.1, 1.68, 1.68, 0.70), // Phone 7.1/1.68     no iris, so it is always wide open: heavy cat's eye
    float4( 5.9, 1.6, 1.6, 0.55),   // Camcorder 5.9/1.6  a 10x video zoom at its wide end, 3-CCD era
    float4(32.0, 1.9, 1.9, 0.55)    // Cine prime 32/1.9  ARRI Ultra Prime T1.9, a Distagon, well corrected
};

static const float4 HC_PROFILE_B[HC_PROFILE_ROWS] =
{
    float4(0.45,  9.0, 0.35, 0.35), // Manual: the slider defaults
    float4(0.35,  8.0, 0.00, 0.35), // eight straight blades: the octagonal opening the 44-2 is named for
    float4(0.45,  9.0, 0.25, 0.35), // rounded, clips from mid-field
    float4(0.30,  7.0, 0.00, 0.35), // seven straight blades, early clip
    float4(0.40,  6.0, 0.20, 0.35), // six, slightly rounded
    float4(0.30, 10.0, 0.60, 0.35), // ten, well rounded
    float4(0.30,  9.0, 0.55, 0.35), // nine rounded
    float4(0.50,  5.0, 0.00, 0.35), // three to five blades, late clip
    float4(0.50,  7.0, 0.30, 0.35), // seven, partly rounded
    float4(0.25, 12.0, 1.00, 0.26), // phone: curvature 1 is a perfect circle, which is what a fixed
                                    //        aperture with no iris looks like at every stop
    float4(0.35,  6.0, 0.00, 0.36), // camcorder: six straight, a video lens stops to a hexagon
    float4(0.30,  9.0, 0.60, 0.34)  // cine prime: nine blades, rounded - FD Times on the Ultra Primes
};

// exit pupil factor, soap-bubble rim, hot center, ring. The factor is focal length over exit-pupil distance, the
// direction the vignette multiplies the field angle by: below 1 the pupil sits farther out and the natural cos^4
// falloff flattens, above 1 it steepens. So a retrofocus wide-angle is the flat row and a compact Triplet the
// steep one. Class-typical [EMPIRICAL], ordered by the glass; the wide rows are set to the corner loss published
// tests show (a real 18 mm loses 1.3-1.8 EV at 16:9, and the 0.65 row is at the low end before the barrel term).
// The apodization is each design's spherical-aberration signature: a fast vintage prime has a bright rim wide
// open, a well-corrected modern one is flat with a trace of ring.
static const float4 HC_PROFILE_C[HC_PROFILE_ROWS] =
{
    float4(1.00, 0.10, 0.00, 0.00), // Manual: the slider defaults
    float4(1.10, 0.15, 0.00, 0.00), // Helios 44-2      symmetric, corners fall away early
    float4(1.05, 0.10, 0.00, 0.05), // Summilux 35      aspheric, mild rim, hint of ring
    float4(1.00, 0.25, 0.10, 0.00), // Noct 58          undercorrected wide open
    float4(1.00, 0.15, 0.00, 0.00), // Planar 50        classic Gauss rim
    float4(0.95, 0.05, 0.00, 0.10), // RF 50/1.2L       corrected, pupil a little farther out than the Gauss rows
    float4(0.90, 0.05, 0.00, 0.00), // RF 85/1.2        corrected, pupil held well out
    float4(1.25, 0.20, 0.15, 0.00), // Cooke Triplet    compact, close pupil, steep falloff
    float4(0.65, 0.10, 0.00, 0.00), // Wide zoom 18     retrofocus, pupil far out, so the corner holds
    float4(0.60, 0.00, 0.05, 0.00), // phone: short and retrofocus, flattest falloff in the table
    float4(0.70, 0.00, 0.10, 0.00), // camcorder: short video zoom, strongly retrofocus, a little hot center
    float4(0.80, 0.05, 0.00, 0.00)  // cine prime: a Distagon, so retrofocus and the pupil sits well out
};

/*==============================================================================
    The pupil field

    Baked here, read by everyone. Storage writes rather than a render target, for the same reason the bloom's
    own bake uses them: a pass that early-outs must not have its target cleared underneath it, and storage
    writes are never cleared by the pass machinery.
==============================================================================*/

texture HC_PupilFieldState { Width = 1; Height = 1; Format = R32F; };

sampler sHC_PupilFieldState { Texture = HC_PupilFieldState; };

storage2D stHC_PupilField      { Texture = HC_PupilField; };
storage2D stHC_PupilFieldLow   { Texture = HC_PupilFieldLow; };
storage2D stHC_PupilFieldState { Texture = HC_PupilFieldState; };

// Which lens row is in force: the chosen one, or the selected body's. Everything that reads a lens row goes through
// here, so the published values and the baked field cannot disagree about which lens is on the camera.
int ResolvedLens()
{
    // 0 Manual, 1 From Camera, then one item per lens row - so thirteen items for twelve rows.
    const int item = clamp(LensPreset, 0, HC_PROFILE_ROWS);

    // Manual's -1 falls back to row 0, which is the row the sliders answer for. One return, so the D3D compiler
    // cannot see a path without a value (it warns X4000 on the two-return form).
    int row = clamp(HC_LENS_ROW_FROM_ITEM(item), 0, HC_PROFILE_ROWS - 1);

    if (item == HC_LENS_FROM_CAMERA)
    {
        // Camera Model 0 is Manual, which has no body: use the manual lens row 0.
        const int body = CameraModel - 1;
        row = (body < 0) ? 0 : clamp(HC_BODY_LENS[clamp(body, 0, HC_CAM_PROFILE_COUNT - 1)], 0, HC_PROFILE_ROWS - 1);
    }

    return row;
}

// The aperture the preset or the sliders resolve to, *without* reading HC_CameraState: Publish writes that
// texture, so a resolver that read it would hash the previous frame's values and the field would key on them.
ApertureState ResolveAperture()
{
    ApertureState s;

    int  profile = ResolvedLens();
    bool preset  = (profile > 0);
    float4 b     = HC_PROFILE_B[profile];
    float4 c     = HC_PROFILE_C[profile];

    s.sides     = preset ? b.y : clamp((float)ApertureSides, 3.0, 32.0);
    s.curvature = preset ? b.z : ApertureBladeCurvature;
    s.softness  = ApertureSoftness;
    s.rim       = preset ? c.y : ApertureRim;
    s.center    = preset ? c.z : ApertureCenter;
    s.ring      = preset ? c.w : ApertureRing;
    s.size      = preset ? b.w : ApertureSize;
    s.baked     = false;

    return s;
}

// Everything the field's geometry depends on. Softness, ring, rim and center are deliberately absent: they
// multiply the field downstream, so moving them must not cost a bake. The values are the *resolved* ones, so a
// preset switch invalidates the field even though no slider moved.
float FieldSignature()
{
    ApertureState ap = ResolveAperture();

    float s = 0.5;
    s = HashStep(s, ap.sides / 32.0);
    s = HashStep(s, ap.curvature);
    s = HashStep(s, ap.size / 0.6);
    s = HashStep(s, LensDirtStrength);
    s = HashStep(s, LensDirtGain / 4.0);
    s = HashStep(s, LensDirtTiling / 4.0);
    s = HashStep(s, DirtSignature());
    // The field also carries the weak groove absorption, so its rebuilds follow the shared groove
    // shape (but not the tiled dirt map, which stays independent of the surface controls).
    if (GrooveDepth > 0.0)
    {
        const float grooveSig = HCCam_SurfaceSignatureValues(
            GrooveDepth, GrooveAngle, WipeCross, (float)GrooveCount, GrooveWidth,
            GrooveLength, GrooveSpread, (float)GrooveSeed, 0.0, 0.0);
        s = HashStep(s, grooveSig);
    }

    // Offset away from zero: a freshly created (zeroed) state texture must always read as changed, or the
    // first bake is skipped and every consumer samples an empty field.
    return 0.5 + 0.5 * s;
}

bool FieldNeeded()
{
    return SignatureChanged(tex2Dlod(sHC_PupilFieldState, float4(0.5, 0.5, 0.0, 0.0)).x, FieldSignature());
}

// The dust map, tiled and shuffled per cell so a repeated pattern does not read as a seam.
float BakeDirt(float2 d, float pupilSize)
{
    if (LensDirtStrength <= 0.0)
        return 1.0;

    float  tiling = max(LensDirtTiling, 0.05);
    float2 duv;

    if (tiling > 1.0)
    {
        float2 tiled = d / pupilSize * tiling + 0.5;
        float2 cell  = floor(tiled);
        float2 f     = frac(tiled) - 0.5;

        float2 h = frac(sin(float2(dot(cell, float2(127.1, 311.7)),
                                   dot(cell, float2(269.5, 183.3)))) * 43758.5453);

        float turn = floor(h.x * 4.0);
        if      (turn == 1.0) f = float2(-f.y,  f.x);
        else if (turn == 2.0) f = float2(-f.x, -f.y);
        else if (turn == 3.0) f = float2( f.y, -f.x);

        duv = frac(f + 0.5 + h.yx);
    }
    else
    {
        duv = d / pupilSize * tiling + 0.5;
    }

    float dust = tex2Dlod(sHC_DirtField, float4(duv, 0.0, 0.0)).x;

    // How much of the map's own depth the pupil sees. At gain 1 the map blocks 34 % of the pupil, which is a lens
    // nobody has ever cleaned: 0.04 % opaque coverage extinguishes 0.08 % (Q_ext = 2 for particles far larger than
    // the wavelength), a clean-ish lens with visible specks sits at 0.05-0.5 %, and the filthiest real glass at
    // about 5 %. 0.146 puts full strength on that 5 %, so the slider spans clean to filthy instead of running
    // three orders past anything a camera can see.
    const float DIRT_PUPIL_DEPTH = 0.146;

    // The map is a transmission now, so gain pushes the defects deeper instead of washing them out: 1 is the bake as
    // generated, and everything above starts from a clean field and drives only the dirty texels toward black.
    float dirty = saturate(1.0 - (1.0 - dust) * LensDirtGain * DIRT_PUPIL_DEPTH);

    return lerp(1.0, dirty, saturate(LensDirtStrength));
}

// The field is 1024^2 texels, so a one-thread-per-texel dispatch launches 1.05M threads every frame just to
// discover the signature is unchanged - measured at 0.010 ms with 8x8 groups and 0.006 ms with 32x32, i.e.
// almost entirely dispatch. Each thread now writes a FIELD_TILE^2 block, which cuts the no-op frame to
// 65,536 threads; the loop only runs on the frame a lens control actually moved.
#define FIELD_TILE 4

[shader("compute")]
void BakeFieldCS(uint3 tid : SV_DispatchThreadID)
{
    if (!FieldNeeded())
        return;

    // Loaded once per thread rather than once per texel: it is the same aperture for all 16.
    ApertureState ap = LoadAperture();

    const int2 base = int2(tid.xy) * FIELD_TILE;

    [loop] for (int y = 0; y < FIELD_TILE; ++y)
    {
        [loop] for (int x = 0; x < FIELD_TILE; ++x)
        {
            const int2 p = base + int2(x, y);
            if (p.x >= HC_PUPIL_SIZE || p.y >= HC_PUPIL_SIZE)
                continue;

            const float2 d = (float2(p) + 0.5) / (float)HC_PUPIL_SIZE - 0.5;

            const float rn   = min(PupilRnAnalytic(d, ap), 4.0);
            float dirt = BakeDirt(d, max(ap.size, 1e-4));

            // Weak rough-cut loss from the same shared surface geometry the bloom uses for phase. The
            // groove grid is scaled once here and once in the bloom, so the dark line in bokeh and the
            // diffraction streak land on the same physical point. The loss is not scaled by the dirt
            // amount: a clean lens with a scratched coating still shows the scratch.
            if (GrooveDepth > 0.0)
            {
                const float h = SurfaceGrooveHeightNm(d / HC_SURFACE_GRID_SCALE, GrooveDepth,
                                                      GrooveAngle, WipeCross, GrooveWidth,
                                                      GrooveLength, GrooveSpread, GrooveCount,
                                                      GrooveSeed);
                dirt *= SurfaceGrooveTransmission(h);
            }

            tex2Dstore(stHC_PupilField, p, float4(rn, dirt, 0.0, 0.0));
        }
    }
}

// The box-downsampled copy the depth of field gathers from: eight by eight of the field's texels per low texel, once
// per bake. It runs before CommitField, because FieldNeeded() stops being true the moment that pass writes.
[shader("compute")]
void BakeFieldLowCS(uint3 tid : SV_DispatchThreadID)
{
    if (!FieldNeeded() || tid.x >= HC_PUPIL_LOW || tid.y >= HC_PUPIL_LOW)
        return;

    const int step = HC_PUPIL_SIZE / HC_PUPIL_LOW;
    const int2 base = int2(tid.xy) * step;
    float2 acc = 0.0;

    [unroll]
    for (int y = 0; y < step; ++y)
    {
        [unroll]
        for (int x = 0; x < step; ++x)
            acc += tex2Dfetch(stHC_PupilField, base + int2(x, y)).xy;
    }

    tex2Dstore(stHC_PupilFieldLow, int2(tid.xy), float4(acc / (float)(step * step), 0.0, 0.0));
}

// In its own pass: the sizes differ (1x1 against 1024x1024, which cannot be bound together) and this must not
// run in the same pass as the store that reads its own state.
[shader("compute")]
void CommitFieldCS(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x != 0 || tid.y != 0)
        return;

    tex2Dstore(stHC_PupilFieldState, int2(0, 0), float4(FieldSignature(), 0.0, 0.0, 0.0));
}

/*==============================================================================
    Publish
==============================================================================*/

float4 PublishPS(float4 vpos : SV_Position) : SV_Target
{
    int    profile = ResolvedLens();
    bool   preset  = (profile > 0);
    float4 a       = HC_PROFILE_A[profile];
    float4 b       = HC_PROFILE_B[profile];
    float4 c       = HC_PROFILE_C[profile];

    // The local names are the accessor names in HC_Camera.fxh with the prefix removed, because the test
    // harness matches them: a value read from the wrong component of the wrong texel is then a failing
    // test rather than a wrong picture.
    float focalMm         = preset ? a.x : FocalLength;
    float fNumber         = preset ? a.y : ApertureNumber;
    float maxAperture     = preset ? a.z : MaxAperture;
    float exitPupilFactor = preset ? c.x : ExitPupilFactor;
    float catEye          = preset ? a.w : CatEye;
    float catEyeStart     = preset ? b.x : CatEyeStart;

    // The barrel clips hardest at the lens's own widest stop, so the fitted cat eye is scaled by the fraction of the
    // maximum pupil *area* in use: (max aperture / aperture)^2 is exactly 1 wide open and falls as the iris closes.
    // Capped at 1, so an aperture set below the lens's maximum cannot clip harder than the lens does wide open. A
    // named preset is always published at its own wide-open stop, so this only moves Manual.
    float catEyeScale = min(maxAperture / max(fNumber, 1.0), 1.0);
    catEyeScale *= catEyeScale;

    // The aperture block comes from the same resolver the field signature hashes, so the two cannot disagree
    // about what the current lens is.
    ApertureState ap = ResolveAperture();

    float sides     = ap.sides;
    float curvature = ap.curvature;
    float softness  = ap.softness;
    float rim       = ap.rim;
    float center    = ap.center;
    float ring      = ap.ring;
    float size      = ap.size;

    // Named for the accessor that reads it, which is what the harness matches on, and signed so Manual can say
    // "no body" rather than "the first body".
    float bodyIndex = (float)(CameraModel - 1);

    int i = (int)vpos.x;

    if (i == HC_CAM_T_HEAD)
        return float4(HC_CAM_MAGIC, HC_CAM_VERSION, (float)(HC_FRAMECOUNT & HC_CAM_STAMP_MASK),
                      preset ? HC_CAM_MODE_PRESET : HC_CAM_MODE_MANUAL);

    if (i == HC_CAM_T_LENS)
        return float4(focalMm, max(fNumber, 1.0), max(maxAperture, 0.95), exitPupilFactor);

    if (i == HC_CAM_T_PUPIL)
        return float4(saturate(catEye * catEyeScale), min(catEyeStart, 0.89),
                      clamp(sides, 3.0, 32.0), saturate(curvature));

    if (i == HC_CAM_T_APOD)
        return float4(clamp(softness, 0.002, 0.9), saturate(rim), saturate(center), saturate(ring));

    if (i == HC_CAM_T_SIZE)
    {
        float4 d          = HC_PROFILE_D[profile];
        float  distortionK1 = preset ? d.x : 0.0;
        float  distortionK2 = preset ? d.y : 0.0;

        return float4(clamp(size, 0.005, 0.6), focalMm / max(fNumber, 1.0), distortionK1, distortionK2);
    }

    if (i == HC_CAM_T_GATE)
    {
        float4 gate;

        if (SensorGate == HC_GATE_FROM_BODY)
        {
            // The body publishes its own index, and HC_CAM_GATE is one row per body - gate width, gate height,
            // pitch. What it is *not* is the sensor's photosite count: HC Digital Sensor takes that from its own
            // HC_CAM_MP row, so the lens geometry and the pixel grid are separate figures that cannot be derived
            // from each other and cannot disagree. With no sensor running, or one whose Camera Preset is Manual,
            // the index reads -1 and this panel's own body is the next best answer. Manual here too has no body,
            // so it falls back to the full-frame gate the reference body used.
            int body = (int)HC_SensorBodyIndex();
            if (body < 0)
                body = CameraModel - 1;
            gate = (body >= 0) ? HC_CAM_GATE[clamp(body, 0, HC_CAM_PROFILE_COUNT - 1)] : HC_GATES[0];
        }
        else
        {
            gate = HC_GATES[clamp(SensorGate, 0, HC_GATE_COUNT - 1)];
        }

        const float gateW   = gate.x;
        const float gateH   = gate.y;
        const float pitchUm = gate.z;

        return float4(gateW, gateH, pitchUm, 0.0);
    }

    if (i == HC_CAM_T_ABERR)
    {
        float4 e          = HC_PROFILE_E[profile];
        float  coatingEra = preset ? e.x : 0.0;
        float  lateralCA  = preset ? e.y : 0.50;
        float  loca       = preset ? e.z : 0.0;
        float  anamorphic = preset ? e.w : 1.0;

        return float4(coatingEra, lateralCA, loca, anamorphic);
    }

    // Shared surface/protector controls are always the live sliders, never a lens-profile override:
    // dust (LensDirt*) already works this way. The F/G/H/I/J tables were removed with these ternaries.
    if (i == HC_CAM_T_SURFACE)
        return float4(GrooveDepth, GrooveAngle, WipeCross, MicroRoughness);

    if (i == HC_CAM_T_OIL)
        return float4(OilThickness, OilFill, (float)GrooveCount, (float)GrooveSeed);

    if (i == HC_CAM_T_GROOVE)
    {
        float surfaceSignature = HCCam_SurfaceSignatureValues(
            GrooveDepth, GrooveAngle, WipeCross,
            (float)GrooveCount, GrooveWidth,
            GrooveLength, GrooveSpread, (float)GrooveSeed,
            OilThickness, OilFill);
        return float4(GrooveWidth, GrooveLength, GrooveSpread, surfaceSignature);
    }

    if (i == HC_CAM_T_PROTECT)
        return float4(Protector, GlassIndex, ProtectorTilt, ProtectorAngle);

    if (i == HC_CAM_T_TINT)
        return float4(GlassThickness, ProtectorTint.r, ProtectorTint.g, ProtectorTint.b);

    // The field's hash, so a consumer can re-bake its own kernel exactly when the pupil changes without
    // knowing which control moved.
    if (i == HC_CAM_T_FIELD)
    {
        // z is the body, as a table row: -1 for Manual, 0..HC_CAM_PROFILE_COUNT-1 for the bodies. HC Digital Sensor
        // reads it when its Camera Preset is on "From Camera Link", which is how one combo owns the whole camera.
        return float4(FieldSignature(), (float)HC_PUPIL_SIZE, bodyIndex, 0.0);
    }

    return 0.0;
}

// Debug maps are the shared state itself, not a reimplementation: aperture is the baked pupil mask,
// dust is the transmission field, grooves use the same hashed surface helper as the bloom bake.
float4 CameraDebugPS(float4 vpos : SV_Position, float2 uv : TEXCOORD0) : SV_Target
{
    if (DebugView <= 0)
        discard;

    float3 outc = 0.0;

    if (DebugView == 1)
    {
        ApertureState ap = LoadAperture();
        float dirt;
        float geom = PupilMaskCore(uv - 0.5, 0.0, 0.0,
                                   3.0 / max(ap.size * (float)HC_PUPIL_SIZE, 1.0), ap, dirt);
        outc = geom.xxx;
    }
    else if (DebugView == 2)
    {
        outc = HCCam_PupilFetch(uv - 0.5).yyy;
    }
    else if (DebugView == 3)
    {
        float depth = HCCam_GrooveDepth();
        float h = SurfaceGrooveHeightNm(uv - 0.5, depth, HCCam_GrooveAngle(), HCCam_WipeCross(),
                                        HCCam_GrooveWidth(), HCCam_GrooveLength(), HCCam_GrooveSpread(),
                                        (int)round(HCCam_GrooveCount()), (int)round(HCCam_GrooveSeed()));
        float g = saturate(-h / max(depth, 1.0));
        outc = g.xxx;
    }

    return float4(HCColor_LinearToBuffer(max(outc, 0.0)), 1.0);
}

technique HC_CameraLink <
    ui_label = "HC Camera Link";
    ui_tooltip = "Required. The one place the lens lives: focal length, aperture, blades, pupil shape, shared surface condition and protector glass.\n\nEvery other HC effect reads the lens from here, so keep it on and above them.";
>
{
    pass Publish     { VertexShader = PostProcessVS; PixelShader = PublishPS; RenderTarget = HC_CameraState; }
    // Dirt before the field: BakeField multiplies the map in, so a frame that rebuilds both has to rebuild the map
    // first. Both early-out on their own signature, so an idle frame is one texture fetch and a return.
    pass BakeDirt    { ComputeShader = BakeDirtCS<32, 32, 1>; DispatchSizeX = (HC_PUPIL_SIZE + 32 * DIRT_TILE - 1) / (32 * DIRT_TILE); DispatchSizeY = (HC_PUPIL_SIZE + 32 * DIRT_TILE - 1) / (32 * DIRT_TILE); DispatchSizeZ = 1; }
    pass CommitDirt  { ComputeShader = CommitDirtCS<1, 1, 1>; DispatchSizeX = 1; DispatchSizeY = 1; DispatchSizeZ = 1; }
    // 32x32 groups, each thread writing a FIELD_TILE^2 block: 8x8 = 64 groups (65,536 threads) for a 1024^2
    // field, instead of 1,024 groups (1.05M threads) that mostly just read the signature and return.
    pass BakeField   { ComputeShader = BakeFieldCS<32, 32, 1>; DispatchSizeX = (HC_PUPIL_SIZE + 32 * FIELD_TILE - 1) / (32 * FIELD_TILE); DispatchSizeY = (HC_PUPIL_SIZE + 32 * FIELD_TILE - 1) / (32 * FIELD_TILE); DispatchSizeZ = 1; }
    pass BakeFieldLow { ComputeShader = BakeFieldLowCS<8, 8, 1>; DispatchSizeX = (HC_PUPIL_LOW + 7) / 8; DispatchSizeY = (HC_PUPIL_LOW + 7) / 8; DispatchSizeZ = 1; }
    pass CommitField { ComputeShader = CommitFieldCS<1, 1, 1>; DispatchSizeX = 1; DispatchSizeY = 1; DispatchSizeZ = 1; }
    pass CameraDebug { VertexShader = PostProcessVS; PixelShader = CameraDebugPS; }
}
