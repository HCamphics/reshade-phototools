/*==============================================================================

    HC Denoise - an agreement-weighted 3x3 for Monte-Carlo passes.

    Lifted out of HC_DoF.fx so it can be tuned on its own and reused, rather than living inside a depth of
    field pass that happens to need it. A gather that samples an aperture with a few dozen taps leaves
    grain; the answer is not a blur, because a blur also mixes everything the grain sits *on* - two sides
    of a silhouette, two layers with different coverage. So each neighbor is weighted by how much it
    agrees with the pixel about the things that matter, and disagrees are simply outvoted:

        guide agreement   the pixel's own "is this the same surface" signal - defocus in the depth of
                          field, coverage for a second layer, anything monotonic in a new effect
        luma agreement    the payload's own brightness, so a weight cannot average across an edge in the
                          image even when the guide says the surface is the same

    Two properties are worth stating because they are the reason this is not a lerp:

      * The center pixel is the seed at weight 1 and `strength` scales only the neighbors. Strength is
        therefore a *ratio*, not a mix: 1 means neighbors count as much as the center, 0.5 means the
        center outweighs them two to one, and 0 is an exact identity whatever the neighbors contain.
        Two-image blends can double-image; this cannot.

      * Averaging can overshoot the values around it, and an overshoot is the one thing a denoiser must
        never add. `DenoiseResolve` can clamp the result's luma back into the range of the samples it came
        from, which is what RTGI does on its early a-trous iterations. Worth being honest about: with the
        positive weights this module provides, the mean is a convex combination and the clamp can never
        fire - measured, not assumed (`dof_check.py` asserts the result stays inside the range either
        way). It stays because a caller may one day supply weights that are not convex - a sharpening
        term, a negative lobe - and because it costs two min/max per tap.

    Usage, for a single surface:

        DenoiseAccum acc = DenoiseSeed(center);
        DenoiseAdd(acc, tap1, guide1, centerGuide, scale, lumStop, strength);
        ... one call per neighbor ...
        float4 out = DenoiseResolve(acc, true);

    The taps are written out by the caller rather than looped here: DXC refuses to unroll a loop whose
    body contains `continue` or `break` (E5032), and a 3x3 written as eight calls is what the depth of
    field already does for that reason. Fetches also stay with the caller, so a pass that needs two
    payloads plus one guide can share three fetches across two accumulators instead of six.

    `guideScale` is the only tuning constant with a non-obvious meaning: the weight is
    exp2(-delta^2 * guideScale), so half weight lands at delta = sqrt(1 / guideScale). 0.16 puts it at 2.5
    px of CoC difference; 16 puts it at a quarter of full coverage.

    Why there is no temporal component, since the obvious next question is "why not accumulate frames":
    ReShade exposes no motion vectors and these effects declare no history buffers, so reprojection would
    have to come from a guide add-on that does not exist here. More fundamental, this pipeline's noise is
    *static in screen space* - the gather hashes its spiral on uv alone - so a frame-to-frame average would
    average the same error with itself, remove nothing, and add ghosting. Making temporal useful would mean
    animating that hash per frame first, which trades a fixed blotch a spatial filter can remove for
    animated grain that a screenshot can freeze mid-accumulation. For a photography pack that is a
    downgrade. So: spatial only, and the honest place to spend effort is the weights, not the history.

    (Written down after evaluating an SVGF/ReBLUR-style architecture for this module; the rest of that
    family - adaptive pass skipping, history clipping, motion-vector guides - follows from temporal
    accumulation and is out of reach for the same reason.)

==============================================================================*/

#ifndef HC_DENOISE_INCLUDED
#define HC_DENOISE_INCLUDED

static const float3 HC_LUMA = float3(0.2126, 0.7152, 0.0722);

struct DenoiseAccum
{
    float4 sum;          // payload, accumulated premultiplied by its weight
    float  weight;       // the sum of those weights
    float  centerLuma;   // the reference the luma weight is measured against
    float  lo;           // lowest payload luma seen, for the overshoot clamp
    float  hi;           // highest
};

