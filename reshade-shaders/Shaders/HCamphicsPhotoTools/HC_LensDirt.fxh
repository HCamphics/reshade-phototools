/*==============================================================================

    HC Lens Dirt - the dust on the front element, baked rather than loaded

    The pack used to ship a 1024^2 PNG of dust. A PNG cannot be seeded, cannot be tuned per layer, and costs a texture
    search path plus a file that has to stay in step with the shader. Everything here is synthesised instead, from a
    stateless hash of the texel's cell, so the map exists only on the GPU and only changes when a control moves.

    The map is periodic by construction - every layer wraps on the unit square - because the pupil field tiles it
    (Dust Tiling, up to 4x with a per-cell shuffle). A generator that was not periodic would draw a seam at every tile
    edge, which is the one thing this effect cannot hide.

    What is baked is transmission: 1.0 is clean glass, 0.3 is a speck that blocks most of the light there. HC_CameraLink
    multiplies it into the shared pupil field, so the same dirt dims the bloom's PSF, the depth of field's bokeh and
    the flare's ghosts, once.

    Cost: 1024^2 texels of layered noise, but only on the frame a control moves - the state texture carries a
    signature and DIRT_TILE cuts the no-op dispatch to 65,536 threads, the trick the pupil field's own bake uses.

==============================================================================*/

#ifndef _HC_LENS_DIRT_INCLUDED
#define _HC_LENS_DIRT_INCLUDED

uniform float LensDirtDensity <
    ui_type = "drag"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05;
    ui_category = "Lens Dirt";
    ui_label = "Dust Density";
    ui_tooltip = "How many specks of dust: single grains and clusters. 0 leaves the glass clean.";
> = 1.0;

uniform float LensDirtScratches <
    ui_type = "drag"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05;
    ui_category = "Lens Dirt";
    ui_label = "Scratch Marks";
    ui_tooltip = "Fine scratch lines. Faint by design, because a real scratch scatters light rather than blocking it.";
> = 1.0;

uniform float LensDirtSmudge <
    ui_type = "drag"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05;
    ui_category = "Lens Dirt";
    ui_label = "Smudge Haze";
    ui_tooltip = "Wide soft patches, like a fingerprint: a broad dimming rather than a spot.";
> = 1.0;

uniform float LensDirtFibers <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05;
    ui_category = "Lens Dirt";
    ui_label = "Loose Fibers";
    ui_tooltip = "Curved hairs and fibers, which are very visible in bokeh.";
> = 1.0;

uniform float LensDirtSpots <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05;
    ui_category = "Lens Dirt";
    ui_label = "Water Spots";
    ui_tooltip = "Dried water drops: a bright ring around a nearly clear middle.";
> = 0.35;

uniform float LensDirtWipe <
    ui_type = "drag"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05;
    ui_category = "Lens Dirt";
    ui_label = "Wipe Streaks";
    ui_tooltip = "Uneven streaks left by a cloth, plus fine grain, so the dirt reads as one dirty surface.";
> = 1.0;

uniform int LensDirtSeed <
    ui_type = "slider"; ui_min = 1; ui_max = 999; ui_step = 1;
    ui_category = "Lens Dirt";
    ui_label = "Dust Seed";
    ui_tooltip = "Which dirt pattern to generate. Change it for a different lens with every other control untouched.";
> = 7;

/*==============================================================================
    Textures and state

    Storage writes rather than a render target, for the reason the pupil field uses them: a pass that early-outs must
    not have its target cleared underneath it, and storage writes are never cleared by the pass machinery.
==============================================================================*/

texture HC_DirtField { Width = HC_PUPIL_SIZE; Height = HC_PUPIL_SIZE; Format = R16F; };
sampler sHC_DirtField
{
    Texture   = HC_DirtField;
    AddressU  = WRAP;
    AddressV  = WRAP;
    MagFilter = LINEAR;
    MinFilter = LINEAR;
    MipFilter = POINT;
};

texture HC_DirtFieldState { Width = 1; Height = 1; Format = R32F; };
sampler sHC_DirtFieldState { Texture = HC_DirtFieldState; };

storage2D stHC_DirtField      { Texture = HC_DirtField; };
storage2D stHC_DirtFieldState { Texture = HC_DirtFieldState; };

/*==============================================================================
    Stateless hash

    One cell in, four deterministic numbers out. Nothing is stored between texels, so the bake is a pure function of
    (seed, position): it can run in any order, at any tile size, without seams.
==============================================================================*/

