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

    Two pieces of glass, so two categories, and the density is the filter's own marking: a photographer
    owns an ND 1.8, not an "ND strength 60". The grade of a diffusion filter is the same kind of fact.
==============================================================================*/

uniform int DiffMode <
    ui_type = "combo";
    ui_items = "Off\0Pro-Mist\0Black Pro-Mist\0Glimmerglass\0Black Diffusion FX\0";
    ui_category = "Diffusion";
    ui_label = "Mode";
    ui_tooltip = "Which diffusion filter to model: Pro-Mist, Black Pro-Mist, Glimmerglass or Black Diffusion FX. Named after Tiffen's glass; not affiliated. Off by default - the bloom already glows.";
> = 0;

uniform int DiffGrade <
    ui_type = "combo";
    ui_items = "1/8\01/4\01/2\01\02\0";
    ui_category = "Diffusion";
    ui_label = "Grade";
    ui_tooltip = "How strong the diffusion is, as the marking on the filter ring reads it. 1/8 is slight; 2 is a dream sequence.";
> = 1;

uniform int NdPreset <
    ui_type = "combo";
    ui_items = "IRND (coated)\0Classic resin\0Budget uncoated\0";
    ui_category = "Neutral Density";
    ui_label = "Preset";
    ui_tooltip = "The ND filter you own. Coated IRND stays neutral and cuts infrared; resin warms as it gets denser; uncoated glass goes magenta.";
> = 0;

uniform float NdStops <
    ui_type = "drag"; ui_min = 0.0; ui_max = 10.0; ui_step = 0.1;
    ui_category = "Neutral Density";
    ui_label = "Density";
    ui_tooltip = "In stops: 3 is an ND 8 and 10 is an ND 1000. 0 is clear glass and costs nothing.";
> = 0.0;

uniform int NdCompensate <
    ui_type = "combo";
    ui_items = "Off\0On\0";
    ui_category = "Neutral Density";
    ui_label = "Compensate";
    ui_tooltip = "On brightens the frame back to compensate for the filter, leaving only its color cast. Off is the real darkness.";
> = 0;

uniform float VndIntensity <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Neutral Density";
    ui_label = "Cross Intensity";
    ui_tooltip = "How hard a variable ND darkens the corners into an X at high density, as crossed polarizers do. 1 takes the corners to black; the lobes meet at the middle.";
> = 0.60;

uniform float VndRotation <
    ui_type = "drag"; ui_min = 0.0; ui_max = 90.0; ui_step = 1.0;
    ui_category = "Neutral Density";
    ui_label = "Cross Rotation";
    ui_tooltip = "Angle of the dark wedges, in degrees. 45 puts the X on the diagonals; 0 and 90 put bands across the frame.";
> = 45.0;


uniform float IrStart <
    ui_type = "drag"; ui_min = 0.0; ui_max = 10.0; ui_step = 0.1;
    ui_category = "Filter - Advanced";
    ui_category_closed = true;
    ui_label = "IR Start";
    ui_tooltip = "Density, in stops, where infrared starts leaking through and reddens the frame. Lower it if your filter goes red early.";
> = 5.0;

uniform float CrossStart <
    ui_type = "drag"; ui_min = 0.0; ui_max = 10.0; ui_step = 0.1;
    ui_category = "Filter - Advanced";
    ui_category_closed = true;
    ui_label = "Cross Start";
    ui_tooltip = "Density, in stops, where a variable ND begins to show its X. It fades in over the next two stops.";
> = 5.0;

uniform int DebugView <
    ui_type = "combo";
    ui_items = "Final\0Scatter\0Difference\0ND Cast\0Cross Pattern\0";
    ui_category = "Debug";
    ui_category_closed = true;
    ui_label = "View";
    ui_tooltip = "Scatter shows the light the filter spread, Difference shows it against the original, ND Cast the filter's color, Cross Pattern the variable ND alone.";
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

