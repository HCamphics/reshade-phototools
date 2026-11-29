/*==============================================================================

    HC Digital Sensor - a digital body: its color science, and its sensor noise.

    Repo:    https://github.com/HCamphics/reshade-phototools
    License: CC BY-NC 4.0 - see LICENSE in the repository root.

    Two things separate a digital body from film, and both are modelled rather than faked with a LUT:

      Color. A camera renders a wide sensor gamut into a narrow display one, and the 3x3 that does it is where
      its hue signature comes from. The matrices in HC_SensorProfiles.fxh are derived from the manufacturer's
      published primaries, so the twist is the real one; the tone curve and saturation on top are the
      manufacturer's "look", which is [EMPIRICAL] and labelled as such.

      Noise. It is shot noise and read noise, added in sensor-linear light *before* the color transform:
      sigma = sqrt(e + read^2) / full_well, so it scales with the square root of signal, grows when ISO rises
      or shadows are lifted, and is per channel with red and blue worse than green. Demosaicing then turns it
      into 2x2 correlated chroma blotches, the wells clip per channel (which converges hues at saturation
      instead of clipping to white), and an optional fixed-pattern band is laid over the rows.

    Both halves are one shader on purpose: two would duplicate the linearization, the hash and the curve path,
    and the noise has to run before the color transform anyway.

    Pipeline, 2 passes
        SensorNoise   full     emissive sample, electrons, shot + read + banding, per-channel saturation clip
        CameraColor   full     white balance, gamut matrix, tone curve, saturation, encode, link warning

    Needs no depth. Reads HC_CameraLink.fx only for the missing-link warning.

==============================================================================*/

#include "ReShade.fxh"
#include "ReShadeUI.fxh"
#include "HC_Camera.fxh"
#include "HC_SensorProfiles.fxh"

/*==============================================================================
    UI uniforms
==============================================================================*/

uniform int CameraPreset <
    ui_type = "combo";
    ui_items = "Manual\0Neutral\0ARRI\0Canon C300\0Sony Venice\0Panasonic\0RED\0BMD 12K\0Hasselblad\0Fuji X-H2S\0Sigma Foveon\0Bolex D16\0Sony VX1000\0";
    ui_category = "Camera";
    ui_label = "Camera Preset";
    ui_tooltip = "Publishes a body's color matrix, tone and sensor figures instead of the controls below. Anything other than Manual ignores the Color controls. Each body also records its own gate; set Sensor Gate in HC Camera Link to match.";
> = 0;

uniform float Exposure <
    ui_type = "drag"; ui_min = -4.0; ui_max = 4.0; ui_step = 0.01;
    ui_category = "Camera";
    ui_label = "Exposure";
    ui_tooltip = "EV, applied before the sensor, so it changes how much light reaches the wells and therefore how much noise they show.";
> = 0.0;

uniform int ISO <
    ui_type = "drag"; ui_min = 100; ui_max = 12800; ui_step = 100;
    ui_category = "Camera";
    ui_label = "ISO";
    ui_tooltip = "Gain. Raising it cuts the electrons per unit of scene light, so every stop roughly doubles the visible grain.";
> = 800;

uniform float WhiteBalance <
    ui_type = "drag"; ui_min = 2000.0; ui_max = 12000.0; ui_step = 50.0;
    ui_category = "Camera";
    ui_label = "White Balance";
    ui_tooltip = "Kelvin. Warmer is a higher value, as on a camera; the neutral point is 6500 and is inert.";
> = 6500.0;


uniform float Tint <
    ui_type = "drag"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Camera";
    ui_label = "Tint";
    ui_tooltip = "Green to magenta, as a camera's second white-balance axis. 0 is neutral.";
> = 0.0;

uniform float MatrixStrength <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Color";
    ui_label = "Color Matrix";
    ui_tooltip = "How much of the body's gamut matrix to apply. 0 is a plain Rec.709 render, 1 is the body's own hue twist.";
> = 1.0;

