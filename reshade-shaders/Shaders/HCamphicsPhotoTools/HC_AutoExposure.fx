/*==============================================================================

    HC Auto Exposure - a camera meter, not a game's eye adaptation.

    A camera does not try to make every frame look like noon. It solves for the metered brightness inside physical
    limits, using a spatial weighting and a highlight policy that belong to the manufacturer. This effect is that
    meter: a metering pattern, a percentile-clipped statistic over a 256-bin log2 histogram, and a two-rate chase
    with a deadband, an EV clamp and an AE lock.

    The three stages, and where each comes from:

        weighting     the metering pattern. Average, center-weighted, spot or highlight-weighted, which is what real
                      bodies actually differ in - Canon's evaluative, Nikon's matrix database and Sony's highlight
                      priority are priors over the same statistic, not different integrators.

        statistic     a percentile-clipped mean over a log2-luminance histogram. This is Unreal's LowPercent and
                      Unity HDRP's 128-bin histogram: drop the darkest and brightest tails by *area*, so a 2% sun
                      disc or a black letterbox bar cannot drag the frame.

        chase         two rates - brightening and darkening - with a deadband so it stops hunting once converged, and
                      a clamp so a cutscene cannot pump the frame from black to white in one frame.

    The honest ceiling. The backbuffer is display-referred: the game already tone-mapped. So the "exposure" here is
    an EV shift on tone-mapped code values. It is not the same operator as opening an aperture, and it cannot recover
    a highlight the game already clipped. That is why nothing here is called EV100, ISO or shutter: the calibration
    control applies only the ISO 2720 difference between a camera's K = 12.5 and a meter's K = 14, a real sixth of a
    stop, and nothing more.

    Pipeline, 5 passes
        AeMeter   grid        strided taps -> weighted log2 luminance -> groupshared -> R32U histogram
        AeSolve   1x1         percentile walk, the chase, the clamp -> 1x1 state, and clears the histogram
        AeCommit  1x1         copies the solved state where the next frame reads it
        AeSceneTap 16x9 grid  256x144 pre-look scene for HC_Scopes: exposed linear light, before tone
        AeApply   full        decode, multiply by exp2 of the applied EV, encode

    Cost: the meter is a fixed 9,216 taps whatever the resolution, the solve is one thread walking 256 bins, and the
    apply is a decode, a gain and an encode. Nothing here reads depth.

    Repo:    https://github.com/HCamphics/reshade-phototools
    License: CC BY-NC 4.0 - see LICENSE in the repository root.

==============================================================================*/

#include "ReShade.fxh"
#include "ReShadeUI.fxh"

// AE reads the shared state - the body HC Digital Sensor publishes - but never draws the link warning, so the
// banner texture stays undeclared here. That is 3.7 MB of VRAM this effect does not spend.
#ifndef HC_NO_LINK_WARNING
#define HC_NO_LINK_WARNING
#endif
#include "HC_Camera.fxh"
#include "HC_Color.fxh"

/*==============================================================================
    Textures

    The histogram needs integer storage: a float texture cannot be atomically incremented, and ReShade does expose
    R32U with atomicAdd - confirmed by compiling it here, and by FlexAgX shipping the same construction. Bins 0..255
    are the luminance histogram, 256..511 the peak-channel one, then two counters: samples taken, and how many
    arrived already clipped white.

    The state is two texels of one RGBA32F, the pack's usual pattern:
        texel 0: applied EV, target EV, metered statistic in EV, fraction of taps already clipped white
        texel 1: initialised flag, EV limit (for the debug bar), still-chasing bit, spare
==============================================================================*/

#define AE_BINS     256
#define AE_EV_MIN (-12.0)
#define AE_EV_MAX (   4.0)

#define AE_MEAS_W 128
#define AE_MEAS_H  72

// Two histograms of AE_BINS, then the sample count and the clip count: one over luminance, which is what the
// metered statistic means, and one over the peak channel, which is what decides how much headroom the frame has.
texture2D AeHist { Width = AE_BINS * 2 + 2; Height = 1; Format = R32U; };
storage2D<uint> stAeHist { Texture = AeHist; };

texture2D AeState { Width = 2; Height = 1; Format = RGBA32F; };
storage2D stAeState { Texture = AeState; };
sampler2D sAeState  { Texture = AeState; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };

// The chase reads last frame's state and writes this frame's. They cannot be the same resource in one pass - reading
// a texture back through its own UAV is undefined in D3D11, which is the trap HC_DoF's samplers document - so the
// solve writes here and a two-thread commit pass copies it back.
//
// POINT filtering is not optional: this is a 2x1 texture, so u = 0.5 is the seam between the two texels and a linear
// tap there returns the average of them. Reads use tex2Dfetch with integer coordinates for the same reason - a
// filter that interpolates two unrelated numbers into one is not a subtle error, it is a different state.
texture2D AeStateNext { Width = 2; Height = 1; Format = RGBA32F; };
storage2D stAeStateNext { Texture = AeStateNext; };
sampler2D sAeStateNext  { Texture = AeStateNext; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };

// The scene-referred pre-look tap published for HC_Scopes: exposed linear light in SDR-white units, written before
// the shoulder and shadow chroma so consumers see the scene the meter shaped, not the finished look. The shared
// textures live in HC_Camera.fxh; these storage wrappers let this effect write them.
storage2D stHC_SceneTap { Texture = HC_SceneTap; };
storage2D stHC_SceneTapStamp { Texture = HC_SceneTapStamp; };

// The dither mask: void-and-cluster, 512^2, four independent fields, generated by _dev/tools/gen_bluenoise.py.
// Blue noise is the right shape for dither - the error goes to the frequencies the eye is least sensitive to - and it
// beats a procedural hash measurably: 1.2% of this mask's energy sits below 0.3 cycles/px. RGBA8, so R and G are
// two independent fields and their difference is the triangular PDF the dither needs in a single fetch. WRAP because
// the mask tiles across the frame; POINT because every pixel must take exactly one mask value rather than a blend of
// four.
texture TexBlueNoise < source = "BlueNoiseHC512.png"; > { Width = 512; Height = 512; Format = RGBA8; };
sampler2D sBlueNoise { Texture = TexBlueNoise; AddressU = WRAP; AddressV = WRAP; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };

uniform float AeFrameTime < source = "frametime"; >;

/*==============================================================================
    UI

    `Meter Preset` is the same idea as the lens presets: Manual leaves the sliders in charge, and picking a body
    overrides them with its metering philosophy.
==============================================================================*/

uniform int AeMode <
    ui_type = "combo";
    ui_items = "Average\0Center Weighted\0Spot\0Highlight Weighted\0";
    ui_category = "Metering";
    ui_label = "Mode";
    ui_tooltip = "Which part of the frame the meter reads. Average is the whole frame, Center weighs the middle, Spot reads the middle 6%, Highlight reads the brightest area.";
> = 1;

uniform float AeCompensation <
    ui_type = "drag"; ui_min = -5.0; ui_max = 5.0; ui_step = 0.3333333;
    ui_category = "Metering";
    ui_label = "Compensation";
    ui_tooltip = "Brightens or darkens the metered result, in thirds of a stop. Negative protects highlights, positive opens shadows. Keep the other Exposure controls at zero while this runs.";
> = 0.0;

uniform float AeAdaptation <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Metering";
    ui_label = "Adaptation";
    ui_tooltip = "How fast the exposure follows a change in the scene. Low is slow and smooth, high is nearly instant for judging a still. AE Lock freezes it.";
> = 0.35;

uniform int AeLock <
    ui_type = "combo";
    ui_items = "Off\0On\0";
    ui_category = "Metering";
    ui_label = "AE Lock";
    ui_tooltip = "Freezes the exposure, so panning past a bright window no longer changes the frame.";
> = 0;

uniform int AeFollowBody <
    ui_type = "checkbox";
    ui_category = "Metering";
    ui_label = "Follow Sensor";
    ui_tooltip = "Meters the way the camera body chosen in HC Digital Sensor meters. Falls back to Meter Preset when that effect is off or set to Manual.";
> = 1;

uniform int AePreset <
    ui_type = "combo";
    ui_items = "Manual\0Neutral\0ARRI\0Canon C300\0Sony Venice\0Panasonic\0RED\0BMD 12K\0Hasselblad\0Fuji X-H2S\0Sigma Foveon\0Bolex D16\0Sony VX1000\0Google Pixel 9\0Sony FX3\0";
    ui_category = "Metering - Advanced";
    ui_category_closed = true;
    ui_label = "Meter Preset";
    ui_tooltip = "Which camera's metering style to use when Follow Sensor is off or the sensor is set to Manual.";
> = 0;

uniform float AeLowPercent <
    ui_type = "drag"; ui_min = 0.0; ui_max = 50.0; ui_step = 1.0;
    ui_category = "Metering - Advanced";
    ui_category_closed = true;
    ui_label = "Low Trim";
    ui_tooltip = "Lower cutoff as a percentile: the darkest pixels below it are ignored, so black bars cannot make the frame too bright.";
> = 12.0;

uniform float AeHighPercent <
    ui_type = "drag"; ui_min = 50.0; ui_max = 100.0; ui_step = 0.5;
    ui_category = "Metering - Advanced";
    ui_category_closed = true;
    ui_label = "High Trim";
    ui_tooltip = "Upper cutoff as a percentile: pixels above it are ignored, so a sun cannot drag the frame down. Lower it to ignore more of the top.";
> = 97.5;

uniform float AeEVLimit <
    ui_type = "drag"; ui_min = 0.0; ui_max = 8.0; ui_step = 0.1;
    ui_category = "Metering - Advanced";
    ui_category_closed = true;
    ui_label = "EV Limit";
    ui_tooltip = "How far the meter may move the exposure from its original value, in stops. It caps both brightening and darkening.";
> = 3.0;

uniform float AeHighlightHeadroom <
    ui_type = "drag"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.1;
    ui_category = "Metering - Advanced";
    ui_category_closed = true;
    ui_label = "Highlight Headroom";
    ui_tooltip = "How far short of white the meter leaves the brightest part of the frame, in stops. 0 puts it on white and a bright wall goes flat; 0.5 to 1 keeps it a highlight.";
> = 0.5;

uniform float AeRolloff <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Metering - Advanced";
    ui_category_closed = true;
    ui_label = "Highlight Rolloff";
    ui_tooltip = "Bends highlights toward white instead of clipping them, so bright areas keep some shape. 0 is a hard clip; 0.3 to 0.6 is gentle.";
> = 0.0;

uniform float AeShadowDither <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Metering - Advanced";
    ui_category_closed = true;
    ui_label = "Shadow Dither";
    ui_tooltip = "Adds fine noise while the meter brightens, which breaks up the stepped bands a lift exposes. 0 is off and costs nothing when the exposure is not raised.";
> = 1.0;

uniform float AeShadowNeutral <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Metering - Advanced";
    ui_category_closed = true;
    ui_label = "Shadow Neutral";
    ui_tooltip = "Pulls color out of the darkest areas as they are brightened, which hides the colored blotches that noise makes there. 0 keeps the color.";
> = 0.4;

uniform int AeCalibration <
    ui_type = "combo";
    ui_items = "Camera\0Meter\0";
    ui_category = "Metering - Advanced";
    ui_category_closed = true;
    ui_label = "Calibration";
    ui_tooltip = "Which ISO 2720 constant the meter assumes. Meter reads a sixth of a stop brighter than Camera.";
> = 0;

uniform int AeShowMeter <
    ui_type = "combo";
    ui_items = "Off\0On\0";
    ui_category = "Debug";
    ui_category_closed = true;
    ui_label = "Show Meter";
    ui_tooltip = "Draws the applied exposure as a bar along the bottom of the frame, with a tick for the meter's target.";
> = 0;

// Declared last so the Debug section sits at the bottom of the panel, not the top.
#include "HC_Debug.fxh"

