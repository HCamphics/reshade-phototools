/*==============================================================================

    HC Shutter - temporal and lamp exposure for a still camera.

    Repo:    https://github.com/HCamphics/reshade-phototools
    License: CC BY-NC 4.0 - see LICENSE in the repository root.

    Four things a shutter does to a frame:

      Motion blur. An exposure of Shutter Angle degrees covers that fraction of the
      frame interval, so moving content integrates along its one-frame screen path.
      The path is estimated by HC Motion (HC_Motion.fx), a separate effect enabled
      above this one; the shared field is read from the full-res field HC Motion publishes.
      It is one frame of history only and is consumed as a spatial sample path, not
      accumulated into the output, so there is no temporal ghosting after disocclusion.

      Rolling-shutter skew. The readout scans sensor rows top-down: row 0 (the top
      edge) is exposed and read Readout Time before the frame timestamp, the bottom
      row at it. The same flow shifts each row's sample time, so verticals lean
      under camera motion and the bands of flicker follow the same row clock.

      AC/PWM lamp flicker. The lamp ripple is integrated analytically over the
      Exposure Time window per sensor row, in scene-linear light. Mains uses one
      rectified term; PWM uses the exact closed-form pulse overlap (mean-normalized
      harmonics with the 1/D factor, no truncation) and a 100% on-time light leaves
      gain at 1.

      EFCS exposure shading. An optional top-to-bottom ramp from an electronic front
      curtain, visible at exposures under 2 ms and wide apertures.

    Pipeline, 1 pass
        ShutterComposite full  exposure integration, flicker, EFCS shading

    The motion field comes from HC_Motion.fx, which must be enabled ABOVE this effect
    (like Launchpad, it publishes the field into shared textures). With HC Motion off,
    absent or listed later, the composite sees a stale field stamp as zero flow and
    still applies flicker and EFCS shading. All defaults are inert on a static frame;
    the technique itself is disabled on load like the other optional looks. The motion
    debug views belong to HC Motion and are compiled with HC_MOTION_DEBUG=1.

    Place after the lens effects (DoF, CA, vignette, coating, bloom, flare, distortion)
    and HC Motion, and before HC Auto Exposure and HC Digital Sensor, so the sensor's
    noise, well clip and color see the modulated, integrated light.

    Timer/frametime units are verified against ReShade 6.9.0 source/runtime.cpp:
    frametime is milliseconds for the last frame, timer is integer milliseconds since
    game start exposed as float. Flicker converts timer to seconds with * 0.001; motion
    converts frametime to seconds for rolling-shutter row timing.

==============================================================================*/

#include "ReShade.fxh"
#include "ReShadeUI.fxh"
#include "HC_Camera.fxh"
#include "HC_Color.fxh"
#include "HC_Motion.fxh"

/*==============================================================================
    UI uniforms
==============================================================================*/

uniform float Amount <
    ui_type = "slider"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Shutter";
    ui_label = "Amount";
    ui_tooltip = "Master mix of the shutter result; 0 returns the untouched frame and 1 applies the full blur, skew, flicker and shading.";
> = 1.0;

uniform float ShutterAngle <
    ui_type = "slider"; ui_min = 0.0; ui_max = 360.0; ui_step = 1.0;
    ui_category = "Shutter";
    ui_label = "Shutter Angle";
    ui_tooltip = "Motion blur exposure as a fraction of frame time in degrees; 180 blurs half the frame interval and 0 leaves no blur.";
> = 180.0;

uniform float ReadoutTime <
    ui_type = "drag"; ui_min = 0.0; ui_max = 100.0; ui_step = 0.1;
    ui_category = "Shutter";
    ui_label = "Readout Time";
    ui_tooltip = "Full-frame row scan in milliseconds for rolling-shutter skew and lamp bands; 0 is a global shutter.";
> = 16.7;

uniform float FlickerDepth <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Lamp Flicker";
    ui_label = "Flicker Depth";
    ui_tooltip = "Lamp modulation depth from 0 to 1; 0 leaves the sensor clean, higher values deepen the rolling bands.";