uniform float Contrast <
    ui_type = "drag"; ui_min = 0.5; ui_max = 2.0; ui_step = 0.01;
    ui_category = "Color";
    ui_label = "Contrast";
    ui_tooltip = "Slope about middle gray. Above 1 deepens the image, below 1 flattens it; the toe and shoulder stay put.";
> = 1.0;

uniform float Toe <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Color";
    ui_label = "Toe";
    ui_tooltip = "Lifts the shadows without moving white, the way a body's black lift does. 0 is a clean black.";
> = 0.0;

uniform float Shoulder <
    ui_type = "drag"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01;
    ui_category = "Color";
    ui_label = "Shoulder";
    ui_tooltip = "Rolls the highlights off instead of clipping them. 0 = hard clip, above 1 pulls them well under white.";
> = 0.25;

uniform float Saturation <
    ui_type = "drag"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01;
    ui_category = "Color";
    ui_label = "Saturation";
    ui_tooltip = "Chroma of the finished image, after the matrix. 1 is the body's own, 0 is monochrome.";
> = 1.0;

uniform float NoiseAmount <
    ui_type = "drag"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01;
    ui_category = "Noise";
    ui_label = "Noise Amount";
    ui_tooltip = "Scales both noise sources together, for taste. 1 is the physical result for the ISO and the sensor below.";
> = 1.0;

uniform float ReadNoise <
    ui_type = "drag"; ui_min = 0.0; ui_max = 20.0; ui_step = 0.1;
    ui_category = "Noise";
    ui_label = "Read Noise";
    ui_tooltip = "Electrons rms of signal-independent noise: what lifts and mottles the shadows. 2 is a modern sensor, 8 an old one.";
> = 2.5;

uniform float FullWell <
    ui_type = "drag"; ui_min = 2.0; ui_max = 200.0; ui_step = 0.5;
    ui_category = "Noise";
    ui_label = "Full Well";
    ui_tooltip = "Thousands of electrons a photosite holds. Higher means cleaner midtones and a softer run into clipping.";
> = 40.0;

uniform float ChromaNoise <
    ui_type = "drag"; ui_min = 1.0; ui_max = 2.0; ui_step = 0.01;
    ui_category = "Noise";
    ui_label = "Chroma Noise";
    ui_tooltip = "Extra noise on red and blue, from their lower quantum efficiency. 1 is as clean as green; real sensors are 1.1 to 1.5.";
> = 1.15;

uniform float Demosaic <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Noise";
    ui_label = "Demosaic Blotch";
    ui_tooltip = "How much neighboring photosites share their noise, which is what turns fine grain into 2x2 chroma blotches. 0 = per pixel.";
> = 0.7;

uniform float Banding <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Noise";
    ui_label = "Banding";
    ui_tooltip = "Fixed-pattern stripes along rows, as older sensors show in shadows. 0 = none; a little is all a modern body needs.";
> = 0.0;

uniform float OpticalLowPass <
    ui_type = "drag"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Noise";
    ui_label = "Micro Contrast";
    ui_tooltip = "Negative is the filter in front of the sensor, softening before the noise is added. Positive is the ISP's sharpening, which leaves halos. 0 is a bare sensor.";
> = -0.25;

uniform float Crosstalk <
    ui_type = "drag"; ui_min = 0.0; ui_max = 0.5; ui_step = 0.01;
    ui_category = "Noise";
    ui_label = "Color Crosstalk";
    ui_tooltip = "How much color leaks between photodiodes in linear light. 0 isolates channels; 0.18 is Foveon-like mush, 0.02 a modern CMOS.";
> = 0.02;

uniform float BlackLevel <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Noise";
    ui_label = "Black Pedestal";
    ui_tooltip = "Dark-current offset, applied per channel with a magenta bias as the ISO rises. Inert at the body's base ISO.";
> = 0.35;

uniform float AmpGlow <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Noise";
    ui_label = "Amp Glow";
    ui_tooltip = "Thermal glow from the frame edge, as a hot amplifier leaves on a long exposure. Grows with the black level. 0 = none.";
> = 0.2;