/*==============================================================================
    The meter presets

    One row per body, in the same order as HC_SensorProfiles.fxh, because a body's metering philosophy is part of the
    camera just as its CFA and its primaries are. A second "house" list would be two ways to say one thing. Row i is
    body row i, and Follow Sensor indexes this table directly - so the order is load-bearing, and run_tests.py
    compares the two combos name by name.

        mode      0 Average, 1 Center, 2 Spot, 3 Highlight
        low/high  the percentile window, in percent of area
        tauUp     seconds to cover 63% of a brightening step; tauDown the same for darkening
        limit     the EV clamp
        bias      the calibration offset in EV

    The numbers are `[EMPIRICAL]` in the pack's sense - the structure is from the sources, the per-body values are a
    documented interpretation, exactly like the lens tables. Speeds are stored as time constants rather than EV/s so
    the chase is frame-rate independent: 0.25 s is roughly 4 EV/s for a large step, and 1.25 s is roughly 0.8 EV/s,
    which is a cinema iris.
==============================================================================*/

#define AE_PRESET_COUNT 14

// ISO 2720: EV100 = log2(L * 100 / K). Going from a camera's K 12.5 to a meter's K 14 makes the meter read a lower
// EV for the same scene, and a lower EV means more exposure: log2(14/12.5) = +0.163 stops *brighter*. Both the table
// below and the Calibration control use the signed value for that reason.
#define AE_K_METER_OFFSET 0.1631

static const float4 AE_PRESET_A[AE_PRESET_COUNT] =
{
    float4(1.0, 12.0, 94.0, 0.35),   // Neutral      center weighted, the pack's own default
    float4(0.0, 10.0, 90.0, 1.25),   // ARRI         average, slow and damped: a cinema iris
    float4(1.0, 15.0, 94.0, 0.45),   // Canon C300   evaluative center, camera K
    float4(3.0, 75.0, 98.0, 0.35),   // Sony Venice  highlight-weighted: protect the window
    float4(1.0, 12.0, 92.0, 0.50),   // Panasonic    center weighted, measured
    float4(1.0, 10.0, 90.0, 0.55),   // RED          center weighted, metered before the ISO curve
    float4(0.0, 12.0, 95.0, 0.60),   // BMD 12K      average over the full frame
    float4(1.0, 20.0, 92.0, 0.60),   // Hasselblad   classic center, long window
    float4(1.0, 12.0, 93.0, 0.40),   // Fuji X-H2S   center weighted, brisk
    float4(0.0, 15.0, 90.0, 0.50),   // Sigma Foveon average, no highlight protection of note
    float4(0.0, 10.0, 88.0, 0.70),   // Bolex D16    average, wide and unhurried
    float4(1.0,  8.0, 85.0, 0.30),   // Sony VX1000  center, fast, and it blows highlights anyway
    float4(1.0, 14.0, 96.0, 0.25),   // Pixel 9      center, hard highlight protection, quick: a phone sets and forgets
    float4(3.0, 70.0, 97.0, 0.40)    // Sony FX3     highlight-weighted like the Venice, but a run-and-gun chase
};

static const float4 AE_PRESET_B[AE_PRESET_COUNT] =
{
    float4(0.33, 3.0,  0.0,               0.0),   // Neutral
    float4(1.25, 2.0,  AE_K_METER_OFFSET, 0.0),   // ARRI: cinema meter K
    float4(0.33, 3.0,  0.0,               0.0),   // Canon C300: camera K
    float4(0.30, 3.0,  AE_K_METER_OFFSET, 0.0),   // Sony Venice: cinema meter K
    float4(0.40, 2.5,  0.0,               0.0),   // Panasonic
    float4(0.45, 3.0,  0.0,               0.0),   // RED
    float4(0.40, 4.0,  0.0,               0.0),   // BMD 12K
    float4(0.60, 2.5,  0.0,               0.0),   // Hasselblad
    float4(0.30, 3.0,  0.0,               0.0),   // Fuji X-H2S
    float4(0.45, 3.0,  0.0,               0.0),   // Sigma Foveon
    float4(0.50, 3.5,  0.0,               0.0),   // Bolex D16
    float4(0.25, 4.0,  AE_K_METER_OFFSET, 0.0),   // Sony VX1000: a meter's K, consumer tolerance
    float4(0.22, 3.5,  0.0,               0.0),   // Google Pixel 9: camera K, and it recovers fast
    float4(0.35, 3.0,  AE_K_METER_OFFSET, 0.0)    // Sony FX3: cinema meter K
};

// where the metered statistic should sit: 18% gray is log2(0.18) in *linear* light, and the meter decodes to linear
// before it measures, so this is the right anchor for both an SDR and an HDR buffer
#define AE_ANCHOR_EV ( -2.4739312 )

// A step larger than this is a cut, not a pan, so it snaps instead of ramping. It has to be well above what a
// pan can do: swinging a window into frame moves the metered mean by a stop or two in one frame, and a 1.5 EV
// threshold turned every such pan into a visible jump. At 3 the pops are gone and a cutscene cut still snaps;
// the price is that a genuine cut below 3 EV ramps over roughly a second, which is the gentler failure.
#define AE_CUT_EV 3.0

// Two thresholds, because one leaves a standing error: waking at 0.06 and settling to 0.015 means it only moves when
// it is a visible distance out, then glides all the way onto the target before locking. Which of the two applies is
// one bit in the state texture.
#define AE_WAKE_EV   0.06
#define AE_SETTLE_EV 0.015

struct AeParams
{
    int   mode;
    float lowTrim;
    float highTrim;
    float tauUp;
    float tauDown;
    float evLimit;
    float bias;
};