/*==============================================================================
    Tables

    ND presets: the absorption coefficient per channel, normalized so green is exactly 1, and a flag
    for whether the glass has an IR-cut coating. The three rows are the three filters the research
    turned up, and they are illustrative rather than measured - a real spectral curve is four hundred
    numbers, not three, and every manufacturer's differs.

    Scatter weights: one weight per octave, and they are the *shape* of the scattering function rather
    than its strength. The octaves now sit at 2, 6, 16 and 40 pixels of footprint, so the tail reaches the
    20-60 px where a real diffusion filter's halation lives instead of stopping four pixels out.
    Normalized at use, so a flat field comes out of the chain unchanged whatever they are set to, and the
    only thing the weights change is where the light went.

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
    float4(0.55, 0.55, 0.45, 0.35),     // Pro-Mist: a tight core, a halo ring, and the veil beyond it
    float4(0.55, 0.55, 0.45, 0.35),     // Black Pro-Mist: the same glass, and the specks eat the far octaves
    float4(0.50, 0.75, 0.35, 0.06),     // Glimmerglass: finer particles, so less reaches the tail at all
    float4(1.00, 0.35, 0.05, 0.00)      // Black Diffusion FX: texture first, the halo nearly gone
};

// (absorption at 1/8, absorption at 1/16, grade scale, spare). Absorption rises with distance: light that
// scattered furthest went through the most resin, so it met the most specks. That is why Black Pro-Mist keeps a
// halo ring and loses only the fog, while Black Diffusion FX - the subtlest of the four - keeps almost nothing.
static const float4 DIFF_TRAIT[DIFF_MODES] =
{
    float4(0.00, 0.00, 1.00, 0.0),      // Pro-Mist: clear glass, nothing absorbs, full grade
    float4(0.10, 0.95, 1.00, 0.0),      // Black Pro-Mist: the ring survives, the fog does not
    float4(0.00, 0.00, 0.65, 0.0),      // Glimmerglass: absorbs nothing, but a gentler grade
    float4(0.85, 0.99, 0.85, 0.0)       // Black Diffusion FX: all but the softening is gone
};

// 1/8, 1/4, 1/2, 1, 2 - as a fraction of each pixel's energy that leaves for the halo. A real 1/4 Pro-Mist
// scatters 3-6%, which is the 0.050 row here, and a 1/2 about 10%. The table read 0.060..0.480, so every grade
// behaved like the one above it - a preset asking for 1/4 got a 1/2. The grades still move up with the wider
// pyramid (the same fraction of light buys a halo that now reaches 40 px), which is why they are not the filter's
// own MTF. There is no Off row: DiffMode owns Off, so the combo index *is* the array index. The table used to
// carry a leading zero for an Off that lived somewhere else, which made 1/8 the off switch and put 2 out of
// reach - the exact shape of an off-by-one, hidden behind a padded float4.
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
        // The tail exists so an encoded buffer's whites can carry HDR-sized weights into the scatter without clipping
        // the halo to the frame's peak. It used to reach ten times at white, which made the coarsest octave - a 16 px
        // texel, and 40 px before the divisors were evened out - the loudest thing in the field, so its facets showed.
        // A fifth of the quadratic keeps the curve continuous at 0.5 and peaks at three.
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
        // to 0.6u^2 - (0.55 + D)u + 0.55D = 0. Leaving the old 2.0 coefficient's root here cost flat white about a tenth
        // of its brightness, because the two halves of the pair stopped agreeing.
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
// view: it has to show what the filter would do. The combo is Final, Scatter, Difference, ND Cast, Cross Pattern -
// the last two read the ND side and do not need the octave chain at all.
bool ScatterActive()
{
    return (DiffMode != 0 && ScatterAmount() > 0.0) || DebugView == 1 || DebugView == 2;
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

    // Onset is a threshold, not a ramp of its own: past Cross Start the corner goes as dark as the density says,
    // so the control reads as "corner stops at full density" rather than half of it.
    float gate = saturate(stops - CrossStart);
    float2 mm  = FieldMm(uv);
    float  f   = max(HCCam_FocalMm(), 1.0);
    float  r2  = dot(mm, mm);

    // sin^2 of the off-axis angle, without the arctangent: r / sqrt(r^2 + f^2).
    float sin2 = r2 / max(r2 + f * f, 1e-6);

    // ...normalized by its own value at the frame corner, so Cross Intensity means "how dark the corner goes" at
    // any focal length. Raw sin^2 was the bug: at 50 mm the corner is only 0.157, so the strongest possible X was
    // a 5.5% dimming and the control read as broken. At 1.0 the corner is now black and the lobes are unmistakable.
    const float rc    = max(CornerMm(), 1e-6);
    const float sin2c = max(rc * rc / (rc * rc + f * f), 1e-6);
    const float off   = saturate(sin2 / sin2c);

    // cos(2 * (azimuth - rotation)) expanded into the field coordinates: cos 2a = (x^2 - y^2) / r^2 and
    // sin 2a = 2xy / r^2, with cos 2*rotation and sin 2*rotation uniform. Two trig calls per pixel become none, and
    // the centre - where atan2(0, 0) has no answer - falls out as lobe 0, so the factor is 1 there by construction.
    const float c2 = cos(2.0 * radians(VndRotation));
    const float s2 = sin(2.0 * radians(VndRotation));
    const float lobe = ((mm.x * mm.x - mm.y * mm.y) * c2 + 2.0 * mm.x * mm.y * s2) / max(r2, 1e-6);

    // ...and the corner darkening itself grows with how far off-axis the corner sits, which is why crossed
    // polarisers ruin a 24 mm and barely touch an 85 mm at the same density. sin2c is that angle; the reference
    // is the 50 mm frame the slider was calibrated against (21.633 mm corner / 50 mm), where the factor is 1.
    const float sin2ref = 0.1577;
    float widen = min(sin2c / sin2ref, 3.0);

    // The pattern is a quadrupole about the nominal density, not a one-way darkening: crossing two polarisers
    // makes the two quadrants on the +/-45 diagonals denser than the filter's rating and the other two thinner,
    // which is why a real VND shows bright lobes either side of the dark X. Measured at 6 stops on a 50 mm: -0.63
    // EV on the dark diagonal, +0.51 EV on the bright one, so the zero crossing sits at lobe^2 = 0.55 and one unit
    // of Cross Intensity moves the corners by 1.9 EV. A one-way 1 - x term could not produce the bright lobes at
    // all, and it read as plain corner vignetting instead of an X.
    float ev = (VndIntensity * gate) * (lobe * lobe - 0.55) * 1.9 * off * widen;
    return exp2(ev);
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
    //
    // Under compensation the leak is scaled by the same shutter lengthening the visible light got, or the
    // compensation would hide the very cast it is supposed to leave behind: a photographer who opens up 10 stops to
    // suit the glass amplifies the unattenuated infrared by that 1024 too. That is the whole reason an IRND exists.
    if (!irCut)
    {
        float leak = max(NdStops - IrStart, 0.0) * 0.02;
        if (NdCompensate != 0)
            leak /= max(T.g, 1e-3);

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
    return ExpandSDR(ApplyNd(ScatterToLinear(tex2Dlod(ReShade::BackBuffer, float4(uv, 0.0, 0.0)).rgb), uv));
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
// instead drifts whenever the parent is odd (1080 -> 135 -> 68: 68 * 2 is not 135) and double-samples rows near one
// edge. Only the 2x step uses this; the wider ones sample at the child centre directly, because their ratio is not 2.
float2 ChildUV(uint2 tid, float2 parentTexel)
{
    return (float2(tid) * 2.0 + 1.0) * parentTexel;
}

// A 9-tap 1-2-1 tent whose outer taps sit half a footprint out, so it averages the whole block one child texel covers.
// The box it replaces was exact only at a 2x ratio, and these octaves are 3x, 2.67x and 2.5x; a fixed +-1 texel tap
// would cover the middle of a 3-texel footprint and alias the rest. Weighted 1-2-1 per axis, normalized by 16, so a
// flat field still comes through untouched.
// A binomial Gaussian over the child's footprint: the five-tap [1 4 6 4 1] / 16, stretched to the ratio. A box averages
// exactly but leaves each level at full texel bandwidth, so reconstructing it bilinearly creases at every texel
// boundary - a Mach band at the grid, which is what reads as blocky around a bright edge. The Gaussian band-limits the
// level before it is ever reconstructed. Five taps per axis span four parent texels, so the step is the ratio over four;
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

// Cubic B-spline reconstruction from four bilinear taps: Sigg and Hadwiger's trick, which is exactly C2 for 1/4 the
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
    // The combo leads with Off, so the table row is one behind it. Without the - 1 every mode ran the row above
    // it, which is the exact shape of the off-by-one this table has already had once.
    float4 w = DIFF_WEIGHT[clamp(DiffMode - 1, 0, DIFF_MODES - 1)];
    float4 t = DIFF_TRAIT [clamp(DiffMode - 1, 0, DIFF_MODES - 1)];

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
    float3 near = w.z * SmoothUp(sScatter2, uv, tx2);
    float3 far  = w.w * SmoothUp(sScatter3, uv, tx3);

    // Beads and flecks scatter the long end of the spectrum a little less, so the tail of a real Pro-Mist is slightly
    // warm while its core stays neutral - which is why it softens skin without going grey. Normalised to unit luma, so
    // the tint moves colour and not exposure.
    const float3 kTailTint = float3(1.04, 1.00, 0.94) / 1.004;

    return (core + kTailTint * (kn * near + kf * far)) / max(w.x + w.y + kn * w.z + kf * w.w, 1e-5);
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
        // The scattered light on its own, four times over and centred on mid-gray: no change is gray, added light
        // is bright, removed light is dark. This is the view that tells the modes apart, because the frame they
        // were mixed into is not there to distract from the difference.
        float3 d = ScatterToDisplay(field) - ScatterToDisplay(base);
        return float4(saturate(0.5 + 4.0 * d), 1.0);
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
        {
            float leak = max(NdStops - IrStart, 0.0) * 0.02;
            if (NdCompensate != 0)
                leak /= max(T.g, 1e-3);

            preview += 0.5 * leak * float3(1.0, 0.0, 0.45);
        }

        return float4(ScatterToDisplay(preview), 1.0);
    }

    if (DebugView == 4)
        // Preview it at a density where the pattern exists, or the view is a white rectangle until the user
        // happens to have 5 stops of glass in - which is exactly when they are trying to set Rotation.
        return float4(CrossFactor(uv, max(NdStops, CrossStart + 2.0)).xxx, 1.0);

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
