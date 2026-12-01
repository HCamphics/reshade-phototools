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
      lifts a shadow). Four octaves with weights that fall steeply is that shape; four octaves with
      weights that barely fall at all is a uniform fog with no glow, which is what this file used to do
      and why the filters looked alike.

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
        Scatter0     half     ND transmission per tap, then a 2x2 box - the exact average
        Scatter1     quarter  downsample, 2x2 box, so a flat field is unchanged
        Scatter2     eighth   the same, again
        Scatter3     1/16     the same, again
        FilterMix    full     the ND itself when nothing scatters, else core/tail recombine

    The neutral density used to get a full-resolution pass of its own. It does not need one: the only
    consumer of the filtered frame is the octave chain and the recombine, and both can evaluate the
    glass inline. That is one full-resolution RGBA16F target - 16 MB at 1080p - plus one dispatch and a
    write and a read of it every frame, for nothing. It also leaves a single code path for "what the sensor
    sees through the glass", which is worth more than the bandwidth.

    Place this first in the optical stack - before the depth of field, the distortion and the vignette.
    Front-filter scatter enters the lens, so its halos are meant to be warped by the distortion and
    darkened at the edges afterwards. In ReShade that is a matter of order, not optics.

    Four octaves, not the five a bloom would use, and the reason is physical: a real diffusion halo is
    a few pixels to a few tens, not a quarter of a frame. Quarter-frame scatter is halation, and this
    pack already has that.

==============================================================================*/

#include "ReShade.fxh"
#include "ReShadeUI.fxh"
#include "HC_Color.fxh"
#include "HC_Lens.fxh"

#define SCR_DIV0 2
#define SCR_DIV1 4
#define SCR_DIV2 8
#define SCR_DIV3 16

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

    Two pieces of glass, so two categories, and the density is the filter's own marking: a photographer
    owns an ND 1.8, not an "ND strength 60". The grade of a diffusion filter is the same kind of fact.
==============================================================================*/

uniform int DiffMode <
    ui_type = "combo";
    ui_items = "Off\0Pro-Mist\0Black Pro-Mist\0Glimmerglass\0Black Diffusion FX\0";
    ui_category = "Diffusion";
    ui_label = "Mode";
    ui_tooltip = "Pro-Mist scatters everywhere and lifts the shadows; Black Pro-Mist has the same particles plus black specks that eat the far scatter, so the halo arrives and the blacks stay; Glimmerglass is finer and subtler at the same number; Black Diffusion FX is texture first, halo last.\n\nNamed after Tiffen's glass, which is what they model. Not affiliated.";
> = 1;

uniform int DiffGrade <
    ui_type = "combo";
    ui_items = "1/8\01/4\01/2\01\02\0";
    ui_category = "Diffusion";
    ui_label = "Grade";
    ui_tooltip = "How much scattering glass is in the filter, as the marking on the ring reads it. 1/8 is a whisper of softening; 2 is a dream sequence.";
> = 1;

uniform int NdPreset <
    ui_type = "combo";
    ui_items = "IRND (coated)\0Classic resin\0Budget uncoated\0";
    ui_category = "Neutral Density";
    ui_label = "Preset";
    ui_tooltip = "The filter you own. Coated IRND stays neutral to 10 stops and cuts near-infrared; resin warms as density rises; uncoated glass cuts green hardest and goes magenta.";
> = 0;

uniform float NdStops <
    ui_type = "drag"; ui_min = 0.0; ui_max = 10.0; ui_step = 0.1;
    ui_category = "Neutral Density";
    ui_label = "Density";
    ui_tooltip = "In stops: 3 is an ND 8 and 10 is an ND 1000. Zero is clear glass - no attenuation, no IR leak and no cross pattern - and then this half of the effect costs nothing.";
> = 0.0;

uniform int NdCompensate <
    ui_type = "combo";
    ui_items = "Off\0On\0";
    ui_category = "Neutral Density";
    ui_label = "Compensate";
    ui_tooltip = "On lifts the frame back by the filter's density and leaves only its color cast, which is what happens when you lengthen the shutter to suit the filter. Off is the real darkness.";