AeParams ResolveAe()
{
    AeParams p;

    p.mode     = AeMode;
    p.lowTrim  = AeLowPercent;
    p.highTrim = AeHighPercent;
    p.evLimit  = AeEVLimit;
    p.bias     = (AeCalibration == 1) ? AE_K_METER_OFFSET : 0.0;

    // The Adaptation slider maps to a time constant the way a camera's ladder does: slow enough to see, fast
    // enough to be useful. Darkening is quicker than brightening, which is how an eye behaves and how the engines
    // ship it (Unreal's SpeedUp 3.0 against SpeedDown 1.0 is a factor of three the other way round; here it is 0.7).
    p.tauUp   = lerp(1.60, 0.04, saturate(AeAdaptation));
    p.tauDown = p.tauUp * 0.70;

    // The sensor's body choice, a frame late. The accessor returns -1 for both "Manual" and "the sensor has not run
    // yet", so neither needs its own flag: either way the preset below decides.
    int i = -1;

    if (AeFollowBody)
    {
        // The sensor publishes its body row (-1 for no body), and the table below is one row per body, so the two
        // are the same number. Its -1 is exact, so do not round: ftoi truncates (int)(-1.0 + 0.5) to 0 = Neutral.
        int body = (int)HC_SensorBodyIndex();
        i = (body < 0) ? -1 : min(body, AE_PRESET_COUNT - 1);
    }

    if (i < 0)
        i = (AePreset <= 0) ? -1 : min(AePreset - 1, AE_PRESET_COUNT - 1);

    if (i >= 0)
    {
        float4 a = AE_PRESET_A[i];
        float4 b = AE_PRESET_B[i];

        p.mode     = (int)a.x;
        p.lowTrim  = a.y;
        p.highTrim = a.z;
        p.tauUp    = a.w;
        p.tauDown  = b.x;
        p.evLimit  = b.y;
        p.bias     = b.z;
    }

    // Highlight weighting is a percentile policy, not a sampling pattern, so the mode alone has to move the
    // window. Without this, picking it in Manual mode returns taps identical to Average and the control does
    // nothing. The preset rows carry their own windows, so this only runs when the table did not answer: a body
    // that asked for 98% (Sony Venice protects the window) must not be pushed to 99.5 by a Manual fallback.
    if (i < 0 && p.mode == 3)
    {
        p.lowTrim  = max(p.lowTrim,  65.0);
        p.highTrim = max(p.highTrim, 99.5);
    }

    return p;
}

/*==============================================================================
    Metering

    A strided grid of taps, fixed at 128x72 whatever the resolution, so the statistic does not drift with the size of
    the framebuffer and a 4K frame costs the same as a 1080p one. Each tap is weighted by the metering pattern; a tap
    below full weight is *included stochastically* against a fixed hash, which is what lets a uint histogram carry a
    fractional spatial weight without float counters.

    The histogram is 256 bins over -12..+4 EV, so about a sixteenth of a stop per bin. That is finer than Unity's
    128 bins over the same range, and the reason is that this pack's frames can come from an HDR swapchain.
==============================================================================*/

#define AE_GROUP 8

groupshared uint g_aeBins[AE_BINS];   // luminance, the metered statistic
groupshared uint g_aeCbins[AE_BINS];  // peak channel, the headroom
groupshared uint g_aeSamples;
groupshared uint g_aeWhite;
// The metering pattern, resolved once for the whole group. Calling ResolveAe() per thread meant 9,216 copies
// of a texture fetch and a dynamic table lookup for one integer that is the same in every lane.
groupshared int  g_aeMode;

// The backbuffer is sRGB-encoded on SDR, so luminance has to be measured in linear light or the meter is reading a
// gamma curve and aiming at the wrong gray. The transfer is HCColor_BufferToLinear, the pack's one copy of it.
// What the back buffer actually holds. ReShade reports it: 0 unknown, 1 sRGB-encoded, 2 scRGB (already linear),
// 3 HDR10 (ST.2084 PQ code values in Rec.2020), 4 HLG. Treating everything above 1 as linear is only right for
// scRGB: on HDR10 it multiplies PQ code values directly, which bends the transfer curve, shifts hue and measures
// highlights with the wrong weights.
// The encoding class comes from HC_Color.fxh rather than a local copy: one definition for the pack, so a branch here
// cannot miss a buffer space the header knows about.

// Where the frame's own highlights run out, in the meter's units, and what counts as already clipped: 1.0 on an sRGB
// frame; 10 on PQ, whose units are 100 nits, so a 1000-nit display; 1/HC_HLG_WHITE (3.7741) on HLG, whose signal 1.0
// is 3.77x diffuse white; 4 on a linear buffer, where a display stops. One definition, so the clip level agrees.
#define AE_PEAK (HC_BUFFER_PQ ? 10.0 : (HC_BUFFER_ENCODED ? 1.0 : (HC_BUFFER_HLG ? (1.0 / HC_HLG_WHITE) : 4.0)))
#define AE_CLIP_LEVEL (AE_PEAK * 0.98)

// Dither amplitude, in codes, at full strength, before the code-space stretch below widens it. Deband.fx's quarter of
// a code either side is invisible at 0 EV, but it cannot hide a step that a large lift has stretched.
#define AE_DITHER_CODES 1.0

// How far the dither may widen, and how fast. A lift multiplies the size of the staircase it is hiding, and how much
// is a property of the transfer curve rather than a guess: an sRGB code is `linear ^ (1/2.4)`, so one 8-bit step
// lifted by G stops *is* G ^ (1/2.4) steps - measured at 1.33 codes for one stop and 1.78 for two - while a linear
// buffer has no curve at all and scales by G. Past a couple of codes the dither stops reading as a transition and
// starts reading as grain, which is a taste limit; AeShadowDither takes it the rest of the way down to off.
#define AE_DITHER_MAX_CODES 2.0

#if HC_BUFFER_PQ || HC_BUFFER_HLG
    // Both sit near G^0.5: HLG's OETF is sqrt below signal 0.5 (where lifts band), PQ is near-uniform in code.
    #define AE_DITHER_STRETCH_POW 0.5
#elif HC_BUFFER_ENCODED
    #define AE_DITHER_STRETCH_POW (1.0 / 2.4)
#else
    #define AE_DITHER_STRETCH_POW 1.0
#endif

// HDR10 code values are PQ normalized to 10,000 nits. The meter works in linear light where 1.0 is SDR white, so
// the decode target is this many nits; the value and the reasoning live in HC_Color.fxh with the transfer itself.
// Get this wrong and the meter aims one or two stops off on an HDR display.
float3 AeDecode(float3 c)
{
    return HCColor_BufferToLinear(c);
}

float3 AeEncode(float3 c)
{
    return HCColor_LinearToBuffer(c);
}

