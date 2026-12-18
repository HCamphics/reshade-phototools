/*==============================================================================

    HC Aperture - the pupil shape, shared by the bloom bake, the depth-of-field gather, the vignette and
    the flare ghosts.

    Repo:    https://github.com/HCamphics/reshade-phototools
    License: CC BY-NC 4.0 - see LICENSE in the repository root.

    Every effect asks the same question: given a point on the pupil, how much light gets through? The
    bloom bakes the answer into a PSF; the depth of field evaluates it per tap, per pixel, which lets
    it rotate the cat's-eye clip with the pixel's field angle - something a single baked kernel cannot
    do. Keeping one function means the effects cannot drift apart.

    The controls are no longer here. They are declared once in HC_CameraLink.fx and published through
    HC_Camera.fxh, so this module reads the pupil instead of defining it: LoadAperture() is one call per
    pixel, and PupilShape() takes the result by value. That matters - a texture read inside the gather's
    tap loop would be one read per tap for a value that cannot change within a frame.

==============================================================================*/

#ifndef _HC_APERTURE_INCLUDED
#define _HC_APERTURE_INCLUDED


#include "ReShade.fxh"
#include "HC_Camera.fxh"

// Self-contained: the depth-of-field effect includes this without the bloom around it.
static const float HC_TAU = 6.28318530718;

// The pupil as the current frame sees it, resolved from the link once per pixel. Values are clamped the
// way the controls' ranges clamp them, so a preset cannot hand the mask something its maths dislikes.
struct ApertureState
{
    float sides;
    float curvature;
    float softness;
    float rim;
    float center;
    float ring;
    float size;
    // Resolved once, so PupilShape does not re-test the link on every gather tap: that would be one texture
    // fetch per tap for a value that cannot change within a draw.
    bool  baked;
};

ApertureState LoadAperture()
{
    ApertureState s;

    s.baked = HCCam_Linked();

    if (s.baked)
    {
        float4 pupil = HCCam_Texel(HC_CAM_T_PUPIL);
        float4 apod  = HCCam_Texel(HC_CAM_T_APOD);
        float4 size  = HCCam_Texel(HC_CAM_T_SIZE);

        s.sides     = clamp(pupil.z, 3.0, 32.0);
        s.curvature = saturate(pupil.w);
        s.softness  = clamp(apod.x, 0.002, 0.9);
        s.rim       = saturate(apod.y);
        s.center    = saturate(apod.z);
        s.ring      = saturate(apod.w);
        s.size      = clamp(size.x, 0.005, 0.6);
    }
    else
    {
        s.sides     = HC_CAM_DEF_SIDES;
        s.curvature = HC_CAM_DEF_CURVATURE;
        s.softness  = HC_CAM_DEF_SOFTNESS;
        s.rim       = HC_CAM_DEF_RIM;
        s.center    = HC_CAM_DEF_CENTER;
        s.ring      = HC_CAM_DEF_RING;
        s.size      = HC_CAM_DEF_SIZE;
    }

    return s;
}

// How much of the pupil the barrel clips at a screen point, and which way it faces: the amount ramps from
// `start` of the way to the corner, so the center stays round and the corners bite hardest. The angle is in
// DEGREES because PupilShape converts with radians() - radians here would convert twice and pin the clip to
// one direction. Both callers share this, which keeps the stop where corners stop clipping equal to the stop
// where the bokeh discs go round.
float2 CatEyeAtField(float2 uv, float amount, float start)
{
    float2 field  = (uv - 0.5) * float2(ReShade::AspectRatio, 1.0);
    float2 corner = float2(ReShade::AspectRatio, 1.0) * 0.5;
    float  fr     = saturate(length(field) / length(corner));

    float s = min(start, 0.89);
    // pow(s, 1.5) written as s * sqrt(s): a log2/exp2 pair becomes a sqrt, and sopt measured it as
    // marginally closer to exact than the pow (1.19e-07 against 4.11e-07).
    float edgeT = saturate((fr - s) / (1.0 - s));
    float amt   = saturate(amount) * edgeT * sqrt(edgeT);

    return float2(amt, degrees(atan2(field.y, field.x)));
}

// The polygon fold: normalized radial distance, 1.0 at the iris edge. This is the function the link bakes
// into HC_PupilField, and the fallback when the link is not publishing - the reference implementation, so a
// disagreement between the two means the bake has a bug rather than this.
float PupilRnAnalytic(float2 d, ApertureState ap)
{
    float sector = HC_TAU / max(ap.sides, 3.0);

    float2 sized  = d * (2.0 / max(ap.size, 1e-4));
    float  radius = length(sized);
    float  th     = atan2(sized.y, sized.x);

    float a    = th - sector * floor(th / sector) - 0.5 * sector;
    float aa   = a * (1.0 - 0.995 * saturate(ap.curvature));
    float edge = cos(0.5 * sector) / max(cos(aa), 1e-3);

    return radius / max(edge, 1e-4);
}

// Per-pixel/per-vertex invariants for the pupil mask. The cat's-eye offset, its trig, the rim
// softness and the size conversion do not change across taps, so DoF hoists them out of its loops.
struct PupilPrecomp
{
    float2 catOff;
    float  rimSoft;
    float  edgeFade;
    float  invSize2;
    bool   hasCat;
    float  soft;
};