> = 0;

uniform float VndIntensity <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Neutral Density";
    ui_label = "Cross Intensity";
    ui_tooltip = "How hard a variable ND darkens the corners into an X at high density. Real crossed polarizers do this on anything wider than about 35 mm.";
> = 0.35;

uniform float VndRotation <
    ui_type = "drag"; ui_min = 0.0; ui_max = 90.0; ui_step = 1.0;
    ui_category = "Neutral Density";
    ui_label = "Cross Rotation";
    ui_tooltip = "Angle of the dark lobes in degrees. 45 puts the X on the diagonals; 0 and 90 put the bands across the frame instead.";
> = 45.0;


uniform float IrStart <
    ui_type = "drag"; ui_min = 0.0; ui_max = 10.0; ui_step = 0.1;
    ui_category = "Filter - Advanced";
    ui_category_closed = true;
    ui_label = "IR Start";
    ui_tooltip = "Density in stops where near-infrared starts to leak through glass without an IR-cut coating. Lower it if your filter goes red early.";
> = 5.0;

uniform float CrossStart <
    ui_type = "drag"; ui_min = 0.0; ui_max = 10.0; ui_step = 0.1;
    ui_category = "Filter - Advanced";
    ui_category_closed = true;
    ui_label = "Cross Start";
    ui_tooltip = "Density in stops where a variable ND begins to show its X. The pattern ramps in over the next two stops.";
> = 5.0;

uniform int DebugView <
    ui_type = "combo";
    ui_items = "Final\0Scatter\0Difference\0ND Cast\0Cross Pattern\0";
    ui_category = "Debug";
    ui_category_closed = true;
    ui_label = "View";
    ui_tooltip = "Scatter is the light the filter spread - the frame as the recombine sees it. Difference is that minus the original, amplified four times around mid-gray, so the halos stand out from a picture that has not moved. ND Cast shows the filter's color next to its green channel, Cross Pattern shows the variable ND darkening alone.\n\nScatter and Difference are how the modes differ: the same halo over a different veil.";
> = 0;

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

/*==============================================================================
    Tables

    ND presets: the absorption coefficient per channel, normalized so green is exactly 1, and a flag
    for whether the glass has an IR-cut coating. The three rows are the three filters the research
    turned up, and they are illustrative rather than measured - a real spectral curve is four hundred
    numbers, not three, and every manufacturer's differs.

    Scatter weights: one weight per octave, and they are the *shape* of the scattering function rather
    than its strength. They fall by about half per octave, which is a narrow peak with a long tail; a
    flat set of weights is a box of uniform fog. Normalized at use, so a flat field comes out of the
    chain unchanged whatever they are set to, and the only thing the weights change is where the light
    went.

    Traits: one row per mode, and the reasoning is in the comment above that table. The grade scale is
    the one number there that is not physics but labelling - the numbers on real filter rings are *not*
    comparable between families, and the research is explicit that a DP who runs Black Pro-Mist at 1/8
    wants Glimmerglass at 1/4 to match.
==============================================================================*/

#define ND_PRESETS  3
#define DIFF_MODES  4
#define DIFF_GRADES 5

static const float4 ND_PRESET[ND_PRESETS] =
{
    float4(0.996, 1.000, 1.002, 1.0),   // IRND: neutral to 10 stops, IR cut
    float4(0.985, 1.000, 1.022, 0.0),   // resin: warms and greens with density, IR leaks
    float4(1.012, 1.000, 1.020, 0.0)    // uncoated: green cut hardest, so it goes magenta, IR leaks
};

static const float4 DIFF_WEIGHT[DIFF_MODES] =
{
    float4(1.00, 0.55, 0.34, 0.22),     // Pro-Mist: a tight core, a halo ring, and the fog beyond it
    float4(1.00, 0.55, 0.34, 0.22),     // Black Pro-Mist: the same glass, and the specks eat the far octaves
    float4(1.00, 0.60, 0.10, 0.03),     // Glimmerglass: finer particles, so less reaches the tail at all
    float4(1.00, 0.90, 0.14, 0.03)      // Black Diffusion FX: texture first, the halo nearly gone
};