// Luminance weights for the space the light is in. Rec.2020 for HDR10 and HLG, Rec.709 everywhere else - weighting
// a wide gamut with narrow-gamut weights is a hue-dependent error in the very number the meter aims.
float3 AeLuma()
{
#if HC_BUFFER_PQ || HC_BUFFER_HLG
    return float3(0.2627, 0.6780, 0.0593);
#else
    return float3(0.2126, 0.7152, 0.0722);
#endif
}

// A metering pattern is a circle on the screen, and uv is not one: one unit of x is the frame's width and one of y
// its height, so (uv - 0.5) * 2 made every pattern an oval 1.78:1 wide on a widescreen display - and a different
// oval on every other aspect, so the same scene metered differently at 16:9 and at 21:9. Scaling x by the aspect
// puts the pattern in screen terms, where a spot is a disc and equal angles are equal.
#define AE_SPOT_AREA 0.06

float AeTapWeight(float2 uv, int mode)
{
    const float aspect = ReShade::AspectRatio;
    float2 c = (uv - 0.5) * float2(aspect, 1.0) * 2.0;
    float  r = length(c);                       // 0 center, 1 half a frame height out, 1.78 mid-left at 16:9

    if (mode == 0) return 1.0;                  // Average: every tap counts
    if (mode == 1) return saturate(1.35 - r * 0.95);   // Center weighted: full at center, nothing past ~1.4

    // Spot: a disc holding AE_SPOT_AREA of the frame. For a circle of radius r in this space the share of the
    // frame is pi * (r/2)^2 / aspect, so the radius that holds it moves with the aspect instead of the area
    // moving with it. 0.368 at 16:9, which is where the old oval's vertical extent already was.
    if (mode == 2) return (r < sqrt(AE_SPOT_AREA * 4.0 * aspect / 3.14159265)) ? 1.0 : 0.0;
    return 1.0;                                 // Highlight weighted: same taps, high percentile (see ResolveAe)
}

[shader("compute")]
void AeMeter_CS(uint3 dtid : SV_DispatchThreadID, uint3 gtid : SV_GroupThreadID)
{
    uint lane   = gtid.y * AE_GROUP + gtid.x;
    uint stride = AE_GROUP * AE_GROUP;

    for (uint i = lane; i < AE_BINS; i += stride)
    {
        g_aeBins[i]  = 0u;
        g_aeCbins[i] = 0u;
    }

    if (lane == 0)
    {
        g_aeSamples = 0u;
        g_aeWhite   = 0u;
        g_aeMode    = ResolveAe().mode;
    }

    barrier();

    if (dtid.x < AE_MEAS_W && dtid.y < AE_MEAS_H)
    {
        int mode = g_aeMode;

        float2 uv  = (float2(dtid.xy) + 0.5) / float2(AE_MEAS_W, AE_MEAS_H);
        float3 lin = AeDecode(tex2Dlod(ReShade::BackBuffer, float4(uv, 0.0, 0.0)).rgb);
        float  l   = max(dot(lin, AeLuma()), 1e-6);

        // The pattern's weight in 1/256ths, as an integer count rather than a stochastic accept/reject: counting
        // costs one atomic more per tap and no sampling noise, and a uniform scale cancels out of every percentile
        // and ratio below. 9,216 taps at 256 each is 2,359,296, inside the 32-bit counter and inside float's
        // exact-integer range.
        uint uw = (uint)(AeTapWeight(uv, mode) * 256.0 + 0.5);

        if (uw > 0u)
        {
            float ev  = log2(l);
            float t   = saturate((ev - AE_EV_MIN) * (1.0 / (AE_EV_MAX - AE_EV_MIN)));
            uint  bin = (uint)(t * (float)(AE_BINS - 1) + 0.5);

            // A second histogram over the peak channel, because a saturated color defeats a luminance one: a red
            // neon at (0.85, 0.05, 0.05) is -2.5 EV of luminance while its red photosite is already at the ceiling,
            // so the headroom the cap below found was two stops of room that did not exist. Its top is what
            // decides how much gain the frame can take.
            float ch  = max(lin.r, max(lin.g, lin.b));
            float tc  = saturate((log2(max(ch, 1e-6)) - AE_EV_MIN) * (1.0 / (AE_EV_MAX - AE_EV_MIN)));
            uint  binc = (uint)(tc * (float)(AE_BINS - 1) + 0.5);

            atomicAdd(g_aeBins[bin],   uw);
            atomicAdd(g_aeCbins[binc], uw);
            atomicAdd(g_aeSamples,     uw);

            // Per channel, not luminance: saturated red neon clips at 1.0 with a luminance of about 0.21, and a
            // luminance-only test never notices it. Real RGB histograms count clipped channels. The level is the
            // buffer's own peak: a fixed 0.98 counted every PQ value over 98 nits as clipped, which is paper white.
            if (ch >= AE_CLIP_LEVEL)
                atomicAdd(g_aeWhite, uw);
        }
    }

    barrier();

    for (uint b = lane; b < AE_BINS; b += stride)
    {
        if (g_aeBins[b] != 0u)
            atomicAdd(stAeHist, int2((int)b, 0), g_aeBins[b]);
        if (g_aeCbins[b] != 0u)
            atomicAdd(stAeHist, int2(AE_BINS + (int)b, 0), g_aeCbins[b]);
    }

    if (lane == 0)
    {
        if (g_aeSamples != 0u) atomicAdd(stAeHist, int2(AE_BINS * 2,     0), g_aeSamples);
        if (g_aeWhite   != 0u) atomicAdd(stAeHist, int2(AE_BINS * 2 + 1, 0), g_aeWhite);
    }
}

/*==============================================================================
    The chase

    One thread, 256 adds. The percentile-clipped mean is a walk up the cumulative histogram: bins below the low trim
    and above the high trim are simply not accumulated, which is exactly Unreal's LowPercent and HDRP's two-sided
    exclusion. The histogram is zeroed here, at the end, so the next frame's meter has a clean slate without another
    pass.

    Then the law: a target in EV, a clamp, a deadband, and two time constants. A step larger than AE_CUT_EV is a cut
    rather than a pan, so it snaps - that is the anti-pumping guard, and it is what the engines' EV clamp exists for.
==============================================================================*/