DenoiseAccum DenoiseSeed(float4 center)
{
    DenoiseAccum a;
    a.sum        = center;
    a.weight     = 1.0;
    a.centerLuma = dot(center.rgb, HC_LUMA);
    a.lo         = a.centerLuma;
    a.hi         = a.centerLuma;
    return a;
}

void DenoiseAdd(inout DenoiseAccum a, float4 payload, float guide, float centerGuide,
                float guideScale, float lumStop, float strength)
{
    float lp = dot(payload.rgb, HC_LUMA);

    float dg = guide - centerGuide;
    float wg = exp2(-dg * dg * guideScale);

    float dl = lp - a.centerLuma;
    float wl = exp2(-dl * dl / (lumStop * lumStop));

    float  w = wg * wl * strength;
    a.sum    += payload * w;
    a.weight += w;
    a.lo      = min(a.lo, lp);
    a.hi      = max(a.hi, lp);
}

// The same tap with SVGF's inverse-variance luminance tolerance under a Gaussian: a noisy region accepts
// more disagreement, so grain is removed in proportion to how much there is. Zero reproduces the
// fixed-tolerance call exactly. The variance comes from a pre-pass, because it cannot be estimated from
// the taps without fetching them twice - see DoFVariance_CS in HC_DoF.fx.
void DenoiseAddVariance(inout DenoiseAccum a, float4 payload, float guide, float centerGuide,
                        float guideScale, float lumStop, float variance, float varianceScale,
                        float strength)
{
    // Squared tolerances add, so this is a variance at unit varianceScale rather than a sigma that could
    // collapse below the fixed one.
    float tol = sqrt(lumStop * lumStop + varianceScale * max(variance, 0.0));

    DenoiseAdd(a, payload, guide, centerGuide, guideScale, tol, strength);
}

// The overshoot clamp is skipped when the caller does not want it (a second layer that is already
// premultiplied by a coverage, for instance), but the range is still tracked: it costs two min/max.
float4 DenoiseResolve(DenoiseAccum a, bool clampToRange)
{
    float4 result = a.sum / max(a.weight, 1e-6);

    float lo = dot(result.rgb, HC_LUMA);
    if (clampToRange && lo > 1e-5)
        result.rgb *= clamp(lo, a.lo, a.hi) / lo;

    return result;
}

// Convenience for a single surface guided by another texture: the whole 3x3 in one call, for an effect
// that has nothing to share between callers. The depth of field does not use this - it fetches two
// payloads and one guide once per tap and feeds two accumulators - but a new effect usually will.
float4 Denoise3x3(sampler payload, sampler guide, float2 uv, float2 texel,
                  float guideScale, float lumStop, float strength, bool clampToRange)
{
    float4 center = tex2Dlod(payload, float4(uv, 0.0, 0.0));
    float  g0     = tex2Dlod(guide,   float4(uv, 0.0, 0.0)).r;

    DenoiseAccum acc = DenoiseSeed(center);

    // Eight offsets rather than a nested 3x3 with a `continue` for the center: DXC refuses to unroll a
    // body containing `continue` (E5032) and this repo's offline tests reject the shape outright.
    static const float2 kNeighbors[8] =
    {
        float2(-1.0, -1.0), float2(0.0, -1.0), float2(1.0, -1.0),
        float2(-1.0,  0.0),                     float2(1.0,  0.0),
        float2(-1.0,  1.0), float2(0.0,  1.0), float2(1.0,  1.0)
    };

    [unroll]
    for (int i = 0; i < 8; ++i)
    {
        float2 t = uv + kNeighbors[i] * texel;
        DenoiseAdd(acc, tex2Dlod(payload, float4(t, 0.0, 0.0)),
                   tex2Dlod(guide, float4(t, 0.0, 0.0)).r, g0, guideScale, lumStop, strength);
    }

    return DenoiseResolve(acc, clampToRange);
}

#endif // HC_DENOISE_INCLUDED
