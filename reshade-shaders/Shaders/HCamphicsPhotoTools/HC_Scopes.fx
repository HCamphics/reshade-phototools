/*==============================================================================

    HC Scopes - display-referred wave parade, vectorscope, RGB histogram and focus peaking.

    Repo:    https://github.com/HCamphics/reshade-phototools
    License: CC BY-NC 4.0 - see LICENSE in the repository root.

    A monitoring overlay for the frame as the game presents it: an RGB wave parade (three panels of 256 columns
    by 256 code levels), a Cb/Cr vectorscope with the Rec.709/Rec.2020 75% and 100% target boxes, the
    Mastering Color Mixer swatch targets and the 123-degree skin-tone line, a 3x256 RGB histogram, and an
    optional Sobel focus peaking. The traces are
    accumulated into R32U storage with atomicAdd, so their memory is fixed at about 1.0 MiB at any resolution.

    The scopes, zebra and ARRI IRE false color read the final display-referred backbuffer. EL Zone and V-Log IRE
    read the pack's HC_SceneTap, written by HC Auto Exposure with exposure applied and before the sensor tone; when
    its stamp is stale (Auto Exposure off or ordered after this effect) both fall back to ARRI IRE display bands.
    ARRI IRE, EL Zone, V-Log IRE and Zebra are display-code tools by default: on an SDR buffer the code is IRE, on
    scRGB the linear value is sRGB-encoded first, and on HDR10/HLG buffers they follow encoded code values, not
    nits. The HDR Nits false-color mode and Use HDR Zebra read absolute nits through HCColor_BufferToLinear,
    anchored to BT.2408's 26, 203 and 1000 nit targets.

    The vectorscope maps Cb/Cr to the panel at +/-0.6 (filmcraft-scopes' span, so the 100% targets stay inside the
    drawable square instead of hanging on the edges); its outer and inner rings are the 100% and 75% radii.

    Pipeline, 4 passes
        Clear        768x256       zero the parade, vectorscope and histogram
        Accumulate   full / step   bin 1 in stride pixels into the active scope
        HistPeak     1x1           largest histogram bin, so the bars normalise to their real peak
        Composite    full          false color, zebra, peaking and the scope window

    The sample count is deterministic from the frame size and stride, so no per-pixel atomic counter is needed.
    The histogram accumulates into groupshared memory and flushes each non-empty bin once per thread group.

    Place it last, after HC Mastering: the scopes then read the graded image the player sees. The technique is
    annotated enabled_in_screenshot = 0, so ReShade skips it while saving a screenshot and the capture stays clean.

    References: filmcraft-scopes for the waveform/vectorscope conventions and the 123-degree line; the
    Panasonic VariCam manual for the EL Zone stop names and V-Log false-color ranges; the Leader/ARRI monitor
    IRE palette table for the display-referred false-color bands.

==============================================================================*/

#include "ReShade.fxh"
#include "HC_Color.fxh"
#ifndef HC_NO_LINK_WARNING
#define HC_NO_LINK_WARNING
#endif
#include "HC_Camera.fxh"
#include "HC_ColorMixer.fxh"

// ReShade's timer is integer milliseconds since the shader loaded; the zebra phase scrolls with it so clipped
// highlights are easier to spot against a textured frame. The technique is skipped while saving a screenshot.
uniform float ScopeTimerMs < source = "timer"; >;
uniform bool OVERLAY_OPEN < source = "overlay_open"; >;
uniform float2 MOUSE_POINT < source = "mousepoint"; >;
uniform bool MMB_CLICK < source = "mousebutton"; keycode = 2; mode = ""; >;

// ---------------------------------------------------------------------------
// UI uniforms
// ---------------------------------------------------------------------------

uniform int ShowScope <
    ui_category = "Scope";
    ui_type = "combo";
    ui_label = "Show Scope";
    ui_tooltip = "Scope drawn from the final backbuffer; Parade + Vector shows both side by side.";
    ui_items = "Off\0Vectorscope\0Wave Parade\0Histogram\0Luma Waveform\0RGB Overlay\0Parade + Vector\0";
> = 0;

uniform int TargetSpace <
    ui_category = "Scope";
    ui_type = "combo";
    ui_label = "Target Space";
    ui_items = "Auto\0Rec.709\0Rec.2020\0";
    ui_tooltip = "Luma and chroma matrix for scopes and targets. Auto uses Rec.2020 on HDR10/HLG buffers and Rec.709 otherwise.";
> = 0;

uniform float ScopeGain <
    ui_category = "Scope";
    ui_type = "slider";
    ui_label = "Trace Intensity";
    ui_tooltip = "Brightness multiplier for accumulated scope traces.";
    ui_min = 0.25;
    ui_max = 4.00;
    ui_step = 0.05;
> = 1.25;

uniform bool HideWhenMenuClosed <
    ui_category = "Scope";
    ui_type = "checkbox";
    ui_label = "Only When Menu Open";
    ui_tooltip = "Hides scopes and assists while the ReShade overlay is closed.";
> = false;

uniform bool ShowGraticule <
    ui_category = "Scope";
    ui_type = "checkbox";
    ui_label = "Show Graticule";
    ui_tooltip = "Draws IRE/code grid lines, the 123-degree skin-tone line, color-bar targets, and HC Mastering's Color Mixer targets.";
> = true;

uniform int ScopeCorner <
    ui_category = "Overlay";
    ui_type = "combo";
    ui_label = "Scope Corner";
    ui_items = "Bottom Right\0Bottom Left\0Top Right\0Top Left\0Center\0";
    ui_tooltip = "Screen anchor position for the scope overlay box.";
> = 0;

uniform float ScopeScale <
    ui_category = "Overlay";
    ui_type = "slider";
    ui_min = 0.50;
    ui_max = 2.00;
    ui_step = 0.05;
    ui_label = "Scope Scale";
    ui_tooltip = "Display scale multiplier for the scope overlay window.";
> = 1.00;

uniform float OverlayOpacity <
    ui_category = "Overlay";
    ui_type = "slider";
    ui_min = 0.15;
    ui_max = 1.00;
    ui_step = 0.01;
    ui_label = "Background Opacity";
    ui_tooltip = "Opacity of the dark backing panel behind the scope graticule and traces.";
> = 0.82;

uniform int FalseColor <
    ui_category = "Exposure & Focus";
    ui_category_closed = true;
    ui_type = "combo";
    ui_label = "False Color";
    ui_tooltip = "Exposure map: ARRI IRE is the display-luma monitor palette, not LogC; EL Zone and V-Log IRE read the scene tap, falling back to ARRI IRE; HDR Nits uses BT.2408 26, 203, 1000 nits.";
    ui_items = "Off\0ARRI IRE\0EL Zone\0V-Log IRE\0HDR Nits\0";
> = 0;

uniform int ZebraMode <
    ui_category = "Exposure & Focus";
    ui_type = "combo";
    ui_label = "Zebra Mode";
    ui_items = "Off\0SDR Clip (98%)\0Skin (70%)\0HDR 1000 Nits\0Custom\0";
    ui_tooltip = "Paints diagonal stripes where exposure clips or skin peaks; Custom reads Zebra Threshold.";
> = 0;

uniform float ZebraThreshold <
    ui_category = "Exposure & Focus";
    ui_type = "slider";
    ui_min = 0.5;
    ui_max = 1.0;
    ui_step = 0.01;
    ui_label = "Zebra Threshold";
    ui_tooltip = "Peak display level for Custom zebra mode from 0.5 to 1.0; read only when Zebra Mode is Custom.";
> = 0.98;

uniform bool FocusPeaking <
    ui_category = "Exposure & Focus";
    ui_type = "checkbox";
    ui_label = "Show Peaking";
    ui_tooltip = "Highlights high-contrast edges using a 3x3 Scharr filter on display-encoded luma.";
> = false;

uniform float PeakingThreshold <
    ui_category = "Exposure & Focus";
    ui_type = "slider";
    ui_min = 0.02;
    ui_max = 1.00;
    ui_step = 0.01;
    ui_label = "Peaking Threshold";
    ui_tooltip = "Minimum Scharr gradient magnitude (0.02 to 1.00) required to draw focus peaking.";
> = 0.25;

uniform float3 PeakingColor <
    ui_category = "Exposure & Focus";
    ui_type = "color";
    ui_label = "Peaking Color";
    ui_tooltip = "Overlay color in sRGB used for in-focus edges.";
> = float3(1.0, 0.22, 0.28);

uniform bool ShowEbuFlags <
    ui_category = "Exposure & Focus";
    ui_type = "checkbox";
    ui_label = "Show EBU Flags";
    ui_tooltip = "Flags pixels outside the EBU R103 -5% to 105% RGB excursion range with diagonal stripes.";
> = false;

uniform int PixelReadout <
    ui_category = "Meters";
    ui_category_closed = true;
    ui_type = "combo";
    ui_label = "Pixel Readout";
    ui_tooltip = "Middle-click a pixel to pin its readout; Off hides it. RGB Codes, Linear Nits or EL Zone Stop picks the value shown.";
    ui_items = "Off\0RGB Codes\0Linear Nits\0EL Zone Stop\0";
