/*==============================================================================

    HC Digital Sensor - a digital body: its sensor, its color science, and its noise.

    Repo:    https://github.com/HCamphics/reshade-phototools
    License: CC BY-NC 4.0 - see LICENSE in the repository root.

    Two things separate a digital body from film, and both are modelled rather than faked with a LUT:

      Color. A camera renders a wide sensor gamut into a narrow display one, and the 3x3 that does it is where
      its hue signature comes from. The matrices in HC_SensorProfiles.fxh are derived from the manufacturer's
      published primaries, so the twist is the real one; the tone curve and saturation on top are the
      manufacturer's "look", which is [EMPIRICAL] and labelled as such.

      Noise. Shot noise and read noise, added in sensor-linear light before the color transform:
      sigma = sqrt(e + read^2), so it scales with the square root of signal, grows when ISO rises or shadows are
      lifted, and is per channel with red and blue worse than green. The wells then clip per channel, which
      converges hues at saturation instead of clipping to white.

      Resolution. The photosite is the unit of everything here, not the frame pixel. A body with more photosites than
      the frame has pixels averages them into one, so its noise at 1080p is not one photosite's; a body with fewer
      cannot invent detail it never resolved, so the frame is sampled on the photosite grid and stretched back out,
      with the grain, the fixed pattern and the ISP's sharpening all at that pitch. Which of the two a body is comes
      from HC_CAM_MP, one number per body - a 1995 camcorder and a medium-format back differ by two orders of
      magnitude, and no amount of smoothing stands in for that.

      Colour resolution is a separate figure, and it belongs to the recording format rather than the sensor: DV keeps
      one Cb and one Cr per four luma samples, so a camcorder's colour bleeds sideways while its brightness stays as
      sharp as the detail circuit left it. That is the artifact such a body actually shows in daylight, when the
      sensor itself is behaving, and HC_CAM_DELIVER carries the factor per body.

    The order below is the order a sensor actually works in, taken from the ISET end-to-end model (Farrell,
    Catrysse and Wandell, 2012): scene light -> sensor-native RGB -> electrons -> static defects -> shot and read
    noise -> well -> quantisation -> back to display RGB. Three consequences of taking that seriously:

      Clip where the wells are. A sensor does not clip in Rec.709. Each photosite saturates against its own
      response, so the colour of a blown highlight is a property of the body's matrix - a Canon's red and a
      Sony's blue run out at different points. The pass transforms into sensor space with the precomputed
      inverse in HC_SensorProfiles.fxh, clips there, and transforms back. Below clipping the two orders agree
      exactly; above it they agree about nothing.

      Defects are static, noise is not. Photo-response and dark-current non-uniformity, and the column and row
      offsets of the readout, are properties of the die: they are baked into Textures/Sensor/*.png by
      _dev/tools/gen_sensor_fpn.py and do not step with the frame. Shot and read noise are redrawn every frame
      from the hash. Swapping those two is invisible for a second and wrong for the whole session.

      One pass, unless something needs the noisy image as an image. The ISP sharpening needs its neighbours'
      noise, and the CCD smear needs a column statistic of it; everything else is per-pixel. So the noise runs
      inside the colour pass whenever it can, and the full-resolution intermediate exists only for those two
      cases. That is one dispatch and a 16 MB write plus a 16 MB read per frame at 1080p that a normal preset
      never pays - the target itself stays declared, because the two bodies that sharpen do need it.

    Pipeline, 1 to 3 passes
        SensorNoise   full     noise and wells into TexSensor   - only when the body needs it
        ColumnSmear   W x 1    per-column overflow: peak, its row, total  - only when CcdSmear > 0
        CameraColor   full     the colour science, and the noise too when it was not needed above

    Needs no depth. Reads HC_CameraLink.fx only for the missing-link warning.

==============================================================================*/

#include "ReShade.fxh"
#include "ReShadeUI.fxh"
#include "HC_Camera.fxh"
#include "HC_SensorProfiles.fxh"
#include "HC_Color.fxh"

/*==============================================================================
    UI uniforms
==============================================================================*/

// Item 1, right after Manual: it is the control a user reaches for most, and nothing had been saved against the
// item while it sat at the end of the list. The bodies follow it, so their item is two more than their row.
#define HC_BODY_FROM_LINK   1
// Body row for a combo item: 0 is Manual (no body), 1 is the link, 2..15 are rows 0..13.
#define HC_BODY_ROW_FROM_ITEM(i) ((i) - 2)

uniform int CameraPreset <
    ui_type = "combo";
    ui_items = "Manual\0From Camera Link\0Neutral\0ARRI\0Canon C300\0Sony Venice\0Panasonic\0RED\0BMD 12K\0Hasselblad\0Fuji X-H2S\0Sigma Foveon\0Bolex D16\0Sony VX1000\0Google Pixel 9\0Sony FX3\0";
    ui_category = "Camera";
    ui_label = "Camera Preset";
    ui_tooltip = "From Camera Link follows HC Camera Link; picking a body here overrides it, and Manual uses the sliders. Anything but Manual ignores the Color controls.";
> = HC_BODY_FROM_LINK;

uniform float Exposure <
    ui_type = "drag"; ui_min = -4.0; ui_max = 4.0; ui_step = 0.01;
    ui_category = "Camera";
    ui_label = "Exposure";
    ui_tooltip = "Brightens or darkens before the sensor, which changes how much noise the shadows show. Keep at zero while HC Auto Exposure runs.";
> = 0.0;

uniform int ISO <
    ui_type = "drag"; ui_min = 100; ui_max = 12800; ui_step = 100;
    ui_category = "Camera";
    ui_label = "ISO";
    ui_tooltip = "Sensor gain. Each stop roughly doubles the visible grain.";
> = 400;

uniform float WhiteBalance <
    ui_type = "drag"; ui_min = 2000.0; ui_max = 12000.0; ui_step = 50.0;
    ui_category = "Camera";
    ui_label = "White Balance";
    ui_tooltip = "Color temperature in Kelvin. Higher is warmer; 6500 is neutral.";
> = 6500.0;


uniform float Tint <
    ui_type = "drag"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Camera";
    ui_label = "Tint";
    ui_tooltip = "Green to magenta balance, the second white balance axis. 0 is neutral.";
> = 0.0;

uniform float MatrixStrength <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Color";
    ui_label = "Color Matrix";
    ui_tooltip = "How much of the camera's color rendering to apply. 0 is a plain standard render, 1 is the body's own color.";
> = 1.0;

uniform float Contrast <
    ui_type = "drag"; ui_min = 0.5; ui_max = 2.0; ui_step = 0.01;
    ui_category = "Color";
    ui_label = "Contrast";
    ui_tooltip = "Slope around middle gray. Above 1 deepens the image, below 1 flattens it.";
> = 1.0;

uniform float Toe <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Color";
    ui_label = "Toe";
    ui_tooltip = "Lifts the shadows without moving white, the way a camera's black level does. 0 is a clean black.";
> = 0.0;

uniform float Shoulder <
    ui_type = "drag"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01;
    ui_category = "Color";
    ui_label = "Shoulder";
    ui_tooltip = "Rolls highlights off gently instead of clipping them. 0 is a hard clip.";
> = 0.25;

uniform float Saturation <
    ui_type = "drag"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01;
    ui_category = "Color";
    ui_label = "Saturation";
    ui_tooltip = "Color intensity after the camera's color rendering. 1 is the body's own, 0 is monochrome.";
> = 1.0;

// The count the frame's pixel grid is built from. 0 is the body's own row: HC_CAM_MP holds the photosites each body
// delivers. The grid then takes *this frame's* aspect rather than the gate's, because the frame is what is being
// sampled - 0.41 MP at 16:9 is 854 x 480, which is the DV frame a VX1000 wrote.
uniform float SensorMegapixels <
    ui_type = "drag"; ui_min = 0.0; ui_max = 120.0; ui_step = 0.1;
    ui_category = "Sensor";
    ui_label = "Sensor Megapixels";
    ui_tooltip = "Below the frame's own pixel count each photosite integrates an area and stretches over several pixels, so 0.4 MP reads like DV and 100 MP like medium format. 0 takes the body's own count.";
> = 0.0;

// How much of the body's *measured* response replaces its published gamut. 0 is the manufacturer's own colour space -
// ARRI Wide Gamut, S-Gamut3.Cine, Hasselblad's measured primaries - and 1 is Adobe's DNG ColorMatrix, which is fitted
// to the sensor's broad spectral response instead of three idealised primaries. They are different objects: over the
// four bodies both sources cover they sit 0.16 to 0.31 rms apart (Sony FX3 closest at 0.16, Fuji widest at 0.31, see
// _dev/tools/matrix_check.py), so this is for seeing which one a body should be, not a default to leave off zero.
uniform float MatrixCalibration <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Color";
    ui_label = "Matrix Calibration";
    ui_tooltip = "0 is the manufacturer's published gamut, 1 is Adobe's measured sensor response. Only the four bodies with a measured matrix move, and nothing below clipping changes.";
> = 0.0;

uniform float PhotoResponse <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Sensor";
    ui_label = "Photo-Response";
    ui_tooltip = "Uneven per-pixel sensitivity, in percent; real sensors sit near 0.5 to 1. A camera preset carries its own figure, so this is the Manual body's. The pattern is fixed, not moving noise.";
> = 0.0;

uniform float ColumnFpn <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Sensor";
    ui_label = "Column FPN";
    ui_tooltip = "Vertical streaks from the sensor readout, nearly always zero: an offset like this needs one amplifier per column, which a CCD has none of and a CMOS sensor cancels. This is the Manual body's.";
> = 0.2;

uniform float NoiseAmount <
    ui_type = "drag"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01;
    ui_category = "Noise";
    ui_label = "Noise Amount";
    ui_tooltip = "Scales both kinds of noise together, for taste. 1 is the physical amount for the ISO and sensor settings.";
> = 1.0;

uniform float ReadNoise <
    ui_type = "drag"; ui_min = 0.0; ui_max = 20.0; ui_step = 0.1;
    ui_category = "Noise";
    ui_label = "Read Noise";
    ui_tooltip = "Base noise the sensor adds in the shadows, in electrons. Around 2 is a modern sensor, 8 an old one.";
> = 2.5;

uniform float FullWell <
    ui_type = "drag"; ui_min = 2.0; ui_max = 200.0; ui_step = 0.5;
    ui_category = "Noise";
    ui_label = "Full Well";
    ui_tooltip = "How many electrons one pixel holds, in thousands. Higher is cleaner and clips more softly.";
> = 40.0;