[shader("compute")]
void AeSolve_CS(uint3 dtid : SV_DispatchThreadID)
{
    if (any(dtid.xy != 0u))
        return;

    AeParams p = ResolveAe();

    uint total = tex2Dfetch(stAeHist, int2(AE_BINS * 2,     0)).x;
    uint white = tex2Dfetch(stAeHist, int2(AE_BINS * 2 + 1, 0)).x;

    float loFrac = saturate(p.lowTrim * 0.01);
    float hiFrac = saturate(p.highTrim * 0.01);

    float binStep = (AE_EV_MAX - AE_EV_MIN) / (float)(AE_BINS - 1);
    float loCount = loFrac * (float)total;
    float hiCount = hiFrac * (float)total;

    // Where the brightest 1.5% of the frame starts, in EV, on the peak channel: how much room the frame has left
    // before something clips. That is the only percentile the target uses - the metered statistic is the trimmed
    // mean this same walk accumulates, so a luminance crossing at that tail would be a value nothing reads.
    // One walk, two results: the mean and the headroom the cap aims at.
    float p98Count = 0.985 * (float)total;
    float p98Ch    = AE_EV_MAX;   // peak channel: the headroom

    float sum = 0.0;
    float n   = 0.0;
    uint  cum = 0u;
    uint  cumC = 0u;

    for (int i = 0; i < AE_BINS; ++i)
    {
        uint  c    = tex2Dfetch(stAeHist, int2(i, 0)).x;
        uint  cc   = tex2Dfetch(stAeHist, int2(AE_BINS + i, 0)).x;
        float here = (float)cum;
        float next = here + (float)c;
        float hereC = (float)cumC;
        float nextC = hereC + (float)cc;

        // Only the part of this bin inside the trimmed window counts. Testing the bin's *start* against the threshold
        // instead would add or drop a whole bin when a large flat region straddles it - a sky or a dark interior
        // crossing the trim by one sample - and that is a visible step in the exposure.
        float take = max(0.0, min(next, hiCount) - max(here, loCount));

        if (take > 0.0)
        {
            // Bin i's center, exactly: the meter rounds to the nearest bin, so bin i *is* AE_EV_MIN + i * binStep.
            // Reading (i + 0.5) * binStep instead would aim the meter a half bin - 0.031 EV - bright, a standing bias
            // no frame shows but a meter cannot be calibrated through.
            sum += (AE_EV_MIN + (float)i * binStep) * take;
            n   += take;
        }

        // The crossing is recorded on the peak channel only: that is the headroom the cap uses, on the same
        // bin-centre convention as the mean. A luminance percentile would be computed and never read.
        if (hereC < p98Count && nextC >= p98Count)
            p98Ch = AE_EV_MIN + (float)i * binStep;

        cum  += c;
        cumC += cc;
    }

    for (int j = 0; j < AE_BINS * 2 + 2; ++j)
        tex2Dstore(stAeHist, int2(j, 0), 0u);

    float metered = (n > 0.0) ? (sum / n) : AE_ANCHOR_EV;

    float4 s0 = tex2Dfetch(sAeState, int2(0, 0));
    float4 s1 = tex2Dfetch(sAeState, int2(1, 0));

    // A non-finite value in the state survives every clamp below unchanged, and NaN fails both comparisons in the
    // chase - so it would be written back every frame for the rest of the session: a black or blown frame that only a
    // preset reload clears. The test is a range, not isnan(): ReShade compiles without IEEE strictness, so fxc assumes
    // a texture value is never NaN and folds isnan() to false (_dev/sopt/src/docs/inexact-tricks.md measured it). No
    // finite value is known to be below 1e30, so nothing can fold this, and NaN and infinity both fail it. Everything
    // in this state is a few stops or a fraction, so the bound costs nothing.
    bool  sane    = all(abs(s0) < 1e30) && all(abs(s1) < 1e30);
    bool  init    = sane && s1.x > 0.5;
    bool  hunt    = sane && s1.z > 0.5;      // still chasing, so the tighter threshold applies
    float applied = init ? clamp(s0.x, -p.evLimit, p.evLimit) : 0.0;

    // What the measurement is aimed at, and it is not one number for every pattern. Average, center and spot
    // measure the light the scene is made of, and 18 % gray is where that belongs. Highlight-weighted measures the
    // brightest part on purpose, so aiming *it* at 18 % gray takes a window or a sky covering a quarter of the frame
    // and pulls it down to middle gray: on the Venice row, whose window is 75-98 %, a frame metered at +1 EV put the
    // whole picture 3.5 stops down and into the clamp. What that pattern exists for is holding the highlights off
    // the ceiling, so the ceiling is what it aims them at - which is how Sony's and Nikon's highlight meters behave,
    // and the same expression the cap below already uses for every other pattern.
    float target = ((p.mode == 3) ? (log2(AE_PEAK) - AeHighlightHeadroom - p98Ch)
                                 : (AE_ANCHOR_EV - metered)) + p.bias;

    // Clip guard: when a lot of the frame is already white the meter is being told about light it cannot use, so the
    // target eases down instead of chasing the clipped area. Bounded at three quarters of a stop on purpose.
    float whiteFrac = (float)white / max((float)total, 1.0);
    target -= saturate((whiteFrac - 0.02) * 10.0) * 0.75;

    // The meter may only ask for as much gain as the frame's highlights can take: pushing the 98.5th percentile past
    // the buffer's peak is what turns a sky into a white slab, and no tone stage downstream brings the hue back. A
    // frame whose brightest 1.5% already sit at the peak can only be darkened, which is the honest answer.
    //
    // The headroom is what keeps a *bright but unclipped* area from being pushed onto the peak: aiming the tail at
    // exactly AE_PEAK meant the meter deliberately placed 2% of the frame at white every frame, which is the
    // "over-brightens bright areas" report. A soft shoulder in AeApply catches whatever still overshoots.
    // The cap that follows is the same statement for the patterns that aim at gray. Highlight weighting aims at the
    // ceiling already, and its anchor carries the row's calibration bias - clamping it again would eat that bias.
    if (p.mode != 3 && target > 0.0)
        target = min(target, max(0.0, log2(AE_PEAK) - AeHighlightHeadroom - p98Ch));

    // The user's compensation rides *on top of* the automatic ceiling. Inside it, a bright sky clamped the meter to
    // 0 EV and dialling +2 EV did nothing at all - a manual override the automatic answer could veto.
    target += AeCompensation;

    target = clamp(target, -p.evLimit, p.evLimit);

    // Frame-rate independent: ReShade hands us the frame's own duration, so 30 fps and 144 fps settle alike without
    // carrying a timer in the state texture.
    float dt = clamp(AeFrameTime * 0.001, 1.0 / 240.0, 0.25);

    // Frame 0 has no history to hold, so it takes the decision outright. Without this the start depended on how
    // far from zero the first measurement happened to be: a -1.6 EV scene snapped, a -1.4 EV one faded in over a
    // second and a half, and neither of those is something anybody asked for. It also gives AE Lock something to
    // freeze instead of starting from zero.
    if (!init)
    {
        applied = target;
    }
    else if (AeLock == 0)
    {
        float delta = target - applied;

        if (abs(delta) > AE_CUT_EV)
        {
            applied = target;
        }
        else if (abs(delta) > (hunt ? AE_SETTLE_EV : AE_WAKE_EV))
        {
            float tau = (delta > 0.0) ? p.tauUp : p.tauDown;
            applied += delta * (1.0 - exp(-dt / max(tau, 1e-3)));
        }
    }

    applied = clamp(applied, -p.evLimit, p.evLimit);

    // Still chasing if what is left is outside the settle threshold - which is the whole of the hysteresis: the
    // next frame only stops because this one got within 0.015, and a frame that did not keeps the tight threshold.
    hunt = abs(target - applied) > AE_SETTLE_EV;

    tex2Dstore(stAeStateNext, int2(0, 0), float4(applied, target, metered, whiteFrac));
    tex2Dstore(stAeStateNext, int2(1, 0), float4(1.0, p.evLimit, hunt ? 1.0 : 0.0, 0.0));
}