> = 0;

uniform bool ShowTelemetry <
    ui_category = "Meters";
    ui_type = "checkbox";
    ui_label = "Show Telemetry";
    ui_tooltip = "Draws this frame's peak nits, average nits and APL as three rows of seven-segment digits.";
> = false;

uniform int SampleStep <
    ui_category = "Advanced";
    ui_category_closed = true;
    ui_type = "combo";
    ui_label = "Sample Quality";
    ui_items = "1x1 (Full)\0 2x2 (Balanced)\0 4x4 (Fast)\0";
    ui_tooltip = "Samples 1 in N^2 pixels per frame; lower stride improves accuracy at higher atomic cost.";
> = 1;

uniform bool WaveformLowPass <
    ui_category = "Advanced";
    ui_category_closed = true;
    ui_type = "checkbox";
    ui_label = "Waveform Low Pass";
    ui_tooltip = "Applies a 3-tap horizontal 1-2-1 filter to waveform rows to suppress subpixel dither noise.";
> = false;

uniform float Desqueeze <
    ui_category = "Advanced";
    ui_category_closed = true;
    ui_type = "slider";
    ui_min = 1.0;
    ui_max = 2.0;
    ui_step = 0.01;
    ui_label = "Desqueeze";
    ui_tooltip = "Widens the scope HUD horizontally for an anamorphically squeezed source; the picture itself is not desqueezed.";
> = 1.0;

bool ScopeHidden()
{
    return HideWhenMenuClosed && !OVERLAY_OPEN;
}

// ---------------------------------------------------------------------------
// R32U storage & typed samplers (~1.003 MiB fixed)
// ---------------------------------------------------------------------------

texture2D TexWave { Width = 768; Height = 256; Format = R32U; };
storage2D<uint> stWave { Texture = TexWave; };
sampler2D<uint> sWave { Texture = TexWave; };

texture2D TexVec { Width = 256; Height = 256; Format = R32U; };
storage2D<uint> stVec { Texture = TexVec; };
sampler2D<uint> sVec { Texture = TexVec; };

texture2D TexHist { Width = 768; Height = 1; Format = R32U; };
storage2D<uint> stHist { Texture = TexHist; };
sampler2D<uint> sHist { Texture = TexHist; };

// Largest histogram bin across all three channels. The bars normalise to this instead of a fixed fraction of the
// sample count, so the peak sits at the top of the panel and the shape above a few percent is not all clipped.
texture2D TexHistPeak { Width = 1; Height = 1; Format = R32U; };
storage2D<uint> stHistPeak { Texture = TexHistPeak; };
sampler2D<uint> sHistPeak { Texture = TexHistPeak; };

texture2D TexMousePoint { Width = 1; Height = 1; Format = RG32F; };
sampler2D sMousePoint { Texture = TexMousePoint; AddressU = CLAMP; AddressV = CLAMP;
                        MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };

// Telemetry: texel 0 peak nits * 16, texel 1 summed nits * 4, texel 2 summed display luma * 4095.
texture2D TexTelemetry { Width = 4; Height = 1; Format = R32U; };
storage2D<uint> stTelemetry { Texture = TexTelemetry; };
sampler2D<uint> sTelemetry { Texture = TexTelemetry; };

// ---------------------------------------------------------------------------
// Color & geometry helpers
// ---------------------------------------------------------------------------

float3 GetLumaWeights(int space)
{
    // Rec.709 vs Rec.2020 luma coefficients.
    return (space == 1)
        ? float3(0.2627, 0.6780, 0.0593)
        : float3(0.2126, 0.7152, 0.0722);
}

// Projects display-encoded R'G'B' in [0, 1] onto normalized Cb/Cr in [-0.5, +0.5].
int ScopeTargetSpace()
{
    if (TargetSpace == 1) return 0;
    if (TargetSpace == 2) return 1;
    return (BUFFER_COLOR_SPACE >= 3) ? 1 : 0;
}

float2 RgbToCbCr(float3 rgb, int space)
{
    float3 w = GetLumaWeights(space);
    float y = dot(rgb, w);
    float cb = 0.5 * (rgb.b - y) / (1.0 - w.b);
    float cr = 0.5 * (rgb.r - y) / (1.0 - w.r);
    return float2(cb, cr);
}

// Overlay colors are authored in display sRGB and go out through the pack's buffer encoding, so they read
// correctly on an sRGB, scRGB, HDR10 or HLG backbuffer.
float3 EncodeOverlaySrgb(float3 srgb)
{
    return HCColor_LinearToBuffer(HCColor_SRGBToLinear(srgb));
}

int GetStrideValue()
{
    if (SampleStep == 0) return 1;
    if (SampleStep == 2) return 4;
    return 2;
}

// The stride is a uniform, and ReShade FX pass dispatch must be a literal expression, so the dispatch cannot
// shrink with it. The Accumulate pass instead maps each thread to tid * stride plus a frame-rotating sub-cell
// offset, which keeps the active threads contiguous and the sample count deterministic. Never let the stride
// leave fewer than 256 wave columns.
int ScopeStride()
{
    return max(1, min(GetStrideValue(), max((int)BUFFER_WIDTH / 256, 1)));
}

// Samples the Accumulate pass takes: one per cell of the ceil(size / stride) grid.
int SampleCount()
{
    const int stride = ScopeStride();
    return ((BUFFER_WIDTH + stride - 1) / stride) * ((BUFFER_HEIGHT + stride - 1) / stride);
}

// Display code values for the scope maths. SDR, PQ and HLG backbuffers already hold display codes; scRGB is
// linear, so it is encoded to sRGB first (1.0 = SDR white) or the vectorscope angles and parade rows bend.
float3 ScopeDisplayRGB(float3 c)
{
#if BUFFER_COLOR_SPACE == 2
    return HCColor_LinearToSRGB(saturate(c));
#else
    return saturate(c);
#endif
}

// The stamp is the masked frame count the tap writer stores; more than one frame old means the tap is stale.
bool SceneTapLive()
{
    uint stamp = (uint)tex2Dlod(sHC_SceneTapStamp, float4(0,0,0,0)).r;
    return ((HC_FRAMECOUNT - stamp) & HC_CAM_STAMP_MASK) <= 1u;
}

float SceneTapLuma(float2 uv)
{
    float3 scene = max(tex2D(sHC_SceneTap, uv).rgb, 0.0);
    return dot(scene, float3(0.2126, 0.7152, 0.0722));
}

float3 FalseColorDimMono(float yDisplay)
{
    return float3(yDisplay * 0.25, yDisplay * 0.25, yDisplay * 0.25);
}

// Display-sRGB palette for the monitor's ARRI IRE mode. This is the display-IRE palette, not ARRI's LogC
// code-value false-color specification.
float3 ArriIrePalette(float yDisplay)
{
    float y = saturate(yDisplay);
    float ire = y * 100.0;
    if (ire < 2.5) return float3(0.35, 0.05, 0.65);                          // Purple 0-2.5
    if (ire < 4.0) return float3(0.05, 0.25, 0.85);                          // Blue 2.5-4
    if (ire >= 38.0 && ire < 42.0) return float3(0.05, 0.60, 0.20);          // Green 38-42
    if (ire >= 52.0 && ire < 56.0) return float3(0.95, 0.35, 0.70);          // Pink 52-56
    if (ire >= 97.0 && ire < 99.0) return float3(0.95, 0.85, 0.10);          // Yellow 97-99
    if (ire >= 99.0) return float3(0.95, 0.05, 0.05);                        // Red 99-100
    return FalseColorDimMono(y);
}

// EL Zone stop palette: colors and stop names follow the Panasonic VariCam manual. The manual publishes no exact
// bin edges or RGB values, so the edges are the midpoints between adjacent stops (an estimate) and the swatches
// are display-sRGB choices.
float3 ElZonePalette(float stop)
{
    if (stop >= 5.5) return float3(1.00, 1.00, 1.00);   // +6 white
    if (stop >= 4.5) return float3(1.00, 0.30, 0.30);   // +5 bright red
    if (stop >= 3.5) return float3(0.80, 0.05, 0.05);   // +4 red
    if (stop >= 2.5) return float3(1.00, 0.55, 0.10);   // +3 bright orange
    if (stop >= 1.5) return float3(0.90, 0.35, 0.05);   // +2 orange
    if (stop >= 0.75) return float3(1.00, 1.00, 0.35);  // +1 bright yellow
    if (stop >= 0.25) return float3(0.90, 0.85, 0.15);  // +0.5 yellow
    if (stop >= -0.25) return float3(0.50, 0.50, 0.50); // 0 gray
    if (stop >= -0.75) return float3(0.35, 1.00, 0.45); // -0.5 bright green
    if (stop >= -1.5) return float3(0.10, 0.70, 0.20);  // -1 green
    if (stop >= -2.5) return float3(0.05, 0.35, 0.10);  // -2 dark green
    if (stop >= -3.5) return float3(0.15, 0.35, 0.90);  // -3 blue
    if (stop >= -4.5) return float3(0.05, 0.10, 0.50);  // -4 dark blue
    if (stop >= -5.5) return float3(0.45, 0.05, 0.60);  // -5 purple
    return float3(0.00, 0.00, 0.00);                    // -6 black
}