uniform float CcdSmear <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Noise";
    ui_label = "Vertical Smear";
    ui_tooltip = "CCD overflow streaking up and down a column from clipped highlights. 0 costs nothing: the reduction pass is skipped.";
> = 0.0;

uniform float ClipKnee <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Noise";
    ui_label = "Clip Knee";
    ui_tooltip = "How the wells run into saturation. 0 is the hard per-channel clip of a 1990s camcorder, 1 rolls the highlights off softly.";
> = 0.35;

uniform int DebugView <
    ui_type = "combo";
    ui_items = "Final\0Sensor Noise\0Color Only\0Tone Only\0False Color\0Zebra\0";
    ui_category = "Debug";
    ui_category_closed = true;
    ui_label = "Debug View";
    ui_tooltip = "Sensor Noise isolates the grain, False Color maps stops around middle gray, Zebra marks everything at or above display white.";
> = 0;

/*==============================================================================
    Resources
==============================================================================*/

texture TexSensor { Width = BUFFER_WIDTH; Height = BUFFER_HEIGHT; Format = RGBA16F; };

sampler sSensor
{
    Texture   = TexSensor;
    AddressU  = CLAMP;
    AddressV  = CLAMP;
    MagFilter = POINT;
    MinFilter = POINT;
    MipFilter = POINT;
};

storage2D stSensor { Texture = TexSensor; };

// One texel per column: (overflow above the well, luminance-weighted row). The CCD smear pass writes it and the
// composite sprouts a streak from it. 1 texel tall on purpose - a smear is a column phenomenon.
texture TexColumn { Width = BUFFER_WIDTH; Height = 1; Format = RG16F; };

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

/*==============================================================================
    Helpers
==============================================================================*/

static const float3 LUMA = float3(0.2126, 0.7152, 0.0722);

float3 SRGBToLinear(float3 c)
{
    c = max(c, 0.0);
    return (c <= 0.04045) ? c * 0.07739938 : pow(mad(c, 0.94786733, 0.052132703), 2.4);
}

float3 LinearToSRGB(float3 c)
{
    c = max(c, 0.0);
    return (c <= 0.0031308) ? c * 12.92 : mad(pow(c, 0.41666666), 1.055, -0.055);
}

// PCG-style integer hash: pure ALU, no VRAM, no tiling seam at any resolution, and no sin - which on a modern
// GPU is a multi-instruction sequence where this is three. Hashing integer pixel coordinates rather than a UV
// is also what lets the static parts (PRNU, row FPN) sit still while the temporal part steps with the frame.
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

// Box-Muller from two hashes: a real gaussian, not a sum of uniforms, because the tail of the read-noise
// distribution is the thing you see when shadows are lifted.
float Gauss(int2 cell, uint salt)
{
    float u1 = max(HashCell(cell, salt), 1e-6);
    float u2 = HashCell(cell + int2(37, 61), salt + 17u);

    return sqrt(-2.0 * log(u1)) * cos(6.2831853 * u2);
}

// CameraPreset 1..n maps to table row 0..n-1; Manual is -1 and uses the sliders.
int ProfileIndex()
{
    return (CameraPreset <= 0) ? -1 : min(CameraPreset - 1, HC_CAM_PROFILE_COUNT - 1);
}

/*==============================================================================
    Pass 1 - the sensor
==============================================================================*/