// Its own pass for the reason above: the solve reads the state it is about to replace.
[shader("compute")]
void AeCommit_CS(uint3 dtid : SV_DispatchThreadID)
{
    if (dtid.x >= 2u || dtid.y != 0u)
        return;

    tex2Dstore(stAeState, int2((int)dtid.x, 0), tex2Dfetch(sAeStateNext, int2((int)dtid.x, 0)));
}

/*==============================================================================
    Scene tap

    Writes the 256x144 scene-referred tap HC_Scopes reads: the ungraded backbuffer decoded to linear light and
    multiplied by this frame's solved exposure, before the shoulder and shadow chroma. Runs before AeApply so the
    backbuffer it reads has not been graded yet. The stamp is the masked frame count, so a reader can reject a stale
    tap when this effect is disabled or ordered after the reader.
==============================================================================*/

[shader("compute")]
void AeSceneTap_CS(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x >= 256u || tid.y >= 144u)
        return;

    // Tap texel centre mapped to a full-resolution backbuffer pixel.
    float2 uv  = (float2(tid.xy) + 0.5) / float2(256.0, 144.0);
    int2   src = clamp(int2(uv * float2(BUFFER_WIDTH, BUFFER_HEIGHT)),
                       int2(0, 0), int2(BUFFER_WIDTH - 1, BUFFER_HEIGHT - 1));

    float4 s0  = tex2Dfetch(sAeStateNext, int2(0, 0));
    float3 lin = AeDecode(tex2Dfetch(ReShade::BackBuffer, src).rgb) * exp2(s0.x);

    tex2Dstore(stHC_SceneTap, int2((int)tid.x, (int)tid.y), float4(lin, 1.0));

    if (tid.x == 0u && tid.y == 0u)
        tex2Dstore(stHC_SceneTapStamp, int2(0, 0), float4((float)(HC_FRAMECOUNT & HC_CAM_STAMP_MASK), 0.0, 0.0, 0.0));
}


/*==============================================================================
    Apply
==============================================================================*/

float3 AeMeterBar(float2 uv, float4 s0)
{
    // The solve publishes the limit it used in texel 1, so the bar is a texel fetch rather than a resolve that
    // returns the same answer for every pixel of the strip.
    float span = max(tex2Dfetch(sAeStateNext, int2(1, 0)).y, 1.0);
    float x    = (uv.x - 0.5) * 2.0;
    float3 col = float3(0.02, 0.02, 0.02);

    // applied EV as a bar growing from the center: green brighter, orange darker
    if (abs(x) < abs(s0.x) / span)
        col = (s0.x >= 0.0) ? float3(0.2, 0.8, 0.3) : float3(0.9, 0.5, 0.2);

    // The target, so the tick and the bar meet once the chase has converged.
    float mx = clamp(s0.y / span, -1.0, 1.0);
    if (abs(x - mx) < 0.012)
        col = float3(1.0, 1.0, 1.0);

    return col;
}

// Soft shoulder on the *light the meter added*, not on the value. Compressing the value would touch highlight detail
// the meter never moved and would not be continuous at zero gain; here out = c + d, so a frame metered at 0 EV is
// bit-identical to no shoulder at all. `room` is the headroom the source pixel still has, so the rolloff can never
// lift a pixel past AE_PEAK and never darkens one below where it started.
float3 AeShoulder(float3 c, float3 d, float amount)
{
    if (amount <= 0.0)
        return d;

    const float3 room = max(AE_PEAK - c, 1e-4);
    const float3 knee = room * lerp(1.0, 0.55, saturate(amount));
    const float3 over = max(d - knee, 0.0) / max(room - knee, 1e-4);

    return min(d, knee) + (room - knee) * (over / (1.0 + over));
}

// Triangular-PDF dither, in codes. Two independent fields of the mask subtracted give a triangular distribution on
// [-1, 1], and that shape is the point: uniform noise of one code leaves the quantisation error's *variance* modulated
// by the signal - the residual texture you see in a smooth gradient - while a triangular PDF decorrelates the first two
// moments and leaves the error flat. One fetch, because R and G share a texel, and no frame term: a photo tool has to
// return the same frame for the same input, so the pattern is fixed in screen space.
float AeTriDither(float2 p)
{
    const float2 n = tex2Dlod(sBlueNoise, float4(p * (1.0 / 512.0), 0.0, 0.0)).rg;
    return n.x - n.y;
}