uniform float ChromaNoise <
    ui_type = "drag"; ui_min = 1.0; ui_max = 2.0; ui_step = 0.01;
    ui_category = "Noise";
    ui_label = "Chroma Noise";
    ui_tooltip = "How much noisier red and blue are than green. They catch a third of green's light and are brightened to match, so a raw file carries twice the color noise; 1 is a smoothed JPEG.";
> = 1.80;

// Frames averaged by a multi-frame mode. Noise falls as the square root of the count, and averaging N draws of a
// static scene is one multiplication rather than N draws. 1 is a single exposure.
uniform int StackFrames <
    ui_type = "drag"; ui_min = 1; ui_max = 32; ui_step = 1;
    ui_category = "Noise";
    ui_label = "Stack Frames";
    ui_tooltip = "Frames averaged in a multi-frame mode. Noise falls as the square root: 12 frames is 3.5x cleaner. 1 is a single exposure.";
> = 1;

uniform float Demosaic <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Noise";
    ui_label = "Demosaic Blotch";
    ui_tooltip = "How much neighbors share their noise, which turns fine grain into color blotches. 0 is per pixel; 0.35 is what an ISO 400 frame shows, 0.7 is a 3200-and-up frame.";
> = 0.35;

uniform float Banding <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Noise";
    ui_label = "Row FPN";
    ui_tooltip = "Fixed horizontal stripes in the shadows, as older sensors show. A camera preset carries its own figure; the number here is the Manual body's.";
> = 0.0;

uniform int Bits <
    ui_type = "drag"; ui_min = 0; ui_max = 16; ui_step = 1;
    ui_category = "Noise";
    ui_label = "Bit Depth";
    ui_tooltip = "Reduces the sensor data to this many bits, as a cheap camera does. A camera preset carries the body's own delivered depth; this is the Manual body's. 0 is off; 8 to 10 gives stepped shadows.";
> = 0;

uniform float OpticalLowPass <
    ui_type = "drag"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Noise";
    ui_label = "Micro Contrast";
    ui_tooltip = "Negative softens the sensor's own detail to stop aliasing, positive sharpens instead. A camera preset carries the body's own filter, including the bodies with none; this is the Manual body's.";
> = -0.35;

uniform float Crosstalk <
    ui_type = "drag"; ui_min = 0.0; ui_max = 0.5; ui_step = 0.01;
    ui_category = "Noise";
    ui_label = "Color Crosstalk";
    ui_tooltip = "How much color leaks between pixels. 0 keeps channels apart, 0.02 is a modern sensor, 0.18 is very mushy.";
> = 0.02;

uniform float BlackLevel <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Noise";
    ui_label = "Black Pedestal";
    ui_tooltip = "Dark current: raises the black point unevenly and leans magenta as ISO rises. A camera preset carries its own; this is the Manual body's. Inert at the camera's base ISO.";
> = 0.35;

uniform float AmpGlow <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Noise";
    ui_label = "Amp Glow";
    ui_tooltip = "A bright corner from a warm amplifier, as long exposures show. A camera preset carries its own; this is the Manual body's. Grows with the ISO, like every other thermal term.";
> = 0.2;

uniform float CcdSmear <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Noise";
    ui_label = "Vertical Smear";
    ui_tooltip = "Vertical streaks from clipped highlights, as a CCD shift register makes. The dial is a datasheet smear figure: 0.5 is -90 dB and 1.0 is -60 dB, past any real part. 0 skips the extra pass.";
> = 0.0;

uniform float ClipKnee <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Noise";
    ui_label = "Clip Knee";
    ui_tooltip = "How the sensor gives up: 0 clips hard like an old camcorder, 1 rolls the highlights off softly. A camera preset carries its own; this is the Manual body's.";
> = 0.35;

uniform int DebugView <
    ui_type = "combo";
    ui_items = "Final\0Sensor Noise\0Color Only\0Tone Only\0False Color\0Zebra\0Fixed Pattern\0";
    ui_category = "Debug";
    ui_category_closed = true;
    ui_label = "Debug View";
    ui_tooltip = "Sensor Noise shows only the grain, False Color maps exposure steps, Zebra marks white, Fixed Pattern shows the static defects alone.";
> = 0;

// Declared last so the Debug section sits at the bottom of the panel, not the top.
#include "HC_Debug.fxh"

/*==============================================================================
    Resources
==============================================================================*/

// The noisy frame, for the two cases that need it as an image: the ISP sharpening wants its neighbours' noise,
// and the CCD smear wants a column statistic of it. Everything else is computed inside the composite, so this
// target is written and read only for those two. RGBA16F because D3D11 has no typed UAV for R11G11B10F - the
// format is a constraint of the write, not a preference.
texture TexSensor { Width = BUFFER_WIDTH; Height = BUFFER_HEIGHT; Format = RGBA16F; };

// LINEAR on *both* filters, and the second reason is the one that is easy to miss. The ISP sharpening steps
// `texel * b.cell`, and a fractional cell (2.25 for a 0.41 MP DV grid in a 1080p frame) puts those taps between
// texels, where a point fetch snaps the kernel between two and three pixels across the frame. But those reads are
// also all `tex2Dlod(..., 0.0)`, which is exactly the boundary where the hardware chooses between the magnification
// and minification filters: D3D11 defines magnification for lod < 0 and minification for lod > 0, and leaves lod == 0
// to the implementation, so a driver is free to take MinFilter there. With MinFilter at POINT the sampler would then
// interpolate on one vendor and snap on another from identical source. Both at LINEAR costs nothing - the texture has
// no mip chain, so a linear minification filter has nothing to do except that one boundary case.
//
// The sharpening's own centre sample and every fetch in the smear pass are integer tex2Dfetch, which no filter
// setting affects.
sampler sSensor
{
    Texture   = TexSensor;
    AddressU  = CLAMP;
    AddressV  = CLAMP;
    MagFilter = LINEAR;
    MinFilter = LINEAR;
    MipFilter = POINT;
};

storage2D stSensor { Texture = TexSensor; };

// One texel per column: (overflow above the well, the luminance-weighted row it sits at). 1 texel tall on
// purpose - a smear is a column phenomenon.
// Two rows. Row 0 is the column's statistics - peak overflow, the row it is on, and its overflow per frame height -
// and row 1 is the colour of the strongest overflow, so a red light streaks red instead of the fixed blue-ish tint
// a constant gave every light. RG16F held the first two channels and silently dropped the third, which is the
// whole-column streak: the effect rendered only its local halo.
texture TexColumn { Width = BUFFER_WIDTH; Height = 2; Format = RGBA16F; };

sampler sColumn
{
    Texture   = TexColumn;
    AddressU  = CLAMP;
    AddressV  = CLAMP;
    MagFilter = POINT;
    MinFilter = POINT;
    MipFilter = POINT;
};

storage2D stColumn { Texture = TexColumn; };

// The baked fixed-pattern fingerprint, generated by _dev/tools/gen_sensor_fpn.py. The 2D map wraps every 128
// pixels - high-frequency enough that the repeat is invisible - and the strips hold the low-frequency part
// that would tile badly: 4096 per-column and per-row offsets, wrapped with a modulo so a 5K frame reuses the
// table instead of clamping into a constant stripe at the right edge.
#define FPN_RES   128.0
#define STRIP_RES 4096u

texture TexSensorFpn < source = "Sensor/fpn.png"; > { Width = 128; Height = 128; Format = RGBA8; };

sampler sFpn
{
    Texture   = TexSensorFpn;
    AddressU  = WRAP;
    AddressV  = WRAP;
    MagFilter = POINT;
    MinFilter = POINT;
    MipFilter = POINT;
};

texture TexSensorStrips < source = "Sensor/strips.png"; > { Width = 4096; Height = 2; Format = RGBA8; };

sampler sStrips
{
    Texture   = TexSensorStrips;
    AddressU  = CLAMP;
    AddressV  = CLAMP;
    MagFilter = POINT;
    MinFilter = POINT;
    MipFilter = POINT;
};

// The back buffer's own texture, through a sampler this effect declares. ReShade::BackBuffer is a sampler with
// whatever state the runtime picked (point, so a fetch lands exactly on a texel); LINEAR here is what makes the
// 2x2 optical low-pass a single fetch, because bilinear weights are 0.25 each at a texel corner.
sampler sBack
{
    Texture   = ReShade::BackBufferTex;
    AddressU  = CLAMP;
    AddressV  = CLAMP;
    MagFilter = LINEAR;
    MinFilter = LINEAR;
    MipFilter = POINT;
};

// The body the user picked, for HC Auto Exposure to read. The texture lives in HC_Camera.fxh, in every effect at
// once: this file only takes the write binding. 0 is Manual, or nothing published yet, and both mean "no body".
// The body the user picked, for HC Auto Exposure to read. The texture lives in HC_Camera.fxh, in every effect at
// once: this file only takes the write binding. 0 is Manual, or nothing published yet, and both mean "no body".
storage2D stHC_SensorBody { Texture = HC_SensorBody; };

/*==============================================================================
    Helpers
==============================================================================*/

// An HDR10 buffer carries Rec.2020 primaries and everything else here carries Rec.709, so the weights follow the
// buffer and the sensor's own matrices - which are derived against Rec.709 - get the primaries crossed around
// them in ToSensor and ToDisplay. Weighting a wide-gamut signal with narrow-gamut weights is a hue-dependent
// error in every luminance this file computes: the noise magnitude, the white balance normalisation, the false
// colour view and the zebra.
#if HC_BUFFER_PQ
static const float3 LUMA = float3(0.2627, 0.6780, 0.0593);
#else
static const float3 LUMA = float3(0.2126, 0.7152, 0.0722);
#endif

// What the back buffer holds, per ReShade: 0 unknown, 1 sRGB-encoded, 2 scRGB (already linear), 3 HDR10 (ST.2084
// code values in Rec.2020). This file used to run the sRGB curves unconditionally and saturate at the end, which
// on an HDR buffer both bends the transfer curve and clamps away the highlight headroom the whole effect models.
// The transfer lives in HC_Color.fxh - the same three cases, one copy for the pack.
float3 SRGBToLinear(float3 c)
{
    return HCColor_BufferToLinear(c);
}

float3 LinearToSRGB(float3 c)
{
    return HCColor_LinearToBuffer(c);
}

// PCG-style integer hash: pure ALU, no VRAM, no tiling seam at any resolution, and no sin - which on a modern
// GPU is a multi-instruction sequence where this is three. Hashing integer pixel coordinates rather than a UV
// is also what lets the static parts (the baked maps, the strips) sit still while the temporal part steps with
// the frame.
uint PcgHash(uint v)
{
    v = v * 747796405u + 2891336453u;
    uint w = ((v >> ((v >> 28u) + 4u)) ^ v) * 277803737u;

    return (w >> 22u) ^ w;
}

