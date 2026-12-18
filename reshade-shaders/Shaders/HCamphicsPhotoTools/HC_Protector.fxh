/*==============================================================================

    HC Protector - shared uncoated, plane-parallel glass slab model

    R1 = ((n - 1) / (n + 1))^2 is one air-glass surface; the incoherent slab
    transmission is (1 - R1)/(1 + R1), slab reflectance is 2R1/(1 + R1), and the
    two-bounce intensity is R1^2 * (1 - R1)^2. Used by HC Lens Coating and
    HC Lens Flare so both read the same protector prior.

==============================================================================*/

#ifndef HC_PROTECTOR_INCLUDED
#define HC_PROTECTOR_INCLUDED

// Uncoated, plane-parallel glass slab at normal incidence, incoherent multiple-reflection sum.
// R1 = ((n - 1) / (n + 1))^2 is one air-glass surface; slab transmission = (1 - R1)/(1 + R1);
// slab reflectance = 2R1/(1 + R1); the two-bounce path intensity is R1^2 * (1 - R1)^2.
// N-BK7 crown is 1.5168 at 587.6 nm; 1.52 is used as the class prior.
#define HC_PROTECTOR_INDEX 1.52

float HCProt_SurfaceR(float n)
{
    float r = (max(n, 1.0) - 1.0) / max(max(n, 1.0) + 1.0, 1e-4);
    return r * r;
}

float HCProt_SlabT(float n)
{
    float r = HCProt_SurfaceR(n);
    return (1.0 - r) / (1.0 + r);
}

float HCProt_SlabR(float n)
{
    float r = HCProt_SurfaceR(n);
    return 2.0 * r / (1.0 + r);
}

float HCProt_TwoBounce(float n)
{
    float r = HCProt_SurfaceR(n);
    float t = 1.0 - r;
    return r * r * t * t;
}

#endif