// (absorption at 1/8, absorption at 1/16, grade scale, spare). Absorption rises with distance: light that
// scattered furthest went through the most resin, so it met the most specks. That is why Black Pro-Mist keeps a
// halo ring and loses only the fog, while Black Diffusion FX - the subtlest of the four - keeps almost nothing.
static const float4 DIFF_TRAIT[DIFF_MODES] =
{
    float4(0.00, 0.00, 1.00, 0.0),      // Pro-Mist: clear glass, nothing absorbs, full grade
    float4(0.25, 0.95, 1.00, 0.0),      // Black Pro-Mist: the ring survives, the fog does not
    float4(0.00, 0.00, 0.60, 0.0),      // Glimmerglass: absorbs nothing, but a gentler grade
    float4(0.85, 0.99, 0.85, 0.0)       // Black Diffusion FX: all but the softening is gone
};

// 1/8, 1/4, 1/2, 1, 2 - as a fraction of the frame replaced by the scattered field. At 1/4 about 5% of
// the light leaves its own pixel (the fine octaves carry half the weights), which is the order of
// magnitude a real diffusion filter scatters. There is no Off row: DiffMode owns Off, so the combo index
// *is* the array index. The table used to carry a leading zero for an Off that lived somewhere else,
// which made 1/8 the off switch and put 2 out of reach - the exact shape of an off-by-one, hidden behind
// a padded float4.
static const float DIFF_GRADE[DIFF_GRADES] =
{
    0.040, 0.080, 0.140, 0.240, 0.400
};

/*==============================================================================
    Helpers
==============================================================================*/

static const float3 LUMA = float3(0.2126, 0.7152, 0.0722);

// What the back buffer holds, per ReShade: 0 unknown, 1 sRGB-encoded, 2 scRGB (linear), 3 HDR10 (ST.2084 code
// values in Rec.2020). Beer-Lambert attenuation and the luma gate below are linear-light operations, so a PQ
// buffer has to be decoded first - treating every space above 1 as linear applied them to code values.
#define SCR_ENCODED (BUFFER_COLOR_SPACE == 0 || BUFFER_COLOR_SPACE == 1)
#define SCR_PQ      (BUFFER_COLOR_SPACE == 3)

// PQ is normalized to 10,000 nits; the filter works in linear light where 1.0 is SDR white.
#define SCR_PQ_WHITE_NITS 100.0

float3 ScatterToLinear(float3 c)
{
#if SCR_PQ
    float3 lin;
    lin.r = HCColor_PQDecode(c.r);
    lin.g = HCColor_PQDecode(c.g);
    lin.b = HCColor_PQDecode(c.b);
    return lin * SCR_PQ_WHITE_NITS;
#elif SCR_ENCODED
    return HCColor_SRGBToLinear(max(c, 0.0));
#else
    return max(c, 0.0);
#endif
}

float3 ScatterToDisplay(float3 c)
{
#if SCR_PQ
    float3 n;
    n.r = HCColor_PQEncode(c.r / SCR_PQ_WHITE_NITS);
    n.g = HCColor_PQEncode(c.g / SCR_PQ_WHITE_NITS);
    n.b = HCColor_PQEncode(c.b / SCR_PQ_WHITE_NITS);
    return n;
#elif SCR_ENCODED
    return HCColor_LinearToSRGB(max(c, 0.0));
#else
    return max(c, 0.0);
#endif
}

// The grade, as one number: the table's blend fraction times the mode's own scale, because the numbers on real
// filter rings are not comparable between families - Glimmerglass at 1/4 is worth less than Pro-Mist at 1/4.
float ScatterAmount()
{
    return DIFF_GRADE[clamp(DiffGrade, 0, DIFF_GRADES - 1)] * DIFF_TRAIT[clamp(DiffMode - 1, 0, DIFF_MODES - 1)].z;
}