[shader("compute")]
void SensorNoiseCS(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x >= BUFFER_WIDTH || tid.y >= BUFFER_HEIGHT)
        return;

    int2   p  = int2((int)tid.x, (int)tid.y);
    float2 uv = (float2(p) + 0.5) * float2(BUFFER_RCP_WIDTH, BUFFER_RCP_HEIGHT);
    float2 t  = float2(BUFFER_RCP_WIDTH, BUFFER_RCP_HEIGHT);

    // Micro Contrast below zero is the optical low-pass: a 2x2 average mixed in before the noise, so the grain
    // sits on a softened image as it does on real hardware. Above zero it is the ISP's sharpening, handled in the
    // colour pass once there is noise to sharpen.
    float3 c = tex2Dlod(ReShade::BackBuffer, float4(uv, 0.0, 0.0)).rgb;
    float  olpf = saturate(-OpticalLowPass);
    if (olpf > 0.0)
    {
        float3 soft = tex2Dlod(ReShade::BackBuffer, float4(uv + float2(-t.x, -t.y), 0.0, 0.0)).rgb
                    + tex2Dlod(ReShade::BackBuffer, float4(uv + float2( t.x, -t.y), 0.0, 0.0)).rgb
                    + tex2Dlod(ReShade::BackBuffer, float4(uv + float2(-t.x,  t.y), 0.0, 0.0)).rgb
                    + tex2Dlod(ReShade::BackBuffer, float4(uv + float2( t.x,  t.y), 0.0, 0.0)).rgb;
        c = lerp(c, soft * 0.25, olpf * 0.5);
    }

    int profile = ProfileIndex();

    // Everything the body says about its sensor, in one place. A dual-gain body switches its read path at a
    // stated ISO, which is why the S1H is cleaner at 4000 than at 2000.
    float isoBase   = (profile >= 0) ? HC_CAM_SENSOR[profile].x : 100.0;
    float switchIso = (profile >= 0) ? HC_CAM_SENSOR[profile].y : 0.0;
    float readE     = (profile >= 0) ? HC_CAM_SENSOR[profile].z : ReadNoise;
    float fullE     = (profile >= 0) ? HC_CAM_SENSOR[profile].w : FullWell * 1000.0;

    // CFA: the quantum the noise is drawn in, the chroma penalty, and whether the demosaic blurs at all.
    float cfaType   = (profile >= 0) ? HC_CAM_CFA[profile].x : 0.0;
    float cfaBlock  = (profile >= 0) ? HC_CAM_CFA[profile].z : lerp(1.0, 2.0, saturate(Demosaic));
    float bleed     = (profile >= 0) ? HC_CAM_CFA[profile].y : ChromaNoise;
    float xtalk     = (profile >= 0) ? HC_CAM_GATE[profile].w : Crosstalk;

    // Dual gain: past the switch the read path is quieter, which is the whole point of the design.
    if (switchIso > 0.0 && (float)ISO >= switchIso)
        readE *= 0.7;

    // Electrons per unit of scene-linear signal at this ISO. Raising ISO divides this, which is the whole
    // reason a high ISO is noisier: the same shadow is made of fewer electrons.
    float gain = max(fullE * (isoBase / max((float)ISO, 1.0)), 1.0);

    float3 lin = SRGBToLinear(c) * exp2(Exposure);
    float3 e   = max(lin, 0.0) * gain;

    // The demosaic quantum: neighbours inside one cell share a noise draw, which is what turns fine grain into
    // the blotches a CFA produces. Foveon has none - it stacks the colours in the same silicon.
    float  block = (cfaType == HC_CFA_FOVEON) ? 1.0 : max(cfaBlock, 1.0);
    int2   cell  = int2(floor(float2(p) / block));

    if (cfaType == HC_CFA_XTRANS)
    {
        // X-Trans is irregular by design, so the cell boundary wanders instead of holding a 2x2 period.
        cell.x += (int)floor(HashCell(int2(p.y, 7), 3u) * 2.0);
    }

    float3 sigmaE = sqrt(max(e, 0.0) + readE * readE);

    // Red and blue collect less light, so their gain is higher and so is their noise.
    float3 n3;
    n3.r = Gauss(cell, 0u)  * sigmaE.r * bleed;
    n3.g = Gauss(cell, 7u)  * sigmaE.g;
    n3.b = Gauss(cell, 13u) * sigmaE.b * bleed;

    float3 noisy = e + n3 * NoiseAmount;

    // Fixed-pattern banding: one offset per row, scaled by the read noise so a clean sensor shows none.
    noisy += (HashCell(int2(p.y, 0), 5u) - 0.5) * 2.0 * Banding * readE * 8.0;

    // Back to scene-linear, then the wells saturate. The knee is where a body's character lives: at 0 the channel
    // clips dead, as a 1990s camcorder does; at 1 it approaches white asymptotically. Clipping each channel
    // separately is what makes a blown highlight converge on its hue instead of turning white.
    noisy = max(noisy / gain, 0.0);

    float  k    = lerp(1.0, 0.35, saturate(ClipKnee));
    float3 hard = min(noisy, k);
    float3 over = max(noisy - k, 0.0) / max(1.0 - k, 1e-4);
    noisy = hard + (1.0 - k) * (1.0 - exp(-over));

    // Colour crosstalk in linear light: each channel keeps 1 - 2k and takes k from either neighbour, which
    // preserves white and pulls saturation toward luminance as k rises. That is a Foveon's colour mush against a
    // modern CMOS's channel isolation, and it happens before any tone curve, where the physics does.
    if (xtalk > 0.0)
    {
        float3 x = noisy;
        noisy = x * (1.0 - 2.0 * xtalk) + (x.gbr + x.brg) * xtalk;
    }

    // Dark current: a pedestal that grows as the ISO is pushed, uneven per channel (the magenta bias real
    // sensors show), plus thermal glow from the frame edge on a long exposure. Zero at base ISO by construction.
    float  push     = saturate(((float)ISO / max(isoBase, 1.0) - 1.0) / 8.0);
    float3 pedestal = BlackLevel * push * float3(0.010, 0.008, 0.013);
    float2 edge     = abs(uv - 0.5) * 2.0;
    float  glow     = AmpGlow * push * 0.010 * dot(edge, edge);
    noisy = max(noisy + pedestal + glow, 0.0);

    // Alpha carries the noise that was added, so the debug view can show it on its own.
    float a = saturate(dot(abs(n3 / gain), LUMA) * 40.0);

    tex2Dstore(stSensor, p, float4(noisy, a));
}