float HashCell(int2 cell, uint salt)
{
    uint v = PcgHash((uint)cell.x * 1973u + (uint)cell.y * 9277u + salt * 26699u);

    return (float)(v & 0xFFFFFFu) / 16777216.0;
}

// Shot and read noise are drawn fresh every frame; the fixed-pattern terms are not, which is what makes them look
// like a sensor rather than like film grain. The seed is the frame count times an odd constant, so consecutive
// frames land far apart in the hash instead of next door to each other.
uint FrameSeed()
{
    return HC_FRAMECOUNT * 2654435761u;
}

// Two uniforms for the Box-Muller draw, correlated across the CFA cell.
//
// The old version hashed the *cell* outright, so every photosite in it drew the same value and the noise came out
// as hard 2x2 or 3x3 tiles. Real demosaicing correlates neighbouring draws; it does not repeat them. So the four
// corners of the cell are hashed and interpolated with a smoothstep: neighbouring pixels now share most of their
// draw and not all of it, the blotch edges are soft, and there is no grid to find.
//
// Block 1 is the per-pixel case and takes the short path - the four-corner form would return the same thing for
// four times the hashes.
// Box-Muller: two independent unit normals from one logarithm and one sine/cosine.
float2 Gauss2(float2 u)
{
    // log2 is one instruction and log is not; -2 ln u is -2 ln2 log2 u.
    float r = sqrt(-1.3862944 * log2(max(u.x, 1e-6)));
    float sn, cs;
    sincos(6.2831853 * u.y, sn, cs);

    return r * float2(cs, sn);
}

// Unit-variance Gaussians, correlated across a demosaic cell. The four corner *Gaussians* are drawn first and then
// interpolated: blending the uniforms that feed Box-Muller instead gives a triangular distribution, so variance sinks
// toward the cell centre and a faint grid appears in smooth areas. The weights are renormalised by their L2 norm, so
// the variance is 1 everywhere, including the centre where all four contribute equally.
float2 ValueGauss2(int2 p, float block, uint seed)
{
    if (block <= 1.5)
        return Gauss2(float2(HashCell(p, 41u + seed), HashCell(p + int2(37, 61), 47u + seed)));

    float2 g = float2(p) / block;
    int2   c = int2(floor(g));
    float2 f = g - float2(c);
    f = f * f * (3.0 - 2.0 * f);

    const float w00 = (1.0 - f.x) * (1.0 - f.y);
    const float w10 = f.x * (1.0 - f.y);
    const float w01 = (1.0 - f.x) * f.y;
    const float w11 = f.x * f.y;

    const float norm = rsqrt(max(w00 * w00 + w10 * w10 + w01 * w01 + w11 * w11, 1e-6));

    const float2 g00 = Gauss2(float2(HashCell(c + int2(0, 0), 41u + seed), HashCell(c + int2(37, 61), 47u + seed)));
    const float2 g10 = Gauss2(float2(HashCell(c + int2(1, 0), 41u + seed), HashCell(c + int2(38, 61), 47u + seed)));
    const float2 g01 = Gauss2(float2(HashCell(c + int2(0, 1), 41u + seed), HashCell(c + int2(37, 62), 47u + seed)));
    const float2 g11 = Gauss2(float2(HashCell(c + int2(1, 1), 41u + seed), HashCell(c + int2(38, 62), 47u + seed)));

    return (g00 * w00 + g10 * w10 + g01 * w01 + g11 * w11) * norm;
}


// CameraPreset 1..n maps to table row 0..n-1; Manual is -1 and uses the sliders.
int ProfileIndex()
{
    // -1 for the link's Manual, 0..13 for a body, and 0 (Neutral) when there is no link at all.
    const int fromLink = min((int)(HCCam_BodyIndex() + 0.5), HC_CAM_PROFILE_COUNT - 1);

    // Manual means no body: no matrix, no sensor curve, the Color controls alone.
    if (CameraPreset == 0)
        return -1;

    // From Camera Link follows the hub, and an explicit body here overrides it. The default item is From Camera Link,
    // so a suite that never touches this combo still has one control owning the whole camera - but an explicit choice
    // on this shader now wins, which is the only reading that makes the other thirteen items do anything at all.
    //
    // (This reverses an earlier ordering where the link always won and this combo was the fallback for a suite with no
    // link. That made every item past Manual dead whenever a link was running, which is every preset.)
    //
    // From Camera Link with no link resolves to Neutral (HC_CAM_DEF_BODY), not to the last body in the table.
    if (CameraPreset == HC_BODY_FROM_LINK)
        return fromLink;

    return clamp(HC_BODY_ROW_FROM_ITEM(CameraPreset), 0, HC_CAM_PROFILE_COUNT - 1);
}


// The baked fixed pattern: one texel per photosite, wrapped every 128 pixels.
float3 FpnTexel(int2 p)
{
    return tex2Dlod(sFpn, float4((float2(p) + 0.5) / FPN_RES, 0.0, 0.0)).rgb;
}

// One entry of a baked strip, wrapped rather than clamped: a 5K frame would otherwise show the last entry as a
// constant stripe for its final thousand columns.
float3 StripTexel(int index, int row)
{
    float x = (float)((uint)index & (STRIP_RES - 1u));

    return tex2Dlod(sStrips, float4((x + 0.5) / (float)STRIP_RES, ((float)row + 0.5) * 0.5, 0.0, 0.0)).rgb;
}

/*==============================================================================
    The sensor
==============================================================================*/

// Everything a body says about itself, resolved once per pixel from the tables. A struct rather than a long
// argument list, because both the noise pass and the fused composite need all of it.
struct SensorBody
{
    int   profile;   // table row, or -1 for the sliders
    int   cfa;       // HC_CFA_*
    float matMix;    // how much of the gamut matrix is in play - and therefore how much sensor space exists
    float readE;     // electrons rms
    float gain;      // electrons per unit of scene-linear signal
    float push;      // 0 at base ISO, 1 eight stops above it
    float bleed;     // chroma noise penalty
    float block;     // CFA noise cell, px
    float xtalk;     // colour crosstalk
    float colFpn;    // column fixed pattern, per body: a property of column-parallel readout, so it is a CMOS
                     // residual (CDS cancels most of it) and zero on a CCD, which reads out through one amplifier
    float rowFpn;    // the same, per row
    float blackLevel;// dark current, as a multiplier on the internal 0.010 electron scale
    float ampGlow;   // corner warmth from the readout
    float clipKnee;  // where the well's soft clip starts, 0 = at full well, 1 = at 35 %
    float prnu;      // photo-response non-uniformity, where 1.0 is +-2 %
    int   bits;      // delivered bit depth, 0 = off
    float sharpen;   // ISP edge enhancement
    float olpf;      // optical low-pass, 0 to 1
    float2 cell;     // back-buffer pixels per photosite, never below 1. Above 1 the sensor is coarser than the
                     // buffer, so the photosite has to be integrated and stretched rather than point-sampled
    int   subs;      // chroma samples per luma sample in the delivered format: 1 keeps colour at full resolution
    bool  ccd;       // the readout shifts charge out of one amplifier, which is the only way smear can happen
    float readBase;  // read noise at base ISO, the figure the fixed-pattern strips are scaled against
    // The colour matrix pair, resolved once per pixel so the two directions cannot disagree: blending a matrix and
    // blending its inverse give a pair that is not an inverse pair, and below clipping that would move the picture
    // instead of only moving where it clips.
    float3 fwd0;
    float3 fwd1;
    float3 fwd2;
    float3 inv0;
    float3 inv1;
    float3 inv2;
    float sub;       // noise averaging from the sensor's photosites down to the back buffer
                   // (1.0 when the buffer is at least as big as the sensor)
};