> = 0.0;

uniform int FlickerMode <
    ui_type = "combo";
    ui_items = "Mains\0PWM\0";
    ui_category = "Lamp Flicker";
    ui_label = "Flicker Mode";
    ui_tooltip = "Which lamp model drives the ripple: Mains is a rectified 100 or 120 Hz lamp, PWM is a duty-cycle LED.";
> = 0;

uniform float FlickerFreq <
    ui_type = "drag"; ui_min = 50.0; ui_max = 2000.0; ui_step = 1.0;
    ui_category = "Lamp Flicker";
    ui_label = "Flicker Frequency";
    ui_tooltip = "Lamp ripple rate in Hz; 100 for 50 Hz mains, 120 for 60 Hz mains, or the PWM switching rate.";
> = 120.0;

uniform float ExposureTime <
    ui_type = "drag"; ui_min = 0.05; ui_max = 100.0; ui_step = 0.01;
    ui_category = "Lamp Flicker";
    ui_label = "Exposure Time";
    ui_tooltip = "Sensor integration window in milliseconds for lamp banding and EFCS shading; 8.33 ms cancels 120 Hz mains banding. It does not drive HC Auto Exposure.";
> = 8.33;

uniform float PwmDuty <
    ui_type = "drag"; ui_min = 0.01; ui_max = 0.99; ui_step = 0.01;
    ui_category = "Shutter - Advanced";
    ui_category_closed = true;
    ui_label = "PWM Duty";
    ui_tooltip = "LED on-time fraction in PWM mode; 0.5 is an even square wave and 0.99 leaves only a narrow dark gap.";
> = 0.5;

uniform float EFCSShading <
    ui_type = "drag"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Shutter - Advanced";
    ui_category_closed = true;
    ui_label = "EFCS Shading";
    ui_tooltip = "Adds top-to-bottom exposure shading from an electronic front curtain at exposures under 0.002 seconds and wide apertures; 0 is off.";
> = 0.0;

uniform float MaxBlur <
    ui_type = "drag"; ui_min = 0.0; ui_max = 50.0; ui_step = 0.5;
    ui_category = "Shutter - Advanced";
    ui_category_closed = true;
    ui_label = "Max Blur";
    ui_tooltip = "Caps the combined blur and skew offset in percent of frame height; lower prevents wrong motion vectors from streaking.";
> = 10.0;

uniform int MotionTaps <
    ui_type = "drag"; ui_min = 2; ui_max = 16; ui_step = 1;
    ui_category = "Shutter - Advanced";
    ui_category_closed = true;
    ui_label = "Motion Taps";
    ui_tooltip = "Samples taken along the motion path; higher smooths fast blur and costs more.";
> = 8;


// Declared last so the Debug section sits at the bottom of the panel, not the top.
#include "HC_Debug.fxh"

/*==============================================================================
    Resources and time sources
==============================================================================*/

// ReShade time sources, verified in runtime.cpp 6.9.0 (dc744a0 lines 3820-3824, 3880-3884):
// frametime is milliseconds for the last frame; timer is integer milliseconds since game start.
uniform float ShutterTimerMs < source = "timer"; >;
uniform float FrameTimeMs    < source = "frametime"; >;

sampler sShutterBack
{
    Texture   = ReShade::BackBufferTex;
    AddressU  = CLAMP;
    AddressV  = CLAMP;
    MagFilter = LINEAR;
    MinFilter = LINEAR;
    MipFilter = POINT;
};


/*==============================================================================
    Lamp flicker and EFCS shading
==============================================================================*/

// sin(x)/x with the removable singularity at zero filled by its Taylor limit. A sine within
// 1e-5 of zero is snapped to exact cancellation (an exposure spanning whole ripple periods).
float FlickerSinc(float x)
{
    if (abs(x) < 1e-4)
        return 1.0 - x * x * (1.0 / 6.0);

    const float s = sin(x);

    return (abs(s) < 1e-5) ? 0.0 : s / x;
}