[shader("compute")]
void ColumnSmearCS(uint3 tid : SV_DispatchThreadID)
{
    if (CcdSmear <= 0.0 || tid.x >= BUFFER_WIDTH || tid.y > 0)
        return;

    float mx   = 0.0;
    float wsum = 0.0;
    float wy   = 0.0;

    // One thread per column, one sample every other row: a smear is a column phenomenon and does not need every
    // line of it to find where the overflow sits.
    for (uint y = 0; y < BUFFER_HEIGHT; y += 2)
    {
        float3 sp = tex2Dlod(sSensor, float4((tid.x + 0.5) * BUFFER_RCP_WIDTH,
                                             (y + 0.5) * BUFFER_RCP_HEIGHT, 0.0, 0.0)).rgb;

        float over = max(dot(sp, LUMA) - 0.95, 0.0);
        if (over > 0.0)
        {
            mx    = max(mx, over);
            wy   += over * (float)y;
            wsum += over;
        }
    }

    float yc = (wsum > 1e-6) ? (wy / wsum) * BUFFER_RCP_HEIGHT : 0.0;

    tex2Dstore(stColumn, int2((int)tid.x, 0), float4(mx, yc, 0.0, 0.0));
}

/*==============================================================================
    Pass 3 - the color science
==============================================================================*/

/*==============================================================================
    Pass 2 - the color science
==============================================================================*/