SensorBody GetSensorBody()
{
    SensorBody b;

    b.profile = ProfileIndex();
    // Tone Only shows the body without its colour twist, and with no matrix there is no sensor space either, so
    // the debug view has to drop both together or it would show a clip in a space the picture is not in.
    b.matMix  = (DebugView == 3) ? 0.0 : MatrixStrength;

    float isoBase   = (b.profile >= 0) ? HC_CAM_SENSOR[b.profile].x : 100.0;
    float switchIso = (b.profile >= 0) ? HC_CAM_SENSOR[b.profile].y : 0.0;
    float readE     = (b.profile >= 0) ? HC_CAM_SENSOR[b.profile].z : ReadNoise;
    float fullE     = (b.profile >= 0) ? HC_CAM_SENSOR[b.profile].w : FullWell * 1000.0;

    b.cfa   = (b.profile >= 0) ? (int)HC_CAM_CFA[b.profile].x : HC_CFA_BAYER;
    b.bleed = (b.profile >= 0) ? HC_CAM_CFA[b.profile].y : ChromaNoise;
    b.block = (b.profile >= 0) ? HC_CAM_CFA[b.profile].z : lerp(1.0, 2.0, saturate(Demosaic));
    b.xtalk = (b.profile >= 0) ? HC_CAM_GATE[b.profile].w : Crosstalk;

    // Column and row fixed pattern, which is the one sensor figure whose *sign* depends on the readout architecture
    // rather than its magnitude. The offset it models comes from column-parallel readout: one amplifier and one ADC
    // per column, each with its own bias, which is a CMOS arrangement. A CCD shifts every charge packet through a
    // single output amplifier and one off-chip converter, so it has no per-column electronics to leave an offset and
    // its pixel-to-pixel uniformity is excellent - both CCD bodies in the table are 0. A CMOS sensor samples the
    // reset level and subtracts it in the column (correlated double sampling), which cancels most of what is left,
    // so its residual is small rather than absent. Giving all fourteen bodies the old shared 0.2 was wrong twice
    // over: a 2024 phone wore a 1995 camcorder's streaks, and the camcorder never had them.
    b.colFpn = (b.profile >= 0) ? HC_CAM_FPN[b.profile].x : ColumnFpn;
    b.rowFpn = (b.profile >= 0) ? HC_CAM_FPN[b.profile].y : Banding;

    // Read noise, in two terms, because one number cannot be right at both ends of the ISO range:
    //
    //   the pixel's source follower - a constant in electrons, which steps down once when the conversion gain doubles
    //   at the dual-gain switch (0.7 is the shipped empirical factor, not a textbook 0.5)
    //   the downstream PGA and ADC - referred back to electrons it *shrinks* as the analog gain rises, which is the
    //   only reason input-referred read noise falls with ISO at all, and it stops shrinking where the analog gain runs
    //   out and every further ISO setting is digital.
    //
    //     sigma_read = sqrt(pixel^2 + (adc / gain)^2)
    //
    // Measured over darktable's 440 profiled bodies (see _dev/references/NOTES.md) the shape is flat, a step at the
    // switch, then a decline to roughly a third of base - and no further. A single readE multiplied per stop would
    // collapse toward zero at ISO 25600+, which is the failure this replaces: the ADC term freezes at the analog
    // ceiling and the pixel term is all that is left at the bottom.
    //
    // The pixel/ADC split is one class prior for every body rather than a per-body figure, because nothing measured
    // separates them. 0.43 pixel, sqrt(1 - 0.43^2) ADC sums to the body's own readE at base and puts the floor at
    // 0.43 x 0.7 = 0.30 of base once the switch has halved the pixel term - which is the ~0.3x both measured curves
    // settle at, and the reason the share is not a round 0.5. [ESTIMATE]
    //
    // Known deviation, deliberately not fitted away: at mid ISO this declines faster than the measured profiles do,
    // because a 1/gain ADC term has all of the decline and those profiles have some of it from in-camera noise
    // reduction (Sony applies light spatial NR in raw above ISO 3200). Erring towards less shadow noise at 3200 than
    // the sensor has is the safer direction of the two.
    const float HC_READ_PIX_SHARE = 0.43;
    const float HC_READ_ADC_ISO   = 6400.0;   // analog gain ceiling: above this, ISO is digital scaling only

    float pixE = readE * HC_READ_PIX_SHARE;
    float adcE = readE * sqrt(max(1.0 - HC_READ_PIX_SHARE * HC_READ_PIX_SHARE, 0.0));

    // Dual gain: past the switch the read path is quieter, which is the whole point of the design.
    if (switchIso > 0.0 && (float)ISO >= switchIso)
        pixE *= 0.7;

    float anaGain = max(min((float)ISO, HC_READ_ADC_ISO) / max(isoBase, 1.0), 1.0);

    b.readBase = readE;
    b.readE = sqrt(pixE * pixE + (adcE / anaGain) * (adcE / anaGain));
    b.gain  = max(fullE * (isoBase / max((float)ISO, 1.0)), 1.0);
    // Push is in stops, because everything it drives - dark current, amp glow, read noise - is a doubling per stop.
    // The linear form saturated at nine times base ISO, which is 3.17 stops, while the comment promised eight.
    b.push  = saturate(log2(max((float)ISO / max(isoBase, 1.0), 1.0)) / 8.0);

    // The demosaic quantum: neighbours inside one cell share most of their draw. A sensor with no colour filter
    // array has no interpolation to correlate, so its noise is per photosite and there is nothing for a blotch to
    // form over. Foveon stacks the colours in the same silicon; a 3CCD head puts each colour on its own sensor
    // through a dichroic prism, which is the one case where the phrase "3 x 410 k pixels" means three full-grained
    // monochrome arrays rather than one interpolated image. A 4 px quantum on either of them is a rainbow mosaic,
    // and it was the VX1000's most obviously wrong artifact.
    if (b.cfa == HC_CFA_FOVEON || b.cfa == HC_CFA_3CCD)
        b.block = 1.0;
    if (b.block < 1.0)
        b.block = 1.0;

    // Resolution, in both directions.
    //
    // Downwards - a body with more photosites than the frame has pixels, which is every modern one. A 24 MP body
    // packs eleven photosites into one 1080p pixel, so the noise at that output is 3.4x smaller than one
    // photosite's, which is why a phone at ISO 400 reads grainier than a full frame at the same print size. That
    // is b.sub, and binning needs no separate term - a 4-in-1 readout and a downscale are both just averaging more
    // sensor area into the same output pixel.
    //
    // Upwards - a body with fewer, which is the 1990s and the D16. Such a sensor cannot invent detail it never
    // resolved, so the frame is sampled *at the photosite grid* and stretched back out: cell is how many output
    // pixels one photosite covers, and above 1 nothing finer than a photosite may appear.
    //
    // The count comes from its own table, not from gate / pitch. Those are the rectangle the lens covers and the
    // die's own pitch, which is a different number wherever a body reads a window of its die (the D16) or bins its
    // output (the phone), and deriving the count in two places is how two figures drift apart. The grid then takes
    // this *frame's* aspect rather than the gate's: the frame is what is being sampled, and a grid of another shape
    // would need a crop that nothing else here models.
    float  mp       = (SensorMegapixels > 0.0) ? SensorMegapixels
                                               : ((b.profile >= 0) ? HC_CAM_MP[b.profile] : 24.0);
    float  sensorPx = max(mp, 0.05) * 1e6;
    float  bufferPx = (float)BUFFER_WIDTH * (float)BUFFER_HEIGHT;
    b.sub = (sensorPx > bufferPx) ? rsqrt(sensorPx / bufferPx) : 1.0;

    float  frameAspect = (float)BUFFER_WIDTH / max((float)BUFFER_HEIGHT, 1.0);
    float  sensorH     = sqrt(sensorPx / max(frameAspect, 1e-3));
    float2 sensorDim   = max(float2(sensorH * frameAspect, sensorH), float2(1.0, 1.0));
    b.cell = max(float2((float)BUFFER_WIDTH, (float)BUFFER_HEIGHT) / sensorDim, float2(1.0, 1.0));

    // ...and the multi-frame mode divides it again, because averaging N exposures is averaging N samples of the
    // same scene: the variance falls by N and the sigma by its root.
    b.sub *= rsqrt(max((float)StackFrames, 1.0));

    // A 2 px demosaic cell is sub-pixel once eleven photosites average into one output pixel, so the blotch
    // correlation fades toward fine grain exactly when the resolution ratio says it should.
    b.block = 1.0 + (b.block - 1.0) * b.sub;

    // The pipeline figures: a body carries its own, a Manual body uses the sliders. The two flags in the pipe table
    // are what keep "known to be absent" (no anti-aliasing filter) apart from "nobody has researched this" - a
    // zero and an unknown are opposite answers and one number cannot carry both.
    float4 pipe = (b.profile >= 0) ? HC_CAM_PIPE[b.profile] : float4(0.0, 0.0, 0.0, 0.0);
    float  olpf = (pipe.y > 0.5) ? pipe.x : OpticalLowPass;
    float  bits = (pipe.w > 0.5) ? (int)pipe.z : Bits;

    // What the delivered format does to colour resolution: DV keeps one Cb and one Cr per four luma samples, which is
    // the artifact a camcorder shows in broad daylight when the sensor itself is behaving. A Manual body has no
    // delivered format, so it keeps full colour resolution.
    b.subs = (b.profile >= 0) ? (int)(HC_CAM_DELIVER[b.profile].x + 0.5) : 1;
    b.ccd  = (b.profile >= 0) && HC_CAM_DELIVER[b.profile].z > 0.5;

    // ...and the four no manufacturer publishes. Every one of these is an [ESTIMATE] and says so at the table.
    float4 dark = (b.profile >= 0) ? HC_CAM_DARK[b.profile] : float4(0.0, 0.0, 0.0, 0.0);

    b.sharpen    = saturate(olpf) + ((b.profile >= 0) ? HC_CAM_CFA[b.profile].w : 0.0);
    b.olpf       = saturate(-olpf);
    b.bits       = bits;
    b.blackLevel = (b.profile >= 0) ? dark.x : BlackLevel;
    b.ampGlow    = (b.profile >= 0) ? dark.y : AmpGlow;
    b.clipKnee   = (b.profile >= 0) ? dark.z : ClipKnee;
    b.prnu       = (b.profile >= 0) ? dark.w : PhotoResponse;

    // The colour matrix pair. At calibration 0 these are the tables the generator rendered from the body's primaries -
    // exact inverses, so below clipping the two directions cancel to the last bit. Off zero, the forward matrix is
    // blended toward Adobe's measured response and the inverse is computed from the *blended* matrix, which is the
    // only way the pair stays a pair; the determinant and three crosses sit behind a uniform branch, so a preset that
    // leaves the control alone never pays for them.
    const int mp3 = max(b.profile, 0) * 3;

    b.fwd0 = HC_CAM_MAT[mp3 + 0];
    b.fwd1 = HC_CAM_MAT[mp3 + 1];
    b.fwd2 = HC_CAM_MAT[mp3 + 2];

    if (MatrixCalibration > 0.0)
    {
        b.fwd0 = lerp(b.fwd0, HC_CAM_MAT_CAL[mp3 + 0], MatrixCalibration);
        b.fwd1 = lerp(b.fwd1, HC_CAM_MAT_CAL[mp3 + 1], MatrixCalibration);
        b.fwd2 = lerp(b.fwd2, HC_CAM_MAT_CAL[mp3 + 2], MatrixCalibration);

        float3 c0  = float3(b.fwd0.x, b.fwd1.x, b.fwd2.x);
        float3 c1  = float3(b.fwd0.y, b.fwd1.y, b.fwd2.y);
        float3 c2  = float3(b.fwd0.z, b.fwd1.z, b.fwd2.z);
        float  det = dot(c0, cross(c1, c2));

        b.inv0 = cross(c1, c2) / det;
        b.inv1 = cross(c2, c0) / det;
        b.inv2 = cross(c0, c1) / det;
    }
    else
    {
        b.inv0 = HC_CAM_MAT_INV[mp3 + 0];
        b.inv1 = HC_CAM_MAT_INV[mp3 + 1];
        b.inv2 = HC_CAM_MAT_INV[mp3 + 2];
    }

    return b;
}

// The photosite this output pixel belongs to. When the sensor is coarser than the buffer, several pixels share one
// photosite, and every per-photosite draw has to be indexed by it: grain, PRNU and the column and row offsets are all
// properties of a photosite, so drawing frame-fine noise over a 480-line image is the one thing that gives a
// resolution drop away as a filter rather than as a sensor. cell is never below 1, so at 1:1 this is the pixel it
// was handed.
int2 PhotositeCoord(int2 p, SensorBody b)
{
    return int2(float2(p) / b.cell);
}