// Simulated V-Log IRE scale on the pack's linear scene tap, not a decode of V-Log footage. Band edges are the
// VariCam false-color IRE ranges; the red band starts at the lower edge and white clip is 61.4 (90% reflectance).
float3 VLogIrePalette(float ire, float yDisplay)
{
    if (ire >= 40.5 && ire < 43.6) return float3(0.05, 0.60, 0.20);   // Green, 18% gray
    if (ire >= 48.7 && ire < 51.8) return float3(0.95, 0.35, 0.70);   // Pink
    if (ire >= 10.3 && ire < 13.2) return float3(0.10, 0.30, 0.90);   // Blue
    if (ire < 10.3) return float3(0.45, 0.05, 0.65);                 // Purple, including below 7.3 IRE
    if (ire >= 55.4 && ire < 58.4) return float3(0.95, 0.85, 0.10);   // Yellow
    if (ire >= 58.4) return float3(0.95, 0.05, 0.05);                 // Red
    return FalseColorDimMono(saturate(yDisplay));
}

// BT.2408 anchors for the nit-calibrated HDR mode: the 26-nit shadow reference, 203-nit diffuse white and
// 1000-nit highlight target.
#define HC_SCOPE_SHADOW_NITS 26.0
#define HC_SCOPE_WHITE_NITS  203.0
#define HC_SCOPE_PEAK_NITS   1000.0

// Absolute display luminance in nits from the final backbuffer. HCColor_BufferToLinear returns linear light in
// SDR-white units (100 nits), so the conversion holds on PQ, HLG, scRGB and encoded buffers alike.
float LuminanceNits(float3 c)
{
    float3 lin = max(HCColor_BufferToLinear(c), 0.0);
#if BUFFER_COLOR_SPACE >= 3
    float luma = dot(lin, float3(0.2627, 0.6780, 0.0593));
#else
    float luma = dot(lin, float3(0.2126, 0.7152, 0.0722));
#endif
    return luma * HC_PQ_WHITE_NITS;
}

float3 HdrNitsPalette(float nits)
{
    if (nits < HC_SCOPE_SHADOW_NITS) return float3(0.35, 0.05, 0.65); // below BT.2408 shadow reference
    if (nits < HC_SCOPE_WHITE_NITS)  return float3(0.05, 0.60, 0.20); // diffuse range up to 203-nit white
    if (nits < HC_SCOPE_PEAK_NITS)   return float3(0.95, 0.85, 0.10); // highlights up to the 1000-nit target
    return float3(0.95, 0.05, 0.05);                                  // at or above the highlight target
}

groupshared uint gHist[768];
groupshared uint gWaveR[256];
groupshared uint gWaveG[256];
groupshared uint gWaveB[256];
groupshared uint gWaveL[256];
groupshared float gTelMax[256];
groupshared float gTelSumNits[256];
groupshared float gTelSumApl[256];

// ---------------------------------------------------------------------------
// Pass 1: clear the R32U buffers
// ---------------------------------------------------------------------------

void ClearCS(uint3 tid : SV_DispatchThreadID)
{
    if (ScopeHidden())
        return;

    if (ShowScope != 0)
    {
        if (tid.x < 768 && tid.y < 256)
            tex2Dstore(stWave, int2(tid.xy), 0u);

        if (tid.x < 256 && tid.y < 256)
            tex2Dstore(stVec, int2(tid.xy), 0u);

        if (tid.x < 768 && tid.y == 0)
            tex2Dstore(stHist, int2(tid.x, 0), 0u);
    }

    if (tid.x < 4 && tid.y == 0)
        tex2Dstore(stTelemetry, int2(tid.x, 0), 0u);
}

// ---------------------------------------------------------------------------
// Column-reduction waveform pass
// One group per output column (256 groups of <1, 512, 1>), so the waveform never uses global atomics.
// Counts are smoothed across adjacent vertical bins in 1/16 steps and accumulated in 32-bit groupshared
// counters, then written once with tex2Dstore. A 16-bit packed counter would overflow on a wide, flat
// column once the 16x splat weights are included.
// ---------------------------------------------------------------------------

void WaveformCS(uint3 tid : SV_DispatchThreadID)
{
    if (ScopeHidden() || (ShowScope != 1 && ShowScope != 4 && ShowScope != 5 && ShowScope != 6))
        return;

    if (tid.y < 256)
    {
        gWaveR[tid.y] = 0u;
        gWaveG[tid.y] = 0u;
        gWaveB[tid.y] = 0u;
        gWaveL[tid.y] = 0u;
    }
    barrier();

    const int stride  = ScopeStride();
    const int cell    = (int)(HC_FRAMECOUNT % (uint)(stride * stride));
    const int2 jitter = int2(cell % stride, cell / stride);
    const int col     = (int)tid.x;
    const int xStart  = min((col * BUFFER_WIDTH + 255) / 256, BUFFER_WIDTH);
    const int xEnd    = min(((col + 1) * BUFFER_WIDTH + 255) / 256, BUFFER_WIDTH);
    int dx = (jitter.x - xStart) % stride;
    if (dx < 0) dx += stride;
    const int xFirst = xStart + dx;
    const int yFirst = jitter.y + (int)tid.y * stride;

    for (int y = yFirst; y < BUFFER_HEIGHT; y += 512 * stride)
    {
        for (int x = xFirst; x < xEnd; x += stride)
        {
            float3 rgb = ScopeDisplayRGB(tex2Dfetch(ReShade::BackBuffer, int2(x, y)).rgb);
            float luma = dot(rgb, GetLumaWeights(ScopeTargetSpace()));
            if (ShowScope == 4)
            {
                float s = luma * 255.0;
                int b0 = clamp((int)floor(s), 0, 255);
                int b1 = min(b0 + 1, 255);
                uint f = (uint)floor((s - floor(s)) * 16.0 + 0.5);
                atomicAdd(gWaveL[b0], 16u - f);
                atomicAdd(gWaveL[b1], f);
            }
            else
            {
                float3 s = rgb * 255.0;
                int3 b0 = clamp((int3)floor(s), 0, 255);
                int3 b1 = min(b0 + 1, 255);
                uint3 f = (uint3)floor((s - floor(s)) * 16.0 + 0.5);
                atomicAdd(gWaveR[b0.r], 16u - f.r);
                atomicAdd(gWaveR[b1.r], f.r);
                atomicAdd(gWaveG[b0.g], 16u - f.g);
                atomicAdd(gWaveG[b1.g], f.g);
                atomicAdd(gWaveB[b0.b], 16u - f.b);
                atomicAdd(gWaveB[b1.b], f.b);
            }
        }
    }

    barrier();

    if (tid.y < 256)
    {
        const int row = 255 - (int)tid.y;
        if (ShowScope == 4)
        {
            tex2Dstore(stWave, int2(col, row), gWaveL[tid.y]);
        }
        else
        {
            tex2Dstore(stWave, int2(col,       row), gWaveR[tid.y]);
            tex2Dstore(stWave, int2(col + 256, row), gWaveG[tid.y]);
            tex2Dstore(stWave, int2(col + 512, row), gWaveB[tid.y]);
        }
    }
}

// ---------------------------------------------------------------------------
// Pass 2: strided accumulation into vectorscope or histogram
// ---------------------------------------------------------------------------

