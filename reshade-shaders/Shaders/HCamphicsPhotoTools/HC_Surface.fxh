#ifndef _HC_SURFACE_INCLUDED
#define _HC_SURFACE_INCLUDED

// Shared procedural front-surface geometry: hashed curved scratches in phase-pupil coordinates.
// The hash is stateless like HC_LensDirt's so the geometry is a pure function of (settings, position).
// Bloom phase and the shared pupil field's weak transmission both call this same helper; the groove
// grid is scaled by HC_SURFACE_GRID_SCALE from physical pupil coordinates so the two agree on the
// physical location of every scratch.
#define HC_GROOVE_WIDTH 0.0025
#define HC_SURFACE_GRID_SCALE 3.0
// Weak rough-cut absorption: a scratch shifts phase first and blocks only a little. Artistic prior:
// 400 nm peak depth attenuates ~8% at a groove centre, 100 nm ~2%.
#define HC_GROOVE_LOSS_PER_NM 0.0002

uint SurfaceHash(uint v)
{
    v = v * 747796405u + 2891336453u;
    v = ((v >> ((v >> 28u) + 4u)) ^ v) * 277803737u;
    return (v >> 22u) ^ v;
}

float4 SurfaceHash4(int2 cell, uint salt)
{
    uint ux = (uint)cell.x;
    uint uy = (uint)cell.y;
    uint h0 = SurfaceHash(ux * 1597334673u ^ uy * 3812015801u ^ salt);
    uint h1 = SurfaceHash(h0 ^ 0x9E3779B9u);
    uint h2 = SurfaceHash(h1 ^ 0x85EBCA6Bu);
    uint h3 = SurfaceHash(h2 ^ 0xC2B2AE35u);
    return float4(h0, h1, h2, h3) * (1.0 / 4294967295.0);
}

// Non-wrapping smooth value noise for groove chatter; the surface is not periodic, unlike HC_LensDirt.
float SurfaceValueNoise(float2 p, uint salt)
{
    float2 fl = floor(p);
    int2   i0 = int2(fl);
    int2   i1 = i0 + 1;
    float2 f  = p - fl;
    f = f * f * (3.0 - 2.0 * f);

    float a = SurfaceHash4(i0, salt).x;
    float b = SurfaceHash4(int2(i1.x, i0.y), salt).x;
    float c = SurfaceHash4(int2(i0.x, i1.y), salt).x;
    float d = SurfaceHash4(i1, salt).x;

    return lerp(lerp(a, b, f.x), lerp(c, d, f.x), f.y);
}

// Plain Euclidean distance to a segment; phase-pupil coordinates do not wrap.
float2 SurfaceSegmentDistance(float2 p, float2 p0, float2 p1)
{
    float2 ab = p1 - p0;
    float  h  = saturate(dot(p - p0, ab) / max(dot(ab, ab), 1e-10));
    return float2(length(p - (p0 + ab * h)), h);
}

// Conservative AABB test for the quadratic's control-point hull plus a Gaussian tail margin.
bool SurfaceHullNear(float2 p, float2 lo, float2 hi, float margin)
{
    return all(p >= lo - margin) && all(p <= hi + margin);
}