uint DirtHash(uint v)
{
    v = v * 747796405u + 2891336453u;
    v = ((v >> ((v >> 28u) + 4u)) ^ v) * 277803737u;
    return (v >> 22u) ^ v;
}

float4 DirtHash4(int2 cell, uint salt)
{
    uint ux = (uint)cell.x;
    uint uy = (uint)cell.y;
    uint h0 = DirtHash(ux * 1597334673u ^ uy * 3812015801u ^ salt);
    uint h1 = DirtHash(h0 ^ 0x9E3779B9u);
    uint h2 = DirtHash(h1 ^ 0x85EBCA6Bu);
    uint h3 = DirtHash(h2 ^ 0xC2B2AE35u);

    return float4(h0, h1, h2, h3) * (1.0 / 4294967295.0);
}

// HLSL's % truncates toward zero, so -1 % 8 is -1 and the "wrapped" cell would hash as 4294967295. Every index in
// this file goes through here for that reason: one negative index is a visible seam at the tile edge.
int2 DirtWrap(int2 c, int n)
{
    return (c % n + n) % n;
}

/*==============================================================================
    The layers
==============================================================================*/

// Smooth periodic value noise: the density field a speck layer is thinned by, and the micro-grain on top of it.
float DirtValueNoise(float2 uv, int n, uint salt)
{
    float2 p  = uv * float(n);
    int2   i0 = DirtWrap(int2(floor(p)), n);
    int2   i1 = DirtWrap(int2(floor(p)) + 1, n);
    float2 f  = frac(p);
    f = f * f * (3.0 - 2.0 * f);

    float a = DirtHash4(i0, salt).x;
    float b = DirtHash4(int2(i1.x, i0.y), salt).x;
    float c = DirtHash4(int2(i0.x, i1.y), salt).x;
    float d = DirtHash4(i1, salt).x;

    return lerp(lerp(a, b, f.x), lerp(c, d, f.x), f.y);
}

// Specks: at most one disc per cell, so 3x3 cells covers any disc that overlaps the texel. `densityField` thins the
// population toward clusters; that is one noise sample instead of a nested cluster mask per candidate cell, and it
// looks the same because the field is smooth, so the neighbours in one cluster agree about being in it.
float DirtSpecks(float2 uv, int gridN, float prob, float rMin, float rRatio,
                 float strMin, float strMax, float blur, float densityField, uint salt)
{
    float2 p    = uv * float(gridN);
    int2   cell = int2(floor(p));
    float2 f    = p - float2(cell);
    float  tpc  = float(HC_PUPIL_SIZE) / float(gridN);
    float  cov  = 0.0;

    // Not [unroll]: the body skips empty cells with continue, and DXC refuses to unroll a body that contains one.
    // The bounds are constant, so fxc unrolls it anyway where that pays.
    for (int dy = -1; dy <= 1; ++dy)
    {
        for (int dx = -1; dx <= 1; ++dx)
        {
            int2   nc = DirtWrap(cell + int2(dx, dy), gridN);
            float4 rA = DirtHash4(nc, salt);

            if (rA.x >= prob * densityField)
                continue;

            float4 rB     = DirtHash4(nc, salt + 101u);
            float2 rel    = f - (float2(dx, dy) + 0.15 + 0.70 * rA.yz);
            float  dist   = length(rel * tpc);
            float  rad    = rMin * pow(rRatio, rA.w);
            float  str    = lerp(strMin, strMax, rB.x);
            float  ang    = atan2(rel.y, rel.x);
            float  edge   = rad * (1.0 + blur * cos(3.0 * ang + 6.2831853 * rB.z));
            float  ramp   = max(0.35 * rad, 0.6);
            float  blob   = str * saturate((edge - dist) / ramp + 0.5);

            cov = 1.0 - (1.0 - cov) * (1.0 - blob);
        }
    }

    return cov;
}

