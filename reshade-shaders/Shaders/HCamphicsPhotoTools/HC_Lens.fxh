/*==============================================================================

    HC Lens - the sensor, the field and the circle of confusion.

    Three effects need the same three things, so they live here instead of being copied: the vignette needs
    the field radius in millimeters, the depth of field needs the CoC law, and the chromatic aberration needs
    both. The copies had already started to drift once (a mirror in the test harness disagreed with the
    shader about which CoC gated a blend), so this is one place or none.

    A render is a *crop* of the sensor, not a stretch of it: the window is fitted inside 36x24 mm whichever
    way it is wider. 3:2 fills the sensor exactly, 16:9 crops the height, 4:3 crops the width, so the corner
    never leaves the image circle and the same lens behaves the same on every monitor shape.

    The CoC is the thin-lens one: c = f^2 / (N (S1 - f)) * |S2 - S1| / S2 is a diameter on the sensor, halved
    once here to give a radius, and scaled to pixels. Folded into k = f^2 / (N (S1 - f)) * pxPerMm, the whole
    law is c = k (S1 / S2 - 1): positive in front of the focus plane, negative behind it, and a pixel costs
    one divide, one multiply and one subtract.

==============================================================================*/

#ifndef _HC_LENS_INCLUDED
#define _HC_LENS_INCLUDED

#include "ReShade.fxh"
// The gate lives in HC_CameraState, so a Super35 or Micro Four Thirds body crops and falls off like one instead
// of like a full-frame camera with a longer lens. 36x24 - the desktop default - is exactly what this file used to
// hardcode, so a scene without the link renders as before.
#include "HC_Camera.fxh"

// Half the size, in millimeters, of the part of the sensor this render covers.
float2 SensorHalfMm(float aspect)
{
    float w = max(HCCam_GateW(), 1.0);
    float h = (aspect >= w / max(HCCam_GateH(), 1.0)) ? w * 0.5 / aspect
                                                     : max(HCCam_GateH(), 1.0) * 0.5;
    return float2(h * aspect, h);
}

// Distance from the optical axis, in millimeters on the sensor.
float2 FieldMm(float2 uv)
{
    return (uv - 0.5) * 2.0 * SensorHalfMm(ReShade::AspectRatio);
}

// Distance from the center to a frame corner, in millimeters - the natural unit for "how far out is this",
// and what a lateral chromatic aberration is quoted against.
float CornerMm()
{
    return length(SensorHalfMm(ReShade::AspectRatio));
}

// The active sensor width in millimeters: a render narrower than the gate aspect crops the horizontal span,
// so using the gate width would understate pixels per millimeter (and every corner shift and CoC with it).
float ActiveSensorWidth()
{
    return max(2.0 * SensorHalfMm(ReShade::AspectRatio).x, 1e-3);
}

// Pixels per millimeter of sensor *radius*, which is the scale the CoC law needs because a CoC is a radius
// and the thin-lens form gives a diameter. Half the plane scale below - do not use it for a distance.
float PixelsPerMm()
{
    return 0.5 * ((float)BUFFER_WIDTH / ActiveSensorWidth()) * 1000.0;
}

// Pixels per millimeter on the sensor plane: the full scale, for distances rather than radii. A lateral
// chromatic aberration is a displacement, so it quotes against this one - getting them mixed up doubles it.
float PixelsPerMmPlane()
{
    return (float)BUFFER_WIDTH / ActiveSensorWidth();
}

// k, the CoC in pixels a surface has at half the focus distance. Everything else is SignedCoCPixels.
float LensCoCSlopeK(float focusM, float focalMm, float fNumber)
{
    float S1 = max(focusM, 1e-3);
    float f  = focalMm * 0.001;
    float N  = max(fNumber, 1.0);

    return (f * f) / (N * max(S1 - f, 1e-4)) * PixelsPerMm();
}

// Signed radius in pixels at a depth: positive in front of the focus plane, negative behind it.
float LensSignedCoCPixels(float depthM, float k, float focusM)
{
    return k * (max(focusM, 1e-3) / max(depthM, 1e-3) - 1.0);
}

// Longitudinal CA fades quickly as the iris closes; the reference is wide open f/1.4.
#define HC_LENS_LOCA_REF_FNUMBER 1.4

float LensLoCAAperture()
{
    return pow(saturate(HC_LENS_LOCA_REF_FNUMBER / max(HCCam_FNumber(), 1.0)), 2.0);
}

#endif // _HC_LENS_INCLUDED