// The two matrix directions, each blended toward identity by matMix. Blending an inverse toward identity is the
// same statement as blending the matrix toward identity: at 0 the pair is identity in both directions, so the
// sensor stage is a no-op and the effect is the plain RGB model it started as.
float3 ToSensor(float3 v, SensorBody b)
{
    // The matrix blends toward identity by matMix, so at zero the stage is the identity: six dots and six
    // lerps to multiply by one. Tone Only and Matrix Strength 0 are the ordinary cases.
    if (b.matMix <= 0.0)
        return v;

    // The tables are Rec.709. An HDR10 buffer is Rec.2020, so the signal is crossed in here and back out in
    // ToDisplay: without it a saturated colour clips in the wrong photosite and a body's colour twist lands on
    // the wrong hue - silent, and it reads as a slightly odd grade rather than as a bug.
    float3 c7 = v;
#if HC_BUFFER_PQ
    c7 = HCColor_Rec2020ToSRGB(c7);
#endif

    // The pair was resolved in GetSensorBody, so this direction and ToDisplay cannot disagree about the matrix.
    float3 r0 = lerp(float3(1.0, 0.0, 0.0), b.inv0, b.matMix);
    float3 r1 = lerp(float3(0.0, 1.0, 0.0), b.inv1, b.matMix);
    float3 r2 = lerp(float3(0.0, 0.0, 1.0), b.inv2, b.matMix);

    return float3(dot(r0, c7), dot(r1, c7), dot(r2, c7));
}

float3 ToDisplay(float3 v, SensorBody b)
{
    if (b.matMix <= 0.0)
        return v;

    float3 r0 = lerp(float3(1.0, 0.0, 0.0), b.fwd0, b.matMix);
    float3 r1 = lerp(float3(0.0, 1.0, 0.0), b.fwd1, b.matMix);
    float3 r2 = lerp(float3(0.0, 0.0, 1.0), b.fwd2, b.matMix);

    float3 c7 = float3(dot(r0, v), dot(r1, v), dot(r2, v));
#if HC_BUFFER_PQ
    c7 = HCColor_SRGBToRec2020(c7);
#endif
    return c7;
}

// The clean frame the sensor sees, optically low-passed in linear light, at the exposure the shutter asks for.
// In linear light on purpose - averaging encoded values is a brightness curve, not a blur.
//
// The low-pass is two fetches, symmetric about the pixel. A bilinear read at a texel *corner* is the 2x2 box
// around that corner, so one read half a texel up and left is a box centred a quarter of a pixel away from the
// pixel it gets blended into: at the shipped -0.35 that dragged the whole image an eighth of a pixel up and
// left, against the depth buffer and every other effect, and further the harder the low-pass was set. A pair at
// Four corner reads average to the binomial [1 2 1] in both axes, centred exactly on the pixel - no phase shift,
// and no direction either. Two opposite corners are not enough: sampling at -half and +half in *both* axes lands
// on the main diagonal, which leaves the kernel
//
//     1/8 1/8  0
//     1/8 1/4 1/8
//      0  1/8 1/8
//
// - zero on one anti-diagonal, so the low-pass smooths along one diagonal and not the other, and a fence at
// 45 degrees keeps its aliasing in one direction. All four corners give 1/16 2/16 1/16 both ways, which is the
// isotropy the filter exists for. Two more fetches, only when the low-pass is on, and the centre weight is
// identical (1 - 3w/4), so the strength does not move.
// One box average over a photosite's footprint: an m x m grid of bilinear reads across the cell, equally weighted.
// Each read is a 2 x 2 average, so m taps per axis cover about 2m pixels between them - which is why the tap count
// has to follow the cell instead of being fixed. Four taps spread over an 8 px cell land on alternate pixels and
// leave a hole in the middle of the kernel, and a hole is a ring: a double edge on every highlight rather than
// blur. Measured in one dimension, four taps are uniform to a 5 px cell and six to a 9, which is where the two
// counts below come from.
float3 CellBox(float2 uv, float2 texel, float2 cell, int m)
{
    float2 step = texel * cell / (float)m;
    float3 sum  = 0.0;

    for (int iy = 0; iy < m; ++iy)
    {
        for (int ix = 0; ix < m; ++ix)
        {
            float2 o = step * (float2((float)ix, (float)iy) - (float)m * 0.5 + 0.5);

            sum += SRGBToLinear(tex2Dlod(sBack, float4(uv + o, 0.0, 0.0)).rgb);
        }
    }

    return sum / (float)(m * m);
}

float3 SampleClean(float2 uv, float2 texel, float2 cell, float olpf, int subs)
{
    float gain = exp2(Exposure);
    float3 c;

    // The sensor is coarser than the frame, so integrate the photosite's footprint instead of point-sampling it.
    // That is the physically right operation as well as the one that looks right: a photodiode is an area
    // integrator with a 70-100 % fill factor, and point-sampling a 6 x 6 cell drops 35 of every 36 buffer pixels -
    // a mosaic of dropped pixels whose thin lines shimmer as they cross cells. The grid slides with the pixel
    // rather than snapping to the photosite, so the result is a low-pass of one photosite's width and not a mosaic
    // of flat squares.
    //
    // The optical low-pass rides along as a slightly wider box rather than a second filter: a blur finer than one
    // photosite has nowhere to show inside it, and this way the control still does something at every resolution.
    if (cell.x > 1.0)
    {
        // Four tiers, and every boundary was chosen by measuring the kernel against the thing it is supposed to
        // reproduce: a box of the photosite's own width, sampled at the same integer offsets. Mean squared error over
        // the taps, for the spans that actually occur:
        //
        //     span                      m=2      m=3      m=4      m=6      ships
        //     2.25  VX1000 @ 1080p     0.0001   0.0046   0.0001   0.0001   m=2
        //     3.00  VX1000 @ 1440p     0.0104   0.0000   0.0033   0.0069   m=3
        //     3.75  D16    @ 8K        0.1434   0.0056   0.0000   0.0008   m=4
        //     4.50  VX1000 @ 4K        0.1638   0.0185   0.0001   0.0003   m=4
        //     9.00  VX1000 @ 8K        0.2014   0.2222   0.0530   0.0035   m=6
        //
        // Three things fall out of that table, and each of them is a correction to a guess that looked reasonable:
        //
        //   * two taps are *identical* to four up to 2.5 and exact at 2.25, because their 1 g taps land on the same
        //     fractional positions; above 2.5 they ring (at 3.0 they read 0.375 0.250 0.375 - a dip in the centre) and
        //     by 4.0 they have holes in the coverage (0.5 0 0.5).
        //   * three taps are exact at exactly 3.0 - a cell/3 spacing puts every tap on a pixel centre, so the kernel is a
        //     uniform 3 x 3 box, which is the photosite itself - and are the best of the four from 2.75 to 3.05. Past
        //     that they concentrate too much weight in the centre and four taps win by two orders of magnitude.
        //   * four taps hold to 5 and six hold to 9, which is where the old two-tier cut already was.
        //
        // 3.0 is not a hypothetical: it is a 0.41 MP DV grid in a 1440p frame, which is the camcorder on a 1440p
        // monitor. The tier below would ring there and the tier above would be approximate; the 3-tap tier is exact.
        //
        // The two-tap tier exists because the old shader jumped straight from a point fetch to sixteen for anything
        // above 1.0: a 2.1 MP body in a 1080p frame is `cell = 1.007` and paid sixteen fetches and sixteen sRGB-to-
        // linear conversions for a sub-pixel blur, with a visible step against `cell == 1.0` on either side of the
        // threshold. Same result, a quarter of the cost.
        //
        // `cell` is square by construction - it is H / sensorH on both axes, because the sensor grid is built from the
        // frame's aspect - so passing a scalar span is exact rather than a collapse.
        float span = min(cell.x + olpf * 2.0, 9.0);

        c = (span > 5.0) ? CellBox(uv, texel, span.xx, 6)
          : (span > 3.05) ? CellBox(uv, texel, span.xx, 4)
          : (span > 2.5)  ? CellBox(uv, texel, span.xx, 3)
                          : CellBox(uv, texel, span.xx, 2);
    }
    else
    {
        c = SRGBToLinear(tex2Dlod(sBack, float4(uv, 0.0, 0.0)).rgb);

        if (olpf > 0.0)
        {
            float3 soft = 0.25 * (SRGBToLinear(tex2Dlod(sBack, float4(uv + float2(-texel.x, -texel.y) * 0.5, 0.0, 0.0)).rgb)
                                + SRGBToLinear(tex2Dlod(sBack, float4(uv + float2( texel.x, -texel.y) * 0.5, 0.0, 0.0)).rgb)
                                + SRGBToLinear(tex2Dlod(sBack, float4(uv + float2(-texel.x,  texel.y) * 0.5, 0.0, 0.0)).rgb)
                                + SRGBToLinear(tex2Dlod(sBack, float4(uv + float2( texel.x,  texel.y) * 0.5, 0.0, 0.0)).rgb));

            c = lerp(c, soft, olpf * 0.5);
        }
    }

    // The format's colour resolution, and the one artifact every one of these camcorders actually shows in daylight.
    // 4:1:1 keeps one Cb and one Cr per four luma samples, so colour bleeds sideways across four pixels while luma
    // edges stay exactly as sharp as the detail circuit left them - which is why DV footage looks soft in colour and
    // crisp in brightness, and why a chroma-only low-pass reads as the format rather than as a blur.
    //
    // Two honest caveats. It runs *here*, at the sensor's input, because a chroma average needs neighbours and this
    // effect has no pass that already holds processed ones: the real encoder sits after the matrix, the knee and the
    // detailing, so the smearing arrives at the picture slightly before the stages that would have preceded it. And
    // the taps are single fetches rather than integrated cells: chroma is being low-passed by definition, so its own
    // aliasing is hidden inside the blur that the format applies to it anyway.
    const float y = dot(c, LUMA);

    if (subs > 1)
    {
        float2 cc = 0.0;
        float  f  = (float)subs;

        // One tap per luma sample, one luma sample per photosite, so the box is `subs` photosites wide.
        for (int i = 0; i < subs; ++i)
        {
            float2 o = texel * cell * ((float)i - (f * 0.5 - 0.5));
            float3 s = SRGBToLinear(tex2Dlod(sBack, float4(uv + float2(o.x, 0.0), 0.0, 0.0)).rgb);
            float  ys = dot(s, LUMA);

            cc += float2(s.r - ys, s.b - ys);
        }

        cc /= f;

        // Back to RGB from this pixel's luma and the box's colour difference. Exact, not approximate: Cr is R - Y and
        // Cb is B - Y, so two channels are the definition and the third follows from the luma identity.
        c.r = y + cc.x;
        c.b = y + cc.y;
        c.g = (y - LUMA.r * c.r - LUMA.b * c.b) / LUMA.g;
    }

    // A dark pixel next to a saturated edge: the averaged colour difference is large, so the reconstruction pushes green
    // or blue negative, and clamping that to zero keeps the positive red lobe - which *raises* the pixel's luminance
    // into a coloured fringe along the edge. Luma is supposed to be untouched by chroma subsampling, so put it back:
    // rescale to the luma this pixel came in with. When nothing was clamped the sum is already y and this is exactly
    // one, so the 1:1 path and every non-subsampled body are unaffected.
    c = max(c, 0.0);

    if (subs > 1 && y > 1e-5)
        c *= y / max(dot(c, LUMA), 1e-6);

    return c * gain;
}

