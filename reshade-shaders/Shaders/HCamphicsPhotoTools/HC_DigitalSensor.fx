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

      Resolution. The photosite is the unit, not the frame pixel: a body with more photosites than the frame has
      pixels averages them into one, and a body with fewer is sampled on its own grid and stretched back out, with
      the grain, the fixed pattern and the ISP's sharpening all at that pitch. HC_CAM_MP says which, one number
      per body.

      Color resolution is the recording format's, not the sensor's: DV keeps one Cb and one Cr per four luma
      samples, so a camcorder's color bleeds sideways while its brightness stays sharp. HC_CAM_DELIVER carries
      that factor per body.

    The order below is the order a sensor works in, from the ISET end-to-end model (Farrell, Catrysse and
    Wandell, 2012): scene light -> sensor-native RGB -> electrons -> static defects -> shot and read noise ->
    well -> quantisation -> display RGB. Three consequences:

      Clip where the wells are. Each photosite saturates against its own response, so the color of a blown
      highlight is the body's matrix talking - a Canon's red and a Sony's blue run out at different points. The
      pass goes into sensor space with the precomputed inverse, clips there, and comes back.

      Defects are static, noise is not. Photo-response and dark-current non-uniformity and the column and row
      offsets are baked into Textures/Sensor/*.png by _dev/tools/gen_sensor_fpn.py; shot and read noise is
      redrawn every frame from the hash.

      One pass, unless something needs the noisy image as an image. The ISP sharpening wants its neighbours'
      noise and the smear wants a column statistic, so the noise runs inside the color pass unless one of those
      is on; the 16 MB write plus 16 MB read per frame at 1080p is then the whole cost of the exception.

    Pipeline, 3 passes dispatched
        SensorNoise   full     noise and wells into TexSensor, and the body publish  - returns when unneeded
        ColumnSmear   W x 1    per-column overflow: peak, its row, total  - returns unless a CCD has CcdSmear > 0
        CameraColor   full     the color science, and the noise too when it was not needed above

    Needs no depth. Reads HC_CameraLink.fx for the missing-link warning and, in From Camera Link, for the body.

==============================================================================*/

#include "ReShade.fxh"
#include "ReShadeUI.fxh"
#include "HC_Camera.fxh"
#include "HC_SensorProfiles.fxh"
#include "HC_Color.fxh"

/*==============================================================================
    UI uniforms
==============================================================================*/

// Item 1, right after Manual: it is the control a user reaches for most. The bodies follow it, so their item is two
// more than their row.
#define HC_BODY_FROM_LINK   1
// Body row for a combo item: 0 is Manual (no body), 1 is the link, 2..14 are rows 0..12.
#define HC_BODY_ROW_FROM_ITEM(i) ((i) - 2)

uniform int CameraPreset <
    ui_type = "combo";
    ui_items = "Manual\0From Camera Link\0ARRI\0Canon C300\0Sony Venice\0Panasonic\0RED\0BMD 12K\0Hasselblad\0Fuji X-H2S\0Sigma Foveon\0Bolex D16\0Sony VX1000\0Google Pixel 9\0Sony FX3\0";
    ui_category = "Camera";
    ui_label = "Camera Preset";
    ui_tooltip = "From Camera Link follows HC Camera Link, or uses the manual sliders when the link is off or Manual; another body overrides it. A body replaces Contrast, Toe, Shoulder and Saturation with its own look.";
> = HC_BODY_FROM_LINK;

uniform float Exposure <
    ui_type = "slider"; ui_min = -4.0; ui_max = 4.0; ui_step = 0.01; ui_units = " EV";
    ui_category = "Camera";
    ui_label = "Exposure";
    ui_tooltip = "Brightens or darkens in EV before the sensor, which changes how much noise the shadows show. Keep at zero while HC Auto Exposure runs.";
> = 0.0;

uniform int ISO <
    ui_type = "drag"; ui_min = 100; ui_max = 12800; ui_step = 100;
    ui_category = "Camera";
    ui_label = "ISO";
    ui_tooltip = "Sensor gain. Each stop roughly doubles the visible grain.";
    ui_spacing = 4;
> = 400;

uniform float WhiteBalance <
    ui_type = "drag"; ui_min = 2000.0; ui_max = 12000.0; ui_step = 50.0; ui_units = " K";
    ui_category = "Camera";
    ui_label = "White Balance";
    ui_tooltip = "Color temperature in Kelvin. Higher is warmer; 6500 is neutral.";
> = 6500.0;

uniform float Tint <
    ui_type = "slider"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Camera";
    ui_label = "Tint";
    ui_tooltip = "Green to magenta balance, the second white balance axis. 0 is neutral.";
> = 0.0;

uniform float MatrixStrength <
    ui_type = "slider"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Color & Tone";
    ui_label = "Color Matrix";
    ui_tooltip = "Blend strength of the camera's color rendering: 0 is a plain standard render, 1 is the body's own color.";
> = 1.0;

// How much of the body's *measured* response replaces its published gamut. 0 is the manufacturer's own colour space -
// ARRI Wide Gamut, S-Gamut3.Cine, Hasselblad's measured primaries - and 1 is Adobe's DNG ColorMatrix, which is fitted
// to the sensor's broad spectral response instead of three idealised primaries. They are different objects: over the
// four bodies both sources cover they sit 0.16 to 0.31 rms apart (Sony FX3 closest at 0.16, Fuji widest at 0.31, see
// _dev/tools/matrix_check.py), so this is for seeing which one a body should be, not a default to leave off zero.
uniform float MatrixCalibration <
    ui_type = "slider"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Color & Tone";
    ui_label = "Matrix Calibration";
    ui_tooltip = "0 is the manufacturer's published gamut, 1 is Adobe's measured sensor response. Only the four bodies with a measured matrix move, and at Matrix Strength 1 nothing below clipping changes.";
> = 0.0;

uniform float Crosstalk <
    ui_type = "slider"; ui_min = 0.0; ui_max = 0.5; ui_step = 0.01;
    ui_category = "Color & Tone";
    ui_label = "Color Crosstalk";
    ui_tooltip = "How much color leaks between pixels. 0 keeps channels apart, 0.02 is a modern sensor, 0.18 is very mushy.";
> = 0.02;

uniform float Saturation <
    ui_type = "slider"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01;
    ui_category = "Color & Tone";
    ui_label = "Saturation";
    ui_tooltip = "Color intensity after the camera's color rendering. 1 is the body's own, 0 is monochrome.";
    ui_spacing = 4;
> = 1.0;

uniform float Contrast <
    ui_type = "slider"; ui_min = 0.5; ui_max = 2.0; ui_step = 0.01;
    ui_category = "Color & Tone";
    ui_label = "Contrast";
    ui_tooltip = "Slope around middle gray. Above 1 deepens the image, below 1 flattens it.";
> = 1.0;

uniform float Toe <
    ui_type = "slider"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Color & Tone";
    ui_label = "Toe";
    ui_tooltip = "Lifts the shadows while leaving black and white fixed. 0 is a clean black.";
> = 0.08;

uniform float Shoulder <
    ui_type = "slider"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01;
    ui_category = "Color & Tone";
    ui_label = "Shoulder";
    ui_tooltip = "Rolls highlights off gently instead of clipping them. 0 is a hard clip.";
> = 0.25;

uniform float ClipKnee <
    ui_type = "slider"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Color & Tone";
    ui_label = "Clip Knee";
    ui_tooltip = "How the sensor gives up: 0 clips hard like an old camcorder, 1 rolls the highlights off softly. A camera preset carries its own; this is the Manual body's.";
> = 0.35;

uniform float BlackLevel <
    ui_type = "slider"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Color & Tone";
    ui_label = "Black Pedestal";
    ui_tooltip = "Dark current: raises the black point unevenly and leans magenta as ISO rises. A camera preset carries its own; this is the Manual body's. Inert at the camera's base ISO.";
> = 0.18;

uniform float NoiseAmount <
    ui_type = "slider"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01;
    ui_category = "Noise";
    ui_label = "Noise Amount";
    ui_tooltip = "Scales both kinds of noise together, for taste. 1 is the physical amount for the ISO and sensor settings.";
> = 1.0;

uniform float ReadNoise <
    ui_type = "drag"; ui_min = 0.0; ui_max = 20.0; ui_step = 0.1; ui_units = " e-";
    ui_category = "Noise";
    ui_label = "Read Noise";
    ui_tooltip = "Base noise the sensor adds in the shadows, in electrons. Around 2 is a modern sensor, 8 an old one.";
> = 2.0;