void AccumCS(uint3 tid : SV_DispatchThreadID, uint3 gtid : SV_GroupThreadID)
{
    if (ShowScope == 0 || ShowScope == 1 || ShowScope == 4 || ShowScope == 5 || ScopeHidden())
        return;

    const int stride  = ScopeStride();
    // Deterministic temporal jitter cycles through the stride^2 sub-cells, so a one-pixel specular that falls
    // between fixed sample points is caught on a later frame instead of never; 1x1 has one cell and no offset.
    const int cell    = (int)(HC_FRAMECOUNT % (uint)(stride * stride));
    const int2 px     = int2(tid.xy) * stride + int2(cell % stride, cell / stride);
    const bool inRange = (px.x < BUFFER_WIDTH && px.y < BUFFER_HEIGHT);
    const uint lane   = gtid.x + gtid.y * 16u;

    // Histogram: 768 bins in 3 KB of groupshared memory, one global atomic per non-empty bin per group instead of
    // one per sample. Both barriers are reached by every thread in the group (the out-of-range threads skip only
    // the sampling), which the barrier rule requires.
    gHist[lane]        = 0u;
    gHist[lane + 256u] = 0u;
    gHist[lane + 512u] = 0u;
    barrier();

    if (inRange)
    {
        float3 rgb = ScopeDisplayRGB(tex2Dfetch(ReShade::BackBuffer, px).rgb);

        if (ShowScope == 2 || ShowScope == 6)
        {
            // Vectorscope: Cb right (+x), Cr up (-y in screen coordinates), +/-0.6 over the panel.
            float2 cbcr = RgbToCbCr(rgb, ScopeTargetSpace());
            float2 uv = float2(0.5 + cbcr.x * (1.0 / 1.2), 0.5 - cbcr.y * (1.0 / 1.2));
            int2 vc = clamp(int2(uv * 255.0 + 0.5), 0, 255);
            atomicAdd(stVec, vc, 1u);
        }
        else if (ShowScope == 3)
        {
            // RGB histogram: 3 x 256 bins into the group's copy.
            int3 bins = clamp(int3(rgb * 255.0 + 0.5), 0, 255);
            atomicAdd(gHist[(int)bins.r], 1u);
            atomicAdd(gHist[(int)bins.g + 256], 1u);
            atomicAdd(gHist[(int)bins.b + 512], 1u);
        }
    }

    barrier();

    if (ShowScope == 3)
    {
        uint v0 = gHist[lane];
        uint v1 = gHist[lane + 256u];
        uint v2 = gHist[lane + 512u];
        if (v0 != 0u) atomicAdd(stHist, int2((int)lane,        0), v0);
        if (v1 != 0u) atomicAdd(stHist, int2((int)lane + 256,  0), v1);
        if (v2 != 0u) atomicAdd(stHist, int2((int)lane + 512,  0), v2);
    }
}

// ---------------------------------------------------------------------------
// Pass 3: the histogram's normaliser. One thread scans the 768 bins; the pass is dispatched 1x1x1 and only does
// work for the histogram mode.
// work for the histogram mode. A single thread keeps the reduction simple; 768 fetches a frame is nothing next to
// the full-resolution accumulate pass.
void HistPeakCS(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x != 0 || ScopeHidden())
        return;

    uint peak = 1u;
    if (ShowScope == 3)
    {
        peak = 0u;
        for (int i = 0; i < 768; i++)
            peak = max(peak, tex2Dfetch(sHist, int2(i, 0)).r);
        peak = max(peak, 1u);
    }

    tex2Dstore(stHistPeak, int2(0, 0), peak);
}

// ---------------------------------------------------------------------------
// Telemetry reduction: fixed 256x144 sample grid -> peak nits, mean nits and average display luma (APL)
// for the current frame. Groups reduce 16x16 samples in groupshared memory before three global atomics per group.
// ---------------------------------------------------------------------------

void TelemetryCS(uint3 tid : SV_DispatchThreadID, uint3 gtid : SV_GroupThreadID)
{
    if (!ShowTelemetry || ScopeHidden())
        return;

    const float2 uv = (float2(tid.xy) + 0.5) / float2(256.0, 144.0);
    const int2 src = clamp(int2(uv * float2(BUFFER_WIDTH, BUFFER_HEIGHT)),
                           int2(0, 0), int2(BUFFER_WIDTH - 1, BUFFER_HEIGHT - 1));
    const float3 raw = tex2Dfetch(ReShade::BackBuffer, src).rgb;
    const float nits = clamp(LuminanceNits(raw), 0.0, 10000.0);
    const float yDisp = dot(ScopeDisplayRGB(raw), float3(0.2126, 0.7152, 0.0722));

    const uint lane = gtid.x + gtid.y * 16u;
    gTelMax[lane] = nits;
    gTelSumNits[lane] = nits;
    gTelSumApl[lane] = yDisp;
    barrier();

    for (uint s = 128u; s > 0u; s >>= 1u)
    {
        if (lane < s)
        {
            gTelMax[lane] = max(gTelMax[lane], gTelMax[lane + s]);
            gTelSumNits[lane] += gTelSumNits[lane + s];
            gTelSumApl[lane] += gTelSumApl[lane + s];
        }
        barrier();
    }

    if (lane == 0u)
    {
        uint peakFixed = (uint)min(floor(gTelMax[0] * 16.0 + 0.5), 4000000000.0);
        uint sumNitsFixed = (uint)min(floor(gTelSumNits[0] * 4.0 + 0.5), 4000000000.0);
        uint sumAplFixed = (uint)min(floor(gTelSumApl[0] * 4095.0 + 0.5), 4000000000.0);
        atomicMax(stTelemetry, int2(0, 0), peakFixed);
        atomicAdd(stTelemetry, int2(1, 0), sumNitsFixed);
        atomicAdd(stTelemetry, int2(2, 0), sumAplFixed);
    }
}

float SampleDisplayLuma(int2 px, float3 weights)
{
    px = clamp(px, int2(0, 0), int2(BUFFER_WIDTH - 1, BUFFER_HEIGHT - 1));
    float3 c = ScopeDisplayRGB(tex2Dfetch(ReShade::BackBuffer, px).rgb);
    return dot(c, weights);
}

float ComputeScharrMagnitude(int2 px, float3 weights)
{
    float tl = SampleDisplayLuma(px + int2(-1, -1), weights);
    float tc = SampleDisplayLuma(px + int2( 0, -1), weights);
    float tr = SampleDisplayLuma(px + int2( 1, -1), weights);
    float ml = SampleDisplayLuma(px + int2(-1,  0), weights);
    float mr = SampleDisplayLuma(px + int2( 1,  0), weights);
    float bl = SampleDisplayLuma(px + int2(-1,  1), weights);
    float bc = SampleDisplayLuma(px + int2( 0,  1), weights);
    float br = SampleDisplayLuma(px + int2( 1,  1), weights);

    // Scharr weights give better rotational symmetry on diagonals than Sobel; the coring floor keeps sensor
    // grain from lighting up flat midtones.
    float gx = 3.0 * (tr - tl) + 10.0 * (mr - ml) + 3.0 * (br - bl);
    float gy = 3.0 * (bl - tl) + 10.0 * (bc - tc) + 3.0 * (br - tr);
    float mag = sqrt(gx * gx + gy * gy) * (1.0 / 16.0);
    return max(mag - 0.02, 0.0);
}

float DrawTargetBox(float2 uv, float3 barRgb, int space, float2 fw)
{
    float2 cbcr = RgbToCbCr(barRgb, space);
    float2 targetUv = float2(0.5 + cbcr.x * (1.0 / 1.2), 0.5 - cbcr.y * (1.0 / 1.2));
    float2 d = abs(uv - targetUv);
    float halfOuter = 0.016;
    // The box keeps its share of the panel; its stroke stays about one pixel at any HUD scale.
    float halfInner = max(halfOuter - max(fw.x, fw.y) * 0.75, 0.001);
    bool inOuter = (d.x <= halfOuter && d.y <= halfOuter);
    bool inInner = (d.x <= halfInner && d.y <= halfInner);
    return (inOuter && !inInner) ? 1.0 : 0.0;
}

// A small rotated-square outline: distinct from the square color-bar boxes, still one pixel thick at any HUD
// scale, and drawn in the swatch's own color so a target is traceable back to its Color Mixer control.
float DrawMixerTarget(float2 uv, float3 targetRgb, int space, float2 fw)
{
    float2 cbcr = RgbToCbCr(targetRgb, space);
    float2 targetUv = float2(0.5 + cbcr.x * (1.0 / 1.2), 0.5 - cbcr.y * (1.0 / 1.2));
    float2 d = abs(uv - targetUv);
    float diamond = d.x + d.y;
    float halfOuter = 0.0125;
    return (abs(diamond - halfOuter) <= max(fw.x, fw.y)) ? 1.0 : 0.0;
}

float3 RenderVectorscopeGraticule(float2 uv, int space)
{
    float3 grat = float3(0.0, 0.0, 0.0);
    float2 centered = uv - 0.5;
    float r = length(centered);
    // One-pixel lines at any HUD scale: fwidth is the UV step of one screen pixel.
    float2 fw = fwidth(uv) * 0.75;
    float  rw = fwidth(r) * 0.75;

    // Outer circle (100% ring) and inner 75% ring.
    if (abs(r - 0.492) <= rw || abs(r - 0.375) <= rw)
        grat += float3(0.16, 0.16, 0.18);

    // Center crosshair.
    if ((abs(centered.x) <= fw.x && abs(centered.y) <= 0.492) ||
        (abs(centered.y) <= fw.y && abs(centered.x) <= 0.492))
        grat += float3(0.12, 0.12, 0.14);

    // 123-degree I-line (skin-tone reference in +Cb right / +Cr up space).
    float rad = radians(123.0);
    float2 skinDir = float2(cos(rad), -sin(rad));
    float proj = dot(centered, skinDir);
    float perp = abs(dot(centered, float2(-skinDir.y, skinDir.x)));
    if (proj > 0.0 && proj < 0.492 && perp <= max(fw.x, fw.y))
        grat += float3(0.32, 0.24, 0.16);

    // 75% and 100% primary/secondary color-bar targets (R, Yl, G, Cy, B, Mg).
    float3 bars[6] = {
        float3(1.0, 0.0, 0.0),
        float3(1.0, 1.0, 0.0),
        float3(0.0, 1.0, 0.0),
        float3(0.0, 1.0, 1.0),
        float3(0.0, 0.0, 1.0),
        float3(1.0, 0.0, 1.0)
    };

    [unroll]
    for (int i = 0; i < 6; ++i)
    {
        float box75 = DrawTargetBox(uv, bars[i] * 0.75, space, fwidth(uv));
        float box100 = DrawTargetBox(uv, bars[i], space, fwidth(uv));
        grat += bars[i] * (0.45 * box75 + 0.25 * box100);
    }

    // Mastering's Color Mixer target swatches. Read from the shared state matching HC Mastering's own
    // uniforms; if Mastering is absent or stale the shared header falls back to its defaults.
    [unroll]
    for (int m = 0; m < 8; ++m)
    {
        float3 sw = HCMixerTarget(m, HC_FRAMECOUNT);
        float mk = DrawMixerTarget(uv, sw, space, fw);
        grat += saturate(sw * 0.8 + 0.2) * (0.55 * mk);
    }

    return grat;
}

