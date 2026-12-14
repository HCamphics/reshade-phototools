/*==============================================================================

    HC FFT Bloom - procedural aperture
    The bloom with its point spread function baked from the aperture controls.

    Author:  HCamphics
    Repo:    https://github.com/HCamphics/reshade-phototools
    License: CC BY-NC 4.0 - see LICENSE in the repository root.

    Same core as HC_FFTBloom.fx; HC_FFTBloom_Common.fxh holds the shared kernel, image and composite
    passes. Here the PSF comes from the pupil in HC_Aperture.fxh instead, so blades, apodization,
    cat's eye, dispersion, beam emphasis and lens dust all reach it. This file adds the bake, which
    only does work when one of those controls changes:

        BakeAperture  pupil and dust -> PSF field
        DustSum       mean fraction of the pupil the dust blocks
        BakeFFTX/Y    transform the PSF
        BakePSF       spectral dispersion and beam emphasis
        WingSum       mean of the finished PSF, for the dust wing
        BakeWing      dust-scatter wing, as a share of that mean
        BakeCommit    store the signature that gates the chain

    The bake runs on a 2x oversampled grid so the PSF holds its shape at small radii; FTB_QUALITY
    trades bake time for dispersion detail. No texture folder is needed.

==============================================================================*/

#define KERNEL_MODE 1
#include "HC_FFTBloom_Common.fxh"
