/*==============================================================================

    HC FFT Bloom - kernel texture
    The bloom with its point spread function read from a DDS kernel.

    Author:  HCamphics
    Repo:    https://github.com/HCamphics/reshade-phototools
    License: CC BY-NC 4.0 - see LICENSE in the repository root.

    Same core as HC_FFTBloom_Aperture.fx - HC_FFTBloom_Common.fxh holds the FFT, the veiling glare and
    the composite, so this file supplies only the kernel texture and compiles no bake pass; the technique
    at the bottom of it lists the passes that do run.

    Kernels are declared in HC_FFTBloom_Common.fxh and read from reshade-shaders/Textures/Kernels. A
    declared file that is missing makes ReShade skip the effect outright, so the folder has to travel
    with the shader. Kernels must be square, power-of-two, 8-bit BGRA DDS.

==============================================================================*/

#define KERNEL_MODE 0
#include "HC_FFTBloom_Common.fxh"