// Smudges: an ellipse per cell, half of them ridged. The 1.45 on the minor axis is the anisotropy - a fingerprint
// pressed and dragged is longer than it is wide, and a circular patch reads as a smear artefact instead.
float DirtSmudges(float2 uv, float densityField, uint salt)
{
    const int gridN = 4;
    float2 p    = uv * float(gridN);
    int2   cell = int2(floor(p));
    float2 f    = p - float2(cell);
    float  tpc  = float(HC_PUPIL_SIZE) / float(gridN);
    float  cov  = 0.0;

    // Not [unroll]: the body skips empty cells with continue, and DXC refuses to unroll a body that contains one.
    for (int dy = -1; dy <= 1; ++dy)
    {
        for (int dx = -1; dx <= 1; ++dx)
        {
            int2   nc = DirtWrap(cell + int2(dx, dy), gridN);
            float4 rA = DirtHash4(nc, salt);

            if (rA.x >= 0.28 * densityField)
                continue;

            float4 rB     = DirtHash4(nc, salt + 211u);
            float2 dpx    = (f - (float2(dx, dy) + 0.20 + 0.60 * rA.yz)) * tpc;
            float  ca     = cos(6.2831853 * rB.z);
            float  sa     = sin(6.2831853 * rB.z);
            float2 rdpx   = float2(ca * dpx.x - sa * dpx.y, (sa * dpx.x + ca * dpx.y) * 1.45);
            float  dist   = length(rdpx);
            float  rad    = lerp(90.0, 240.0, rA.w);
            float  env    = saturate(1.0 - dist / rad);

            env = env * env * (3.0 - 2.0 * env);

            float ridge = 1.0;
            if (rB.w > 0.5)
            {
                float warp = 3.5 * sin(0.03 * dpx.x + 0.02 * dpx.y);
                ridge      = 0.65 + 0.35 * cos(0.55 * dist + warp);
            }

            float str = lerp(0.03, 0.08, rB.x);
            cov = 1.0 - (1.0 - cov) * (1.0 - env * str * (0.6 + 0.4 * ridge));
        }
    }

    return cov;
}

// Water spots: a ring, not a disc. The centre of a dried droplet is nearly clear and the residue sits at the rim, and
// that rim is the part that diffracts.
float DirtSpots(float2 uv, uint salt)
{
    const int gridN = 6;
    float2 p    = uv * float(gridN);
    int2   cell = int2(floor(p));
    float2 f    = p - float2(cell);
    float  tpc  = float(HC_PUPIL_SIZE) / float(gridN);
    float  cov  = 0.0;

    // Not [unroll]: the body skips empty cells with continue, and DXC refuses to unroll a body that contains one.
    for (int dy = -1; dy <= 1; ++dy)
    {
        for (int dx = -1; dx <= 1; ++dx)
        {
            int2   nc = DirtWrap(cell + int2(dx, dy), gridN);
            float4 rA = DirtHash4(nc, salt);

            if (rA.x >= 0.10)
                continue;

            float4 rB   = DirtHash4(nc, salt + 331u);
            float2 dpx  = (f - (float2(dx, dy) + 0.25 + 0.50 * rA.yz)) * tpc;
            float  dist = length(dpx);
            float  rad  = lerp(14.0, 38.0, rA.w);
            float  rim  = exp(-0.5 * pow((dist - rad) / 1.8, 2.0));
            float  fill = saturate((rad - dist) / 2.0) * 0.02;
            float  str  = lerp(0.08, 0.22, rB.x);

            cov = 1.0 - (1.0 - cov) * (1.0 - (rim * str + fill));
        }
    }

    return cov;
}

// Distance from uv to a segment, wrapped on the unit square: the segment is brought into the texel's neighbourhood
// before measuring, so a fibre crossing the edge is the same fibre seen from either side.
float2 DirtSegmentDistance(float2 uv, float2 p0, float2 p1)
{
    float2 mid = 0.5 * (p0 + p1);
    float2 d   = (uv - mid) - round(uv - mid);
    float2 a   = p0 - mid;
    float2 ab  = p1 - p0;
    float  h   = saturate(dot(d - a, ab) / max(dot(ab, ab), 1e-10));

    return float2(length(d - (a + ab * h)), h);
}

// Is any part of a curve near this texel? The curve lies inside the hull of its control points, so the hull plus the
// stroke width is a sound bound - and because the map tiles, the test is on the shortest wrapped delta. This is the
// difference between evaluating every fibre's four segments on every texel and evaluating the one or two that reach it.
bool DirtHullNear(float2 uv, float2 lo, float2 hi, float margin)
{
    float2 mid = (lo + hi) * 0.5;
    float2 d   = uv - mid;
    d -= round(d);

    return all(abs(d) <= (hi - lo) * 0.5 + margin);
}