uniform float FullWell <
    ui_type = "drag"; ui_min = 2.0; ui_max = 200.0; ui_step = 0.5; ui_units = " ke-";
    ui_category = "Noise";
    ui_label = "Full Well";
    ui_tooltip = "How many electrons one pixel holds, in thousands. Higher is cleaner and clips more softly.";
> = 45.0;

// Frames averaged by a multi-frame mode. Noise falls as the square root of the count, and averaging N draws of a
// static scene is one multiplication rather than N draws. 1 is a single exposure.
uniform int StackFrames <
    ui_type = "drag"; ui_min = 1; ui_max = 32; ui_step = 1;
    ui_category = "Noise";
    ui_label = "Stack Frames";
    ui_tooltip = "Frames averaged in a multi-frame mode. Noise falls as the square root: 12 frames is 3.5x cleaner. 1 is a single exposure.";
    ui_spacing = 4;
> = 1;

uniform float ChromaNoise <
    ui_type = "slider"; ui_min = 1.0; ui_max = 2.0; ui_step = 0.01;
    ui_category = "Noise";
    ui_label = "Chroma Noise";
    ui_tooltip = "How much noisier red and blue are than green. They catch a third of green's light and are brightened to match, so a raw file carries twice the color noise; 1 is a smoothed JPEG.";
> = 1.00;

uniform float Demosaic <
    ui_type = "slider"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Noise";
    ui_label = "Demosaic Blotch";
    ui_tooltip = "How much neighbors share their noise, which turns fine grain into color blotches. 0 is per pixel; 0.35 is a soft ISO 400 blotch, 1 is the reference body's two-pixel quantum.";
> = 1.00;

// The count the frame's pixel grid is built from. 0 is the body's own row: HC_CAM_MP holds the photosites each body
// delivers. The grid then takes *this frame's* aspect rather than the gate's, because the frame is what is being
// sampled - 0.41 MP at 16:9 is 854 x 480, not the 4:3 DV raster such a body recorded.
uniform float SensorMegapixels <
    ui_category = "Sensor";
    ui_type = "drag";
    ui_label = "Megapixels";
    ui_tooltip = "Below the frame's own pixel count, photosites integrate an area and stretch over several pixels, so 0.4 MP reads like DV and 100 MP like medium format. 0 is off (native): the body's own count.";
    ui_min = 0.0;
    ui_max = 120.0;
    ui_step = 0.1;
    ui_units = " MP";
> = 0.0;

uniform bool SpatialCfa <
    ui_category = "Sensor";
    ui_label = "Spatial CFA";
    ui_tooltip = "Samples one Bayer color per photosite and demosaics with a 5x5 kernel, for real color moire and correlated color noise. RGGB Bayer bodies only; X-Trans, RGBW, Foveon, 3CCD and quad-Bayer bypass it.";
> = false;

uniform bool Olpf4Spot <
    ui_category = "Sensor";
    ui_label = "Four-Spot OLPF";
    ui_tooltip = "Splits each sample into four linear-light taps half a photosite apart, suppressing above-Nyquist moire before the color filter array. On coarse photosites CellBox still integrates the footprint.";
> = false;

uniform float OpticalLowPass <
    ui_type = "slider"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Sensor";
    ui_label = "Micro Contrast";
    ui_tooltip = "Negative softens the sensor's own detail to stop aliasing, positive sharpens. A camera preset carries the body's own filter where one is known; the rest fall back to this.";
> = -0.35;

uniform float PhotoResponse <
    ui_type = "slider"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Sensor - Advanced";
    ui_category_closed = true;
    ui_label = "PRNU";
    ui_tooltip = "Photo-response non-uniformity: uneven per-pixel sensitivity in percent; real sensors sit near 0.5 to 1. A camera preset carries its own; this is the Manual body's. Fixed, not moving noise.";
> = 0.30;

uniform float ColumnFpn <
    ui_type = "slider"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Sensor - Advanced";
    ui_category_closed = true;
    ui_label = "Column FPN";
    ui_tooltip = "Vertical streaks from the column readout, usually very faint. A camera preset carries its own; this is the Manual body's. 0 clears them.";
> = 0.01;

uniform float Banding <
    ui_type = "slider"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Sensor - Advanced";
    ui_category_closed = true;
    ui_label = "Row FPN";
    ui_tooltip = "Fixed horizontal stripes in the shadows, as older sensors show. A camera preset carries its own figure; the number here is the Manual body's.";
    ui_spacing = 4;
> = 0.0;

uniform float AmpGlow <
    ui_type = "slider"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Sensor - Advanced";
    ui_category_closed = true;
    ui_label = "Amp Glow";
    ui_tooltip = "A bright corner from a warm amplifier, as long exposures show. A camera preset carries its own; this is the Manual body's. Grows with the ISO, like every other thermal term.";
> = 0.0;

uniform float CcdSmear <
    ui_type = "slider"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Sensor - Advanced";
    ui_category_closed = true;
    ui_label = "Vertical Smear";
    ui_tooltip = "Vertical streaks from clipped highlights, as a CCD shift register makes. The column term uses a datasheet smear figure: 0.5 is -90 dB and 1.0 is -60 dB; the local bloom is stylized. 0 skips the smear.";
> = 0.0;

uniform int Bits <
    ui_type = "drag"; ui_min = 0; ui_max = 16; ui_step = 1; ui_units = " bit";
    ui_category = "Sensor - Advanced";
    ui_category_closed = true;
    ui_label = "Bit Depth";
    ui_tooltip = "Reduces the sensor data to this many bits, as a cheap camera does. A camera preset carries its own; this is the Manual body's. 0 is off (native); 8 to 10 gives stepped shadows, below 8 posterizes.";
> = 0;

uniform int DebugView <
    ui_type = "combo";
    ui_items = "Final\0Sensor Noise\0Color Only\0Tone Only\0Fixed Pattern\0";
    ui_category = "Debug";
    ui_category_closed = true;
    ui_label = "Debug View";
    ui_tooltip = "Sensor Noise shows only the grain, Color Only and Tone Only isolate those stages, Fixed Pattern shows the static defects; false color and zebra live in HC Scopes.";
> = 0;

// Declared last so the Debug section sits at the bottom of the panel, not the top.
#include "HC_Debug.fxh"

// CCD smear trigger: the peak pre-clip sensor signal, in the shader's saturation-normalised units, at which a
// photosite counts as a highlight. The smear amplitude carried to the column pass is the full well signal, not
// the margin above this trigger; subtracting it would remove most of the datasheet-calibrated ratio near white.
#define HC_SMEAR_TRIGGER 0.95

/*==============================================================================
    Resources
==============================================================================*/

// The noisy frame, for the two cases that need it as an image: the ISP sharpening wants its neighbours' noise,
// and the CCD smear wants a column statistic of it. Everything else is computed inside the composite, so this
// target is written and read only for those two. RGBA16F because D3D11 has no typed UAV for R11G11B10F - the
// format is a constraint of the write, not a preference.
texture TexSensor { Width = BUFFER_WIDTH; Height = BUFFER_HEIGHT; Format = RGBA16F; };

// LINEAR on *both* filters. The ISP sharpening steps `texel * b.cell`, a fractional cell puts those
// `tex2Dlod(..., 0.0)` taps between texels, and lod == 0 is the one value D3D11 leaves to the implementation
// (magnification for lod < 0, minification for lod > 0), so a driver may take MinFilter and interpolate on one
// vendor while another snaps. The texture has no mip chain, so LINEAR costs nothing here. The sharpening's centre
// sample and every smear fetch are integer tex2Dfetch, which no filter setting affects.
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

// Pre-clip smear signal for the CCD detector. The datasheet smear figure is a ratio of illuminated charge, so the
// detector has to see the signal before the soft clip compresses it into display range. Only .x is used; RGBA16F is
// the safe typed-UAV format here (the same reason as TexSensor), and the amplitude is capped at 1.0 so half-float
// headroom is not a concern. The target is allocated even when no CCD smear runs, a known full-frame VRAM cost.
texture TexSmearOverflow { Width = BUFFER_WIDTH; Height = BUFFER_HEIGHT; Format = RGBA16F; };
sampler sSmearOverflow
{
    Texture   = TexSmearOverflow;
    AddressU  = CLAMP;
    AddressV  = CLAMP;
    MagFilter = POINT;
    MinFilter = POINT;
    MipFilter = POINT;
};
storage2D stSmearOverflow { Texture = TexSmearOverflow; };

// Two rows, one texel per column. Row 0 is the column's statistics - peak overflow, the row it is on, and its
// overflow per frame height - and row 1 is the colour of the strongest overflow, so a red light streaks red
// instead of the fixed blue-ish tint a constant gave every light. RGBA16F, not RG16F: a two-channel format drops
// the third silently, and that channel is the whole-column streak.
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
storage2D stHC_SensorBody { Texture = HC_SensorBody; };