// Integral residual of a duty-D pulse centered at u = 0.5 in one PWM cycle: the cumulative
// on-time rises by 1 per cycle, so K(u) = H(u) - u is periodic. The mean over an exposure
// window is 1 + (K(uEnd) - K(uStart)) / (f * ExposureSec), exact for any duty and exposure
// and equal to the infinite Fourier series a_k = 2 sin(pi k D) / (pi k D).
float PwmCycleK(float u, float duty)
{
    const float lo = 0.5 - 0.5 * duty;
    const float hi = 0.5 + 0.5 * duty;

    if (u < lo)
        return -u;
    if (u < hi)
        return (u - lo) / duty - u;

    return 1.0 - u;
}

// Per-sensor-row lamp gain in scene-linear light. ReShade uv.y is top-down, so row 0 is the
// top edge and is read ReadoutSec before the frame timestamp; the bottom row is read at the
// timestamp. Floored rows give every pixel on a sensor row the same phase. Timer is float32
// milliseconds (ULP about 2 ms near 2^24 ms, ~4.7 hours), so the clock phase is reduced before
// the sub-millisecond row offset is subtracted; the band spacing stays stable while absolute
// phase can drift in very long sessions.
float FlickerRowGain(float uvY)
{
    if (FlickerDepth <= 0.0)
        return 1.0;

    const float PI     = 3.14159265359;
    const float TWO_PI = 6.28318530718;
    const float H      = max((float)BUFFER_HEIGHT, 1.0);

    const float exposureSec = max(ExposureTime, 0.05) * 0.001;
    const float readoutSec  = max(ReadoutTime, 0.0) * 0.001;
    const float freqHz      = max(FlickerFreq, 1.0);

    const float row     = clamp(floor(uvY * H), 0.0, H - 1.0) / H;
    const float tauRead = readoutSec * (1.0 - row);
    const float tOffset = tauRead + 0.5 * exposureSec;

    const float baseCycles = frac(frac(freqHz * (ShutterTimerMs * 0.001)) - freqHz * tOffset);

    float gain = 1.0;

    if (FlickerMode == 0)
    {
        // Rectified mains: 50 Hz mains -> 100 Hz ripple, 60 Hz mains -> 120 Hz ripple.
        const float atten = FlickerSinc(PI * freqHz * exposureSec);
        gain += FlickerDepth * atten * cos(TWO_PI * baseCycles);
    }
    else if (PwmDuty < 0.999)
    {
        // Clamp the duty away from 0 (the 1/D normalization diverges there); a 100% on-time
        // light (D >= 0.999, reachable only from a preset) leaves gain at 1.
        const float duty     = clamp(PwmDuty, 0.01, 0.999);
        const float q        = max(freqHz * exposureSec, 1e-6);
        const float endCyc   = frac(baseCycles + 0.5 * freqHz * exposureSec);
        const float startCyc = frac(endCyc - freqHz * exposureSec);
        const float uEnd     = frac(endCyc + 0.5);
        const float uStart   = frac(startCyc + 0.5);
        const float mean     = 1.0 + (PwmCycleK(uEnd, duty) - PwmCycleK(uStart, duty)) / q;

        gain += FlickerDepth * (mean - 1.0);
    }

    return max(gain, 0.0);
}

float EfcsGain(float uvY)
{
    if (abs(EFCSShading) <= 1e-5)
        return 1.0;

    const float exposureSec = max(ExposureTime, 0.05) * 0.001;
    const float speedFactor = saturate((0.002 - exposureSec) / 0.0019);
    const float pupilFactor = 2.8 / max(HCCam_FNumber(), 0.7);
    const float stopShift   = EFCSShading * speedFactor * pupilFactor * (saturate(uvY) - 0.5) * 1.5;

    return exp2(stopShift);
}

/*==============================================================================
    Composite
==============================================================================*/