// Does anything need the noisy frame as an *image*? Two things do: the ISP sharpening needs its neighbours'
// noise, and the CCD smear needs a column statistic of the frame. Everything else here is per-pixel, so for a
// normal preset the noise runs inside the composite and the 16 MB intermediate is never written.
bool NeedsNoisyImage(SensorBody b)
{
    // Takes the body rather than resolving its own: both entry points need one anyway, and a second
    // GetSensorBody() per pixel is a second set of table lookups, a log2 and two rsqrts for the same struct.
    return (CcdSmear > 0.0 && b.ccd) || b.sharpen > 0.0;
}

// The body's whole sensor, for one pixel: light in, scene-linear light out, plus the noise magnitude the debug
// view shows. Both callers pass the clean colour and the pixel coordinate, so the hash and the baked maps agree
// about where they are whether this runs in the noise pass or in the composite - which is what keeps the fused
// path and the two-pass path the same picture.
float3 SensorSample(float3 lin, float2 uv, int2 p, SensorBody b, out float noiseMag)
{
    // Every draw below is per photosite rather than per frame pixel. At 1:1 that is the same integer; below the
    // frame's resolution several pixels share a photosite and therefore have to share its grain, its gain and its
    // column offset, or the image is a clean 4K picture wearing 4K noise.
    const int2 sp = PhotositeCoord(p, b);

    // 1. Into the space the wells live in. With the matrix off this is identity, and the whole stage is the
    //    plain RGB model it started as.
    float3 s = ToSensor(max(lin, 0.0), b);

    // 1b. White balance where a camera applies it: gains on the sensor signal, before the wells. Two consequences
    //     that are the point: a channel pushed up by a tungsten setting also runs out of headroom sooner, and the
    //     matrix that follows sees a balanced signal rather than an unbalanced one. Normalized so 6500 K with no
    //     tint is exactly inert.
    //
    //     Spaced in mireds, and keeping the control's own convention - the tooltip's 'higher is warmer', so 2000 K
    //     is the cool end. What mireds fix is the spacing: a colour temperature difference is proportional to 1/T,
    //     so stepping linearly in kelvin spends the same 0.154 of the range on 2000 to 3000 as on 11000 to 12000,
    //     where the first is twenty times the colour change. Every camera's kelvin slider is spaced this way, which
    //     is why equal steps feel equal. Measured: 3000 to 2000 K moves 0.48 of the range, 12000 to 11000 moves
    //     0.02, and linearly in kelvin both move 0.154.
    //
    //     Normalised by the gain's own luma so a white balance cannot change the exposure along with the colour -
    //     the point of moving white balance onto the sensor signal is that the wells see it, not that the frame
    //     gets darker. At 6500 K with no tint the gain is exactly one and none of this runs.
    //     Folded, because this runs once per pixel: 0.30 * tWB is one reciprocal and one mad
    //     (-866.66666 = 0.3e6 / 346.154, 0.13333333 = 0.3 * 153.846 / 346.154), and clamping the
    //     scaled value to +-0.3 is the same statement as clamping tWB to +-1. sopt found the fold worth
    //     40 % of the statement and could only get there by deleting the two guards, which stay.
    float rwb   = rcp(max(WhiteBalance, 1.0));
    float wr    = clamp(mad(-866.66666, rwb, 0.13333333), -0.30, 0.30);
    float3 wb   = float3(1.0 + wr, 1.0 - 0.20 * Tint, 1.0 - wr);
    s *= wb / max(dot(wb, LUMA), 1e-3);

    // 2. Electrons at this ISO, then the sensor's own gain pattern. Both static maps are fetched once: photo
    //    response scales the signal, dark current offsets it later. The strips come with them, because they now carry
    //    two different things - a per-column gain applied to the signal here and a per-column offset added after the
    //    noise below.
    const bool   strips  = (b.colFpn > 0.0 || b.rowFpn > 0.0);
    float3 fpnTex = (b.prnu > 0.0 || b.blackLevel > 0.0) ? FpnTexel(sp) : float3(0.5, 0.5, 0.5);
    float3 colStrip = strips ? StripTexel(sp.x, 0) : float3(0.5, 0.5, 0.5);
    float3 rowStrip = strips ? StripTexel(sp.y, 1) : float3(0.5, 0.5, 0.5);
    float3 e      = max(s, 0.0) * b.gain;

    // Against the body's own figure, not the Manual slider: PhotoResponse is the Manual body's, and it is 0 by
    // default - so reading it here meant no preset body's photo-response ever applied at all.
    //
    // The 0.04 sets the scale, and the number it produces is an *amplitude*, not a deviation: a table figure of 1.0 is
    // a uniform +-2 % of gain, whose standard deviation is 2/sqrt(3) = 1.15 %. That sigma is what EMVA 1288 reports as
    // S_g (0.13-1.6 % across the parts surveyed), so the 0.2-0.8 the bodies carry is 0.23-0.92 % sigma - inside the
    // band, not at its edge. Comparing the peak to the deviation is the mistake this note exists to prevent.
    if (b.prnu > 0.0)
        e *= 1.0 + (fpnTex.r - 0.5) * (0.04 * b.prnu);

    // The column's own *gain*, from the strip's green channel: a white series centred on 0.5, so (g - 0.5) is a
    // zero-mean per-column multiplier and costs no extra fetch. The offset below only shows in the shadows, because an
    // offset is a fixed number of electrons against a signal that grows; a gain error shows in the midtones and
    // highlights instead, so a column-parallel readout leaves a stripe that is dark at one end of the exposure range
    // and bright at the other. That is isetcam's `column prnu` (sensorGet.m), which this did not have.
    if (b.colFpn > 0.0)
        e *= 1.0 + (colStrip.g - 0.5) * (0.015 * b.colFpn);

    // 2b. Dark current and amp glow, in electrons, before the noise and before the well. Both are thermal charge
    //     that accumulated in the well during the exposure, so both carry shot noise of their own and both count
    //     toward saturation. Added after the noise and after the clip - which is where they were - they were a
    //     mathematically clean pedestal that could never saturate: no sensor has one. Uneven per channel on
    //     purpose, since the dark current of a real sensor is (it is what puts the magenta bias in a long
    //     exposure), and modulated by the baked dark-current map rather than being flat.
    //
    //     Amp glow is *not* a vignette. It is the readout amplifier's own emission, so it is anchored to where that
    //     amplifier physically sits and falls off with distance from it - one corner, not a symmetric ramp that
    //     brightens all four. This used to be `dot(abs(uv - 0.5), ...)`, which put the same glow in every corner and
    //     none anywhere else: a radial mask that no sensor produces. The anchor is a convention (nobody publishes a
    //     per-body amp-glow map), the falloff is not - it is tight, because the emission falls off within a small
    //     part of the frame, and squared in the exponent so it does not wash the middle.
    const float2 HC_AMP_SEAT = float2(0.88, 0.88);   // where the output amplifier sits, in uv
    const float2 ampV = uv - HC_AMP_SEAT;
    float  glow  = exp(-dot(ampV, ampV) * 30.0);     // squared distance directly: `length` then squaring it is a sqrt for nothing
    // Not guarded on `b.ampGlow > 0.0`: the multiply below already zeroes it, and a ternary compiles to a select,
    // which computes the exp anyway. Only a `[branch]` would skip it, for one SFU op.

    //     The 0.010 is *not* a thermal figure and no source backs it: research found nobody publishes black level as a
    //     function of ISO gain or of temperature (EMVA 1288's offset is a constant regression term, deliberately, because
    //     it absorbs DC restoration). At 8 stops of push with BlackLevel 2.0 it puts a twentieth of a unit of signal
    //     under the shadows, which reads as the magenta lift a pushed frame has. Dark current proper - 0.6 to 16 e/pix/s
    //     at 25 C - is under one electron in a video frame, so what this models is a *pedestal*, and the name in the
    //     database is the only thing still calling it dark current.
    float3 darkE = (b.blackLevel * b.push * float3(0.010, 0.008, 0.013) * (0.5 + fpnTex.g)
                  + b.ampGlow * b.push * 0.010 * glow) * b.gain;

    // 3. Shot and read noise, one Gaussian per channel. The variances add, so the two sources are one draw:
    //    sigma = sqrt(e + read^2), which is the paper's formula and the reason there is no Poisson loop here.
    //    Two Box-Muller pairs carry three channels; the frame seed is what makes the draw different every frame.
    float3 n3 = 0.0;

    if (NoiseAmount > 0.0)
    {
        // Inside the guard: three square roots and the read-noise term for a draw that is about to be
        // multiplied by zero.
        float3 sigmaE = sqrt(max(e + darkE, 0.0) + b.readE * b.readE);
        const uint seed = FrameSeed();
        const float2 rg = ValueGauss2(sp, b.block, seed);
        const float2 bb = ValueGauss2(sp + int2(19, 7), b.block, seed + 1u);

        // Divided by the photosite averaging: the variance adds over those photosites and the signal sums, so
        // the ratio falls by its square root.
        n3 = float3(rg.x * sigmaE.r * b.bleed, rg.y * sigmaE.g, bb.x * sigmaE.b * b.bleed) * b.sub;
    }

    noiseMag = saturate(dot(abs(n3 / b.gain), LUMA) * 40.0);

    float3 noisy = e + darkE + n3 * NoiseAmount;

    // 4. The readout's own offsets, in electrons, from the baked strips: the ADC bank's per-column offset with
    //    its slow drift, and the row offset. Static on purpose - this is the chip, not the frame - and one scalar
    //    for all three channels, because it is one amplifier's offset. Read from the fetches step 2 already made.
    if (strips)
    {
        float  fpn      = (colStrip.r - 0.5) * 2.0 * b.colFpn + (colStrip.b - 0.5) * b.colFpn
                        + (rowStrip.r - 0.5) * 2.0 * b.rowFpn + (rowStrip.b - 0.5) * b.rowFpn;
        // The 8.0 anchors the table to electrons: at readE 2 e- a figure of 0.25 comes out as about 4 e- of column
        // offset, and EMVA 1288 puts DSNU between 0.2 and 22 e- across the parts surveyed (one datasheet's 21.7 e- sits
        // at the top of that band). The table's range of 0 to 0.35 therefore spans 0 to ~6 e- - inside the band, at the
        // quiet end, which is what a sorted CMOS row should be.
        // b.readBase, not b.readE: DSNU is a fixed offset in electrons, and it is *output*-referred structure -
        // measured on IMX265 it grows from 1.4 LSB at 2 dB of gain to 60 LSB at 24 dB. Scaling it by the ISO-
        // dependent read noise made the streaks fade as ISO rose, which is backwards.
        noisy += fpn * b.readBase * 8.0;
    }

    // 5. Back to scene-referred units inside the sensor space, where the wells saturate. Each channel runs out of
    //    its own headroom, so which one clips first is the body's matrix talking: a blown red and a blown blue
    //    are different colours on different cameras, and that is the whole point of clipping here.
    float3 v    = max(noisy / b.gain, 0.0);
    float  k    = lerp(1.0, 0.35, saturate(b.clipKnee));
    float3 hard = min(v, k);
    float3 over = max(v - k, 0.0) / max(1.0 - k, 1e-4);
    v = hard + (1.0 - k) * (1.0 - exp(-over));

    // 6. Colour crosstalk between photodiodes, still in sensor space and before any tone curve: each channel
    //    keeps 1 - 2k and takes k from either neighbour, which preserves white and pulls saturation toward
    //    luminance as k rises. That is a Foveon's colour mush against a modern CMOS's channel isolation.
    if (b.xtalk > 0.0)
        v = v * (1.0 - 2.0 * b.xtalk) + (v.gbr + v.brg) * b.xtalk;

    // 7. The ADC's quantisation, where the paper puts it: after conversion gain, before white balance and the
    //    colour matrix. The levels are counted against the well rather than against SDR white, so the step
    //    density is the sensor's - which is why an 8-bit body bands in the shadows and not in the highlights.
    if (b.bits > 0)
    {
        // Counted against the well, not against the knee: step 5 already maps the well onto 0..1, so the level count is
        // exp2(Bits) - 1 and dividing it by k inflated an 8-bit body to 728 levels that moved whenever ClipKnee did.
        float stepSize = exp2((float)b.bits) - 1.0;
        v = floor(v * stepSize + 0.5) / stepSize;
    }

    // 8. Back to display-referred light. Below clipping this is the inverse of step 1, so nothing has moved; above
    //    it, the difference is the body's own highlight colour.
    return ToDisplay(max(v, 0.0), b);
}