/*==============================================================================
    Helpers
==============================================================================*/

// Weights follow the buffer: an HDR10 buffer is Rec.2020 while the sensor's matrices are Rec.709, so ToSensor and
// ToDisplay cross the primaries around them. Narrow-gamut weights on a wide-gamut signal is a hue-dependent error
// in every luminance here - the noise magnitude, the white balance, the saturation.
#if HC_BUFFER_PQ
static const float3 LUMA = float3(0.2627, 0.6780, 0.0593);
#else
static const float3 LUMA = float3(0.2126, 0.7152, 0.0722);
#endif

// What the back buffer holds, per ReShade: 0 unknown, 1 sRGB-encoded, 2 scRGB (already linear), 3 HDR10 (ST.2084
// code values in Rec.2020). Running the sRGB curves on an HDR buffer bends the transfer and clamps away the
// highlight headroom the whole effect models, so the transfer in HC_Color.fxh is called by its own name here -
// SRGBToLinear would be a lie on a PQ buffer.

// PCG-style integer hash: pure ALU, no VRAM, no tiling seam at any resolution, and no sin - which on a modern
// GPU is a multi-instruction sequence where this is three. Hashing integer pixel coordinates rather than a UV is
// also what lets the static parts (the baked maps, the strips) sit still while the temporal part steps.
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

// Two independent uniforms from one hash: pack the high and low 16-bit halves into the mantissas of two
// floats (1.0 + bits/65536), then subtract 1.0. Standard IEEE-754 bit-pattern construction, reimplemented
// with our PCG hash; it avoids one hash call per Gaussian corner.
float2 HashCell2(int2 cell, uint salt)
{
    uint v = PcgHash((uint)cell.x * 1973u + (uint)cell.y * 9277u + salt * 26699u);
    uint2 mantissa = uint2(v >> 16u, v & 0xFFFFu) << 7u;
    return asfloat(mantissa | 0x3F800000u) - 1.0;
}

// Shot and read noise are drawn fresh every frame; the fixed-pattern terms are not, which is what makes them look
// like a sensor rather than film grain. Frame count times an odd constant, so consecutive frames land far apart.
uint FrameSeed()
{
    return HC_FRAMECOUNT * 2654435761u;
}

// Box-Muller: two independent unit normals from one logarithm and one sine/cosine.
float2 Gauss2(float2 u)
{
    // log2 is one instruction and log is not; -2 ln u is -2 ln2 log2 u.
    float r = sqrt(-1.3862944 * log2(max(u.x, 1e-6)));
    float sn, cs;
    sincos(6.2831853 * u.y, sn, cs);

    return r * float2(cs, sn);
}

// Unit-variance Gaussians, correlated across a demosaic cell: real demosaicing correlates neighbouring draws rather
// than repeating them, and hashing the cell outright would tile the noise at the cell's pitch. The four corner
// *Gaussians* are drawn and then interpolated - blending the uniforms that feed Box-Muller instead gives a
// triangular distribution, so variance sinks toward the cell centre and a faint grid appears in smooth areas. The
// weights are renormalised by their L2 norm so the variance is 1 everywhere; block 1 takes the short path.
float2 ValueGauss2(int2 p, float block, uint seed)
{
    if (block <= 1.5)
        return Gauss2(HashCell2(p, 41u + seed));

    float2 g = float2(p) / block;
    int2   c = int2(floor(g));
    float2 f = g - float2(c);
    f = f * f * (3.0 - 2.0 * f);

    const float w00 = (1.0 - f.x) * (1.0 - f.y);
    const float w10 = f.x * (1.0 - f.y);
    const float w01 = (1.0 - f.x) * f.y;
    const float w11 = f.x * f.y;

    const float norm = rsqrt(max(w00 * w00 + w10 * w10 + w01 * w01 + w11 * w11, 1e-6));

    const float2 g00 = Gauss2(HashCell2(c + int2(0, 0), 41u + seed));
    const float2 g10 = Gauss2(HashCell2(c + int2(1, 0), 41u + seed));
    const float2 g01 = Gauss2(HashCell2(c + int2(0, 1), 41u + seed));
    const float2 g11 = Gauss2(HashCell2(c + int2(1, 1), 41u + seed));

    return (g00 * w00 + g10 * w10 + g01 * w01 + g11 * w11) * norm;
}