PupilPrecomp PupilPrecompute(float catEye, float catEyeAngle, float pixSoft, ApertureState ap)
{
    float size = max(ap.size, 1e-4);
    float apScale = size / 0.35;
    float ce = saturate(catEye);
    float u = min(0.85 * ce * apScale * apScale, 0.90);
    float ang = radians(catEyeAngle);
    PupilPrecomp p;
    p.catOff = float2(cos(ang), sin(ang)) * u;
    p.rimSoft = clamp(max(3.0 * ap.softness, pixSoft), 0.02, 0.35);
    p.edgeFade = saturate(u / max(p.rimSoft, 1e-3));
    p.invSize2 = 2.0 / size;
    p.hasCat = ce > 0.0;
    p.soft = clamp(max(ap.softness, pixSoft), 0.002, 0.9);
    return p;
}

// The pupil as a bare geometric mask, with the dust handed back separately. The shared pupil field
// already stores dirt; callers that attenuate the mask (and the bloom's debug view) multiply it in,
// because a fully opaque speck and the outside of the pupil both read zero in the attenuated mask.
// PupilShape below is this with the dust applied, so the maths stays in one place.
float PupilMaskCorePre(float2 d, PupilPrecomp pre, ApertureState ap,
                       out float dirtOut, bool coarse = false)
{
    // One fetch for both channels: this runs once per gather tap, and rn and dirt share a texel. `coarse` takes the
    // box-downsampled field instead, for the callers that sample it at tap spacing rather than per pixel.
    float rn, dirt;
    if (ap.baked)
    {
        float2 field = coarse ? HCCam_PupilFetchLow(d) : HCCam_PupilFetch(d);
        rn   = min(field.x, 4.0);
        dirt = field.y;
    }
    else
    {
        rn   = PupilRnAnalytic(d, ap);
        dirt = 1.0;
    }

    float soft = pre.soft;
    float mask = 1.0 - smoothstep(1.0 - soft, 1.0 + 0.5 * soft, rn);

    float ring = ap.ring;
    if (ring > 0.001)
        mask *= smoothstep(ring * 0.85, ring + 1e-4, rn);

    // Apodization: a narrow bright band at the pupil edge (soap-bubble rim) and a broad center glow, fitted
    // to six measured lens kernels at 5.8% mean profile error. Applied to the mask, so it composes with
    // blades, ring, cat's eye and dispersion for free; both at zero leaves the disc flat and the shader inert.
    float rim = ap.rim;
    float cen = ap.center;
    if (rim > 0.0 || cen > 0.0)
    {
        float band = exp(-(1.0 - rn) * (1.0 - rn) * 100.0);   // exp(-((1-rn)/0.10)^2)
        float hot  = exp(-rn * rn * 3.3058);                  // exp(-(rn/0.55)^2)
        mask *= max(1.0 + 1.8 * rim * band - cen * (1.0 - hot), 0.02);
    }

    // Mechanical vignetting: the barrel rims project onto the pupil, so what survives is the overlap of two
    // offset circles - a vesica, not a disc. Traced patents agree: a Helios 44-2 is 61% round in the corner at
    // f/2 and 95% at f/4, because stopping down pulls the iris inside the rims.
    if (pre.hasCat)
    {
        // Offset in pupil radii, from the traced corners: 0.62 is a Helios 44-2 at f/2, 0.85 a Canon RF
        // 85/1.2. The bite falls with pupil area, so stopping down removes it; the clamp keeps the strongest
        // setting short of a sliver.
        float2 q = d * pre.invSize2 - pre.catOff;
        // Softer than the blade edge, as the rim is defocused - but only the lens's own softness is amplified
        // by three. A per-tap footprint in that product eats the crescent into a blob.
        // That width is why the carve cannot simply multiply the mask: at zero offset the two pupils sit on top of each
        // other, and a soft edge nearly twice as wide as the blade's cuts into the interior. Blending the carve in by
        // how far the pupil has actually moved leaves the pupil untouched near Cat Eye Start and reaches full shape
        // once the offset is wider than the edge, where every traced amount already sits.
        float carve = 1.0 - smoothstep(1.0 - pre.rimSoft, 1.0 + 0.5 * pre.rimSoft, length(q));
        mask *= lerp(1.0, carve, pre.edgeFade);
    }

    dirtOut = dirt;
    return mask;
}

float PupilMaskCore(float2 d, float catEye, float catEyeAngle, float pixSoft, ApertureState ap,
                    out float dirtOut, bool coarse = false)
{
    PupilPrecomp pre = PupilPrecompute(catEye, catEyeAngle, pixSoft, ap);
    return PupilMaskCorePre(d, pre, ap, dirtOut, coarse);
}

float PupilShape(float2 d, float catEye, float catEyeAngle, float pixSoft, ApertureState ap)
{
    float dirt;
    return max(PupilMaskCore(d, catEye, catEyeAngle, pixSoft, ap, dirt) * dirt, 0.0);
}

// Same shape, read from the downsampled field: the depth of field's gather evaluates this once per tap, where the
// fine map is neither resolvable nor affordable.
float PupilShapeGather(float2 d, float catEye, float catEyeAngle, float pixSoft, ApertureState ap)
{
    float dirt;
    return max(PupilMaskCore(d, catEye, catEyeAngle, pixSoft, ap, dirt, true) * dirt, 0.0);
}

float PupilShapePre(float2 d, PupilPrecomp pre, ApertureState ap)
{
    float dirt;
    return max(PupilMaskCorePre(d, pre, ap, dirt) * dirt, 0.0);
}

float PupilShapeGatherPre(float2 d, PupilPrecomp pre, ApertureState ap)
{
    float dirt;
    return max(PupilMaskCorePre(d, pre, ap, dirt, true) * dirt, 0.0);
}

#endif // _HC_APERTURE_INCLUDED