// Manual bilinear fetch on the R32U trace textures: R32U has no hardware filtering, so the four taps are fetched
// and blended here. The half-texel offset puts the sample at the texel centres.
float WaveBilinearRaw(float2 uv)
{
    float2 p = uv * float2(768.0, 256.0) - 0.5;
    float2 f = p - floor(p);
    int2 i0 = (int2)floor(p);
    int2 i1 = i0 + int2(1, 1);
    i0 = clamp(i0, int2(0, 0), int2(767, 255));
    i1 = clamp(i1, int2(0, 0), int2(767, 255));
    float c00 = (float)tex2Dfetch(sWave, int2(i0.x, i0.y)).r;
    float c10 = (float)tex2Dfetch(sWave, int2(i1.x, i0.y)).r;
    float c01 = (float)tex2Dfetch(sWave, int2(i0.x, i1.y)).r;
    float c11 = (float)tex2Dfetch(sWave, int2(i1.x, i1.y)).r;
    return lerp(lerp(c00, c10, f.x), lerp(c01, c11, f.x), f.y);
}

float WaveBilinear(float2 uv)
{
    float c = WaveBilinearRaw(uv);
    if (WaveformLowPass)
        c = 0.25 * WaveBilinearRaw(uv + float2(-1.0 / 768.0, 0.0))
          + 0.50 * c
          + 0.25 * WaveBilinearRaw(uv + float2( 1.0 / 768.0, 0.0));
    return c * (1.0 / 16.0);
}

// Bilinear fetch inside one 256x256 wave panel; uv spans that panel only.
float WaveBilinearPanelRaw(float2 uv, int panel)
{
    float2 p = float2((panel + uv.x) * 256.0, uv.y * 256.0) - 0.5;
    float2 f = p - floor(p);
    int2 i0 = (int2)floor(p);
    int2 i1 = i0 + int2(1, 1);
    int xmin = panel * 256;
    int xmax = xmin + 255;
    i0 = clamp(i0, int2(xmin, 0), int2(xmax, 255));
    i1 = clamp(i1, int2(xmin, 0), int2(xmax, 255));
    float c00 = (float)tex2Dfetch(sWave, i0).r;
    float c10 = (float)tex2Dfetch(sWave, int2(i1.x, i0.y)).r;
    float c01 = (float)tex2Dfetch(sWave, int2(i0.x, i1.y)).r;
    float c11 = (float)tex2Dfetch(sWave, i1).r;
    return lerp(lerp(c00, c10, f.x), lerp(c01, c11, f.x), f.y);
}

float WaveBilinearPanel(float2 uv, int panel)
{
    float c = WaveBilinearPanelRaw(uv, panel);
    if (WaveformLowPass)
        c = 0.25 * WaveBilinearPanelRaw(uv + float2(-1.0 / 256.0, 0.0), panel)
          + 0.50 * c
          + 0.25 * WaveBilinearPanelRaw(uv + float2( 1.0 / 256.0, 0.0), panel);
    return c * (1.0 / 16.0);
}

float VecBilinear(float2 uv)
{
    float2 p = uv * 256.0 - 0.5;
    float2 f = p - floor(p);
    int2 i0 = (int2)floor(p);
    int2 i1 = i0 + int2(1, 1);
    i0 = clamp(i0, int2(0, 0), int2(255, 255));
    i1 = clamp(i1, int2(0, 0), int2(255, 255));
    float c00 = (float)tex2Dfetch(sVec, int2(i0.x, i0.y)).r;
    float c10 = (float)tex2Dfetch(sVec, int2(i1.x, i0.y)).r;
    float c01 = (float)tex2Dfetch(sVec, int2(i0.x, i1.y)).r;
    float c11 = (float)tex2Dfetch(sVec, int2(i1.x, i1.y)).r;
    return lerp(lerp(c00, c10, f.x), lerp(c01, c11, f.x), f.y);
}

// Scope panel content. `uv` spans the panel and the result is display sRGB (background, graticule and traces),
// before the border and buffer encoding.
float3 RenderScopePanel(float2 uv, int showScope, float totalSamples)
{
    float3 scopeSrgb = float3(0.035, 0.035, 0.04);
    float2 fw = fwidth(uv) * 0.75;

    if (showScope == 6)
    {
        float split = 540.0 / 750.0;
        if (uv.x < split)
        {
            uv.x /= split;
            showScope = 1;
        }
        else
        {
            uv.x = (uv.x - split) / (1.0 - split);
            showScope = 2;
        }
    }

    if (showScope == 1)
    {
        // Wave parade.
        if (ShowGraticule)
        {
            // 0%, 25%, 50%, 75%, 100% horizontal lines and the two panel dividers, one pixel wide at any scale.
            float gy = frac(uv.y * 4.0);
            if (min(gy, 1.0 - gy) * 0.25 <= fw.y)
                scopeSrgb += float3(0.11, 0.11, 0.12);

            float gx = frac(uv.x * 3.0);
            if (min(gx, 1.0 - gx) / 3.0 <= fw.x)
                scopeSrgb += float3(0.15, 0.15, 0.16);
        }

        float cnt = WaveBilinear(uv);

        // Normalise by the fraction of a column's samples that lands in this bin, not by the raw count: the raw
        // count scales with the frame size, so ultrawide or larger frames brightened the trace. A density of 1/12
        // of the column was full brightness before and stays full now; the log curve keeps the same dynamic range.
        float samplesPerColumn = max(totalSamples / 256.0, 1.0);
        float density = cnt / samplesPerColumn;
        float val = saturate(log2(1.0 + density * (12.0 * 255.0)) / log2(256.0) * ScopeGain);

        int panel = clamp((int)(uv.x * 3.0), 0, 2);
        float3 traceCol = (panel == 0) ? float3(1.0, 0.25, 0.25)
                        : (panel == 1) ? float3(0.25, 1.0, 0.35)
                                       : float3(0.30, 0.55, 1.0);
        scopeSrgb += traceCol * val;
    }
    else if (showScope == 4 || showScope == 5)
    {
        // Single-panel waveform: Luma Waveform or RGB Overlay.
        if (ShowGraticule)
        {
            float gy = frac(uv.y * 4.0);
            if (min(gy, 1.0 - gy) * 0.25 <= fw.y)
                scopeSrgb += float3(0.11, 0.11, 0.12);
            float gx = frac(uv.x * 4.0);
            if (min(gx, 1.0 - gx) * 0.25 <= fw.x)
                scopeSrgb += float3(0.11, 0.11, 0.12);
        }

        float samplesPerColumn = max(totalSamples / 256.0, 1.0);
        if (showScope == 4)
        {
            float cnt = WaveBilinearPanel(uv, 0);
            float density = cnt / samplesPerColumn;
            float val = saturate(log2(1.0 + density * (12.0 * 255.0)) / log2(256.0) * ScopeGain);
            scopeSrgb += float3(0.88, 0.90, 0.95) * val;
        }
        else
        {
            float rCnt = WaveBilinearPanel(uv, 0);
            float gCnt = WaveBilinearPanel(uv, 1);
            float bCnt = WaveBilinearPanel(uv, 2);
            float rVal = saturate(log2(1.0 + (rCnt / samplesPerColumn) * (12.0 * 255.0)) / log2(256.0) * ScopeGain);
            float gVal = saturate(log2(1.0 + (gCnt / samplesPerColumn) * (12.0 * 255.0)) / log2(256.0) * ScopeGain);
            float bVal = saturate(log2(1.0 + (bCnt / samplesPerColumn) * (12.0 * 255.0)) / log2(256.0) * ScopeGain);
            scopeSrgb += float3(1.0, 0.25, 0.25) * rVal
                       + float3(0.25, 1.0, 0.35) * gVal
                       + float3(0.30, 0.55, 1.0) * bVal;
        }
    }
    else if (showScope == 2)
    {
        // Vectorscope.
        if (ShowGraticule)
            scopeSrgb += RenderVectorscopeGraticule(uv, ScopeTargetSpace());

        float cnt = VecBilinear(uv);
        float normDenom = max(totalSamples / 256.0, 1.0);
        float val = saturate(log2(cnt + 1.0) / log2(normDenom + 1.0) * ScopeGain);

        // Tint the trace by its own Cb/Cr position, reconstructed at the 50% luma point.
        float2 cbcr = float2((uv.x - 0.5) * 1.2, (0.5 - uv.y) * 1.2);
        float3 w = GetLumaWeights(ScopeTargetSpace());
        float rOff = cbcr.y * 2.0 * (1.0 - w.r);
        float bOff = cbcr.x * 2.0 * (1.0 - w.b);
        float gOff = -(w.r * rOff + w.b * bOff) / w.g;
        float3 chromaTint = saturate(0.5 + float3(rOff, gOff, bOff));
        scopeSrgb += chromaTint * val;
    }
    else if (showScope == 3)
    {
        // RGB histogram.
        if (ShowGraticule)
        {
            float gx = frac(uv.x * 4.0);
            if (min(gx, 1.0 - gx) * 0.25 <= fw.x)
                scopeSrgb += float3(0.11, 0.11, 0.12);
        }

        int bin = clamp((int)(uv.x * 256.0), 0, 255);
        float3 counts = float3(
            (float)tex2Dfetch(sHist, int2(bin,       0)).r,
            (float)tex2Dfetch(sHist, int2(bin + 256, 0)).r,
            (float)tex2Dfetch(sHist, int2(bin + 512, 0)).r
        );

        // Normalise to the largest bin, with 3 % headroom so the peak never touches the border. A fixed
        // fraction of totalSamples saturated every bin above 1/32 of the image, which flattened the shape.
        float normDenom = max((float)tex2Dfetch(sHistPeak, int2(0, 0)).r, 1.0);
        float3 heights = saturate((log2(counts + 1.0) / log2(normDenom + 1.0)) * ScopeGain * 0.97);
        float yFromBottom = 1.0 - uv.y;

        // A dim fill and a bright one-pixel top edge per channel, so overlapping R, G and B bars stay readable
        // instead of merging into a white block.
        float3 fill = (1.0 - step(heights, yFromBottom)) * 0.35;
        float3 stroke = 1.0 - step(float3(fw.y, fw.y, fw.y), abs(yFromBottom - heights));
        scopeSrgb += max(fill, stroke);
    }

    return scopeSrgb;
}