float3 SampleShutterLinear(float2 uv)
{
    return HCColor_BufferToLinear(tex2Dlod(sShutterBack, float4(uv, 0.0, 0.0)).rgb);
}

// SV_Position must stay first: ReShade assigns input registers by declaration order.
float4 ShutterPS(float4 vpos : SV_Position, float2 uv : TEXCOORD0) : SV_Target
{
    const float4 orig = tex2Dlod(sShutterBack, float4(uv, 0.0, 0.0));


    if (Amount <= 0.0)
        return HCWarn(orig, uv);

    const float3 origLin = HCColor_BufferToLinear(orig.rgb);
    const float  frameTime = clamp(FrameTimeMs * 0.001, 0.001, 1.0);
    const float  readoutSec = max(ReadoutTime, 0.0) * 0.001;
    const float  H = max((float)BUFFER_HEIGHT, 1.0);
    const float  row = clamp(floor(uv.y * H), 0.0, H - 1.0) / H;
    const float  tauRead = readoutSec * (1.0 - row);
    const float  exposureSec = (ShutterAngle / 360.0) * frameTime;

    const bool  motionAllowed = (ShutterAngle > 0.0 || ReadoutTime > 0.0);
    // HC Motion's shared field; zero when its stamp is not this frame's (effect off/absent/later).
    const float2 flowUv = HCMotionSampleFlow(uv, HCMotionLuma(orig.rgb));
    const float2 flowPx = flowUv * float2((float)BUFFER_WIDTH, (float)BUFFER_HEIGHT);
    const float  maxShiftPx = ((tauRead + exposureSec) / frameTime) * length(flowPx);
    const float  clampPx = MaxBlur * 0.01 * (float)BUFFER_HEIGHT;
    const float  clampScale = (maxShiftPx > 1e-5 && clampPx < maxShiftPx) ? clampPx / maxShiftPx : 1.0;
    const bool  motionOn = motionAllowed && min(maxShiftPx, clampPx) > 0.25;
    const bool  flickerOn = FlickerDepth > 0.0;
    const bool  efcsOn = abs(EFCSShading) > 1e-5;

    if (!motionOn && !flickerOn && !efcsOn)
        return HCWarn(orig, uv);

    float3 motionLin = origLin;

    if (motionOn)
    {
        const float2 flowScaled = flowPx * clampScale;
        const int    taps = (exposureSec > 1e-6) ? max(MotionTaps, 1) : 1;
        float3       acc  = 0.0;

        [loop]
        for (int i = 0; i < taps; ++i)
        {
            const float s = (exposureSec > 1e-6) ? ((float)i + 0.5) / (float)taps : 0.0;
            const float tBefore = tauRead + s * exposureSec;
            const float2 shiftPx = (tBefore / frameTime) * flowScaled;
            const float2 sampleUv = uv - shiftPx * float2(BUFFER_RCP_WIDTH, BUFFER_RCP_HEIGHT);

            acc += SampleShutterLinear(sampleUv);
        }

        motionLin = acc / (float)taps;
    }

    float3 effectLin = motionLin;

    if (flickerOn || efcsOn)
        effectLin *= FlickerRowGain(uv.y) * EfcsGain(uv.y);

    const float3 outLin = lerp(origLin, effectLin, saturate(Amount));

    return HCWarn(float4(HCColor_LinearToBuffer(outLin), orig.a), uv);
}

/*==============================================================================
    Technique
==============================================================================*/

// Disabled on load like the other optional looks. The single composite returns the frame
// untouched when Amount is 0 or when no motion, flicker or shading is active; the motion field
// is published by HC Motion, which must be enabled above this effect.
technique HC_Shutter <
    enabled = false;
    ui_label = "HC Shutter";
    ui_tooltip = "Shutter-angle motion blur and rolling-shutter skew from HC Motion's field, plus AC/PWM lamp flicker banding and EFCS shading. Needs HC Motion above it; place after the lens effects.";
>
{
    pass ShutterComposite { VertexShader = PostProcessVS; PixelShader = ShutterPS; }
}