// Whether the chain has any work to do at all. Every pass asks, so a frame with both filters at zero costs five
// dispatch launches and a bounds check, and no bandwidth - which is what lets the tooltip say "costs nothing"
// without it being a small lie.
// The two debug views that read the octaves ask for them even with the mode Off, which is the point of a debug
// view: it has to show what the filter would do.
bool ScatterActive()
{
    return (DiffMode != 0 && ScatterAmount() > 0.0) || DebugView == 2 || DebugView == 3;
}

bool FilterActive()
{
    return NdStops > 0.0 || DiffMode != 0 || DebugView != 0;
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

// A variable ND is two polarizers turned against each other. On axis that is even across the frame; off
// axis the glass sees a different polarization angle, and the error depends on the azimuth relative to
// the polarizer's own axis. Hence four lobes: rotate the stack and the X rotates with it.
float CrossFactor(float2 uv, float stops)
{
    if (VndIntensity <= 0.0 || stops <= CrossStart)
        return 1.0;

    float gate = saturate((stops - CrossStart) * 0.5);
    float2 mm  = FieldMm(uv);
    float  f   = max(HCCam_FocalMm(), 1.0);
    float  r2  = dot(mm, mm);

    // sin^2 of the off-axis angle, without the arctangent: r / sqrt(r^2 + f^2).
    float sin2 = r2 / max(r2 + f * f, 1e-6);

    // cos(2 * (azimuth - rotation)) expanded into the field coordinates: cos 2a = (x^2 - y^2) / r^2 and
    // sin 2a = 2xy / r^2, with cos 2*rotation and sin 2*rotation uniform. Two trig calls per pixel become none, and
    // the centre - where atan2(0, 0) has no answer - falls out as lobe 0, so the factor is 1 there by construction.
    const float c2 = cos(2.0 * radians(VndRotation));
    const float s2 = sin(2.0 * radians(VndRotation));
    const float lobe = ((mm.x * mm.x - mm.y * mm.y) * c2 + 2.0 * mm.x * mm.y * s2) / max(r2, 1e-6);

    return saturate(1.0 - VndIntensity * gate * lobe * lobe * sin2);
}

float3 ApplyNd(float3 lin, float2 uv)
{
    if (NdStops <= 0.0)
        return lin;

    bool   irCut;
    float3 T = NdTransmittance(NdStops, irCut);

    // Compensation divides out the green channel, so the frame keeps its brightness and only the
    // difference between the channels survives - which is exactly what the eye sees when the shutter
    // has already been lengthened to suit the filter.
    float3 c = (NdCompensate != 0) ? lin * (T / max(T.g, 1e-6)) : lin * T;

    // Near-infrared is *not* attenuated by the dye, so the leak is measured on the light that arrived,
    // not on what got through. That is why a 10-stop non-IRND goes red in the shadows: the visible
    // signal is 1/1024 of itself and the IR is still nearly all there. Red-dominant, because an IR leak
    // lands mostly in the red site of the CFA.
    if (!irCut)
    {
        float leak = max(NdStops - IrStart, 0.0) * 0.02;
        c += dot(lin, LUMA) * leak * float3(1.0, 0.0, 0.45);
    }

    return c * CrossFactor(uv, NdStops);
}

// What the sensor sees through the glass at one point of the frame, in linear light. Both consumers use this:
// the octave chain at its four taps, and the recombine at the pixel itself. Attenuation happens *before* any
// averaging because Beer-Lambert is not linear - averaging first and attenuating after would darken the halos as
// if the glass had scattered the light, which is the diffusion filter's job, not the ND's.
float3 FilterTap(float2 uv)
{
    return ApplyNd(ScatterToLinear(tex2Dlod(ReShade::BackBuffer, float4(uv, 0.0, 0.0)).rgb), uv);
}

/*==============================================================================
    Passes 1 to 4 - the octave chain

    Each step is the exact 2x2 average of the step above it: four bilinear taps half a source texel out,
    which land on texel centers, so nothing is interpolated at this stage and a flat field survives the
    chain unchanged. That property is what makes the recombine an energy-conserving blur rather than a
    brightness change, and it is the reason for the box rather than a "nicer" kernel with taps that miss.

    The first step reads the back buffer through the glass, so the four taps each evaluate the neutral
    density. That is the same number of evaluations as the full-resolution pass it replaced - a quarter of
    the pixels, four taps each - and it saves writing and reading a 16 MB texture at 1080p to do it.
==============================================================================*/

// Where a child texel sits in its parent's texel grid. A child covers exactly two parent texels per axis, so its
// centre in parent-texel units is 2 * tid + 1 - the boundary between them - and BoxDown's half-texel offsets then
// land on 2 * tid + 0.5 and 2 * tid + 1.5, which are the centres. Dividing by the child size instead drifts
// whenever the parent is odd (1080 -> 135 -> 68: 68 * 2 is not 135) and double-samples rows near one edge.
float2 ChildUV(uint2 tid, float2 parentTexel)
{
    return (float2(tid) * 2.0 + 1.0) * parentTexel;
}

float3 BoxDown(sampler2D src, float2 uv, float2 texel)
{
    float2 t = texel * 0.5;

    return 0.25 * (tex2Dlod(src, float4(uv + float2(-t.x, -t.y), 0.0, 0.0)).rgb
                 + tex2Dlod(src, float4(uv + float2( t.x, -t.y), 0.0, 0.0)).rgb
                 + tex2Dlod(src, float4(uv + float2(-t.x,  t.y), 0.0, 0.0)).rgb
                 + tex2Dlod(src, float4(uv + float2( t.x,  t.y), 0.0, 0.0)).rgb);
}

[shader("compute")]
void Scatter0CS(uint3 tid : SV_DispatchThreadID)
{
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

    float2 tx = float2(1.0 / (float)SCR_W0, 1.0 / (float)SCR_H0);
    float2 uv = ChildUV(tid.xy, tx);

    tex2Dstore(stScatter1, int2(tid.xy), float4(BoxDown(sScatter0, uv, tx), 1.0));
}

[shader("compute")]
void Scatter2CS(uint3 tid : SV_DispatchThreadID)
{
    if (!ScatterActive())
        return;

    if (tid.x >= SCR_W2 || tid.y >= SCR_H2)
        return;

    float2 tx = float2(1.0 / (float)SCR_W1, 1.0 / (float)SCR_H1);
    float2 uv = ChildUV(tid.xy, tx);

    tex2Dstore(stScatter2, int2(tid.xy), float4(BoxDown(sScatter1, uv, tx), 1.0));
}

[shader("compute")]
void Scatter3CS(uint3 tid : SV_DispatchThreadID)
{
    if (!ScatterActive())
        return;

    if (tid.x >= SCR_W3 || tid.y >= SCR_H3)
        return;

    float2 tx = float2(1.0 / (float)SCR_W2, 1.0 / (float)SCR_H2);
    float2 uv = ChildUV(tid.xy, tx);

    tex2Dstore(stScatter3, int2(tid.xy), float4(BoxDown(sScatter2, uv, tx), 1.0));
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

float3 ScatterField(float2 uv)
{
    // The combo leads with Off, so the table row is one behind it. Without the - 1 every mode ran the row above
    // it, which is the exact shape of the off-by-one this table has already had once.
    float4 w = DIFF_WEIGHT[clamp(DiffMode - 1, 0, DIFF_MODES - 1)];
    float4 t = DIFF_TRAIT [clamp(DiffMode - 1, 0, DIFF_MODES - 1)];

    float kn = 1.0 - t.x;
    float kf = 1.0 - t.y;

    float3 core = w.x * tex2Dlod(sScatter0, float4(uv, 0.0, 0.0)).rgb
                + w.y * tex2Dlod(sScatter1, float4(uv, 0.0, 0.0)).rgb;
    float3 near = w.z * tex2Dlod(sScatter2, float4(uv, 0.0, 0.0)).rgb;
    float3 far  = w.w * tex2Dlod(sScatter3, float4(uv, 0.0, 0.0)).rgb;

    return (core + kn * near + kf * far) / max(w.x + w.y + kn * w.z + kf * w.w, 1e-5);
}

float4 FilterMixInner(float2 uv)
{
    // What the sensor sees through the glass, and what the diffusion turned it into. With nothing to scatter the
    // field *is* the frame, so the four fetches are skipped rather than reading targets nobody wrote.
    float3 base  = FilterTap(uv);
    float3 field = ScatterActive() ? ScatterField(uv) : base;

    if (DebugView == 2)
        return float4(ScatterToDisplay(field), 1.0);

    if (DebugView == 3)
    {
        // The scattered light on its own, four times over and centred on mid-gray: no change is gray, added light
        // is bright, removed light is dark. This is the view that tells the modes apart, because the frame they
        // were mixed into is not there to distract from the difference.
        float3 d = ScatterToDisplay(field) - ScatterToDisplay(base);
        return float4(saturate(0.5 + 4.0 * d), 1.0);
    }

    if (DebugView == 4)
    {
        // Relative to the green channel on a mid-gray card: at 10 stops the raw transmittance is 1/1024 and a
        // debug view of it is a black rectangle. The IR floor is added on the same mid-gray reference, because on
        // a resin or uncoated filter past IR Start the leaked infrared *is* the cast - a preview without it shows a
        // tidy colour shift over a picture that has gone red.
        bool   irCut;
        float3 T    = NdTransmittance(max(NdStops, 0.1), irCut);
        float3 preview = T / max(T.g, 1e-6) * 0.5;

        if (!irCut)
            preview += 0.5 * max(NdStops - IrStart, 0.0) * 0.02 * float3(1.0, 0.0, 0.45);

        return float4(ScatterToDisplay(preview), 1.0);
    }

    if (DebugView == 5)
        // Preview it at a density where the pattern exists, or the view is a white rectangle until the user
        // happens to have 5 stops of glass in - which is exactly when they are trying to set Rotation.
        return float4(CrossFactor(uv, max(NdStops, CrossStart + 2.0)).xxx, 1.0);

    float a = (DiffMode == 0) ? 0.0 : ScatterAmount();

    // One convex blend: with base == field - a flat wall - this is exactly base whatever a is, which is the
    // property that makes the filter a filter and not an exposure change.
    return float4(ScatterToDisplay(lerp(base, field, a)), 1.0);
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
    ui_tooltip = "The glass in front of the lens: a neutral density filter that casts as it darkens, and a diffusion filter that scatters light into the shadows.\n\nFirst in the optical stack - put it above the depth of field, the distortion and the vignette, so its halos get warped and vignetted like light that entered the lens.";
>
{
    pass Scatter0 { ComputeShader = Scatter0CS<8, 8, 1>; DispatchSizeX = (SCR_W0 + 7) / 8; DispatchSizeY = (SCR_H0 + 7) / 8; DispatchSizeZ = 1; }
    pass Scatter1 { ComputeShader = Scatter1CS<8, 8, 1>; DispatchSizeX = (SCR_W1 + 7) / 8; DispatchSizeY = (SCR_H1 + 7) / 8; DispatchSizeZ = 1; }
    pass Scatter2 { ComputeShader = Scatter2CS<8, 8, 1>; DispatchSizeX = (SCR_W2 + 7) / 8; DispatchSizeY = (SCR_H2 + 7) / 8; DispatchSizeZ = 1; }
    pass Scatter3 { ComputeShader = Scatter3CS<8, 8, 1>; DispatchSizeX = (SCR_W3 + 7) / 8; DispatchSizeY = (SCR_H3 + 7) / 8; DispatchSizeZ = 1; }
    pass FilterMix { VertexShader = PostProcessVS; PixelShader = FilterMixPS; }
}