// Fibres: nine candidates at most, each a quadratic split into four segments so it curves. A fixed trip count with a
// break, rather than a dynamic loop bound, so fxc can unroll the segment work.
float DirtFibers(float2 uv, float amount, uint salt)
{
    float cov  = 0.0;
    int   live = (int)round(9.0 * saturate(amount));

    [loop]
    for (int i = 0; i < 9; ++i)
    {
        if (i >= live)
            break;

        float4 rA  = DirtHash4(int2(i, 1), salt);
        float4 rB  = DirtHash4(int2(i, 2), salt);
        float2 p0  = rA.xy;
        float  ang = 6.2831853 * rA.z;
        float  len = 0.08 + 0.20 * rA.w;
        float2 dir = float2(cos(ang), sin(ang));
        float2 p2  = p0 + len * dir;
        float2 p1  = 0.5 * (p0 + p2) + (rB.x - 0.5) * 0.8 * len * float2(-dir.y, dir.x);

        float  wpx    = 0.4 + 0.4 * rB.y;
        float  margin = (wpx + 2.0) / float(HC_PUPIL_SIZE);

        if (!DirtHullNear(uv, min(p0, min(p1, p2)), max(p0, max(p1, p2)), margin))
            continue;

        float minD  = 1e9;
        float bestT = 0.0;

        [unroll]
        for (int k = 0; k < 4; ++k)
        {
            float  t0 = float(k) * 0.25;
            float  t1 = t0 + 0.25;
            float2 q0 = (1.0 - t0) * (1.0 - t0) * p0 + 2.0 * (1.0 - t0) * t0 * p1 + t0 * t0 * p2;
            float2 q1 = (1.0 - t1) * (1.0 - t1) * p0 + 2.0 * (1.0 - t1) * t1 * p1 + t1 * t1 * p2;
            float2 dt = DirtSegmentDistance(uv, q0, q1);

            if (dt.x < minD)
            {
                minD  = dt.x;
                bestT = lerp(t0, t1, dt.y);
            }
        }

        float dpx   = minD * float(HC_PUPIL_SIZE);
        float taper = lerp(0.25, 0.55, rB.z) * (0.35 + 0.65 * sin(3.14159265 * bestT));
        float blob  = taper * saturate((wpx - dpx) / max(0.5 * wpx, 0.6) + 0.5);

        cov = 1.0 - (1.0 - cov) * (1.0 - blob);
    }

    return cov;
}

// Scratches: two thirds pulled toward one axis, because a cloth scratches in a direction. The taper keeps the ends
// from looking cut off.
float DirtScratches(float2 uv, float amount, uint salt)
{
    float cov  = 0.0;
    int   live = (int)round(14.0 * saturate(amount));

    [loop]
    for (int i = 0; i < 14; ++i)
    {
        if (i >= live)
            break;

        float4 rA  = DirtHash4(int2(i, 10), salt);
        float4 rB  = DirtHash4(int2(i, 11), salt);
        float2 p0  = rA.xy;
        float  ang = (rB.w < 0.6 ? 1.1 : 6.2831853 * rA.z) + (rA.z - 0.5) * 0.55;
        float  len = 0.04 + 0.18 * pow(rA.w, 1.5);
        float2 p1  = p0 + len * float2(cos(ang), sin(ang));

        float wpx    = 0.35 + 0.55 * rB.x;
        float margin = (wpx + 2.0) / float(HC_PUPIL_SIZE);

        if (!DirtHullNear(uv, min(p0, p1), max(p0, p1), margin))
            continue;

        float2 dt  = DirtSegmentDistance(uv, p0, p1);
        float  dpx = dt.x * float(HC_PUPIL_SIZE);
        float  tap = sqrt(max(sin(3.14159265 * dt.y), 0.0));
        float  att = lerp(0.10, 0.25, rB.y) * tap * saturate((wpx - dpx) / 0.7 + 0.5);

        cov = 1.0 - (1.0 - cov) * (1.0 - att);
    }

    return cov;
}

// The wipe: a sum of integer-frequency cosines, so it is smooth, periodic, and has no cell structure to alias.
float DirtWipeField(float2 uv, uint salt)
{
    float field = 0.0;

    [unroll]
    for (int i = 0; i < 10; ++i)
    {
        float4 rA = DirtHash4(int2(i, 1), salt);
        float4 rB = DirtHash4(int2(i, 2), salt);
        int    f  = 1 << min((int)(rA.x * 4.0), 3);
        int    fx = (int)floor(rA.y * float(2 * f + 1)) - f;
        int    fy = (int)floor(rA.z * float(2 * f + 1)) - f;

        if (fx == 0 && fy == 0)
            fx = 1;

        field += (0.3 + 0.7 * rA.w) * cos(6.2831853 * (float(fx) * uv.x + float(fy) * uv.y + rB.y));
    }

    return saturate(field / 10.0 + 0.5);
}