float4 CameraColorInner(float4 vpos : SV_Position, float2 uv : TEXCOORD0) : SV_Target
{
    float4 sensor = tex2Dlod(sSensor, float4(uv, 0.0, 0.0));
    float3 lin    = sensor.rgb;

    if (DebugView == 1)
        return float4(sensor.aaa, 1.0);

    // CCD vertical smear: charge overflowing a clipped photosite is dragged out along the column by the shift
    // register. The reduction pass already found the overflow and where it sits, so this is one fetch and a
    // falloff.
    if (CcdSmear > 0.0)
    {
        float2 col = tex2Dlod(sColumn, float4(uv.x, 0.5, 0.0, 0.0)).xy;
        float  d   = abs(uv.y - col.y);
        lin += col.x * CcdSmear * exp(-d * 14.0) * float3(0.85, 0.90, 1.0);
    }

    int   profile = ProfileIndex();
    float matMix  = MatrixStrength;

    // Edge enhancement: the sharpening a consumer body bakes in, and the thing the VX1000 is recognised by. An
    // unsharp mask at one pixel's radius, applied to the camera signal before the matrix so the halos land where
    // the camera's own would.
    float sharpen = saturate(OpticalLowPass) + ((profile >= 0) ? HC_CAM_CFA[profile].w : 0.0);
    if (sharpen > 0.0)
    {
        float2 t = float2(BUFFER_RCP_WIDTH, BUFFER_RCP_HEIGHT);
        float3 blur = (tex2Dlod(sSensor, float4(uv + float2( t.x, 0.0), 0.0, 0.0)).rgb
                     + tex2Dlod(sSensor, float4(uv + float2(-t.x, 0.0), 0.0, 0.0)).rgb
                     + tex2Dlod(sSensor, float4(uv + float2(0.0,  t.y), 0.0, 0.0)).rgb
                     + tex2Dlod(sSensor, float4(uv + float2(0.0, -t.y), 0.0, 0.0)).rgb) * 0.25;

        lin = max(lin + (lin - blur) * sharpen * 2.0, 0.0);
    }

    float contrast, toe, shoulder, saturation;

    if (profile >= 0)
    {
        float4 look = HC_CAM_LOOK[profile];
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

    // White balance, normalized so 6500 K with no tint is exactly inert. Kelvin above 6500 warms the image,
    // as the number does on a camera.
    float t  = clamp((WhiteBalance - 6500.0) / 6500.0, -1.0, 1.0);
    float3 wb = float3(1.0 + 0.30 * t, 1.0 - 0.20 * Tint, 1.0 - 0.30 * t);
    lin *= wb;

    // The body's gamut matrix, blended toward identity by Color Matrix. Tone Only skips it.
    if (DebugView != 3 && matMix > 0.0)
    {
        int p = max(profile, 0);
        float3 r0 = lerp(float3(1.0, 0.0, 0.0), HC_CAM_MAT[p * 3 + 0], matMix);
        float3 r1 = lerp(float3(0.0, 1.0, 0.0), HC_CAM_MAT[p * 3 + 1], matMix);
        float3 r2 = lerp(float3(0.0, 0.0, 1.0), HC_CAM_MAT[p * 3 + 2], matMix);

        lin = float3(dot(r0, lin), dot(r1, lin), dot(r2, lin));
    }

    lin = max(lin, 0.0);

    // Tone: shoulder, then contrast about middle gray, then a toe lift that cannot touch white. Color Only
    // skips all three.
    if (DebugView != 2)
    {
        lin = lin / (1.0 + shoulder * lin);
        lin = 0.18 * pow(max(lin, 1e-6) / 0.18, contrast);
        lin = lerp(lin, 1.0 - (1.0 - saturate(lin)) * (1.0 - saturate(lin)), toe);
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
        // Zebra: everything at or above display white, over a dimmed image so the framing stays readable.
        float3 enc = LinearToSRGB(saturate(lin));
        return (dot(lin, LUMA) >= 0.98) ? float4(1.0, 0.0, 1.0, 1.0) : float4(enc * 0.55, 1.0);
    }

    float luma = dot(lin, LUMA);
    lin = lerp(luma.xxx, lin, saturation);

    return float4(LinearToSRGB(saturate(lin)), 1.0);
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
    ui_tooltip = "A digital body: its gamut matrix and tone, then its sensor noise in linear light.\n\nPlace it after the lens effects. Sensor noise is added before the color transform, so it responds to ISO, exposure and shadow lift the way a real one does.";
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
        ComputeShader = ColumnSmearCS<64, 1, 1>;
        DispatchSizeX = (BUFFER_WIDTH + 63) / 64;
        DispatchSizeY = 1;
        DispatchSizeZ = 1;
    }
    pass CameraColor { VertexShader = PostProcessVS; PixelShader = CameraColorPS; }
}