// Hashed curved scratches: quadratic Bezier grooves through a bent midpoint, a mix of aligned and
// stray angles, power-law lengths and per-groove widths. Coverage combines like independent blockers
// so crossings saturate smoothly instead of forming flat-topped, hard-clipped plateaus.
float SurfaceScratchFamily(float2 q, float widthScale, float lengthScale, float spread,
                           int count, int seed, uint saltOffset)
{
    float cov = 0.0;
    uint salt = (uint)clamp(seed, 1, 999) * 193u + saltOffset;
    int live = clamp(count, 0, 16);

    [loop]
    for (int i = 0; i < 16; ++i)
    {
        if (i >= live)
            break;

        float4 rA = SurfaceHash4(int2(i, 1), salt + 7u);
        float4 rB = SurfaceHash4(int2(i, 2), salt + 101u);
        float4 rC = SurfaceHash4(int2(i, 3), salt + 211u);

        // 60% stay near the base axis, 40% swing out to a stray angle; jitter uses rA.z only,
        // and the stray base uses rC.x, so the two no longer share one random number. The stray
        // swing is continuous in spread (0 = aligned, 1 = full circle) instead of snapping on.
        float  jitter = radians((rA.z - 0.5) * 10.0 * spread);
        float  stray  = (rB.w >= 0.6) ? (rC.x - 0.5) * 6.2831853 * saturate(spread) : 0.0;
        float  ang    = stray + jitter;
        // A small floor keeps the cluster from stacking every groove on the origin at spread 0.
        float2 center = (rA.xy - 0.5) * 0.06 * (0.25 + 0.75 * max(spread, 0.0));
        float  len    = max((0.012 + 0.020 * pow(max(rA.w, 1e-4), 1.5)) * lengthScale, 1e-4);
        float2 dir    = float2(cos(ang), sin(ang));
        float2 perp   = float2(-dir.y, dir.x);
        float2 p0     = center - len * dir;
        float2 p2     = center + len * dir;
        float2 p1     = center + (rB.z - 0.5) * 0.8 * len * saturate(spread) * perp;

        float sig    = max(HC_GROOVE_WIDTH * widthScale * (0.65 + 0.70 * rB.y), 1e-5);
        float margin = 5.0 * sig;

        if (!SurfaceHullNear(q, min(p0, min(p1, p2)), max(p0, max(p1, p2)), margin))
            continue;

        float minD  = 1e9;
        float bestT = 0.0;
        float2 q0 = p0;

        [unroll]
        for (int k = 0; k < 4; ++k)
        {
            float  t1 = float(k + 1) * 0.25;
            float2 q1 = (1.0 - t1) * (1.0 - t1) * p0 + 2.0 * (1.0 - t1) * t1 * p1 + t1 * t1 * p2;
            float2 dt = SurfaceSegmentDistance(q, q0, q1);

            if (dt.x < minD)
            {
                minD  = dt.x;
                bestT = lerp(float(k) * 0.25, t1, dt.y);
            }
            q0 = q1;
        }

        // Smooth longitudinal taper. sqrt(sin) has an infinite derivative at the ends and would heap
        // aliasing into the phase gradient; squaring gives zero slope at both tips for one multiply.
        // The Gaussian cross-section is kept.
        float taper  = saturate(sin(3.14159265 * bestT));
        taper *= taper;
        float groove = (0.35 + 0.65 * rB.x) * taper * exp(-0.5 * (minD * minD) / (sig * sig));
        cov = 1.0 - (1.0 - cov) * (1.0 - groove);
    }

    return cov;
}

float SurfaceGrooveHeightNm(float2 d, float depthNm, float angleDeg, float wipeCross,
                            float widthScale, float lengthScale, float spread, int count, int seed)
{
    if (depthNm <= 0.0)
        return 0.0;

    float s, c;
    sincos(radians(angleDeg), s, c);
    float2 q = float2(d.x * c + d.y * s, -d.x * s + d.y * c);

    // No -q inversion: the weak phase's diffraction intensity is already symmetric, and the mirror
    // would clone every groove 180 degrees away in a bokeh disc.
    float h = SurfaceScratchFamily(q, widthScale, lengthScale, spread, count, seed, 0u);
    if (wipeCross > 0.0)
    {
        float2 qc = float2(q.y, -q.x);
        float crossCov = saturate(wipeCross)
                       * SurfaceScratchFamily(qc, widthScale, lengthScale, spread, count, seed, 1301u);
        h = 1.0 - (1.0 - h) * (1.0 - crossCov);
    }

    // One value-noise sample per texel, outside the groove loop: subtle skip-and-pressure beading.
    // Clear texels skip it entirely; most of the pupil misses every groove hull.
    if (h <= 0.0)
        return 0.0;
    float chatter = 0.75 + 0.25 * SurfaceValueNoise(q * 96.0,
                                                    (uint)clamp(seed, 1, 999) * 193u + 577u);
    h *= chatter;
    return -depthNm * saturate(h);
}

// Weak amplitude loss on the shared pupil field where a groove is cut. Kept separate from the
// geometry and from HC_DirtField: phase stays in the bloom, this only makes the scratch visible in
// bokeh and the bloom mask at the same physical location.
float SurfaceGrooveTransmission(float heightNm)
{
    return 1.0 - saturate(-heightNm * HC_GROOVE_LOSS_PER_NM);
}

#endif