// CameraPreset 0 is Manual (-1, the sliders); 1 follows the link; 2.. map to rows 0..HC_CAM_PROFILE_COUNT-1.
int ProfileIndex()
{
    // -1 for the link's Manual, 0..12 for a body. floor, not a bare cast: HLSL truncates toward zero, so
    // (int)(-1.0 + 0.5) is 0 and the Manual sliders would never be read.
    const int fromLink = min((int)floor(HCCam_BodyIndex() + 0.5), HC_CAM_PROFILE_COUNT - 1);

    // Manual means no body: no matrix, no sensor curve, the Color controls alone.
    if (CameraPreset == 0)
        return -1;

    // From Camera Link follows the hub, and an explicit body here overrides it. The default item is From Camera Link,
    // so a suite that never touches this combo still has one control owning the whole camera - and an explicit choice
    // on this shader wins, which is the only reading that makes the other thirteen items do anything at all.
    //
    // From Camera Link with no link resolves to Manual (HC_CAM_DEF_BODY is -1).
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
    float colFpn;    // column fixed pattern, per body: CMOS residual, zero on a CCD (see the note below)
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
    // The colour matrix pair, resolved once per pixel so the two directions cannot disagree: a blended matrix and a
    // blended inverse are not an inverse pair, and below clipping that moves the picture.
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

    float isoBase   = (b.profile >= 0) ? HC_CAM_SENSOR[b.profile].x : 400.0;
    float switchIso = (b.profile >= 0) ? HC_CAM_SENSOR[b.profile].y : 3200.0;
    float readE     = (b.profile >= 0) ? HC_CAM_SENSOR[b.profile].z : ReadNoise;
    float fullE     = (b.profile >= 0) ? HC_CAM_SENSOR[b.profile].w : FullWell * 1000.0;

    b.cfa   = (b.profile >= 0) ? (int)HC_CAM_CFA[b.profile].x : HC_CFA_BAYER;
    b.bleed = (b.profile >= 0) ? HC_CAM_CFA[b.profile].y : ChromaNoise;
    b.block = (b.profile >= 0) ? HC_CAM_CFA[b.profile].z : lerp(1.0, 2.0, saturate(Demosaic));
    b.xtalk = (b.profile >= 0) ? HC_CAM_GATE[b.profile].w : Crosstalk;

    // Column and row fixed pattern: the offset models column-parallel readout - one amplifier and one ADC per
    // column, each with its own bias - so it is a CMOS residual that correlated double sampling only mostly
    // cancels, and it is zero on a CCD, which shifts every charge packet through one output amplifier.
    b.colFpn = (b.profile >= 0) ? HC_CAM_FPN[b.profile].x : ColumnFpn;
    b.rowFpn = (b.profile >= 0) ? HC_CAM_FPN[b.profile].y : Banding;

    // Read noise in two terms, because one number cannot be right at both ends of the ISO range: the pixel's source
    // follower, a constant in electrons that steps down at the dual-gain switch, and the downstream PGA and ADC,
    // which *shrink* as analog gain rises and freeze once the gain runs out and further ISO is digital:
    //
    //     sigma_read = sqrt(pixel^2 + (adc / gain)^2)
    //
    // 0.43/0.57 pixel/ADC is one class prior for every body, given nothing measured separates them; it puts the
    // floor at 0.43 x 0.7 = 0.30 of base, which is the ~0.3x the measured curves settle at, and the mid-ISO
    // decline is deliberately faster than measured rather than fitted away. [ESTIMATE]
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
    b.push  = saturate(log2(max((float)ISO / max(isoBase, 1.0), 1.0)) / 8.0);

    // The demosaic quantum: neighbours inside one cell share most of their draw. A sensor with no colour filter
    // array has no interpolation to correlate - Foveon stacks the colours in one silicon, a 3CCD head puts each
    // colour on its own die - so a 4 px quantum on either is a rainbow mosaic.
    if (b.cfa == HC_CFA_FOVEON || b.cfa == HC_CFA_3CCD)
        b.block = 1.0;

    // Resolution, in both directions. Downwards, a body with more photosites than the frame has pixels averages
    // them into one output pixel - that is b.sub, and binning needs no separate term. Upwards, a body with fewer
    // cannot invent detail, so the frame is sampled at the photosite grid and stretched back out.
    //
    // The count comes from its own table, not from gate / pitch: a body that windows its die (the D16) or bins its
    // output (the phone) has a different count from that division, and deriving two figures is how they drift. The
    // grid then takes this *frame's* aspect, because the frame is what is being sampled.
    float  mp       = (SensorMegapixels > 0.0) ? SensorMegapixels
                                               : ((b.profile >= 0) ? HC_CAM_MP[b.profile] : 24.0);
    float  sensorPx = max(mp, 0.05) * 1e6;
    float  bufferPx = (float)BUFFER_WIDTH * (float)BUFFER_HEIGHT;
    b.sub = (sensorPx > bufferPx) ? rsqrt(sensorPx / bufferPx) : 1.0;

    float  frameAspect = (float)BUFFER_WIDTH / max((float)BUFFER_HEIGHT, 1.0);
    float  sensorH     = sqrt(sensorPx / max(frameAspect, 1e-3));
    float2 sensorDim   = max(float2(sensorH * frameAspect, sensorH), float2(1.0, 1.0));
    b.cell = max(float2((float)BUFFER_WIDTH, (float)BUFFER_HEIGHT) / sensorDim, float2(1.0, 1.0));

    // ...and a multi-frame mode divides it again: averaging N exposures is N samples, so the sigma falls by a root.
    b.sub *= rsqrt(max((float)StackFrames, 1.0));

    // A 2 px demosaic cell is sub-pixel once eleven photosites average into one pixel, so the blotch fades.
    b.block = 1.0 + (b.block - 1.0) * b.sub;

    // The pipeline figures: a body carries its own, a Manual body uses the sliders. The two pipe flags keep "known
    // to be absent" (no anti-aliasing filter) apart from "nobody has researched this" - opposite answers that one
    // number cannot carry.
    float4 pipe = (b.profile >= 0) ? HC_CAM_PIPE[b.profile] : float4(0.0, 0.0, 0.0, 0.0);
    float  olpf = (pipe.y > 0.5) ? pipe.x : OpticalLowPass;
    float  bits = (pipe.w > 0.5) ? (int)pipe.z : Bits;

    // The delivered format's colour resolution: DV keeps one Cb and one Cr per four luma samples. A Manual body has
    // no delivered format, so it keeps full colour resolution.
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

    // The colour matrix pair. At calibration 0 these are the generated tables, exact inverses. Off zero the forward
    // matrix is blended toward Adobe's measured response and the inverse is recomputed from the *blended* matrix,
    // the only way the pair stays a pair - and it sits behind a uniform branch, so the default never pays for it.
    // Manual has no body, so it uses identity for both directions.
    if (b.profile >= 0)
    {
        const int mp3 = b.profile * 3;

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
    }
    else
    {
        b.fwd0 = float3(1.0, 0.0, 0.0);
        b.fwd1 = float3(0.0, 1.0, 0.0);
        b.fwd2 = float3(0.0, 0.0, 1.0);
        b.inv0 = b.fwd0;
        b.inv1 = b.fwd1;
        b.inv2 = b.fwd2;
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
    // At zero the six dots and six lerps are multiplying by one. Tone Only and Matrix Strength 0 are the ordinary
    // cases.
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
// The 1:1 low-pass is four corner reads, which average to the binomial [1 2 1] in both axes, centred exactly on the
// pixel: two opposite corners would land on the main diagonal and leave zeros on the other one, so the filter would
// smooth one diagonal and not the other.
//
// CellBox is one box average over the photosite's footprint: an m x m grid of bilinear reads, equally weighted. Each
// read is a 2 x 2 average, so m taps per axis cover about 2m pixels, which is why the tap count follows the cell -
// four taps over an 8 px cell land on alternate pixels, and a hole in a kernel is a ring, not a blur.
float3 CellBox(float2 uv, float2 texel, float2 cell, int m)
{
    float2 step = texel * cell / (float)m;
    float3 sum  = 0.0;

    for (int iy = 0; iy < m; ++iy)
    {
        for (int ix = 0; ix < m; ++ix)
        {
            float2 o = step * (float2((float)ix, (float)iy) - (float)m * 0.5 + 0.5);

            sum += HCColor_BufferToLinear(tex2Dlod(sBack, float4(uv + o, 0.0, 0.0)).rgb);
        }
    }

    return sum / (float)(m * m);
}

float3 SampleClean(float2 uv, float2 texel, float2 cell, float olpf, int subs)
{
    float gain = exp2(Exposure);
    float3 c;

    // Four bilinear taps on a square half a photosite wide (plus or minus a quarter photosite), decoded in linear light
    // before the color filter array sees it. Only the 1:1 path: on a coarse sensor the four-spot kernel would
    // replace CellBox and sample alternate pixels instead of integrating the photosite footprint.
    if (Olpf4Spot && cell.x <= 1.0)
    {
        float2 o = texel * cell * 0.25;
        c = 0.25 * (HCColor_BufferToLinear(tex2Dlod(sBack, float4(uv + float2(-o.x, -o.y), 0.0, 0.0)).rgb)
                  + HCColor_BufferToLinear(tex2Dlod(sBack, float4(uv + float2( o.x, -o.y), 0.0, 0.0)).rgb)
                  + HCColor_BufferToLinear(tex2Dlod(sBack, float4(uv + float2(-o.x,  o.y), 0.0, 0.0)).rgb)
                  + HCColor_BufferToLinear(tex2Dlod(sBack, float4(uv + float2( o.x,  o.y), 0.0, 0.0)).rgb));
    }
    // The sensor is coarser than the frame, so integrate the photosite's footprint instead of point-sampling it: a
    // photodiode is an area integrator, and point-sampling a 6 x 6 cell drops 35 of every 36 buffer pixels into a
    // mosaic whose thin lines shimmer as they cross cells. The grid slides with the pixel rather than snapping to
    // the photosite, so the result is a low-pass one photosite wide, not a mosaic of flat squares. The optical
    // low-pass rides along as a slightly wider box: a blur finer than one photosite has nowhere to show inside it.
    else if (cell.x > 1.0)
    {
        // Four tiers, every boundary chosen by measuring the kernel against a box of the photosite's own width
        // sampled at the same integer offsets - mean squared error over the taps:
        //
        //     cell width, Optical Low Pass 0                m=2      m=3      m=4      m=6      ships
        //     2.25  VX1000 @ 1080p                        0.0001   0.0046   0.0001   0.0001    m=2
        //     3.00  VX1000 @ 1440p                        0.0104   0.0000   0.0033   0.0069    m=3
        //     3.75  D16    @ 8K                           0.1434   0.0056   0.0000   0.0008    m=4
        //     4.50  VX1000 @ 4K                           0.1638   0.0185   0.0001   0.0003    m=4
        //     9.00  VX1000 @ 8K                           0.2014   0.2222   0.0530   0.0035    m=6
        //
        // Those "ships" figures are measured at zero low-pass. The shipped Micro Contrast of -0.35 widens the span
        // by 0.7, so a body that falls back to the slider ships the tier above its own cell: 2.25 gets m=3 (span
        // 2.95), 3.00 gets m=4 (3.70), 4.50 gets m=6 (5.20). Quality does not turn on it - the rows differ by
        // <= 0.01 either way - but a boundary moved back to "restore exactness" would change the default look.
        //
        // Two taps are exact at 2.25 and identical to four below 2.5, then ring (3.0 reads 0.375 0.250 0.375) and
        // open holes (0.5 0 0.5 at 4.0); three are exact at 3.0, where a cell/3 spacing puts every tap on a pixel
        // centre; four hold to 5 and six to 9. The two-tap tier is for a body just above 1.0 (cell 1.007 at
        // 1080p), where sixteen fetches for a sub-pixel blur is the wrong trade.
        //
        // `cell` is square by construction - H / sensorH on both axes - so a scalar span is exact, not a collapse.
        float span = min(cell.x + olpf * 2.0, 9.0);

        c = (span > 5.0) ? CellBox(uv, texel, span.xx, 6)
          : (span > 3.05) ? CellBox(uv, texel, span.xx, 4)
          : (span > 2.5)  ? CellBox(uv, texel, span.xx, 3)
                          : CellBox(uv, texel, span.xx, 2);
    }
    else
    {
        c = HCColor_BufferToLinear(tex2Dlod(sBack, float4(uv, 0.0, 0.0)).rgb);

        if (olpf > 0.0)
        {
            float3 soft = 0.25 * (HCColor_BufferToLinear(tex2Dlod(sBack, float4(uv + float2(-texel.x, -texel.y) * 0.5, 0.0, 0.0)).rgb)
                                + HCColor_BufferToLinear(tex2Dlod(sBack, float4(uv + float2( texel.x, -texel.y) * 0.5, 0.0, 0.0)).rgb)
                                + HCColor_BufferToLinear(tex2Dlod(sBack, float4(uv + float2(-texel.x,  texel.y) * 0.5, 0.0, 0.0)).rgb)
                                + HCColor_BufferToLinear(tex2Dlod(sBack, float4(uv + float2( texel.x,  texel.y) * 0.5, 0.0, 0.0)).rgb));

            c = lerp(c, soft, olpf * 0.5);
        }
    }

    // The format's color resolution, and the artifact these camcorders actually show in daylight: 4:1:1 keeps one Cb
    // and one Cr per four luma samples, so color bleeds sideways while luma edges stay as sharp as the detail circuit
    // left them. It runs *here*, at the sensor's input, because a chroma average needs neighbours and the real
    // encoder sits after the matrix, the knee and the detailing - so it arrives slightly early, and the taps are
    // single fetches because chroma is being low-passed by definition.
    const float y = dot(c, LUMA);

    if (subs > 1)
    {
        float2 cc = 0.0;
        float  f  = (float)subs;

        // One tap per luma sample, one luma sample per photosite, so the box is `subs` photosites wide.
        for (int i = 0; i < subs; ++i)
        {
            float2 o = texel * cell * ((float)i - (f * 0.5 - 0.5));
            float3 s = HCColor_BufferToLinear(tex2Dlod(sBack, float4(uv + float2(o.x, 0.0), 0.0, 0.0)).rgb);
            float  ys = dot(s, LUMA);

            cc += float2(s.r - ys, s.b - ys);
        }

        cc /= f;

        // Back to RGB from this pixel's luma and the box's color difference. Exact: Cr is R - Y and Cb is B - Y, so
        // two channels are the definition and the third follows from the luma identity.
        c.r = y + cc.x;
        c.b = y + cc.y;
        c.g = (y - LUMA.r * c.r - LUMA.b * c.b) / LUMA.g;
    }

    // A dark pixel next to a saturated edge: the averaged color difference pushes green or blue negative, and
    // clamping keeps the positive red lobe, which *raises* the pixel's luminance into a colored fringe. Luma is
    // supposed to be untouched by chroma subsampling, so rescale to the luma this pixel came in with - exactly one
    // when nothing was clamped, so the 1:1 path does not move.
    c = max(c, 0.0);

    if (subs > 1 && y > 1e-5)
        c *= y / max(dot(c, LUMA), 1e-6);

    return c * gain;
}

// Does anything need the noisy frame as an *image*? The ISP sharpening needs its neighbours' noise and the CCD
// smear a column statistic; everything else is per-pixel, so a normal preset never writes the 16 MB intermediate.
bool NeedsNoisyImage(SensorBody b)
{
    // Takes the body rather than resolving its own: a second GetSensorBody() per pixel is eight table reads, a log2
    // and two rsqrts for the same struct.
    return (CcdSmear > 0.0 && b.ccd) || b.sharpen > 0.0 || (SpatialCfa && b.cfa == HC_CFA_BAYER);
}

// The same gate from the profile row alone, for the early-out before GetSensorBody() resolves the matrices, ISO
// gains and resolution. Every field here has to mirror GetSensorBody() exactly: a mismatch either skips a pass
// the composite reads or forces the whole grid to pay for the body when nothing needs it.
bool NeedsNoisyImageProfile(int profile)
{
    const int cfa   = (profile >= 0) ? (int)HC_CAM_CFA[profile].x : HC_CFA_BAYER;
    const bool ccd  = (profile >= 0) && HC_CAM_DELIVER[profile].z > 0.5;
    const float4 pipe = (profile >= 0) ? HC_CAM_PIPE[profile] : float4(0.0, 0.0, 0.0, 0.0);
    const float  olpf = (pipe.y > 0.5) ? pipe.x : OpticalLowPass;
    const float  sharpen = saturate(olpf) + ((profile >= 0) ? HC_CAM_CFA[profile].w : 0.0);

    return (CcdSmear > 0.0 && ccd) || sharpen > 0.0 || (SpatialCfa && cfa == HC_CFA_BAYER);
}

// The body's whole sensor, for one pixel: light in, scene-linear light out, plus the noise magnitude the debug
// view shows. Both callers pass the clean color and the pixel coordinate, so the hash and the baked maps agree
// about where they are in the noise pass and in the composite alike - that is what keeps the two paths the same
// picture.
float3 SensorSample(float3 lin, float2 uv, int2 p, SensorBody b, out float noiseMag, out float overflowPre)
{
    // Every draw below is per photosite, not per frame pixel: below the frame's resolution several pixels share a
    // photosite and have to share its grain, gain and column offset, or the image is clean 4K wearing 4K noise.
    const int2 sp = PhotositeCoord(p, b);

    // 1. Into the space the wells live in. With the matrix off this is identity.
    float3 s = ToSensor(max(lin, 0.0), b);

    // 1b. White balance where a camera applies it: gains on the sensor signal, before the wells, so a channel pushed
    //     up by a tungsten setting also runs out of headroom sooner. Normalized by the gain's own luma, so 6500 K
    //     with no tint is exactly inert and no setting changes the exposure.
    //
    //     Spaced in mireds, because a color temperature difference is proportional to 1/T: stepping linearly in
    //     kelvin spends the same 0.154 of the range on 2000 to 3000 K as on 11000 to 12000 K, where the first is
    //     twenty times the color change. Every camera's kelvin slider is spaced this way.
    //
    //     Folded, because this runs once per pixel: 0.30 * tWB is one reciprocal and one mad (-866.66666, 0.13333333),
    //     and clamping the scaled value to +-0.3 is the same statement as clamping tWB to +-1. sopt's fold was worth
    //     40 % of the statement and only reachable by deleting these two guards, so the guards stay.
    float rwb   = rcp(max(WhiteBalance, 1.0));
    float wr    = clamp(mad(-866.66666, rwb, 0.13333333), -0.30, 0.30);
    float3 wb   = float3(1.0 + wr, 1.0 - 0.20 * Tint, 1.0 - wr);
    s *= wb / max(dot(wb, LUMA), 1e-3);

    // 2. Electrons at this ISO, then the sensor's own gain pattern. Both static maps are fetched once: photo
    //    response scales the signal, dark current offsets it later, and the strips carry both a per-column gain
    //    applied here and a per-column offset added after the noise.
    const bool   strips  = (b.colFpn > 0.0 || b.rowFpn > 0.0);
    float3 fpnTex = (b.prnu > 0.0 || b.blackLevel > 0.0) ? FpnTexel(sp) : float3(0.5, 0.5, 0.5);
    float3 colStrip = strips ? StripTexel(sp.x, 0) : float3(0.5, 0.5, 0.5);
    float3 rowStrip = strips ? StripTexel(sp.y, 1) : float3(0.5, 0.5, 0.5);
    float3 e      = max(s, 0.0) * b.gain;

    // Against the body's own figure, not the Manual slider: PhotoResponse is the Manual body's, so reading it here
    // would drop every preset body's photo-response. 0.04 makes a table figure of 1.0 a uniform +-2 % of gain, whose
    // sigma (1.15 %) is what EMVA 1288 reports as S_g - comparing that peak to a deviation is the easy mistake.
    if (b.prnu > 0.0)
        e *= 1.0 + (fpnTex.r - 0.5) * (0.04 * b.prnu);

    // The column's own *gain*, from the strip's green channel: a white series centred on 0.5, so (g - 0.5) is a
    // zero-mean per-column multiplier and costs no extra fetch. Where the offset below only shows in the shadows, a
    // gain error shows in the midtones, so a column-parallel readout leaves a stripe that is dark at one end of the
    // exposure range and bright at the other. That is isetcam's `column prnu` (sensorGet.m).
    if (b.colFpn > 0.0)
        e *= 1.0 + (colStrip.g - 0.5) * (0.015 * b.colFpn);

    // 2b. Dark current and amp glow, in electrons, before the noise and before the well: both are thermal charge
    //     that accumulated in the well, so both carry shot noise of their own and both count toward saturation.
    //     Uneven per channel on purpose - it is what puts the magenta bias in a long exposure.
    //
    //     Amp glow is *not* a vignette. It is the readout amplifier's own emission, so it is anchored where that
    //     amplifier sits and falls off from there - one corner, not a ramp that brightens all four. The anchor is a
    //     convention (nobody publishes a per-body amp-glow map); the tight, squared falloff is not.
    const float2 HC_AMP_SEAT = float2(0.88, 0.88);   // where the output amplifier sits, in uv
    const float2 ampV = uv - HC_AMP_SEAT;
    float  glow  = exp(-dot(ampV, ampV) * 30.0);     // squared distance directly: `length` then squaring it is a sqrt for nothing
    // Not guarded on `b.ampGlow > 0.0`: the multiply below already zeroes it, and a ternary compiles to a select,
    // which computes the exp anyway. Only a `[branch]` would skip it, for one SFU op.

    //     The 0.010 is *not* a thermal figure and no source backs it: nobody publishes black level as a function of
    //     ISO gain or temperature. Dark current proper - 0.6 to 16 e/pix/s at 25 C - is under one electron in a
    //     video frame, so what this models is a *pedestal*, which is why it reads as a magenta lift, not as noise.
    float3 darkE = (b.blackLevel * b.push * float3(0.010, 0.008, 0.013) * (0.5 + fpnTex.g)
                  + b.ampGlow * b.push * 0.010 * glow) * b.gain;

    // 3. Shot and read noise, one Gaussian per channel. The variances add, so the two sources are one draw:
    //    sigma = sqrt(e + read^2) - the paper's formula, and the reason there is no Poisson loop here. Two
    //    Box-Muller pairs carry three channels.
    float3 n3 = 0.0;

    if (NoiseAmount > 0.0)
    {
        // Inside the guard: three square roots and the read-noise term for a draw that is about to be
        // multiplied by zero.
        float3 sigmaE = sqrt(max(e + darkE, 0.0) + b.readE * b.readE);
        const uint seed = FrameSeed();
        const float2 rg = ValueGauss2(sp, b.block, seed);
        const float2 bb = ValueGauss2(sp + int2(19, 7), b.block, seed + 1u);

        // Divided by the photosite averaging: variance adds over those photosites and the signal sums.
        n3 = float3(rg.x * sigmaE.r * b.bleed, rg.y * sigmaE.g, bb.x * sigmaE.b * b.bleed) * b.sub;
    }

    noiseMag = saturate(dot(abs(n3 / b.gain), LUMA) * 40.0);

    float3 noisy = e + darkE + n3 * NoiseAmount;

    // 4. The readout's own offsets, in electrons, from the baked strips: the ADC bank's per-column offset with its
    //    slow drift, and the row offset. Static - this is the chip, not the frame - and one scalar for all three
    //    channels, because it is one amplifier's offset. Read from the fetches step 2 already made.
    if (strips)
    {
        float  fpn      = (colStrip.r - 0.5) * 2.0 * b.colFpn + (colStrip.b - 0.5) * b.colFpn
                        + (rowStrip.r - 0.5) * 2.0 * b.rowFpn + (rowStrip.b - 0.5) * b.rowFpn;
        // The 8.0 anchors the table to electrons: at readE 2 e- a table figure of 0.06 comes out as about 2 e- of
        // column offset, and the table's 0 to 0.06 spans 0 to ~2 e- - inside EMVA 1288's DSNU band (0.2 to 22 e-)
        // at the quiet end, which is what a sorted CMOS row should be.
        // b.readBase, not b.readE: DSNU is a fixed offset in electrons and *output*-referred structure - measured on
        // IMX265 it grows from 1.4 LSB at 2 dB of gain to 60 LSB at 24 dB - so scaling it by the ISO-dependent read
        // noise made the streaks fade as ISO rose, which is backwards.
        noisy += fpn * b.readBase * 8.0;
    }

    // 5. Back to scene-referred units inside the sensor space, where the wells saturate. Each channel runs out of
    //    its own headroom, so which one clips first is the body's matrix talking - the point of clipping here.
    float3 v    = max(noisy / b.gain, 0.0);
    float  k    = lerp(1.0, 0.35, saturate(b.clipKnee));

    // CCD smear is calibrated against the illuminated signal, not against display pixels and not against the margin
    // above a threshold. v is the pre-clip, saturation-normalised sensor signal (scene-referred at this ISO, not an
    // electron count; v = 1 is the model's clipping point). Trigger on the peak channel near saturation, but carry
    // the full well signal capped at 1.0 as the amplitude so the datasheet dB ratio is not reduced by the trigger.
    const float smearPeak = max(v.r, max(v.g, v.b));
    overflowPre = (smearPeak > HC_SMEAR_TRIGGER) ? min(smearPeak, 1.0) : 0.0;

    float3 hard = min(v, k);
    float3 over = max(v - k, 0.0) / max(1.0 - k, 1e-4);
    v = hard + (1.0 - k) * (1.0 - exp(-over));

    // 6. Colour crosstalk between photodiodes, still in sensor space and before any tone curve: each channel keeps
    //    1 - 2k and takes k from either neighbour, which preserves white and pulls saturation toward luminance.
    if (b.xtalk > 0.0)
        v = v * (1.0 - 2.0 * b.xtalk) + (v.gbr + v.brg) * b.xtalk;

    // 7. The ADC's quantisation, where the paper puts it: after conversion gain, and after the sensor-side white
    //    balance and matrix that 1b applies on purpose; before the display matrix. Levels are counted against the
    //    well rather than SDR white, which is why an 8-bit body bands in the shadows and not in the highlights.
    if (b.bits > 0)
    {
        // Counted against the well, not the knee: step 5 already maps the well onto 0..1, so dividing by k would
        // move the level count with ClipKnee.
        float stepSize = exp2((float)b.bits) - 1.0;
        v = floor(v * stepSize + 0.5) / stepSize;
    }

    // 8. Back to display-referred light. Below clipping this is the inverse of step 1; above it, the difference is
    //    the body's own highlight color.
    return ToDisplay(max(v, 0.0), b);
}

/*==============================================================================
    Spatial CFA - RGGB mosaic and Malvar-He-Cutler 5x5 demosaic

    Each photosite keeps one scalar channel, in sensor-native well-clipped units, so the mosaic and the 5x5
    reconstruction are the sensor's own color rather than a statistical approximation of it. Bayer RGGB only:
    X-Trans and Quad-Bayer need phase-specific weights/remosaicing and are not modeled here.
==============================================================================*/

#define CFA_TILE 20
groupshared float g_cfaTile [CFA_TILE * CFA_TILE];
groupshared float g_cfaNoise[CFA_TILE * CFA_TILE];
groupshared float g_cfaOverflow[CFA_TILE * CFA_TILE];

// One scalar Box-Muller draw at a photosite, independent of the RGB path's two-value draw.
float CfaNoise(int2 p, uint seed)
{
    return Gauss2(float2(HashCell(p, 41u + seed), HashCell(p + int2(37, 61), 47u + seed))).x;
}

// One photosite of the mosaic: the scene light goes through the matrix and white balance, then through the
// photosite's own PRNU, column gain, dark current, shot/read noise, fixed-pattern offsets and well clip. The
// scalar is in sensor-native scene units so the demosaic kernels sum to one on a flat field.
float CfaMosaicSample(int2 p, SensorBody b, out float noiseMag, out float overflowPre)
{
    const float2 texel = float2(BUFFER_RCP_WIDTH, BUFFER_RCP_HEIGHT);
    const float2 uv    = (float2(p) + 0.5) * texel;
    float3 lin = SampleClean(uv, texel, b.cell, b.olpf, b.subs);
    float3 s   = ToSensor(max(lin, 0.0), b);

    const float rwb = rcp(max(WhiteBalance, 1.0));
    const float wr  = clamp(mad(-866.66666, rwb, 0.13333333), -0.30, 0.30);
    const float3 wb = float3(1.0 + wr, 1.0 - 0.20 * Tint, 1.0 - wr);
    s *= wb / max(dot(wb, LUMA), 1e-3);

    const int cx   = p.x & 1;
    const int cy   = p.y & 1;
    const int chan = (cx == 0 && cy == 0) ? 0 : ((cx == 1 && cy == 1) ? 2 : 1);
    const float sv = (chan == 0) ? s.r : ((chan == 1) ? s.g : s.b);

    const bool   strips  = (b.colFpn > 0.0 || b.rowFpn > 0.0);
    const float3 fpnTex  = (b.prnu > 0.0 || b.blackLevel > 0.0) ? FpnTexel(p) : float3(0.5, 0.5, 0.5);
    const float3 colStrip = strips ? StripTexel(p.x, 0) : float3(0.5, 0.5, 0.5);
    const float3 rowStrip = strips ? StripTexel(p.y, 1) : float3(0.5, 0.5, 0.5);
    float e = max(sv, 0.0) * b.gain;

    if (b.prnu > 0.0)
        e *= 1.0 + (fpnTex.r - 0.5) * (0.04 * b.prnu);
    if (b.colFpn > 0.0)
        e *= 1.0 + (colStrip.g - 0.5) * (0.015 * b.colFpn);

    const float2 ampV = uv - float2(0.88, 0.88);
    const float  glow = exp(-dot(ampV, ampV) * 30.0);
    const float  darkC = (chan == 0) ? 0.010 : ((chan == 1) ? 0.008 : 0.013);
    const float  darkE = (b.blackLevel * b.push * darkC * (0.5 + fpnTex.g)
                        + b.ampGlow * b.push * 0.010 * glow) * b.gain;

    noiseMag = 0.0;
    float n = 0.0;
    if (NoiseAmount > 0.0)
    {
        const float sigmaE = sqrt(max(e + darkE, 0.0) + b.readE * b.readE);
        const float bleed  = (chan == 1) ? 1.0 : b.bleed;
        const float lw     = (chan == 0) ? LUMA.r : ((chan == 1) ? LUMA.g : LUMA.b);
        n = CfaNoise(p, FrameSeed()) * sigmaE * bleed * b.sub;
        noiseMag = saturate(abs(n / b.gain) * lw * 40.0);
    }

    float noisy = e + darkE + n * NoiseAmount;

    if (strips)
    {
        const float fpn = (colStrip.r - 0.5) * 2.0 * b.colFpn + (colStrip.b - 0.5) * b.colFpn
                        + (rowStrip.r - 0.5) * 2.0 * b.rowFpn + (rowStrip.b - 0.5) * b.rowFpn;
        noisy += fpn * b.readBase * 8.0;
    }

    float v = max(noisy / b.gain, 0.0);
    overflowPre = (v > HC_SMEAR_TRIGGER) ? min(v, 1.0) : 0.0;
    const float k = lerp(1.0, 0.35, saturate(b.clipKnee));
    const float hard = min(v, k);
    const float over = max(v - k, 0.0) / max(1.0 - k, 1e-4);
    return hard + (1.0 - k) * (1.0 - exp(-over));
}

float CfaTileAt(int lx, int ly, int dx, int dy)
{
    return g_cfaTile[(ly + dy) * CFA_TILE + lx + dx];
}

// Malvar-He-Cutler weights: alpha 1/2 for G at R/B, beta 5/8 for R/B at G, gamma 3/4 for R/B at the opposite
// site; every kernel sums to 8/8 so a flat field is unchanged.
float3 CfaDemosaic(int lx, int ly, int2 p)
{
    const float c  = CfaTileAt(lx, ly, 0, 0);
    const float n  = CfaTileAt(lx, ly, 0, -1);
    const float s  = CfaTileAt(lx, ly, 0,  1);
    const float w  = CfaTileAt(lx, ly, -1, 0);
    const float e  = CfaTileAt(lx, ly,  1, 0);
    const float nn = CfaTileAt(lx, ly, 0, -2);
    const float ss = CfaTileAt(lx, ly, 0,  2);
    const float ww = CfaTileAt(lx, ly, -2, 0);
    const float ee = CfaTileAt(lx, ly,  2, 0);
    const float nw = CfaTileAt(lx, ly, -1, -1);
    const float ne = CfaTileAt(lx, ly,  1, -1);
    const float sw = CfaTileAt(lx, ly, -1,  1);
    const float se = CfaTileAt(lx, ly,  1,  1);

    const float diag   = nw + ne + sw + se;
    const float gAtRB  = (4.0 * c + 2.0 * (n + s + w + e) - (nn + ss + ww + ee)) * 0.125;
    const float hG     = (5.0 * c + 4.0 * (w + e) - (ww + ee) - diag + 0.5 * (nn + ss)) * 0.125;
    const float vG     = (5.0 * c + 4.0 * (n + s) - (nn + ss) - diag + 0.5 * (ww + ee)) * 0.125;
    const float opp    = (6.0 * c + 2.0 * diag - 1.5 * (nn + ss + ww + ee)) * 0.125;

    const int cy = p.y & 1;
    const int cx = p.x & 1;
    if (cx == 0 && cy == 0) return float3(c, gAtRB, opp);
    if (cx == 1 && cy == 1) return float3(opp, gAtRB, c);
    if (cy == 0)            return float3(hG, c, vG);
    return float3(vG, c, hG);
}

/*==============================================================================
    Pass 1 - the sensor, when something downstream needs it as an image

    Runs for two cases only - ISP sharpening and the CCD smear - and publishes the body for HC Auto Exposure
    while it is here, because that has to happen whether or not this pass has any work.
==============================================================================*/

[shader("compute")]
void SensorNoiseCS(uint3 tid : SV_DispatchThreadID, uint3 gid : SV_GroupThreadID)
{
    // Resolve only the two fields the publish and the spatial gate need. The full body carries derived matrices,
    // log2/rsqrt and table lookups that early-out threads must not pay for; they still need the profile row for the
    // publish and the CFA type for the gate.
    SensorBody b;
    b.profile = ProfileIndex();
    b.cfa     = (b.profile >= 0) ? (int)HC_CAM_CFA[b.profile].x : HC_CFA_BAYER;

    // The body and its stamp. A <1,1,1> dispatch for two numbers would cost a pipeline barrier every frame, so
    // it rides the first thread of a pass that is dispatched anyway.
    if (all(tid.xy == 0u))
    {
        // The resolved body *row*, not the combo item: HC Auto Exposure indexes its one-row-per-body table with it,
        // and HC Camera Link takes the gate from it when Sensor Gate is From Sensor Body. Both want a row - -1 for
        // no body. The row is published *plus one*, so 0 means "Manual or not running yet" rather than "body row 0";
        // ReShade does not clear a shared texture when a technique is switched off, so .y carries the frame stamp and
        // readers check it.
        tex2Dstore(stHC_SensorBody, int2(0, 0),
                   float4((float)(b.profile + 1), (float)(HC_FRAMECOUNT & HC_CAM_STAMP_MASK), 0.0, 0.0));
    }

    // The mosaic is RGGB Bayer only; X-Trans, RGBW, Foveon, 3CCD and quad-Bayer must not be forced through it.
    const bool spatial = SpatialCfa && b.cfa == HC_CFA_BAYER;

    if (spatial)
    {
        b = GetSensorBody();
        const uint slot = gid.y * 16u + gid.x;
        const int2 origin = int2(tid.xy) - int2(gid.xy) - int2(2, 2);

        // 16x16 core plus a 2 px apron: 20x20 mosaic samples in groupshared, each thread loading at most two.
        // The trip count is uniform so the tile fill is convergent.
        for (uint iter = 0; iter < ((uint)(CFA_TILE * CFA_TILE) + 255u) / 256u; ++iter)
        {
            const uint i = slot + iter * 256u;
            if (i >= (uint)(CFA_TILE * CFA_TILE))
                continue;
            const int tx = (int)(i % (uint)CFA_TILE);
            const int ty = (int)(i / (uint)CFA_TILE);
            const int2 p = clamp(origin + int2(tx, ty), int2(0, 0), int2(BUFFER_WIDTH - 1, BUFFER_HEIGHT - 1));
            float nm;
            float ov;
            g_cfaTile[i]     = CfaMosaicSample(p, b, nm, ov);
            g_cfaNoise[i]    = nm;
            g_cfaOverflow[i] = ov;
        }
    }

    // Unconditional barrier: every thread in the group reaches it, so fxc cannot reject it as a sync in
    // varying control flow (X4026). The non-spatial path pays one group barrier but skips the CFA work.
    barrier();

    if (spatial)
    {
        if (tid.x >= BUFFER_WIDTH || tid.y >= BUFFER_HEIGHT)
            return;

        const int lx = (int)gid.x + 2;
        const int ly = (int)gid.y + 2;
        const int2 p = int2(tid.xy);
        float3 v = CfaDemosaic(lx, ly, p);

        if (b.xtalk > 0.0)
            v = v * (1.0 - 2.0 * b.xtalk) + (v.gbr + v.brg) * b.xtalk;

        if (b.bits > 0)
        {
            float stepSize = exp2((float)b.bits) - 1.0;
            v = floor(v * stepSize + 0.5) / stepSize;
        }

        const float3 lin = ToDisplay(max(v, 0.0), b);
        tex2Dstore(stSensor, p, float4(lin, g_cfaNoise[ly * CFA_TILE + lx]));
        // The spatial path also feeds the CCD smear: without this write ColumnSmear would read the overflow
        // target stale on a Bayer CCD body such as the Bolex D16.
        if (CcdSmear > 0.0 && b.ccd)
            tex2Dstore(stSmearOverflow, p, float4(g_cfaOverflow[ly * CFA_TILE + lx], 0.0, 0.0, 1.0));
        return;
    }

    if (tid.x >= BUFFER_WIDTH || tid.y >= BUFFER_HEIGHT)
        return;

    // The full-grid early-out uses the profile-only gate. No matrix, ISO curve or resolution is resolved for a
    // preset that does not need the noisy image; only the publish above still happens, as it must.
    if (!NeedsNoisyImageProfile(b.profile))
        return;

    b = GetSensorBody();
    if (!NeedsNoisyImage(b))
        return;

    int2   p     = int2(tid.xy);
    float2 uv    = (float2(p) + 0.5) * float2(BUFFER_RCP_WIDTH, BUFFER_RCP_HEIGHT);
    float2 texel = float2(BUFFER_RCP_WIDTH, BUFFER_RCP_HEIGHT);

    float  noiseMag;
    float  overflowPre;
    float3 lin = SensorSample(SampleClean(uv, texel, b.cell, b.olpf, b.subs), uv, p, b, noiseMag, overflowPre);

    // Alpha carries the noise that was added, so the debug view can show it on its own.
    tex2Dstore(stSensor, p, float4(lin, noiseMag));

    // ColumnSmear only reads this for a CCD body; writing it only in that case keeps the common path's bandwidth
    // unchanged.
    if (CcdSmear > 0.0 && b.ccd)
        tex2Dstore(stSmearOverflow, p, float4(overflowPre, 0.0, 0.0, 1.0));
}

/*==============================================================================
    Pass 2 - the CCD smear

    Eight slices of the column per group, combined in shared memory: one thread per column would be a scan with
    the rest of the GPU watching, and the group combine gives the same answer.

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
    // Uniform branches, so every thread in the group takes them or none does - which is what the barrier later
    // requires. The slider is tested before the body: the pass is dispatched whatever the preset says, and resolving
    // the body first bought eight table reads, a log2 and two rsqrts per thread for a pass that returns.
    if (CcdSmear <= 0.0)
        return;

    // The architectural invariant: only a charge-transfer CCD can smear - a CMOS sensor reads a row at a time into
    // its own amplifier, so a vertical streak is not a thing it can produce at any setting.
    const SensorBody body = GetSensorBody();

    if (!body.ccd)
        return;

    // No early return past this point: a thread that exits before the barrier deadlocks its group, so the
    // padding columns clamp instead and only the store is guarded.
    uint col  = min(tid.x, (uint)max(BUFFER_WIDTH - 1, 1));
    uint slot = gid.x + gid.y * 64u;

    float  mx   = 0.0;
    float  my   = 0.0;
    float  wsum = 0.0;
    float3 mc   = 1.0;

    // Read the pre-clip highlight signal written by SensorNoise. Measuring the soft-clipped display image here
    // would cap the amplitude at a fraction of 1.0 (the display's soft clip) and starve the dB-calibrated column
    // term on extreme highlights; the datasheet figure is a charge ratio, so the signal has to be read before the
    // clip. The trigger is separate from this amplitude (see HC_SMEAR_TRIGGER and SensorSample).
    for (uint y = gid.y; y < (uint)BUFFER_HEIGHT; y += SMEAR_SLICES)
    {
        const float over = tex2Dfetch(sSmearOverflow, int2((int)col, (int)y)).x;
        if (over > 0.0)
        {
            // The strongest row and where it is, not a centroid: two highlights in one column put the centroid
            // between them, which draws one smear in the dark gap and none on either light. Fetch the colour only
            // for a new peak; a non-peak row needs no display fetch.
            if (over > mx)
            {
                mx = over;
                my = (float)y;
                mc = tex2Dfetch(sSensor, int2((int)col, (int)y)).rgb;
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

    // Both statistics are per frame height: summing raw rows made the streak twice as bright at 4K, because the same
    // scene covers twice as many of them. The color is normalised to its own peak - the streak's brightness comes
    // from the overflow, and this is only which color the charge was.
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
    float  overflowUnused;

    if (NeedsNoisyImage(b))
    {
        float4 sensor = tex2Dfetch(sSensor, p);

        lin      = sensor.rgb;
        noiseMag = sensor.a;
    }
    else
    {
        lin = SensorSample(SampleClean(uv, texel, b.cell, b.olpf, b.subs), uv, p, b, noiseMag, overflowUnused);
    }

    if (DebugView == 1)
        return float4(noiseMag.xxx, 1.0);

    if (DebugView == 4)
    {
        // The static defects on their own, centred on mid-gray: red the photo-response map, green the column
        // strip, blue the row strip. The only view here that is the same every frame, which is how you tell a
        // fixed pattern from grain. At photosite coordinates, since that is what the pattern belongs to.
        const int2 sp = PhotositeCoord(p, b);
        float3 fpn = FpnTexel(sp);

        return float4(saturate(0.5 + float3(fpn.r - 0.5,
                                            StripTexel(sp.x, 0).r - 0.5,
                                            StripTexel(sp.y, 1).r - 0.5) * 2.0), 1.0);
    }

    // CCD vertical smear: charge overflowing a clipped photosite is dragged out along the column by the shift
    // register. Both statistics the reduction pass found are needed - a smear is not one shape: the brightest
    // overflow and its row, which is a local bleed around the light, and the column's total, because every row is
    // read out through the same register and the charge leaves a share on all of them, which is what reads as a smear.
    if (CcdSmear > 0.0 && b.ccd)
    {
        // Interline-transfer smear is a *datasheet figure in dB*: the dark-column signal relative to the illuminated
        // one, measured with a tenth of the frame lit. Published parts run -66, -88 and -100 dB, so the dial is that
        // figure rather than an arbitrary multiplier: 1.0 is -60 dB, worse than any real part and there for a look,
        // 0.5 is -90 dB which is a good CCD. Higher is worse, as the value itself is.
        //
        const float SMEAR_DB       = lerp(-120.0, -60.0, saturate(CcdSmear));
        const float SMEAR_TRANSFER = 10.0 * pow(10.0, SMEAR_DB * 0.05);   // per-row share, from the ratio at f = 0.1

        // Row 0 at v = 0.25, row 1 at v = 0.75: two texels of a two-row texture.
        float4 col  = tex2Dlod(sColumn, float4(uv.x, 0.25, 0.0, 0.0));
        float3 tint = tex2Dlod(sColumn, float4(uv.x, 0.75, 0.0, 0.0)).rgb;
        float  d    = abs(uv.y - col.y);

        // Tinted by the light that overflowed, not by a constant: the charge that made the streak came from those
        // photosites. Two terms with two scales on purpose - the local bleed is charge spreading between neighbouring
        // rows as it is clocked (blooming, not the column leak) and keeps the dial as its weight, while the
        // column-wide term is the quantity the datasheets specify and the one the dB conversion governs.
        lin += (col.x * exp(-d * 14.0) * CcdSmear + col.z * SMEAR_TRANSFER) * tint;
    }

    // Edge enhancement: the sharpening a consumer body bakes in, the thing the VX1000 is recognised by, and the
    // reason this pass reads the noisy image at all - a halo has to carry the grain around it. One step is one
    // *photosite*: the ISP works on the grid the sensor read out, which is why a coarse body's edges glow wide.
    if (b.sharpen > 0.0)
    {
        float2 step = texel * b.cell;
        float3 blur = (tex2Dlod(sSensor, float4(uv + float2(step.x, 0.0), 0.0, 0.0)).rgb
                     + tex2Dlod(sSensor, float4(uv - float2(step.x, 0.0), 0.0, 0.0)).rgb
                     + tex2Dlod(sSensor, float4(uv + float2(0.0, step.y), 0.0, 0.0)).rgb
                     + tex2Dlod(sSensor, float4(uv - float2(0.0, step.y), 0.0, 0.0)).rgb) * 0.25;

        // Bounded to half the pixel either way. The plain linear delta is asymmetric on a high-contrast edge: a 0.1
        // against 4.0 clips to black on the dark side, a dark halo where a camera shows crispness, while the bright
        // side has no ceiling. A log-ratio multiplier is the obvious-looking symmetric form and is worse - it grows
        // with lin / blur rather than with the step, so symmetry of *stops* is not symmetry of amplitude when the two
        // sides are three stops apart.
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
        // The toe lift, written so it leaves everything above white alone: saturate(lin) would make the target 1.0
        // for any HDR pixel and pull it down to SDR white. Identical on [0, 1].
        float3 toeX = saturate(lin);
        lin += toe * (toeX - toeX * toeX);
    }

    float luma = dot(lin, LUMA);
    lin = lerp(luma.xxx, lin, saturation);

    return float4(HCColor_LinearToBuffer(lin), 1.0);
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
        ComputeShader = SensorNoiseCS<16, 16, 1>;
        DispatchSizeX = (BUFFER_WIDTH  + 15) / 16;
        DispatchSizeY = (BUFFER_HEIGHT + 15) / 16;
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