/*==============================================================================
    Pass 1 - the sensor, when something downstream needs it as an image

    Runs for two cases only - ISP sharpening and the CCD smear - and publishes the body for HC Auto Exposure
    while it is here, because that has to happen whether or not this pass has any work.
==============================================================================*/

[shader("compute")]
void SensorNoiseCS(uint3 tid : SV_DispatchThreadID)
{
    // The bounds test first: the dispatch is a full 8x8 grid over the buffer, so on the ten presets that do not need
    // the intermediate most threads are padding, and they should not resolve a body on their way out.
    if (tid.x >= BUFFER_WIDTH || tid.y >= BUFFER_HEIGHT)
        return;

    // One resolution of the body, used for the publish and for the work. Resolving it twice - once for the row to
    // publish and once for the pixels - was two calls that had to agree by construction rather than by sharing.
    SensorBody b = GetSensorBody();

    // The body and its stamp. A <1,1,1> dispatch for two numbers would cost a pipeline barrier every frame, so
    // it rides the first thread of a pass that is dispatched anyway.
    if (all(tid.xy == 0u))
    {
        // The resolved body *row*, not the combo item. Two consumers read this: HC Auto Exposure, which
        // indexes its own one-row-per-body table with it, and HC Camera Link, which takes the gate from it when
        // Sensor Gate is From Sensor Body. Both want a row - -1 for no body - and publishing the item meant the
        // gate was read one row along, so a Neutral body used ARRI's 28.25 x 18.17 open gate for every millimetre
        // figure in the lens maths.
        // The row is published *plus one*, so that an unwritten texel - which is (0, 0, 0, 0) - means "this technique
        // is not running" rather than "body row 0". Neutral is a row a suite can genuinely choose, and Manual is -1,
        // so with a plain row in .x a disabled effect was indistinguishable from a Neutral one: HC Auto Exposure metered
        // with Neutral's headroom and HC Camera Link took Neutral's gate. ReShade does not clear a shared texture when
        // a technique is switched off either, so the value can also be a body that was live twenty frames ago - which
        // is what the stamp in .y is for, and readers now check it instead of trusting .x.
        tex2Dstore(stHC_SensorBody, int2(0, 0),
                   float4((float)(b.profile + 1), (float)(HC_FRAMECOUNT & HC_CAM_STAMP_MASK), 0.0, 0.0));
    }

    if (!NeedsNoisyImage(b))
        return;

    int2   p     = int2((int)tid.x, (int)tid.y);
    float2 uv    = (float2(p) + 0.5) * float2(BUFFER_RCP_WIDTH, BUFFER_RCP_HEIGHT);
    float2 texel = float2(BUFFER_RCP_WIDTH, BUFFER_RCP_HEIGHT);

    float  noiseMag;
    float3 lin = SensorSample(SampleClean(uv, texel, b.cell, b.olpf, b.subs), uv, p, b, noiseMag);

    // Alpha carries the noise that was added, so the debug view can show it on its own.
    tex2Dstore(stSensor, p, float4(lin, noiseMag));
}

/*==============================================================================
    Pass 2 - the CCD smear

    This used to give each column to a *single* thread that walked the whole of it: 1920 threads on a card with
    thousands of shader cores, each running a 540-iteration serial loop. That is not a reduction, it is a scan
    with the rest of the GPU watching. Eight slices of the column per group, combined in shared memory, give the
    same answer with the pass actually parallel - and every row is sampled now, where the serial version skipped
    half of them to go faster.

    Everything is additive or a maximum, so the combine is exact rather than approximate.
==============================================================================*/

#define SMEAR_SLICES 8

groupshared float  g_smearMax[64 * SMEAR_SLICES];
groupshared float  g_smearY  [64 * SMEAR_SLICES];
groupshared float  g_smearSum[64 * SMEAR_SLICES];
groupshared float3 g_smearC  [64 * SMEAR_SLICES];   // the colour at the peak, for the streak's tint

[shader("compute")]
void ColumnSmearCS(uint3 tid : SV_DispatchThreadID, uint3 gid : SV_GroupThreadID)
{
    // Uniform branch, so every thread in the group takes it or none does - which is what a barrier requires.
    // One resolution of the body, for both the gate and the threshold. The architectural invariant: only a
    // charge-transfer CCD can smear - a CMOS sensor reads a row at a time into its own amplifier, so a vertical
    // streak is not a thing it can produce at any setting.
    const SensorBody body = GetSensorBody();

    if (CcdSmear <= 0.0 || !body.ccd)
        return;

    // No early return past this point: a thread that exits before the barrier deadlocks its group, so the
    // padding columns clamp instead and only the store is guarded.
    uint col  = min(tid.x, (uint)max(BUFFER_WIDTH - 1, 1));
    uint slot = gid.x + gid.y * 64u;

    float  mx   = 0.0;
    float  my   = 0.0;
    float  wsum = 0.0;
    float3 mc   = 1.0;

    // Where *white* lands once the well has been soft-clipped, which is what "overflowed" means on this side of
    // the sensor. Step 5 maps a full well (v = 1) to k + (1 - k)(1 - 1/e): 0.916 at the shipped ClipKnee of 0.35
    // and 0.761 at 1.0. A fixed 0.95 in the mapped space therefore asked for 0.16 EV above white on one setting
    // and 1.6 EV on the other, and no SDR pixel could reach it at all - which is why nothing smeared.
    // The *body's* knee, not the slider: the wells clip at `b.clipKnee`, so a threshold computed from the Manual
    // slider's default is a threshold for somebody else's sensor. It used to read `ClipKnee` here while SensorSample
    // clipped with the per-body figure, and on a CCD whose row sets a different knee - the D16 at 0.20, the VX1000 at
    // 0.25 - the smear was triggered against a well top the pixels never reached, or reached only after they had
    // already rolled off.
    const float kClip   = lerp(1.0, 0.35, saturate(body.clipKnee));
    const float wellTop = kClip + (1.0 - kClip) * (1.0 - exp(-1.0));

    for (uint y = gid.y; y < (uint)BUFFER_HEIGHT; y += SMEAR_SLICES)
    {
        // Integer fetch: this loop runs BUFFER_HEIGHT / 8 times per column, and there is no filtering to be had at a
        // texel centre anyway.
        float3 sp = tex2Dfetch(sSensor, int2((int)col, (int)y)).rgb;

        // The peak channel, not the luma. The well that overflows is one photosite, and a saturated blue is the
        // clearest case of it: its luma is 0.07, so a blue specular blew its well, clipped and produced no smear
        // at all. Overflow is what any single channel has past the top.
        float over = max(max(sp.r, max(sp.g, sp.b)) - 0.95 * wellTop, 0.0);
        if (over > 0.0)
        {
            // The strongest row and where it is, not a centroid: two highlights in one column put the centroid
            // between them, which draws one smear in the dark gap and none on either light.
            if (over > mx)
            {
                mx = over;
                my = (float)y;
                mc = sp;
            }
            wsum += over;
        }
    }

    g_smearMax[slot] = mx;
    g_smearY  [slot] = my;
    g_smearSum[slot] = wsum;
    g_smearC  [slot] = mc;

    barrier();

    if (gid.y != 0u || tid.x >= (uint)BUFFER_WIDTH)
        return;

    float  tMax = 0.0, tY = 0.0, tSum = 0.0;
    float3 tC   = 1.0;
    [unroll]
    for (uint s = 0; s < SMEAR_SLICES; ++s)
    {
        uint i = gid.x + s * 64u;

        // Argmax across the slices, so the peak keeps its own row - and its own colour.
        if (g_smearMax[i] > tMax)
        {
            tMax = g_smearMax[i];
            tY   = g_smearY[i];
            tC   = g_smearC[i];
        }
        tSum += g_smearSum[i];
    }

    // Both statistics are per frame height: the peak is already a mapped value, and the total is divided by the row
    // count. Summing raw rows made the streak twice as bright at 4K, because the same scene then covers twice as
    // many of them - and a 200-row highlight put a fifth of white down the whole column at 1080p.
    // Normalised to its own peak: the streak's brightness comes from the overflow, and this is only which colour
    // the charge was.
    float3 tc = tC / max(max(tC.r, max(tC.g, tC.b)), 1e-4);

    tex2Dstore(stColumn, int2((int)tid.x, 0),
               float4(tMax, tY * BUFFER_RCP_HEIGHT, tSum * BUFFER_RCP_HEIGHT, 0.0));
    tex2Dstore(stColumn, int2((int)tid.x, 1), float4(tc, 0.0));
}