/*==============================================================================
    The bake
==============================================================================*/

float DirtSignature()
{
    float s = 0.5;
    s = HashStep(s, LensDirtDensity / 2.0);
    s = HashStep(s, LensDirtScratches / 2.0);
    s = HashStep(s, LensDirtSmudge / 2.0);
    s = HashStep(s, LensDirtFibers);
    s = HashStep(s, LensDirtSpots);
    s = HashStep(s, LensDirtWipe / 2.0);
    s = HashStep(s, (float)clamp(LensDirtSeed, 1, 999) / 999.0);

    return 0.5 + 0.5 * s;
}

bool DirtNeeded()
{
    return SignatureChanged(tex2Dlod(sHC_DirtFieldState, float4(0.5, 0.5, 0.0, 0.0)).x, DirtSignature());
}

// Transmission at one texel. Every layer is a coverage, and coverages combine the way independent blockers do: one
// minus the product of the clear fractions. Multiplying transmissions instead would double-darken where two defects
// overlap.
float DirtTransmission(float2 uv, uint seed)
{
    // One shared density field thins all three populations, so they cluster in the same places - which is what dirt
    // does, and costs one noise evaluation instead of a mask per candidate cell.
    const float field = DirtValueNoise(uv, 8, seed + 464u);

    float cover = 0.0;
    cover = 1.0 - (1.0 - cover) * (1.0 - DirtSpecks(uv, 64, 0.20 * LensDirtDensity, 0.5, 9.0, 0.30, 0.90, 0.10, 1.0, seed + 7u));
    cover = 1.0 - (1.0 - cover) * (1.0 - DirtSpecks(uv, 96, 0.34 * LensDirtDensity, 0.5, 7.0, 0.45, 1.00, 0.10, field, seed + 313u));
    cover = 1.0 - (1.0 - cover) * (1.0 - DirtSmudges(uv, field, seed + 999u) * saturate(LensDirtSmudge));
    cover = 1.0 - (1.0 - cover) * (1.0 - DirtSpots(uv, seed + 409u) * saturate(LensDirtSpots));
    cover = 1.0 - (1.0 - cover) * (1.0 - DirtFibers(uv, LensDirtFibers, seed + 55u));
    cover = 1.0 - (1.0 - cover) * (1.0 - DirtScratches(uv, LensDirtScratches, seed + 900u));

    cover = saturate(cover);

    // The wipe and the grain are not blockers but unevenness: an 11% swing in transmission across the element, and a
    // fraction of a code of texture so the clear areas are not unnaturally flat.
    const float wipe  = lerp(1.0, 0.89 + 0.11 * DirtWipeField(uv, seed + 42u), saturate(LensDirtWipe));
    const float grain = 1.0 - (0.03 * saturate(LensDirtWipe)) * DirtValueNoise(uv, HC_PUPIL_SIZE / 2, seed + 88u);

    return saturate((1.0 - cover) * wipe * grain);
}

// 32x32 groups writing a DIRT_TILE^2 block, the same shape as the pupil field's bake: a cached frame launches 65,536
// threads that read one texel of state and return, instead of 1.05M.
#define DIRT_TILE 4

[shader("compute")]
void BakeDirtCS(uint3 tid : SV_DispatchThreadID)
{
    if (!DirtNeeded())
        return;

    const int2 base = int2(tid.xy) * DIRT_TILE;
    const uint seed = (uint)clamp(LensDirtSeed, 1, 999) * 193u;

    [loop] for (int y = 0; y < DIRT_TILE; ++y)
    {
        [loop] for (int x = 0; x < DIRT_TILE; ++x)
        {
            const int2 p = base + int2(x, y);
            if (p.x >= HC_PUPIL_SIZE || p.y >= HC_PUPIL_SIZE)
                continue;

            const float2 uv = (float2(p) + 0.5) / (float)HC_PUPIL_SIZE;

            tex2Dstore(stHC_DirtField, p, float4(DirtTransmission(uv, seed), 0.0, 0.0, 0.0));
        }
    }
}

// In its own pass: the sizes differ, and this must not run alongside the stores that read the state it writes.
[shader("compute")]
void CommitDirtCS(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x != 0u || tid.y != 0u)
        return;

    tex2Dstore(stHC_DirtFieldState, int2(0, 0), float4(DirtSignature(), 0.0, 0.0, 0.0));
}

#endif