// Chroma is what amplification hurts first: channel noise that was invisible at one code is a colored blotch at
// eight, and a body matrix's negative lobes turn it into opposing hues. Rolling shadow chroma toward neutral hides
// both, and deep shadow is near-neutral on a real sensor anyway.
//
// Toward *luminance*, not toward a 0.25R + 0.5G + 0.25B luma. Desaturating is supposed to take the color out and
// leave the light: that Y moves a deep blue (0, 0, 1) by 3.5x and a deep green by 0.7x, so the shadows change
// brightness as they go gray, which is the one thing a chroma roll must not do. lerp toward dot(lit, AeLuma())
// keeps the luma exactly, is a quarter of the instructions, and takes the wide-gamut weights under PQ with it.
float3 AeShadowChroma(float3 lit, float3 base, float ev)
{
    const float lift   = saturate(max(ev, 0.0) * 0.5);
    const float lum    = dot(base, AeLuma());
    const float dark   = 1.0 - saturate(lum / max(AE_PEAK * 0.02, 1e-6));
    const float amount = AeShadowNeutral * lift * dark;

    if (amount <= 0.0)
        return lit;

    return lerp(lit, dot(lit, AeLuma()).xxx, amount);
}

// The lift multiplies in linear light, and near black an 8-bit code is a tiny linear quantity, so every source step is
// stretched by the gain and the texture's staircase is drawn as a contour. A neighborhood mean cannot fix that: a
// sixteen-pixel average on a display-referred frame is a smear, and a flatness test passes either side of a real edge,
// so the picture comes back with a doubled copy of itself. Debanding wants a band-width kernel and a far stricter
// detector than anything worth paying for in this pass. What is left is the part that cannot ghost - per-pixel dither
// applied after the encode, which breaks the contour with noise instead of moving light around.
float4 AeApply_PS(float4 vpos : SV_Position, float2 uv : TEXCOORD0) : SV_Target
{
    // The freshly solved state, not the committed one: this frame should show this frame's decision.
    float4 s0 = tex2Dfetch(sAeStateNext, int2(0, 0));

    if (AeShowMeter != 0 && uv.y > 0.93)
        return float4(AeMeterBar(uv, s0), 1.0);

    // Only a frame the meter is brightening can band: at 0 EV, or darkening, this is byte-identical to the ungraded frame.
    const float lift = saturate(max(s0.x, 0.0));

    const float3 c = tex2D(ReShade::BackBuffer, uv).rgb;

    // A frame the meter is not moving is the frame it was handed. The decode and the encode are exact inverses, so
    // the round trip is six transfer evaluations and a blue-noise fetch to arrive at the same bits, and everything
    // below is already inert at zero - the shoulder returns its own delta, the chroma roll its own color, the
    // dither zero codes. The early return takes that cost out and changes nothing.
    if (abs(s0.x) < 1e-5)
        return float4(c, 1.0);

    // The gain is a light quantity, so it is applied in linear light: an sRGB-encoded multiply would be a power curve,
    // not an exposure. No saturate - an HDR buffer legitimately exceeds 1.0 and the swapchain does its own clamping.
    float3 base = AeDecode(c);
    float3 gain = exp2(s0.x);

    // The shoulder compresses only the added light, so at 0 EV the frame is bit-identical to the ungraded one.
    float3 lit = base + AeShoulder(base, base * (gain - 1.0), AeRolloff);

    lit = AeShadowChroma(lit, base, s0.x);

    // Dither in display codes, after the encode, at a fraction of one code: it moves no light and samples no
    // neighbours, so it cannot smear anything.
    float3 outc = AeEncode(lit);

    // The width follows the *code-space* stretch, not the exposure. An 8-bit step in the game's own back buffer is
    // the contour this exists to hide, and a lift multiplies that step's size: one stop turns a one-code staircase
    // into a 1.33-code one, two stops into 1.78 - the transfer curve's own exponent, not the exposure. `lift` still
    // gates the whole thing to zero, so a frame the meter is not brightening stays byte-identical to the ungraded
    // one, and AeShadowDither scales it from off to all of it.
    const float stretch = min(exp2(max(s0.x, 0.0) * AE_DITHER_STRETCH_POW), AE_DITHER_MAX_CODES);
    const float codes   = AeShadowDither * lift * stretch * AE_DITHER_CODES;

    outc += AeTriDither(vpos.xy) * (codes / ((float)((1 << BUFFER_COLOR_BIT_DEPTH) - 1)));

    // Same rule as the grade: on scRGB the frame is allowed above 1.0, so only the bounded buffers get saturated.
#if BUFFER_COLOR_SPACE == 2
    return float4(outc, 1.0);
#else
    return float4(saturate(outc), 1.0);
#endif
}

technique HC_AutoExposure <
    ui_label = "HC Auto Exposure";
    ui_tooltip = "Meters the finished frame and brightens or darkens it to keep the scene readable. It cannot recover highlights the game already clipped.\n\nLeave the other Exposure controls at zero while this runs.";
>
{
    pass AeMeter { ComputeShader = AeMeter_CS<8, 8, 1>; DispatchSizeX = (AE_MEAS_W + 7) / 8; DispatchSizeY = (AE_MEAS_H + 7) / 8; DispatchSizeZ = 1; }
    pass AeSolve { ComputeShader = AeSolve_CS<1, 1, 1>; DispatchSizeX = 1; DispatchSizeY = 1; DispatchSizeZ = 1; }
    pass AeCommit { ComputeShader = AeCommit_CS<2, 1, 1>; DispatchSizeX = 1; DispatchSizeY = 1; DispatchSizeZ = 1; }
    pass AeSceneTap { ComputeShader = AeSceneTap_CS<16, 16, 1>; DispatchSizeX = 16; DispatchSizeY = 9; DispatchSizeZ = 1; }
    pass AeApply { VertexShader = PostProcessVS; PixelShader = AeApply_PS; }
}