struct VSOUT
{
    float4 vpos : SV_Position;
    float2 uv : TEXCOORD0;
};

float2 PinnedPixel()
{
    float2 stored = tex2Dfetch(sMousePoint, int2(0, 0)).xy;
    float2 pt = (stored.x > 0.5 || stored.y > 0.5) ? stored : MOUSE_POINT;
    return clamp(pt, float2(0.0, 0.0), float2(BUFFER_WIDTH - 1.0, BUFFER_HEIGHT - 1.0));
}

float4 CompositePS(VSOUT i) : SV_Target
{
    float4 vpos = i.vpos;
    float2 uv = i.uv;
    int2 px = int2(vpos.xy);
    float4 orig = tex2Dfetch(ReShade::BackBuffer, px);
    if (ScopeHidden())
        return float4(orig.rgb, orig.a);

    float3 outColor = orig.rgb;
    float3 disp = ScopeDisplayRGB(orig.rgb);
    float yDisplay = dot(disp, float3(0.2126, 0.7152, 0.0722));

    // 1. Optional false color replaces the frame. A stale scene tap falls back to ARRI IRE display bands.
    if (FalseColor != 0)
    {
        int mode = ((FalseColor == 2 || FalseColor == 3) && !SceneTapLive()) ? 1 : FalseColor;
        float3 srgb;
        if (mode == 2)
        {
            float yScene = SceneTapLuma(uv);
            float stop = log2(max(yScene, 1e-6) / 0.18);
            srgb = ElZonePalette(stop);
        }
        else if (mode == 3)
        {
            float L = SceneTapLuma(uv);
            float V = (L < 0.01) ? (5.6 * L + 0.125) : (0.241514 * log10(L + 0.00873) + 0.598206);
            float ire = (V * 1023.0 - 64.0) / (940.0 - 64.0) * 100.0;
            srgb = VLogIrePalette(ire, yDisplay);
        }
        else if (mode == 4)
        {
            srgb = HdrNitsPalette(LuminanceNits(orig.rgb));
        }
        else
        {
            srgb = ArriIrePalette(yDisplay);
        }
        outColor = EncodeOverlaySrgb(srgb);
    }

    // 2. Optional display-referred zebra, over the frame or the false-color output.
    if (ZebraMode != 0)
    {
        float peak = max(disp.r, max(disp.g, disp.b));
        float threshold = (ZebraMode == 1) ? 0.98 : ((ZebraMode == 2) ? 0.70 : ZebraThreshold);
        bool zebraHit = (ZebraMode == 3) ? (LuminanceNits(orig.rgb) >= HC_SCOPE_PEAK_NITS) : (peak >= threshold);
        // The diagonal scrolls once a second (timer is milliseconds), so clipped highlights catch the eye.
        float stripe = frac((vpos.x + vpos.y) / 16.0 - ScopeTimerMs * 0.001);
        if (zebraHit && stripe < 0.5)
            outColor = EncodeOverlaySrgb(float3(1.0, 0.0, 1.0));
    }

    // 2b. EBU R103 out-of-range flags: catch negative scRGB and RGB excursions outside -5%..105%.
    if (ShowEbuFlags)
    {
#if BUFFER_COLOR_SPACE == 2
        float3 checkRgb = orig.rgb;
#else
        float3 checkRgb = disp;
#endif
        bool illegal = any(checkRgb < float3(-0.05, -0.05, -0.05))
                    || any(checkRgb > float3( 1.05,  1.05,  1.05));
        if (illegal && frac((vpos.x - vpos.y) / 12.0) < 0.5)
            outColor = EncodeOverlaySrgb(float3(1.0, 0.15, 0.85));
    }

    // 3. Optional Scharr focus peaking.
    if (FocusPeaking)
    {
        float3 weights = GetLumaWeights(ScopeTargetSpace());
        float edge = ComputeScharrMagnitude(px, weights);
        if (edge > PeakingThreshold)
        {
            float strength = saturate((edge - PeakingThreshold) / max(1.0 - PeakingThreshold, 1e-4));
            float3 peakBuf = EncodeOverlaySrgb(PeakingColor);
            outColor = lerp(outColor, peakBuf, lerp(0.55, 1.0, strength));
        }
    }

    // 4. Crosshair at the pinned readout pixel.
    if (PixelReadout != 0 && !ScopeHidden())
    {
        float2 d = abs(vpos.xy - PinnedPixel());
        bool cross = (d.x <= 2.5 && d.y <= 0.5) || (d.y <= 2.5 && d.x <= 0.5);
        if (cross && !(d.x < 1.0 && d.y < 1.0))
            outColor = EncodeOverlaySrgb(float3(1.0, 1.0, 1.0));
    }

    return float4(outColor, orig.a);
}

// ---------------------------------------------------------------------------
// Vertex-culled HUD geometry and seven-segment readouts
// ---------------------------------------------------------------------------

float2 ScopeBoxSize()
{
    float2 baseSize = (ShowScope == 2) ? float2(280.0, 280.0) : ((ShowScope == 6) ? float2(750.0, 210.0) : float2(540.0, 210.0));
    float2 screen = float2(BUFFER_WIDTH, BUFFER_HEIGHT);
    float2 boxSize = floor(baseSize * ScopeScale * float2(clamp(Desqueeze, 1.0, 2.0), 1.0));
    return min(boxSize, max(screen - 40.0, 1.0));
}

float2 ScopeTopLeft(float2 boxSize)
{
    float margin = 20.0;
    float2 screen = float2(BUFFER_WIDTH, BUFFER_HEIGHT);
    if (ScopeCorner == 1) return float2(margin, screen.y - boxSize.y - margin);
    if (ScopeCorner == 2) return float2(screen.x - boxSize.x - margin, margin);
    if (ScopeCorner == 3) return float2(margin, margin);
    if (ScopeCorner == 4) return floor((screen - boxSize) * 0.5);
    return screen - boxSize - margin;
}

float2 ReadoutSize()
{
    if (PixelReadout == 1) return float2(41.0, 59.0);
    if (PixelReadout == 3) return float2(41.0, 25.0);
    return float2(63.0, 25.0);
}

float SegmentMask(float2 p, float2 c, float2 h)
{
    float2 d = abs(p - c);
    return (d.x <= h.x && d.y <= h.y) ? 1.0 : 0.0;
}