/*==============================================================================
    Pass 3 - the color science

    The camera's rendering of what the sensor produced. When the noise did not need a target of its own it is
    computed here instead, which is the whole point of the split: one pass and no round trip.
==============================================================================*/

float4 CameraColorInner(float4 vpos : SV_Position, float2 uv : TEXCOORD0) : SV_Target
{
    int2       p     = int2(vpos.xy);
    float2     texel = float2(BUFFER_RCP_WIDTH, BUFFER_RCP_HEIGHT);
    SensorBody b     = GetSensorBody();

    float3 lin;
    float  noiseMag;

    if (NeedsNoisyImage(b))
    {
        float4 sensor = tex2Dfetch(sSensor, p);

        lin      = sensor.rgb;
        noiseMag = sensor.a;
    }
    else
    {
        lin = SensorSample(SampleClean(uv, texel, b.cell, b.olpf, b.subs), uv, p, b, noiseMag);
    }

    if (DebugView == 1)
        return float4(noiseMag.xxx, 1.0);

    if (DebugView == 6)
    {
        // The static defects on their own, centred on mid-gray: red the photo-response map, green the column
        // strip, blue the row strip. The only view here that is the same every frame, which is how you tell a
        // fixed pattern from grain. At photosite coordinates, since that is what the pattern belongs to.
        const int2 sp = PhotositeCoord(p, b);
        float3 fpn = FpnTexel(sp).rgb;

        return float4(saturate(0.5 + float3(fpn.r - 0.5,
                                            StripTexel(sp.x, 0).r - 0.5,
                                            StripTexel(sp.y, 1).r - 0.5) * 2.0), 1.0);
    }

    // CCD vertical smear: charge overflowing a clipped photosite is dragged out along the column by the shift
    // register. The reduction pass found three things, and the effect needs all three - a smear is not one shape.
    //
    //   * the brightest overflow in the column and the row it is on: a local bleed around the light itself.
    //   * the column's total overflow: every row is read out through the same register, so the charge that
    //     passed through leaves a share on all of them, not on the rows near the light. This is the part that
    //     reads as a smear on a CCD and the part a centroid could not produce.
    //
    if (CcdSmear > 0.0 && b.ccd)
    {
        // Interline-transfer smear is a *datasheet figure in dB*: the dark-column signal relative to the illuminated
        // one, measured with a tenth of the frame lit. Published parts run -66 dB (0.05 %, an antiblooming interline
        // pixel), -88 dB (punchthrough readout) and -100 dB (a FIT light shield with a dual-channel register the full
        // height of the frame). So the dial is that figure rather than an arbitrary multiplier: 1.0 is -60 dB, worse
        // than any of the three and there for a look, 0.5 is -90 dB which is a good CCD, 0.53 is the -88 dB part and
        // 0.9 is -66 dB, the poor consumer part in the literature. Higher is worse, as the value itself is.
        //
        // The constant used to be 1.0, which at a tenth of the frame lit is **-20 dB** - forty decibels, two hundred
        // times, stronger than the worst part anybody published. That is why the streak read as a painted bar.
        const float SMEAR_DB       = lerp(-120.0, -60.0, saturate(CcdSmear));
        const float SMEAR_TRANSFER = 10.0 * pow(10.0, SMEAR_DB * 0.05);   // per-row share, from the ratio at f = 0.1

        // Row 0 at v = 0.25, row 1 at v = 0.75: two texels of a two-row texture.
        float4 col  = tex2Dlod(sColumn, float4(uv.x, 0.25, 0.0, 0.0));
        float3 tint = tex2Dlod(sColumn, float4(uv.x, 0.75, 0.0, 0.0)).rgb;
        float  d    = abs(uv.y - col.y);

        // Tinted by the light that overflowed, not by a constant. A fixed bluish tint put blue down the column of
        // a red neon, and the charge that produced the streak came from that neon's own photosites.
        //
        // Two terms with two different scales on purpose. The local bleed around the light is charge spreading between
        // neighbouring rows as it is clocked - blooming, not the column leak - so it keeps the dial as its weight. The
        // column-wide term is the quantity the datasheets specify, and that is the one the dB conversion governs.
        lin += (col.x * exp(-d * 14.0) * CcdSmear + col.z * SMEAR_TRANSFER) * tint;
    }

    // Edge enhancement: the sharpening a consumer body bakes in, and the thing the VX1000 is recognised by. It is
    // also the reason this pass reads the noisy image at all - a halo has to carry the grain around it. One step is
    // one *photosite*, not one frame pixel: the enhancement belongs to the ISP, which works on the grid the sensor
    // read out, and that is why a coarse body's edges glow a photosite wide instead of merely being soft.
    if (b.sharpen > 0.0)
    {
        float2 step = texel * b.cell;
        float3 blur = (tex2Dlod(sSensor, float4(uv + float2(step.x, 0.0), 0.0, 0.0)).rgb
                     + tex2Dlod(sSensor, float4(uv - float2(step.x, 0.0), 0.0, 0.0)).rgb
                     + tex2Dlod(sSensor, float4(uv + float2(0.0, step.y), 0.0, 0.0)).rgb
                     + tex2Dlod(sSensor, float4(uv - float2(0.0, step.y), 0.0, 0.0)).rgb) * 0.25;

        // Bounded, and symmetric in relative terms. The plain linear delta is asymmetric on a high-contrast edge:
        // the dark side falls through zero - a 0.1 against 4.0 clips to black, which is a dark halo where a camera
        // shows crispness - while the bright side has no ceiling at all. Clamping the delta to half the pixel
        // either way bounds both: that same edge keeps 0.1 -> 0.05 instead of 0.0, and the bright side keeps the
        // +49 % it had, so nothing that looked right moves.
        //
        // A log-ratio multiplier - lin * exp(k * log(lin / blur)) - is the obvious-looking symmetric form and is
        // worse: it grows with lin / blur rather than with the step, so at k = 1 it takes that edge's bright side
        // to +95 % (7.81 from 4.0) while only bringing the dark side to -63 %. Symmetry of *stops* is not symmetry
        // of amplitude when the two sides are three stops apart to begin with.
        float3 delta = (lin - blur) * b.sharpen * 2.0;
        lin = max(lin + clamp(delta, -0.5 * lin, 0.5 * lin), 0.0);
    }

    float contrast, toe, shoulder, saturation;

    if (b.profile >= 0)
    {
        float4 look = HC_CAM_LOOK[b.profile];

        contrast   = look.x;
        toe        = look.y;
        shoulder   = look.z;
        saturation = look.w;
    }
    else
    {
        contrast   = Contrast;
        toe        = Toe;
        shoulder   = Shoulder;
        saturation = Saturation;
    }

    // Tone Only means the tone curve and nothing else: the body's saturation is part of its colour twist, which
    // that view drops along with the matrix, so it must not come back in through the look.
    if (DebugView == 3)
        saturation = 1.0;

    // White balance and the body's matrix are behind us: both run in sensor space inside SensorSample, where the
    // wells are, so a channel clips after the balance and before the look. What is left here is the look itself.
    lin = max(lin, 0.0);

    // Tone: shoulder, then contrast about middle gray, then a toe lift that cannot touch white. Color Only skips
    // all three.
    if (DebugView != 2)
    {
        lin = lin / (1.0 + shoulder * lin);
        // Three log2 and three exp2 per pixel to multiply by one is the common case, since every preset body
        // ships contrast 1.0.
        if (abs(contrast - 1.0) > 1e-4)
            lin = 0.18 * pow(max(lin, 1e-6) / 0.18, contrast);
        // The toe lift, written so it leaves everything above white alone: saturate(lin) made the target 1.0 for any
        // HDR pixel and the lerp pulled it down to SDR white (4.0 became 3.25 at Toe 0.25). Identical on [0, 1].
        float3 toeX = saturate(lin);
        lin += toe * (toeX - toeX * toeX);
    }

    if (DebugView == 4)
    {
        // Stops from middle gray in the ARRI monitor's palette. The point is to read exposure, not to look nice.
        float st = log2(max(dot(lin, LUMA), 1e-6) / 0.18);
        float3 fc = (st < -4.0) ? float3(0.10, 0.05, 0.35)
                  : (st < -2.0) ? float3(0.10, 0.25, 0.75)
                  : (st <  0.0) ? float3(0.15, 0.55, 0.30)
                  : (st <  2.0) ? float3(0.85, 0.80, 0.20)
                  : (st <  4.0) ? float3(0.90, 0.45, 0.10)
                                : float3(0.90, 0.10, 0.10);
        return float4(fc, 1.0);
    }

    if (DebugView == 5)
    {
        // Zebra: any channel at or above display white, over a dimmed image so the framing stays readable. The
        // peak channel rather than the luma, because the sensor clips per channel: a saturated blue reads 0.07 by
        // luma and is the one case where the photographer most needs to know. Dimmed in linear light, so two stops
        // down stays two stops down on a PQ curve instead of turning into a different tone.
        float3 enc = LinearToSRGB(lin * 0.25);
        return (max(lin.r, max(lin.g, lin.b)) >= 0.98) ? float4(1.0, 0.0, 1.0, 1.0) : float4(enc, 1.0);
    }

    float luma = dot(lin, LUMA);
    lin = lerp(luma.xxx, lin, saturation);

    return float4(LinearToSRGB(lin), 1.0);
}

float4 CameraColorPS(float4 vpos : SV_Position, float2 uv : TEXCOORD0) : SV_Target
{
    return HCWarn(CameraColorInner(vpos, uv), uv);
}

/*==============================================================================
    Technique
==============================================================================*/

technique HC_DigitalSensor <
    ui_label = "HC Digital Sensor";
    ui_tooltip = "A camera body: sensor noise, color response and tone.\n\nPlace it after the lens effects, and leave its Exposure at zero while HC Auto Exposure runs.";
>
{
    pass SensorNoise
    {
        ComputeShader = SensorNoiseCS<8, 8, 1>;
        DispatchSizeX = (BUFFER_WIDTH  + 7) / 8;
        DispatchSizeY = (BUFFER_HEIGHT + 7) / 8;
        DispatchSizeZ = 1;
    }
    pass ColumnSmear
    {
        ComputeShader = ColumnSmearCS<64, 8, 1>;
        DispatchSizeX = (BUFFER_WIDTH + 63) / 64;
        DispatchSizeY = 1;
        DispatchSizeZ = 1;
    }
    pass CameraColor { VertexShader = PostProcessVS; PixelShader = CameraColorPS; }
}