float DigitOn(float2 p, uint mask)
{
    float on = 0.0;
    if ((mask & 1u) != 0u)  on = max(on, SegmentMask(p, float2(0.50, 0.08), float2(0.30, 0.055)));
    if ((mask & 2u) != 0u)  on = max(on, SegmentMask(p, float2(0.84, 0.29), float2(0.055, 0.20)));
    if ((mask & 4u) != 0u)  on = max(on, SegmentMask(p, float2(0.84, 0.71), float2(0.055, 0.20)));
    if ((mask & 8u) != 0u)  on = max(on, SegmentMask(p, float2(0.50, 0.92), float2(0.30, 0.055)));
    if ((mask & 16u) != 0u) on = max(on, SegmentMask(p, float2(0.16, 0.71), float2(0.055, 0.20)));
    if ((mask & 32u) != 0u) on = max(on, SegmentMask(p, float2(0.16, 0.29), float2(0.055, 0.20)));
    if ((mask & 64u) != 0u) on = max(on, SegmentMask(p, float2(0.50, 0.50), float2(0.28, 0.055)));
    return on;
}

uint DigitMask(int d)
{
    uint masks[10] = { 63u, 6u, 91u, 79u, 102u, 109u, 125u, 7u, 127u, 111u };
    return masks[clamp(d, 0, 9)];
}

int DigitAt(int value, int place)
{
    int d = value;
    int p = max(place, 0);
    if (p >= 4) d = d / 10000;
    else if (p == 3) d = d / 1000;
    else if (p == 2) d = d / 100;
    else if (p == 1) d = d / 10;
    else d = d;
    return d % 10;
}

VSOUT FrameVS(uint id : SV_VertexID)
{
    VSOUT o;
    float2 uv = float2((id << 1u) & 2u, id & 2u);
    o.uv = uv;
    o.vpos = float4(uv * float2(2.0, -2.0) + float2(-1.0, 1.0), 0.0, 1.0);
    bool active = !ScopeHidden()
        && (FalseColor != 0 || ZebraMode != 0 || ShowEbuFlags || FocusPeaking || PixelReadout != 0);
    if (!active)
        o.vpos = float4(1000000.0, 1000000.0, 0.0, 1.0);
    return o;
}

struct ScopeVSOUT
{
    float4 vpos : SV_Position;
    float2 uv : TEXCOORD0;
    float2 localPx : TEXCOORD1;
};

ScopeVSOUT ScopeVS(uint id : SV_VertexID)
{
    ScopeVSOUT o;
    float2 corners[6] = {
        float2(0.0, 0.0), float2(1.0, 0.0), float2(0.0, 1.0),
        float2(0.0, 1.0), float2(1.0, 0.0), float2(1.0, 1.0)
    };
    float2 corner = corners[clamp((int)id, 0, 5)];
    float2 boxSize = ScopeBoxSize();
    float2 topLeft = ScopeTopLeft(boxSize);
    o.uv = corner;
    o.localPx = corner * boxSize;
    float2 px = topLeft + o.localPx;
    float2 clip = float2(px.x / BUFFER_WIDTH * 2.0 - 1.0, 1.0 - px.y / BUFFER_HEIGHT * 2.0);
    o.vpos = float4(clip, 0.0, 1.0);
    if (ShowScope == 0 || ScopeHidden())
        o.vpos = float4(1000000.0, 1000000.0, 0.0, 1.0);
    return o;
}

float4 ScopePS(ScopeVSOUT i) : SV_Target
{
    float4 vpos = i.vpos;
    float2 uv = i.uv;
    float2 localPx = i.localPx;
    float2 boxSize = ScopeBoxSize();
    float totalSamples = max((float)SampleCount(), 1.0);
    float3 scopeSrgb = RenderScopePanel(uv, ShowScope, totalSamples);
    bool isBorder = (localPx.x < 1.0 || localPx.y < 1.0 ||
                     localPx.x >= boxSize.x - 1.0 || localPx.y >= boxSize.y - 1.0);
    if (isBorder)
        scopeSrgb = float3(0.24, 0.24, 0.26);
    float3 scopeBuf = EncodeOverlaySrgb(saturate(scopeSrgb));
    int2 px = clamp(int2(vpos.xy), int2(0, 0), int2(BUFFER_WIDTH - 1, BUFFER_HEIGHT - 1));
    float4 orig = tex2Dfetch(ReShade::BackBuffer, px);
    return float4(lerp(orig.rgb, scopeBuf, OverlayOpacity), orig.a);
}

float4 SaveMouseVS(uint id : SV_VertexID) : SV_Position
{
    float off = (MMB_CLICK && PixelReadout != 0 && !ScopeHidden()) ? 0.0 : 2.0;
    return float4(off, off, 0.0, 1.0);
}

float4 SaveMousePS(float4 vpos : SV_Position) : SV_Target
{
    return float4(MOUSE_POINT, 0.0, 0.0);
}

struct ReadoutVSOUT
{
    float4 vpos : SV_Position;
    float2 uv : TEXCOORD0;
};

ReadoutVSOUT ReadoutVS(uint id : SV_VertexID)
{
    ReadoutVSOUT o;
    float2 corners[6] = {
        float2(0.0, 0.0), float2(1.0, 0.0), float2(0.0, 1.0),
        float2(0.0, 1.0), float2(1.0, 0.0), float2(1.0, 1.0)
    };
    float2 corner = corners[clamp((int)id, 0, 5)];
    float2 size = ReadoutSize();
    float2 pt = PinnedPixel();
    float2 screen = float2(BUFFER_WIDTH, BUFFER_HEIGHT);
    float2 topLeft = clamp(pt + float2(12.0, 12.0), float2(0.0, 0.0), max(screen - size, float2(0.0, 0.0)));
    o.uv = corner;
    float2 px = topLeft + corner * size;
    float2 clip = float2(px.x / BUFFER_WIDTH * 2.0 - 1.0, 1.0 - px.y / BUFFER_HEIGHT * 2.0);
    o.vpos = float4(clip, 0.0, 1.0);
    if (PixelReadout == 0 || ScopeHidden())
        o.vpos = float4(1000000.0, 1000000.0, 0.0, 1.0);
    return o;
}

float4 ReadoutPS(ReadoutVSOUT i) : SV_Target
{
    float4 vpos = i.vpos;
    float2 uv = i.uv;
    float2 size = ReadoutSize();
    float2 cell = float2(9.0, 15.0);
    float2 gap = float2(2.0, 2.0);
    float2 pad = float2(5.0, 5.0);
    float2 q = uv * size - pad;

    float2 pt = PinnedPixel();
    int2 pp = clamp(int2(pt), int2(0, 0), int2(BUFFER_WIDTH - 1, BUFFER_HEIGHT - 1));
    float3 raw = tex2Dfetch(ReShade::BackBuffer, pp).rgb;
    float3 disp = ScopeDisplayRGB(raw);
    float3 readout = float3(0.015, 0.015, 0.02);

    if (q.x >= 0.0 && q.y >= 0.0)
    {
        int col = (int)floor(q.x / (cell.x + gap.x));
        int row = (int)floor(q.y / (cell.y + gap.y));
        if (PixelReadout == 1)
        {
            if (col >= 0 && col < 3 && row >= 0 && row < 3)
            {
                float2 dp = q - float2((float)col * (cell.x + gap.x), (float)row * (cell.y + gap.y));
                if (dp.x < cell.x && dp.y < cell.y)
                {
                    float3 ch = (row == 0) ? disp.rrr : ((row == 1) ? disp.ggg : disp.bbb);
                    int value = clamp((int)floor(ch.r * 255.0 + 0.5), 0, 255);
                    int digit = DigitAt(value, 2 - col);
                    float on = DigitOn(dp / cell, DigitMask(digit));
                    float3 tint = (row == 0) ? float3(1.0, 0.25, 0.25)
                                : (row == 1) ? float3(0.25, 1.0, 0.35)
                                             : float3(0.30, 0.55, 1.0);
                    readout = lerp(readout, tint, on);
                }
            }
        }
        else if (PixelReadout >= 2 && col >= 0 && col < 5 && row == 0)
        {
            float2 dp = q - float2((float)col * (cell.x + gap.x), 0.0);
            if (dp.x < cell.x && dp.y < cell.y)
            {
                float2 duv = dp / cell;
                if (PixelReadout == 2)
                {
                    float nits = LuminanceNits(raw);
                    int value = clamp((int)floor(nits + 0.5), 0, 99999);
                    int digit = DigitAt(value, 4 - col);
                    float on = DigitOn(duv, DigitMask(digit));
                    readout = lerp(readout, float3(1.0, 0.85, 0.25), on);
                }
                else
                {
                    float yScene = SceneTapLive()
                        ? SceneTapLuma((pt + 0.5) / float2(BUFFER_WIDTH, BUFFER_HEIGHT))
                        : dot(disp, float3(0.2126, 0.7152, 0.0722));
                    float stop = clamp(log2(max(yScene, 1e-6) / 0.18), -9.9, 9.9);
                    float3 tint = float3(0.40, 0.90, 0.50);
                    float on = 0.0;
                    if (col == 0)
                    {
                        float2 c = duv - 0.5;
                        on = (abs(c.y) <= 0.07 && abs(c.x) <= 0.30) ? 1.0 : 0.0;
                        if (stop >= 0.0 && abs(c.x) <= 0.07 && abs(c.y) <= 0.30)
                            on = 1.0;
                    }
                    else if (col == 1)
                    {
                        int v10 = clamp((int)floor(abs(stop) * 10.0 + 0.5), 0, 99);
                        on = max(DigitOn(duv, DigitMask(v10 / 10)),
                                 (duv.x > 0.82 && duv.y > 0.82) ? 1.0 : 0.0);
                    }
                    else if (col == 2)
                    {
                        int v10 = clamp((int)floor(abs(stop) * 10.0 + 0.5), 0, 99);
                        on = DigitOn(duv, DigitMask(v10 % 10));
                    }
                    readout = lerp(readout, tint, on);
                }
            }
        }
    }

    int2 px = clamp(int2(vpos.xy), int2(0, 0), int2(BUFFER_WIDTH - 1, BUFFER_HEIGHT - 1));
    float4 orig = tex2Dfetch(ReShade::BackBuffer, px);
    float3 buf = EncodeOverlaySrgb(saturate(readout));
    return float4(lerp(orig.rgb, buf, 0.92), orig.a);
}

struct TelemetryVSOUT
{
    float4 vpos : SV_Position;
    float2 uv : TEXCOORD0;
};

TelemetryVSOUT TelemetryVS(uint id : SV_VertexID)
{
    TelemetryVSOUT o;
    float2 corners[6] = {
        float2(0.0, 0.0), float2(1.0, 0.0), float2(0.0, 1.0),
        float2(0.0, 1.0), float2(1.0, 0.0), float2(1.0, 1.0)
    };
    float2 corner = corners[clamp((int)id, 0, 5)];
    float2 size = float2(75.0, 59.0);
    o.uv = corner;
    float2 pos = float2(20.0, (ShowScope != 0 && ScopeCorner == 3) ? 20.0 + ScopeBoxSize().y + 8.0 : 20.0);
    float2 px = pos + corner * size;
    float2 clip = float2(px.x / BUFFER_WIDTH * 2.0 - 1.0, 1.0 - px.y / BUFFER_HEIGHT * 2.0);
    o.vpos = float4(clip, 0.0, 1.0);
    if (!ShowTelemetry || ScopeHidden())
        o.vpos = float4(1000000.0, 1000000.0, 0.0, 1.0);
    return o;
}

float Glyph3x5(int g, int x, int y)
{
    if (x < 0 || x > 2 || y < 0 || y > 4)
        return 0.0;
    uint m = 0u;
    if (g == 0) { // P
        m = (y == 0) ? 7u : ((y == 1) ? 5u : ((y == 2) ? 7u : 4u));
    } else if (g == 1) { // K
        m = (y == 0) ? 5u : ((y == 1) ? 5u : ((y == 2) ? 6u : 5u));
    } else if (g == 2) { // A
        m = (y == 0) ? 2u : ((y == 1) ? 5u : ((y == 2) ? 7u : 5u));
    } else { // V
        m = (y == 0) ? 5u : ((y == 1) ? 5u : ((y == 2) ? 5u : ((y == 3) ? 5u : 2u)));
    }
    return ((m >> (2 - x)) & 1u) != 0u ? 1.0 : 0.0;
}

float4 TelemetryPS(TelemetryVSOUT i) : SV_Target
{
    float4 vpos = i.vpos;
    float2 uv = i.uv;
    float2 cell = float2(9.0, 15.0);
    float2 gap = float2(2.0, 2.0);
    float2 pad = float2(5.0, 5.0);
    float2 q = uv * float2(75.0, 59.0) - pad;
    float3 tel = float3(0.015, 0.015, 0.02);

    uint peakFixed = tex2Dfetch(sTelemetry, int2(0, 0)).r;
    uint sumNitsFixed = tex2Dfetch(sTelemetry, int2(1, 0)).r;
    uint sumAplFixed = tex2Dfetch(sTelemetry, int2(2, 0)).r;
    float peakNits = (float)peakFixed / 16.0;
    float avgNits = ((float)sumNitsFixed / 4.0) / 36864.0;
    float apl = ((float)sumAplFixed / 4095.0) / 36864.0 * 100.0;

    if (q.x >= 0.0 && q.y >= 0.0)
    {
        int row = (int)floor(q.y / (cell.y + gap.y));
        if (row >= 0 && row < 3)
        {
            float3 tint = (row == 0) ? float3(1.0, 0.90, 0.80)
                        : (row == 1) ? float3(0.95, 0.85, 0.20)
                                     : float3(0.30, 0.90, 0.45);
            float ly = q.y - (float)row * (cell.y + gap.y) - 5.0;
            if (ly >= 0.0 && ly < 5.0)
            {
                int g0 = (row == 0) ? 0 : ((row == 1) ? 2 : 2);
                int g1 = (row == 0) ? 1 : ((row == 1) ? 3 : 0);
                float on = 0.0;
                if (q.x >= 0.0 && q.x < 3.0)
                    on = Glyph3x5(g0, (int)floor(q.x), (int)floor(ly));
                else if (q.x >= 4.0 && q.x < 7.0)
                    on = Glyph3x5(g1, (int)floor(q.x - 4.0), (int)floor(ly));
                tel = lerp(tel, tint, on * 0.9);
            }
            float2 qd = q - float2(10.0, 0.0);
            if (qd.x >= 0.0)
            {
                int col = (int)floor(qd.x / (cell.x + gap.x));
                if (col >= 0 && col < 5 && row < 3)
                {
                    float2 dp = qd - float2((float)col * (cell.x + gap.x), (float)row * (cell.y + gap.y));
                    if (dp.x < cell.x && dp.y < cell.y)
                    {
                        float value = (row == 0) ? peakNits : ((row == 1) ? avgNits : apl);
                        int digit = DigitAt(clamp((int)floor(value + 0.5), 0, 99999), 4 - col);
                        float on = DigitOn(dp / cell, DigitMask(digit));
                        tel = lerp(tel, tint, on);
                    }
                }
            }
        }
    }

    int2 px = clamp(int2(vpos.xy), int2(0, 0), int2(BUFFER_WIDTH - 1, BUFFER_HEIGHT - 1));
    float4 orig = tex2Dfetch(ReShade::BackBuffer, px);
    float3 buf = EncodeOverlaySrgb(saturate(tel));
    return float4(lerp(orig.rgb, buf, 0.92), orig.a);
}

// ---------------------------------------------------------------------------
// Technique
// ---------------------------------------------------------------------------

technique HC_Scopes <
    enabled = false;
    enabled_in_screenshot = 0;
    ui_label = "HC Scopes";
    ui_tooltip = "Display-referred wave parade, vectorscope, histogram, luma waveform, RGB overlay, and Scharr focus peaking. Place it last; skipped during screenshots.";
>
{
    pass SaveMouse
    {
        VertexShader = SaveMouseVS;
        PixelShader = SaveMousePS;
        RenderTarget = TexMousePoint;
        PrimitiveTopology = POINTLIST;
        VertexCount = 1;
    }

    pass Clear
    {
        ComputeShader = ClearCS<16, 16, 1>;
        DispatchSizeX = 48;
        DispatchSizeY = 16;
        DispatchSizeZ = 1;
    }

    pass Waveform
    {
        ComputeShader = WaveformCS<1, 512, 1>;
        DispatchSizeX = 256;
        DispatchSizeY = 1;
        DispatchSizeZ = 1;
    }

    pass Accumulate
    {
        ComputeShader = AccumCS<16, 16, 1>;
        DispatchSizeX = (BUFFER_WIDTH + 15) / 16;
        DispatchSizeY = (BUFFER_HEIGHT + 15) / 16;
        DispatchSizeZ = 1;
    }

    pass HistPeak
    {
        ComputeShader = HistPeakCS<1, 1, 1>;
        DispatchSizeX = 1;
        DispatchSizeY = 1;
        DispatchSizeZ = 1;
    }

    pass Telemetry
    {
        ComputeShader = TelemetryCS<16, 16, 1>;
        DispatchSizeX = 16;
        DispatchSizeY = 9;
        DispatchSizeZ = 1;
    }

    pass Composite
    {
        VertexShader = FrameVS;
        PixelShader = CompositePS;
        PrimitiveTopology = TRIANGLELIST;
        VertexCount = 3;
    }

    pass ScopePanel
    {
        VertexShader = ScopeVS;
        PixelShader = ScopePS;
        PrimitiveTopology = TRIANGLELIST;
        VertexCount = 6;
    }

    pass ReadoutPanel
    {
        VertexShader = ReadoutVS;
        PixelShader = ReadoutPS;
        PrimitiveTopology = TRIANGLELIST;
        VertexCount = 6;
    }

    pass TelemetryPanel
    {
        VertexShader = TelemetryVS;
        PixelShader = TelemetryPS;
        PrimitiveTopology = TRIANGLELIST;
        VertexCount = 6;
    }

}
