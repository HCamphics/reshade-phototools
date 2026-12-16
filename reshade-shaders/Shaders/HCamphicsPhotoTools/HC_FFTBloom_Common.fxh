/*==============================================================================

    HC FFT Bloom - shared core
    Convolution bloom as a multiplication in the frequency domain, so cost follows the FFT size rather
    than the kernel size: any PSF at the same runtime price.

    Author:  HCamphics
    Repo:    https://github.com/HCamphics/reshade-phototools
    License: CC BY-NC 4.0 - see LICENSE in the repository root.

    Two effects share this file and differ only in where the point spread function comes from:

        HC_FFTBloom.fx           PSF read from a DDS kernel in Textures/Kernels
        HC_FFTBloom_Aperture.fx  PSF baked on the GPU from the aperture controls

    Pipeline

        once per kernel change
        BakeAperture  pupil and dust -> PSF field             (KERNEL_MODE 1 only)
        DustSum       mean fraction of the pupil the dust blocks
        BakeFFTX/Y    transform the PSF
        BakePSF       spectral dispersion and beam emphasis
        WingSum       mean of the finished PSF, for the dust wing
        BakeWing      dust-scatter wing, as a share of that mean
        BakeCommit    store the signature that gates the chain
        KernelFFTX/Y  transform the kernel
        KernelCommit  energy, peak and the signature, read from the DC bin

        every frame
        ImageFFTX     rows -> spectrum; red and green share one complex transform
        ImageFFTY     columns -> spectrum
        IFFTX         multiply by the kernel spectrum, inverse rows
        IFFTY         inverse columns
        Glare0-3      veiling-glare pyramid, every frame while Veiling Glare > 0
        Composite     add the glow to the frame, lens dirt, tonemap

    HC_FFTBloom_Aperture.fx dispatches 20 passes (19 compute and the composite); HC_FFTBloom.fx dispatches
    12 (11 compute and the composite).

    The bake passes only do work when a kernel control changes: they compare a hash of those controls
    against the stored signature and return. A pass list is fixed at load time, so they still dispatch.

    Blend Mode decides how the glow meets the scene. The convolution input is PrefilterLinear, a bright pass:
    with the default threshold the glow is only the light above it. Mode 0, Scatter, accounts for that and is
    the conserving one: the glow is the spread of the prefiltered scene P, so it adds the spread and takes P
    back out. h*P = P on a flat field, so a flat frame is unchanged at any Threshold, and at Threshold -1
    (P == S) it is exactly (1-t)*S + t*(h*S). Additive adds the glow without attenuating the core, which
    inflates the frame by t*(mean of the glow); Screen is a display formula, not light transport. Scatter is
    the default, and a stored mode 3 (the removed lerp) falls to it. Beam Emphasis is artistic, not optical;
    the rest of the aperture group is aperture geometry.

    Limits
        - Runs on the tonemapped LDR frame, so clipped highlights have already lost their headroom.
        - Needs compute shaders: D3D11/12, Vulkan, OpenGL 4.3+. D3D9 and D3D10 cannot load it.
        - Kernels must be square, power-of-two, 8-bit BGRA DDS, and declared here: a declared file that
          is missing makes ReShade skip the whole effect.

==============================================================================*/

#include "ReShade.fxh"
#include "ReShadeUI.fxh"
// Both kernel modes draw the camera-link warning, so this is not inside the aperture branch.
#include "HC_Camera.fxh"
#include "HC_Color.fxh"

/*==============================================================================
    Preprocessor settings
==============================================================================*/


#ifndef KERNEL_MODE

    #define KERNEL_MODE 0
#endif

// Quality tier. Anything that adds or removes passes, textures or dispatch sizes has to be gated
// here, because ReShade builds a fixed pass list at load time and a uniform can never skip a pass.
// Set it per effect: ReShade overlay -> the effect's ... menu -> Edit preprocessor definitions, or
// the preset line PreprocessorDefinitions=FTB_QUALITY=1,
#ifndef FTB_QUALITY
    #define FTB_QUALITY 0
#endif

// Dispersion samples used when baking the procedural PSF. Bake-time only, so a higher count costs
// a slower first bake and never frame time.
#if FTB_QUALITY >= 1
    #define BAKE_DISP_STEPS 64
#else
    #define BAKE_DISP_STEPS 16
#endif

// DispWeight() puts blue at t = 0, green at 0.5 and red at 1, so with fewer than three samples a channel
// receives no weight at all and the normalized PSF loses it entirely.
#if BAKE_DISP_STEPS < 3
    #error "BAKE_DISP_STEPS must be at least 3 (one sample per primary) or the PSF loses a channel"
#endif

#ifndef FFT_SIZE
    #define FFT_SIZE 512
#endif

#if FFT_SIZE == 256
    #define LOG2_FFT 8
#elif FFT_SIZE == 512
    #define LOG2_FFT 9
#elif FFT_SIZE == 1024
    #define LOG2_FFT 10
#else
    #error "FFT_SIZE must be 256, 512 or 1024"
#endif

#define FFT_THREADS   (FFT_SIZE / 2)

// The fused row pass caches the two blue samples of its row in registers, so the caching assumes exactly two
// iterations per lane - which FFT_THREADS = FFT_SIZE / 2 gives for every allowed FFT_SIZE. A different dispatch
// width would silently corrupt the spectrum, so the two are defined together and never overridden apart.

#define DUST_SUM_THREADS 256
#define RCP_FFT_SIZE  (1.0 / FFT_SIZE)
#define INV_SQRT_N    rsqrt((float)FFT_SIZE)

#ifndef BAKE_OVERSAMPLE
    #define BAKE_OVERSAMPLE 2
#endif

#if BAKE_OVERSAMPLE != 2
    #error "BAKE_OVERSAMPLE must be 2 (LOG2_BAKE assumes one extra bit)"
#endif

#define BAKE_SIZE        (FFT_SIZE * BAKE_OVERSAMPLE)
#define LOG2_BAKE        (LOG2_FFT + 1)
#define BAKE_THREADS     (BAKE_SIZE / 2)
#define RCP_BAKE_SIZE    (1.0 / BAKE_SIZE)
#define INV_SQRT_BAKE    rsqrt((float)BAKE_SIZE)

// The procedural aperture PSF is physically a very small Airy core relative to the frame grid. At 1:1 it
// collapses into roughly one FFT texel and the bloom reads as a sharp copy of the scene. This artistic scale
// widens the PSF so its core spans several FFT texels while keeping the blade spikes tight; KernelScale still
// zooms it further.
#ifndef APERTURE_PSF_SCALE
    #define APERTURE_PSF_SCALE 2.0
#endif

// 0.20 rather than 0.15: an FFT convolution is periodic, so a light near the left edge whose PSF reaches
// further than the padding wraps onto the right edge as a ghost of itself. 0.20 costs about 14 percent of
// the content resolution inside the grid and removes the wrap for every kernel the pack ships.
#ifndef EDGE_PADDING
    #define EDGE_PADDING  0.20
#endif

#ifndef SPECTRUM_16F
    #define SPECTRUM_16F 0
#endif

#if SPECTRUM_16F
    #define SPEC_FMT RGBA16F
#else
    #define SPEC_FMT RGBA32F
#endif

// The per-frame spectra carry no kernel detail and are re-read four times a frame, so they are half
// float by default: half the bandwidth on the passes that dominate the cost. The kernel and bake
// textures keep full precision - the dust wing sits about 1e-5 down the kernel's own energy, which 16
// bits would quantize away.
#ifndef IMAGE_16F
    #define IMAGE_16F 1
#endif

#if IMAGE_16F
    #define IMG_FMT RGBA16F
#else
    #define IMG_FMT RGBA32F
#endif

// The B spectra hold one complex pair per texel and nothing else, so they are two-channel textures: half the VRAM
// and half the bytes on every pass that reads or writes them. RG16F and RG32F both have typed UAVs in D3D11 -
// which is the same constraint that keeps the colour spectra at four channels for the packed R+G pair.
#if IMAGE_16F
    #define IMG_FMT_B RG16F
#else
    #define IMG_FMT_B RG32F
#endif

#if SPECTRUM_16F
    #define SPEC_FMT_B RG16F
#else
    #define SPEC_FMT_B RG32F
#endif

#if KERNEL_MODE == 0

// Every path listed must exist. A missing source texture makes ReShade log
// "Source ... was not found" and skip the whole effect.
#ifndef KERNEL_TEXTURE
    #define KERNEL_TEXTURE_0 "Kernels/DecagonApertureDirty.dds"
    #define KERNEL_TEXTURE_1 "Kernels/DirtyStreak.dds"
    #define KERNEL_TEXTURE_2 "Kernels/HeptagonApertureDirty.dds"
    #define KERNEL_TEXTURE_3 "Kernels/HumanEye.dds"
    #define KERNEL_TEXTURE_4 "Kernels/MovieLens.dds"
    #define KERNEL_TEXTURE_5 "Kernels/PhoneCamera1.dds"
    #define KERNEL_TEXTURE_6 "Kernels/PhoneCamera2.dds"
    #define KERNEL_TEXTURE_7 "Kernels/Streak.dds"
    #define KERNEL_TEXTURE   KERNEL_TEXTURE_0
#endif
#endif

// Shared-memory padding. On: 16F image spectra with padded shared arrays measured 0.192 ms against
// 0.205 ms without the padding, on a 15-pass bloom at 1080p. Off is available for A/B.
//
// The shift is 4, not 5, because the arrays hold float2: two of the 32 LDS banks per element, so 32 banks
// span 16 elements and a stride of 16 - which the butterfly schedule produces - puts both operands on the
// same bank. i >> 5 leaves that collision in place; i >> 4 breaks it. Every size macro below pads with the
// same shift it is indexed by, and run_tests.py section 17 checks the pair.
// Two radix-2 stages per barrier in the transform (see FFTStages1FusedN). Off is the plain radix-2
// schedule, for A/B.
#ifndef FFT_FUSED
    #define FFT_FUSED 1
#endif

#ifndef BANK_SKEW
    #define BANK_SKEW 1
#endif

#if BANK_SKEW
    // Per-frame passes transform FFT_SIZE elements and the bake transforms BAKE_SIZE, so the two get their own
    // slices. Sizing both from BAKE_SIZE - which only the bake needs - made every per-frame pass allocate twice
    // the LDS it used, and at FFT_SIZE = 1024 that is two arrays of 2112 floats2: 33,792 bytes, past the 32 KB
    // a D3D11 threadgroup is documented to have.
    #define GFFT_SIZE      (FFT_SIZE  + (FFT_SIZE  >> 4))
    #define GFFT_SIZE_BAKE (BAKE_SIZE + (BAKE_SIZE >> 4))
    #define GIDX(i)        ((i) + ((i) >> 4))
#else
    #define GFFT_SIZE      FFT_SIZE
    #define GFFT_SIZE_BAKE BAKE_SIZE
    #define GIDX(i)        (i)
#endif

static const float TAU = 6.28318530718;
static const float3 LUMA = float3(0.2126, 0.7152, 0.0722);

/*==============================================================================
    UI uniforms
==============================================================================*/


uniform float BloomIntensity <
    ui_type = "drag"; ui_min = 0.0; ui_max = 10.0; ui_step = 0.01;
    ui_category = "Bloom";
    ui_label = "Intensity";
    ui_tooltip = "Overall strength of the glow; with Scatter, the fraction of light moved into it.";
> = 0.5;

uniform float Threshold <
    ui_type = "drag"; ui_min = -1.0; ui_max = 5.0; ui_step = 0.01;
    ui_category = "Bloom";
    ui_label = "Threshold";
    ui_tooltip = "How bright a pixel must be to glow. -1 disables the threshold, so the whole frame glows; Scatter then becomes the exact physical mix. Raise it to keep the glow on lights.";
> = 0.85;

uniform float SoftKnee <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Bloom";
    ui_label = "Soft Knee";
    ui_tooltip = "Softens the edge of the threshold. Does nothing while Threshold is -1.";
> = 0.5;

uniform float HighlightShoulder <
    ui_type = "drag"; ui_min = 0.0; ui_max = 0.9; ui_step = 0.01;
    ui_category = "Bloom";
    ui_label = "Highlight Shoulder";
    ui_tooltip = "Tames how hard a clipped highlight blooms by compressing the brightest input. 0 is off; 0.2 to 0.5 suits SDR games.";
> = 0.0;

uniform int BlendMode <
    ui_type = "combo";
    ui_items = "Scatter (conserving)\0Additive\0Screen (clamped)\0";
    ui_category = "Bloom";
    ui_label = "Blend Mode";
    ui_tooltip = "Scatter is the physical default: it adds the glow and takes its source back out, so a flat frame is unchanged; Additive adds the glow on top; Screen is a display formula.";
> = 0;

uniform float HighlightBoost <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Bloom";
    ui_label = "Highlight Boost";
    ui_tooltip = "Artistic. Pushes near-clipped highlights higher, so a lamp the game clipped still makes rays and blades. Invents light.";
> = 0.0;

// Veiling glare: light scattering between the lens surfaces. It is a far wider and heavier-tailed blur than
// the PSF, and it lifts blacks instead of adding a disc, so it is summed from a pyramid of the thresholded
// scene rather than from the aperture bake - no extra convolutions, and nothing to re-bake.
uniform float VeilingGlare <
    ui_type = "drag"; ui_min = 0.0; ui_max = 3.0; ui_step = 0.01;
    ui_category = "Bloom";
    ui_label = "Veiling Glare";
    ui_tooltip = "Haze from light scattering inside the lens, as a fraction of the scene. A modern multicoated prime loses 0.4-0.5 percent this way; a vintage single-coated lens 3-5.";
> = 0.012;

uniform float3 GlareTint <
    ui_type = "color";
    ui_category = "Bloom";
    ui_label = "Glare Tint";
    ui_tooltip = "Artistic. Color of the haze: warm for tungsten, cyan for a cold LED.";
> = float3(1.0, 0.86, 0.62);

uniform float GlareSpread <
    ui_type = "drag"; ui_min = 0.5; ui_max = 2.0; ui_step = 0.01;
    ui_category = "Bloom";
    ui_label = "Glare Spread";
    ui_tooltip = "Artistic. How far the haze reaches. Below 1 stays near the lights, above 1 floods the frame.";
> = 1.0;

uniform float KernelScale <
    ui_type = "drag"; ui_min = 0.05; ui_max = 3.0; ui_step = 0.01;
    ui_category = "Kernel";
    ui_label = "Scale";
    ui_tooltip = "Zooms the glow shape. Above 1 gives a bigger, softer glow but crops the outer rays.";
> = 1.0;

uniform float KernelRotation <
    ui_type = "drag"; ui_min = -180.0; ui_max = 180.0; ui_step = 0.1;
    ui_category = "Kernel";
    ui_tooltip = "Artistic. Rotation of the glow shape, in degrees.";
    ui_label = "Rotation";
> = 0.0;

uniform float AnamorphicStretch <
    ui_type = "drag"; ui_min = 0.25; ui_max = 4.0; ui_step = 0.01;
    ui_category = "Kernel";
    ui_label = "Anamorphic Stretch";
    ui_tooltip = "Stretches the glow vertically, like an anamorphic lens. 1 is off.";
> = 1.0;

#if KERNEL_MODE == 0
uniform int KernelFile <
    ui_type = "combo";
    ui_items = "DecagonApertureDirty\0DirtyStreak\0HeptagonApertureDirty\0HumanEye\0MovieLens\0PhoneCamera1\0PhoneCamera2\0Streak\0";
    ui_category = "Kernel";
    ui_label = "Kernel File";
    ui_tooltip = "Which pre-baked kernel to use, from Textures/Kernels.";
> = 0;
#endif

#if KERNEL_MODE == 1
// The aperture shape and the pupil function live in the shared module, so the depth of field, the
// vignette and the flare evaluate exactly the aperture this bake uses. The shape's controls are
// published by HC_CameraLink.fx; only the bake-specific ones are left here.
#include "HC_Aperture.fxh"

uniform float ApertureCatEyeAngle <
    ui_type = "drag"; ui_min = -180.0; ui_max = 180.0; ui_step = 1.0;
    ui_category = "Kernel";
    ui_label = "Cat Eye Angle";
    ui_tooltip = "Which way the cat-eye shape points. One shape serves the whole frame, so it cannot follow the frame angle.";
> = 0.0;

uniform float ApertureDispersion <
    ui_type = "drag"; ui_min = 0.0; ui_max = 0.5; ui_step = 0.005;
    ui_category = "Kernel";
    ui_label = "Dispersion";
    ui_tooltip = "Splits the pupil by color so rays fan into a rainbow. 0 is none; 0.1 to 0.2 is visible.";
> = 0.12;

uniform float ApertureBeamGain <
    ui_type = "drag"; ui_min = 1.0; ui_max = 8.0; ui_step = 0.05;
    ui_category = "Kernel";
    ui_label = "Beam Emphasis";
    ui_tooltip = "Lifts the diffraction rays out of the black. Scaled by how far the lens is stopped down: nothing at f/4, full by f/16, because they do not exist wide open.";
> = 2.0;

uniform float DustSize <
    ui_type = "drag"; ui_min = 2.0; ui_max = 100.0; ui_step = 1.0;
    ui_category = "Lens Dirt";
    ui_label = "Dust Size";
    ui_tooltip = "How big the dust grains are, in microns. Coarse grit throws a tight bright ring; fine dust spreads a wide faint haze. 30 suits normal lens dust.";
> = 30.0;

// Lens Dirt, Dust Gain and Dust Tiling publish from HC_CameraLink.fx now: they are baked into the shared
// pupil field, so the same specks dim the PSF, the bokeh and the ghosts. Only the scatter of the blocked
// light is a bloom post-process, so only that stays here.
uniform float LensDirtScatter <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Lens Dirt";
    ui_label = "Dust Scatter";
    ui_tooltip = "Turns the light that dust blocks into a faint haze and wide halo instead of only dimming. 0 is off.";
> = 0.0;
#endif

uniform float3 BloomTint <
    ui_type = "color";
    ui_category = "Color";
    ui_label = "Tint";
    ui_tooltip = "Artistic. Colors the glow. White keeps the glow's own color fringing.";
> = float3(1.0, 1.0, 1.0);

// Post-processing of the finished kernel, so it sits next to Tint rather than with the controls that
// shape the pupil. Per channel: dispersion gives the kernel its color, and a gray Levels curve does
// not flatten that - it moves each channel on its own, so saturation shifts as it does on a photo.
uniform float KernelDehaze <
    ui_type = "drag"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Color";
    ui_label = "Kernel Dehaze";
    ui_tooltip = "Artistic. Deepens the glow shape's midtones per channel, so color survives. 0 is off.";
> = 0.0;

// Item 6 is the bake spectrum and exists only in the aperture mode; offering it in the kernel mode painted the
// frame black, because a DDS kernel has no bake to show.
#if KERNEL_MODE == 1
    #define DEBUG_VIEW_ITEMS "Final Composite\0Bloom Only\0Pre-Filtered Input\0Pupil + Kernel\0Spectrum Magnitude\0Quadrants\0Bake Spectrum\0"
#else
    #define DEBUG_VIEW_ITEMS "Final Composite\0Bloom Only\0Pre-Filtered Input\0Pupil + Kernel\0Spectrum Magnitude\0Quadrants\0"
#endif

uniform int DebugView <
    ui_type = "combo";
    ui_items = DEBUG_VIEW_ITEMS;
    ui_category = "Debug";
    ui_category_closed = true;
    ui_label = "Debug View";
    ui_tooltip = "Pupil + Kernel shows the glow shape; the other views show the bloom, its input, the spectrum and the bake. Leave at Final Composite.";
> = 0;

// Declared last so the Debug section sits at the bottom of the panel, not the top.
#include "HC_Debug.fxh"

/*==============================================================================
    Resources
==============================================================================*/


// Veiling glare pyramid: four levels of the thresholded scene, each a 2x box of the one above. A texel at
// level i covers 4 * 2^i screen px, so the sum spans the frame without touching the aperture bake.
#define GLARE0_W ((BUFFER_WIDTH + 3) / 4)
#define GLARE0_H ((BUFFER_HEIGHT + 3) / 4)
#define GLARE1_W ((BUFFER_WIDTH + 7) / 8)
#define GLARE1_H ((BUFFER_HEIGHT + 7) / 8)
#define GLARE2_W ((BUFFER_WIDTH + 15) / 16)
#define GLARE2_H ((BUFFER_HEIGHT + 15) / 16)
#define GLARE3_W ((BUFFER_WIDTH + 31) / 32)
#define GLARE3_H ((BUFFER_HEIGHT + 31) / 32)

texture TexGlare0 { Width = GLARE0_W; Height = GLARE0_H; Format = RGBA16F; };
texture TexGlare1 { Width = GLARE1_W; Height = GLARE1_H; Format = RGBA16F; };
texture TexGlare2 { Width = GLARE2_W; Height = GLARE2_H; Format = RGBA16F; };
texture TexGlare3 { Width = GLARE3_W; Height = GLARE3_H; Format = RGBA16F; };

sampler sGlare0 { Texture = TexGlare0; AddressU = CLAMP; AddressV = CLAMP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };
sampler sGlare1 { Texture = TexGlare1; AddressU = CLAMP; AddressV = CLAMP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };
sampler sGlare2 { Texture = TexGlare2; AddressU = CLAMP; AddressV = CLAMP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };
sampler sGlare3 { Texture = TexGlare3; AddressU = CLAMP; AddressV = CLAMP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };

storage2D stGlare0 { Texture = TexGlare0; };
storage2D stGlare1 { Texture = TexGlare1; };
storage2D stGlare2 { Texture = TexGlare2; };
storage2D stGlare3 { Texture = TexGlare3; };

texture TexImageA   { Width = FFT_SIZE; Height = FFT_SIZE; Format = IMG_FMT; };
texture TexImageB   { Width = FFT_SIZE; Height = FFT_SIZE; Format = IMG_FMT_B; };
texture TexKernelA  { Width = FFT_SIZE; Height = FFT_SIZE; Format = SPEC_FMT; };
texture TexKernelB  { Width = FFT_SIZE; Height = FFT_SIZE; Format = SPEC_FMT_B; };

sampler sImageA  { Texture = TexImageA;  AddressU = CLAMP; AddressV = CLAMP; };
sampler sImageB  { Texture = TexImageB;  AddressU = CLAMP; AddressV = CLAMP; };

storage2D stImageA  { Texture = TexImageA;  };
storage2D stImageB  { Texture = TexImageB;  };
storage2D stKernelA { Texture = TexKernelA; };
storage2D stKernelB { Texture = TexKernelB; };

texture TexKernelEnergy { Width = 1; Height = 1; Format = RGBA32F; };
sampler sKernelEnergy   { Texture = TexKernelEnergy; };
storage2D stKernelEnergy { Texture = TexKernelEnergy; };

// The signature lives in its own 1x1 texture so no pass ever reads a texel it also writes.
// Having KernelFFTYCS read TexKernelEnergy and write it back in the same pass is undefined
// behavior in D3D11 (the SRV is bound alongside the UAV) and zeroed energy and peak under
// DXVK, which made the whole bloom composite multiply by zero.
texture TexKernelState  { Width = 1; Height = 1; Format = RGBA32F; };

// Which of the two shared bloom slots this effect owns. HC_Camera.fxh holds them and HCBloomTwice() reads the
// other one; a chain with both bloom shaders in it is a frame-rate disaster and double-counts the highlight
// energy, and neither effect can see the other from inside itself.
#if KERNEL_MODE == 0
    #define HC_BLOOM_SLOT HC_BloomSlot0
#else
    #define HC_BLOOM_SLOT HC_BloomSlot1
#endif

storage2D stHC_BloomSlot { Texture = HC_BLOOM_SLOT; };
sampler sKernelState    { Texture = TexKernelState; };
storage2D stKernelState { Texture = TexKernelState; };

// Mean fraction of the aperture blocked by dust, reduced once per bake and used by the PSF pass to
// size the veiling-glare wing. Kept in its own texture because TexBakeState is read by BakeNeeded()
// in every bake pass, and writing a texel a pass also reads is undefined in D3D11.
texture TexDustMean { Width = 1; Height = 1; Format = RGBA16F; };
storage2D stDustMean { Texture = TexDustMean; };

#if KERNEL_MODE == 0

texture TexBloomKernel0 < source = KERNEL_TEXTURE_0; > { Width = FFT_SIZE; Height = FFT_SIZE; Format = RGBA8; };
texture TexBloomKernel1 < source = KERNEL_TEXTURE_1; > { Width = FFT_SIZE; Height = FFT_SIZE; Format = RGBA8; };
texture TexBloomKernel2 < source = KERNEL_TEXTURE_2; > { Width = FFT_SIZE; Height = FFT_SIZE; Format = RGBA8; };
texture TexBloomKernel3 < source = KERNEL_TEXTURE_3; > { Width = FFT_SIZE; Height = FFT_SIZE; Format = RGBA8; };
texture TexBloomKernel4 < source = KERNEL_TEXTURE_4; > { Width = FFT_SIZE; Height = FFT_SIZE; Format = RGBA8; };
texture TexBloomKernel5 < source = KERNEL_TEXTURE_5; > { Width = FFT_SIZE; Height = FFT_SIZE; Format = RGBA8; };
texture TexBloomKernel6 < source = KERNEL_TEXTURE_6; > { Width = FFT_SIZE; Height = FFT_SIZE; Format = RGBA8; };
texture TexBloomKernel7 < source = KERNEL_TEXTURE_7; > { Width = FFT_SIZE; Height = FFT_SIZE; Format = RGBA8; };

sampler sBloomKernel0 { Texture = TexBloomKernel0; AddressU = WRAP; AddressV = WRAP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };
sampler sBloomKernel1 { Texture = TexBloomKernel1; AddressU = WRAP; AddressV = WRAP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };
sampler sBloomKernel2 { Texture = TexBloomKernel2; AddressU = WRAP; AddressV = WRAP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };
sampler sBloomKernel3 { Texture = TexBloomKernel3; AddressU = WRAP; AddressV = WRAP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };
sampler sBloomKernel4 { Texture = TexBloomKernel4; AddressU = WRAP; AddressV = WRAP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };
sampler sBloomKernel5 { Texture = TexBloomKernel5; AddressU = WRAP; AddressV = WRAP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };
sampler sBloomKernel6 { Texture = TexBloomKernel6; AddressU = WRAP; AddressV = WRAP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };
sampler sBloomKernel7 { Texture = TexBloomKernel7; AddressU = WRAP; AddressV = WRAP; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };
#endif

#if KERNEL_MODE == 1
// One complex pair per texel and nothing read from .zw, so the bake uses the two-channel format the kernel's B
// spectrum already uses: half the VRAM and half the bytes per bake pass, and a float4 store into RG is accepted.
texture TexBakeA     { Width = BAKE_SIZE; Height = BAKE_SIZE; Format = SPEC_FMT_B; };

texture TexAperture  { Width = BAKE_SIZE; Height = BAKE_SIZE; Format = SPEC_FMT; };
// Two scalars only - the geometric mask and the dust - so RG16F rather than four channels holding one number.
texture TexPupil     { Width = BAKE_SIZE; Height = BAKE_SIZE; Format = RG16F; };
texture TexBakeState { Width = 1; Height = 1; Format = R32F; };

sampler sBakeState { Texture = TexBakeState; };

sampler sApertureKernel
{
    Texture   = TexAperture;
    AddressU  = WRAP;
    AddressV  = WRAP;
    MagFilter = LINEAR;
    MinFilter = LINEAR;
    MipFilter = POINT;
};

sampler sApertureKernelPoint
{
    Texture   = TexAperture;
    AddressU  = CLAMP;
    AddressV  = CLAMP;
    MagFilter = POINT;
    MinFilter = POINT;
    MipFilter = POINT;
};

sampler sBakeSpec
{
    Texture   = TexBakeA;
    AddressU  = CLAMP;
    AddressV  = CLAMP;
    MagFilter = POINT;
    MinFilter = POINT;
    MipFilter = POINT;
};

// The same spectrum, filtered and wrapped. The dispersion loop resamples it at non-integer coordinates, and a
// point fetch there truncates: the spectral fan then shows stair-steps and Moire. Wrapping is the correct
// addressing because a spectrum is periodic.
sampler sBakeSpecLinear
{
    Texture   = TexBakeA;
    AddressU  = WRAP;
    AddressV  = WRAP;
    MagFilter = LINEAR;
    MinFilter = LINEAR;
    MipFilter = POINT;
};

sampler sPupil
{
    Texture   = TexPupil;
    AddressU  = CLAMP;
    AddressV  = CLAMP;
    MagFilter = POINT;
    MinFilter = POINT;
    MipFilter = POINT;
};

storage2D stBakeA       { Texture = TexBakeA; };
storage2D stAperture    { Texture = TexAperture; };
storage2D stPupil       { Texture = TexPupil; };
storage2D stBakeState   { Texture = TexBakeState; };
#endif

/*==============================================================================
    Helpers
==============================================================================*/

// HashStep and SignatureChanged live in HC_Camera.fxh now, so the camera link's pupil bake and this kernel
// bake share one definition of "changed".

float2 ComplexMul(float2 a, float2 b)
{
    return float2(a.x * b.x - a.y * b.y,
                  a.x * b.y + a.y * b.x);
}

// Bit reversal by hand rather than through the reversebits intrinsic: ReShade 6.8.0.2's parser
// rejects it ("Function "reversebits" is not defined") even though its code generator emits it, and
// the FFT only ever needs the low LOG2_FFT bits reversed. Unrolled, so it costs nothing at runtime.
uint BitRev(uint i)
{
    uint r = 0u;
    [unroll]
    for (uint b = 0u; b < LOG2_FFT; ++b)
    {
        r = (r << 1u) | (i & 1u);
        i >>= 1u;
    }
    return r;
}

uint BitRevBake(uint i)
{
    uint r = 0u;
    [unroll]
    for (uint b = 0u; b < LOG2_BAKE; ++b)
    {
        r = (r << 1u) | (i & 1u);
        i >>= 1u;
    }
    return r;
}

float Luminance(float3 c)
{
    return dot(c, LUMA);
}

// The exact sRGB piecewise curve, not pow(x, 2.2): the two differ by several percent below 0.04, and the
// depth of field, the vignette and the flare all use this one, so stacking them has to agree near black.
// The curve itself lives in HC_Color.fxh now, with the rest of the transfer helpers.
float3 SRGBToLinear(float3 c)
{
    return HCColor_SRGBToLinear(c);
}

// What the back buffer holds, per ReShade: 0 unknown, 1 sRGB-encoded, 2 scRGB (linear), 3 HDR10 (ST.2084 code
// values). The bloom does its arithmetic in linear light either way, so only the two ends of the chain care - and
// they have to care, or an HDR10 frame gets the sRGB curve applied to PQ code values and a scRGB frame gets the
// sRGB decode applied twice. The three cases live in HCColor_BufferToLinear now, one copy for the whole pack.
float3 DisplayToLinear(float3 c)
{
    return HCColor_BufferToLinear(c);
}

float3 LinearToDisplay(float3 c)
{
    return HCColor_LinearToBuffer(c);
}

float2 ContentSize()
{
    float innerX = 1.0 - 2.0 * EDGE_PADDING;
    return float2(innerX, innerX / ReShade::AspectRatio);
}

float2 ContentMin()
{
    float2 size = ContentSize();
    return float2(EDGE_PADDING, 0.5 - size.y * 0.5);
}

float2 GridToScreen(float2 gridUV)
{
    return (gridUV - ContentMin()) / ContentSize();
}

float2 ScreenToGrid(float2 screenUV)
{
    return ContentMin() + screenUV * ContentSize();
}

float3 SampleSceneRaw(float2 uv)
{

    return tex2Dlod(ReShade::BackBuffer, float4(uv, 0.0, 0.0)).rgb;
}

float3 SceneLinear(float2 uv)
{
#ifdef SELFTEST_PATTERN

    return (length(uv - 0.5) < 0.004) ? float3(1.0, 1.0, 1.0) : float3(0.0, 0.0, 0.0);
#else
    float3 c = DisplayToLinear(SampleSceneRaw(uv));
    // Range test, not isfinite/isnan: ReShade 6.8 has no isfinite, and fxc assumes texture values are
    // finite and folds isnan() away. Both NaN and infinity fail abs(x) < 1e30.
    if (!all(abs(c) < 1e30))
        return float3(0.0, 0.0, 0.0);
    return c;
#endif
}

float3 PrefilterLinear(float3 linearColor, float2 uv)
{
    // No exposure gain here: multiplying before the threshold and dividing again in the composite
    // cancels exactly once Threshold is -1, so the control would look inert at its default.
    if (!all(abs(linearColor) < 1e30))
        return float3(0.0, 0.0, 0.0);
    float3 c = linearColor;

    if (HighlightShoulder > 0.0)
        c = c / (1.0 + HighlightShoulder * c);

    // Lamps the game clipped at 1.0 have nowhere left to go, so their PSF is dim and the aperture does not read.
    // This lifts only what is already above 0.75 - the top quarter of the range - which is why it is an artistic
    // control and not part of the physical chain.
    if (HighlightBoost > 0.0)
        c *= 1.0 + 3.0 * HighlightBoost * saturate(Luminance(c) - 0.75);

    float L = Luminance(c);
    float w = 1.0;

    if (Threshold >= 0.0)
    {

        float knee = max(Threshold * SoftKnee, 1e-4);
        float rq = clamp(L - (Threshold - knee), 0.0, 2.0 * knee);
        rq = (0.25 / knee) * rq * rq;
        w = max(rq, L - Threshold) / max(L, 1e-5);
    }

    // sopt: c is in [0,1] and w in [0, 1.7e10], so the clamp can never trigger (bit-exact).
    return c * w;
}

#if KERNEL_MODE == 1
/*==============================================================================
    Procedural aperture
==============================================================================*/



// The bloom's entry point: same maths, with its own pixel-softness floor from the bake grid. The cat's
// eye is passed rather than read because this runs four times per bake texel. The bare geometric mask
// comes back alongside the attenuated one: DustSumCS needs the pupil's shape on its own, because the
// light a speck blocks is exactly what the veiling wing has to put back.
float ApertureMask(float2 d, float catEye, ApertureState pupil, out float maskGeom)
{
    float dirt;
    maskGeom = PupilMaskCore(d, catEye, ApertureCatEyeAngle,
                             3.0 / max(pupil.size * (float)FFT_SIZE, 1.0), pupil, dirt);
    return max(maskGeom * dirt, 0.0);
}

/*==============================================================================
    Kernel signature and sampling
==============================================================================*/


// Beam Emphasis, scaled by how far the lens is stopped down. The rays exist at every aperture but sit three to four
// orders under the core at f/2.8, so a star wide open is something no camera does. 0 at f/4, full at f/16, where
// the Airy disk has passed the 5.95 um pitch of a 24 MP sensor.
float ApertureRayGain()
{
    float stopped = saturate((HCCam_FNumber() - 4.0) / 12.0);
    return 1.0 + (max(ApertureBeamGain, 1.0) - 1.0) * stopped;
}

float BakeSignature()
{
    // Bump this whenever the bake maths changes. The cache is keyed on parameters alone, so without a salt a
    // fixed kernel would keep being reused until a slider moved - which is how a corrected bake can look broken.
    // 3.0: the veiling wing became a share of the PSF's mean instead of an absolute level, and the dust
    // statistic reads the geometric mask rather than dividing it back out of the attenuated one.
    // 3.1: the diffraction-ray lift is scaled by how far the lens is stopped down.
    // 3.2: the dust wing is the Fraunhofer lobe of the dust size, normalised to carry half the blocked light.
    // 3.3: the apodization block and the two lens terms the dust wing needs joined the key.
    // 3.4: the aperture PSF is scaled so the Airy core spans multiple FFT texels.
    // 3.5: the pupil is shifted to the FFT origin so the spectrum has no alternating sign for bilinear resampling.
    #define BAKE_SIGNATURE_VERSION 3.5

    // The link's field signature covers the pupil's shape and the dust, because it bakes those into
    // HC_PupilField. The apodization is not in the field - the bake applies it to rn here - and the wing
    // radius scales with the focal length and the gate width, so those six values have to be hashed here.
    // The cat's eye is not in the field either - it stores rn, the clip is applied here - so it stays.
    float s = 0.5;
    s = HashStep(s, BAKE_SIGNATURE_VERSION);
    s = HashStep(s, HCCam_FieldSignature());
    s = HashStep(s, HCCam_CatEye());
    s = HashStep(s, (ApertureCatEyeAngle + 180.0) / 360.0);
    s = HashStep(s, ApertureDispersion / 0.5);
    s = HashStep(s, ApertureBeamGain / 8.0);
    s = HashStep(s, HCCam_FNumber() / 32.0);   // the ray gain is scaled by it, so the bake follows the iris
    s = HashStep(s, HCCam_Softness());         // apodization, applied to rn by the bake rather than the field
    s = HashStep(s, HCCam_Rim());
    s = HashStep(s, HCCam_Center());
    s = HashStep(s, HCCam_Ring());
    s = HashStep(s, HCCam_FocalMm() / 300.0);  // the dust wing's radius is f * theta1 / gate
    s = HashStep(s, HCCam_GateW() / 60.0);

    s = HashStep(s, LensDirtScatter);
    s = HashStep(s, DustSize / 100.0);
    s = HashStep(s, (float)BAKE_DISP_STEPS / 64.0);

    // Offset away from zero: a freshly created (zeroed) state texture must always read as changed.
    return 0.5 + 0.5 * s;
}
#endif

bool BakeNeeded()
{
#if KERNEL_MODE == 1
    return SignatureChanged(tex2Dlod(sBakeState, float4(0.5, 0.5, 0.0, 0.0)).x, BakeSignature());
#else
    return false;
#endif
}

// Must list every uniform that changes the kernel grid, otherwise a control will
// appear to do nothing.
float KernelSignature()
{
    float s = 0.5;
    s = HashStep(s, KernelScale / 3.0);
    s = HashStep(s, (KernelRotation + 180.0) / 360.0);
    s = HashStep(s, AnamorphicStretch / 4.0);
    s = HashStep(s, KernelDehaze);
#if KERNEL_MODE == 0
    s = HashStep(s, (float)KernelFile / 8.0);
#else
    s = HashStep(s, BakeSignature());
#endif
    return 0.5 + 0.5 * s;
}

bool KernelNeeded()
{
    // True when any control that shapes the kernel changed since the spectrum was last built.
    // Every pass in the kernel chain is compute, so skipping its writes is safe: the previous
    // spectrum simply stays in TexKernelA/B. A pixel shader here would leave its render targets
    // undefined instead (AMD zeroes them), which is what broke the cache before.
    return SignatureChanged(tex2Dlod(sKernelState, float4(0.5, 0.5, 0.0, 0.0)).x, KernelSignature());
}

// Note: computing these two decisions once per frame in a dedicated pass was tried and MEASURED
// as a regression - the extra 1-thread dispatch cost 0.017 ms under DXVK, more than the ~0.014 ms
// of per-thread hashing it saved. Keep the hashes in the gated passes unless the dispatch cost
// changes.

// A Levels-style midtone response, verified against a LUT rather than derived:
// midtone 0.5 is exactly u^2 on 0..1 (every level of the reference LUT matched, 0 mismatches;
// floor(v^2/255) was off by one level on 55 of them). That is the u^(1/gamma) form PhotoCraft uses
// (crates/compose/src/adjust/tone.rs, levels_gamma); their shadow-toe branch only applies above
// gamma 1, and this control stops at 0.5 -> 1.0, so it is unreachable here.
float LevelsMidtone(float u, float midtone)
{
    return pow(saturate(u), 1.0 / max(midtone, 0.05));
}

// The kernel is convolved in linear light, but Levels is a curve pulled on a display-encoded image
// - which is also exactly what the DDS kernels are. Convert, curve, convert back; with Kernel Dehaze at 0
// none of this runs and SampleKernel is unchanged. Applied per channel, so the color the dispersion
// bake put in the kernel is preserved as color (each channel moves by a different amount) instead of
// being flattened to a single luminance curve.
float3 DehazeKernel(float3 k)
{
    if (KernelDehaze <= 0.0)
        return k;

    float  midtone = 1.0 - 0.5 * saturate(KernelDehaze);   // slider 0 -> 1.0, 1 -> 0.5
    float3 d = pow(saturate(k), 1.0 / 2.2);
    d = float3(LevelsMidtone(d.r, midtone),
               LevelsMidtone(d.g, midtone),
               LevelsMidtone(d.b, midtone));
    return pow(d, 2.2);
}

float3 SampleKernel(float2 gridUV)
{
    // The kernel array origin is integer texel FFT_SIZE/2 (the inverse applies the matching (-1)^(k+row)
    // shift), whose UV is centerGrid. Transform offsets from that origin so rotation and scale keep the
    // peak at FFT_SIZE/2 instead of moving it a grid texel off pivot 0.5.
    float2 centerGrid = float2(0.5 + 0.5 * RCP_FFT_SIZE, 0.5 + 0.5 * RCP_FFT_SIZE);
    float2 d = gridUV - centerGrid;

    float ang = radians(-KernelRotation);
    float ca = cos(ang);
    float sa = sin(ang);
    d = float2(d.x * ca - d.y * sa, d.x * sa + d.y * ca);

    d /= max(KernelScale, 1e-4);
    d.y /= max(AnamorphicStretch, 1e-4);

    // The kernel lives on the unit square, and both samplers wrap. A sample outside it therefore comes back
    // round the other side, which is why a KernelScale below 1 used to tile the PSF across the whole grid
    // instead of shrinking it into the padding - the documented "below 1 keeps them all" was a repeating
    // pattern. Two texels of taper at the kernel's own resolution: a full-size kernel keeps its edge, and
    // nothing outside the square is ever read.
    float  reach  = max(abs(d.x), abs(d.y));
    float  window = saturate((0.5 - reach) * (0.5 * (float)FFT_SIZE));

#if KERNEL_MODE == 1
    // BakePSF centers the PSF on aperture texel BAKE_SIZE/2, whose center is at (o + 0.5) / BAKE_SIZE.
    // With d measured from centerGrid, aperture UV = peak center + d.
    float2 kuv = frac(0.5 + 0.5 * RCP_BAKE_SIZE + d);
    float3 k = tex2Dlod(sApertureKernel, float4(kuv, 0.0, 0.0)).rgb;
    return DehazeKernel(max(k, 0.0)) * window;
#else
    float2 kuv = frac(centerGrid + d);
    float3 k;
    if      (KernelFile == 1) k = tex2Dlod(sBloomKernel1, float4(kuv, 0.0, 0.0)).rgb;
    else if (KernelFile == 2) k = tex2Dlod(sBloomKernel2, float4(kuv, 0.0, 0.0)).rgb;
    else if (KernelFile == 3) k = tex2Dlod(sBloomKernel3, float4(kuv, 0.0, 0.0)).rgb;
    else if (KernelFile == 4) k = tex2Dlod(sBloomKernel4, float4(kuv, 0.0, 0.0)).rgb;
    else if (KernelFile == 5) k = tex2Dlod(sBloomKernel5, float4(kuv, 0.0, 0.0)).rgb;
    else if (KernelFile == 6) k = tex2Dlod(sBloomKernel6, float4(kuv, 0.0, 0.0)).rgb;
    else if (KernelFile == 7) k = tex2Dlod(sBloomKernel7, float4(kuv, 0.0, 0.0)).rgb;
    else                      k = tex2Dlod(sBloomKernel0, float4(kuv, 0.0, 0.0)).rgb;
    // sopt: an 8-bit kernel texture read is in [0,1], so the clamp is dead code (bit-exact).
    return DehazeKernel(SRGBToLinear(k)) * window;
#endif
}

groupshared float2 g_fft0[GFFT_SIZE];
groupshared float2 g_fft1[GFFT_SIZE];

// The bake's own slice. It is written as a copy of the single-complex stage family below rather than a
// parameterised version of it, because ReShade FX has no reference parameter: an array argument is copied
// through registers, and for 2048 float2 that is worse than the duplication.
groupshared float2 g_bake[GFFT_SIZE_BAKE];


/*==============================================================================
    FFT
==============================================================================*/

void FFTStages1N(uint lane, uint n, uint log2n, bool forward)
{
    uint halfSize = 1;
    for (uint s = 0; s < log2n; ++s)
    {
        if (lane < (n >> 1))
        {
            uint idx = lane;
            uint j  = idx & (halfSize - 1u);
            uint i0 = (idx << 1) - j;
            uint i1 = i0 + halfSize;

            float2 u = g_fft0[GIDX(i0)];
            float2 v = g_fft0[GIDX(i1)];

            float ang = (forward ? -TAU : TAU) * (float)j / (float)(halfSize << 1);
            float sn, cs;
            sincos(ang, sn, cs);

            float2 t = ComplexMul(float2(cs, sn), v);
            g_fft0[GIDX(i0)] = u + t;
            g_fft0[GIDX(i1)] = u - t;
        }
        halfSize <<= 1;
        barrier();
    }
}

void FFTStages2N(uint lane, uint n, uint log2n, bool forward)
{
    uint halfSize = 1;
    for (uint s = 0; s < log2n; ++s)
    {
        if (lane < (n >> 1))
        {
            uint idx = lane;
            uint j  = idx & (halfSize - 1u);
            uint i0 = (idx << 1) - j;
            uint i1 = i0 + halfSize;

            float ang = (forward ? -TAU : TAU) * (float)j / (float)(halfSize << 1);
            float sn, cs;
            sincos(ang, sn, cs);
            float2 w = float2(cs, sn);

            float2 u0 = g_fft0[GIDX(i0)];
            float2 v0 = g_fft0[GIDX(i1)];
            float2 t0 = ComplexMul(w, v0);
            g_fft0[GIDX(i0)] = u0 + t0;
            g_fft0[GIDX(i1)] = u0 - t0;

            float2 u1 = g_fft1[GIDX(i0)];
            float2 v1 = g_fft1[GIDX(i1)];
            float2 t1 = ComplexMul(w, v1);
            g_fft1[GIDX(i0)] = u1 + t1;
            g_fft1[GIDX(i1)] = u1 - t1;
        }
        halfSize <<= 1;
        barrier();
    }
}

// Two radix-2 stages per barrier. The four elements a butterfly pair of consecutive stages touches -
// i0, i0+m, i0+2m, i0+3m - are closed under both stages, so one thread can do both before the barrier.
// That halves the barrier and sincos count for the same arithmetic, and because the grouping follows the
// existing bit-reversed schedule the input permutation is untouched. Verified against numpy to 1e-13.

float2 MulMinusI(float2 v) { return float2( v.y, -v.x); }
float2 MulPlusI (float2 v) { return float2(-v.y,  v.x); }

void FFTStageHalf1(uint lane, uint n, uint m, bool forward)
{
    if (lane < (n >> 1))
    {
        uint idx = lane;
        uint j  = idx & (m - 1u);
        uint i0 = (idx << 1) - j;
        uint i1 = i0 + m;
        float ang = (forward ? -TAU : TAU) * (float)j / (float)(m << 1);
        float sn, cs;
        sincos(ang, sn, cs);
        float2 t = ComplexMul(float2(cs, sn), g_fft0[GIDX(i1)]);
        float2 u = g_fft0[GIDX(i0)];
        g_fft0[GIDX(i0)] = u + t;
        g_fft0[GIDX(i1)] = u - t;
    }
}

void FFTStageHalf2(uint lane, uint n, uint m, bool forward)
{
    if (lane < (n >> 1))
    {
        uint idx = lane;
        uint j  = idx & (m - 1u);
        uint i0 = (idx << 1) - j;
        uint i1 = i0 + m;
        float ang = (forward ? -TAU : TAU) * (float)j / (float)(m << 1);
        float sn, cs;
        sincos(ang, sn, cs);
        float2 w = float2(cs, sn);
        float2 u0 = g_fft0[GIDX(i0)], v0 = g_fft0[GIDX(i1)];
        float2 t0 = ComplexMul(w, v0);
        g_fft0[GIDX(i0)] = u0 + t0;
        g_fft0[GIDX(i1)] = u0 - t0;
        float2 u1 = g_fft1[GIDX(i0)], v1 = g_fft1[GIDX(i1)];
        float2 t1 = ComplexMul(w, v1);
        g_fft1[GIDX(i0)] = u1 + t1;
        g_fft1[GIDX(i1)] = u1 - t1;
    }
}

void FFTStages1FusedN(uint lane, uint n, uint log2n, bool forward)
{
    uint s = 0;
    for (; s + 1 < log2n; s += 2)
    {
        uint m = 1u << s;
        if (lane < (n >> 2))
        {
            uint idx = lane;
            uint j  = idx & (m - 1u);
            uint i0 = (idx - j) * 4u + j;
            uint i1 = i0 + m, i2 = i0 + 2u * m, i3 = i0 + 3u * m;

            float ang = (forward ? -TAU : TAU) * (float)j / (float)(4u * m);
            float sn, cs;
            sincos(ang, sn, cs);
            float2 w  = float2(cs, sn);
            float2 ws = ComplexMul(w, w);                            // the first stage's twiddle
            float2 wn = forward ? MulMinusI(w) : MulPlusI(w);         // the second stage's odd pair

            float2 a = g_fft0[GIDX(i0)], b = g_fft0[GIDX(i1)];
            float2 c = g_fft0[GIDX(i2)], d = g_fft0[GIDX(i3)];
            float2 t1 = ComplexMul(ws, b), t3 = ComplexMul(ws, d);
            float2 A = a + t1, B = a - t1, C = c + t3, D = c - t3;
            float2 tA = ComplexMul(w,  C), tB = ComplexMul(wn, D);
            g_fft0[GIDX(i0)] = A + tA;
            g_fft0[GIDX(i2)] = A - tA;
            g_fft0[GIDX(i1)] = B + tB;
            g_fft0[GIDX(i3)] = B - tB;
        }
        barrier();
    }
    if (s < log2n)
    {
        FFTStageHalf1(lane, n, 1u << s, forward);
        barrier();
    }
}

void FFTStages2FusedN(uint lane, uint n, uint log2n, bool forward)
{
    uint s = 0;
    for (; s + 1 < log2n; s += 2)
    {
        uint m = 1u << s;
        if (lane < (n >> 2))
        {
            uint idx = lane;
            uint j  = idx & (m - 1u);
            uint i0 = (idx - j) * 4u + j;
            uint i1 = i0 + m, i2 = i0 + 2u * m, i3 = i0 + 3u * m;

            float ang = (forward ? -TAU : TAU) * (float)j / (float)(4u * m);
            float sn, cs;
            sincos(ang, sn, cs);
            float2 w  = float2(cs, sn);
            float2 ws = ComplexMul(w, w);
            float2 wn = forward ? MulMinusI(w) : MulPlusI(w);

            float2 a0 = g_fft0[GIDX(i0)], b0 = g_fft0[GIDX(i1)];
            float2 c0 = g_fft0[GIDX(i2)], d0 = g_fft0[GIDX(i3)];
            float2 t10 = ComplexMul(ws, b0), t30 = ComplexMul(ws, d0);
            float2 A0 = a0 + t10, B0 = a0 - t10, C0 = c0 + t30, D0 = c0 - t30;
            float2 tA0 = ComplexMul(w,  C0), tB0 = ComplexMul(wn, D0);
            g_fft0[GIDX(i0)] = A0 + tA0;
            g_fft0[GIDX(i2)] = A0 - tA0;
            g_fft0[GIDX(i1)] = B0 + tB0;
            g_fft0[GIDX(i3)] = B0 - tB0;

            float2 a1 = g_fft1[GIDX(i0)], b1 = g_fft1[GIDX(i1)];
            float2 c1 = g_fft1[GIDX(i2)], d1 = g_fft1[GIDX(i3)];
            float2 t11 = ComplexMul(ws, b1), t31 = ComplexMul(ws, d1);
            float2 A1 = a1 + t11, B1 = a1 - t11, C1 = c1 + t31, D1 = c1 - t31;
            float2 tA1 = ComplexMul(w,  C1), tB1 = ComplexMul(wn, D1);
            g_fft1[GIDX(i0)] = A1 + tA1;
            g_fft1[GIDX(i2)] = A1 - tA1;
            g_fft1[GIDX(i1)] = B1 + tB1;
            g_fft1[GIDX(i3)] = B1 - tB1;
        }
        barrier();
    }
    if (s < log2n)
    {
        FFTStageHalf2(lane, n, 1u << s, forward);
        barrier();
    }
}

void FFTStages1(uint lane, bool forward)
{
#if FFT_FUSED
    FFTStages1FusedN(lane, FFT_SIZE, LOG2_FFT, forward);
#else
    FFTStages1N(lane, FFT_SIZE, LOG2_FFT, forward);
#endif
}
void FFTStages2(uint lane, bool forward)
{
#if FFT_FUSED
    FFTStages2FusedN(lane, FFT_SIZE, LOG2_FFT, forward);
#else
    FFTStages2N(lane, FFT_SIZE, LOG2_FFT, forward);
#endif
}
// The bake needs one complex only: the mask is a real scalar, so a second channel was always transformed as
// zeros and never read. That is why this family touches g_bake alone, and why the two-complex FFTStages2Bake
// that used to sit here is gone - it had no callers and would have needed the large slice back.
void FFTStageHalf1Bake(uint lane, uint m, bool forward)
{
    for (uint idx = lane; idx < (BAKE_SIZE >> 1); idx += (BAKE_SIZE >> 1))
    {
        uint j  = idx & (m - 1u);
        uint i0 = (idx << 1) - j;
        uint i1 = i0 + m;
        float ang = (forward ? -TAU : TAU) * (float)j / (float)(m << 1);
        float sn, cs;
        sincos(ang, sn, cs);
        float2 t = ComplexMul(float2(cs, sn), g_bake[GIDX(i1)]);
        float2 u = g_bake[GIDX(i0)];
        g_bake[GIDX(i0)] = u + t;
        g_bake[GIDX(i1)] = u - t;
    }
}

void FFTStages1FusedBakeN(uint lane, bool forward)
{
    uint s = 0;
    for (; s + 1 < LOG2_BAKE; s += 2)
    {
        uint m = 1u << s;
        for (uint idx = lane; idx < (BAKE_SIZE >> 2); idx += (BAKE_SIZE >> 2))
        {
            uint j  = idx & (m - 1u);
            uint i0 = (idx - j) * 4u + j;
            uint i1 = i0 + m, i2 = i0 + 2u * m, i3 = i0 + 3u * m;

            float ang = (forward ? -TAU : TAU) * (float)j / (float)(4u * m);
            float sn, cs;
            sincos(ang, sn, cs);
            float2 w  = float2(cs, sn);
            float2 ws = ComplexMul(w, w);
            float2 wn = forward ? MulMinusI(w) : MulPlusI(w);

            float2 a = g_bake[GIDX(i0)], b = g_bake[GIDX(i1)];
            float2 c = g_bake[GIDX(i2)], d = g_bake[GIDX(i3)];
            float2 t1 = ComplexMul(ws, b), t3 = ComplexMul(ws, d);
            float2 A = a + t1, B = a - t1, C = c + t3, D = c - t3;
            float2 tA = ComplexMul(w,  C), tB = ComplexMul(wn, D);
            g_bake[GIDX(i0)] = A + tA;
            g_bake[GIDX(i2)] = A - tA;
            g_bake[GIDX(i1)] = B + tB;
            g_bake[GIDX(i3)] = B - tB;
        }
        barrier();
    }
    if (s < LOG2_BAKE)
    {
        FFTStageHalf1Bake(lane, 1u << s, forward);
        barrier();
    }
}

void FFTStages1BakeN(uint lane, bool forward)
{
    uint halfSize = 1;
    for (uint s = 0; s < LOG2_BAKE; ++s)
    {
        for (uint idx = lane; idx < (BAKE_SIZE >> 1); idx += (BAKE_SIZE >> 1))
        {
            uint j  = idx & (halfSize - 1u);
            uint i0 = (idx << 1) - j;
            uint i1 = i0 + halfSize;

            float2 u = g_bake[GIDX(i0)];
            float2 v = g_bake[GIDX(i1)];

            float ang = (forward ? -TAU : TAU) * (float)j / (float)(halfSize << 1);
            float sn, cs;
            sincos(ang, sn, cs);

            float2 t = ComplexMul(float2(cs, sn), v);
            g_bake[GIDX(i0)] = u + t;
            g_bake[GIDX(i1)] = u - t;
        }
        halfSize <<= 1;
        barrier();
    }
}

void FFTStages1Bake(uint lane, bool forward)
{
#if FFT_FUSED
    FFTStages1FusedBakeN(lane, forward);
#else
    FFTStages1BakeN(lane, forward);
#endif
}

/*==============================================================================
    Kernel spectrum
==============================================================================*/


[shader("compute")]
void KernelFFTXCS(uint3 dtid : SV_DispatchThreadID, uint3 gtid : SV_GroupThreadID)
{
    if (!KernelNeeded())
        return;

    uint row  = dtid.y;
    uint lane = gtid.x;

    float blue0 = 0.0, blue1 = 0.0;
    bool  second = false;
    for (uint k = lane; k < FFT_SIZE; k += FFT_THREADS)
    {
        float2 g = float2(((float)k + 0.5) * RCP_FFT_SIZE, ((float)row + 0.5) * RCP_FFT_SIZE);
        float3 kern = SampleKernel(g);
        g_fft0[GIDX(BitRev(k))] = float2(kern.r, 0.0);
        g_fft1[GIDX(BitRev(k))] = float2(kern.g, 0.0);
        if (second) blue1 = kern.b; else blue0 = kern.b;
        second = true;
    }
    barrier();

    FFTStages2(lane, true);

    for (uint k2 = lane; k2 < FFT_SIZE; k2 += FFT_THREADS)
    {
        float2 r = g_fft0[GIDX(k2)] * INV_SQRT_N;
        float2 gg = g_fft1[GIDX(k2)] * INV_SQRT_N;
        tex2Dstore(stKernelA, int2((int)k2, (int)row), float4(r.x, r.y, gg.x, gg.y));
    }
    barrier();

    second = false;
    for (uint k3 = lane; k3 < FFT_SIZE; k3 += FFT_THREADS)
    {
        g_fft0[GIDX(BitRev(k3))] = float2(second ? blue1 : blue0, 0.0);
        second = true;
    }
    barrier();

    FFTStages1(lane, true);

    for (uint k4 = lane; k4 < FFT_SIZE; k4 += FFT_THREADS)
    {
        float2 b = g_fft0[GIDX(k4)] * INV_SQRT_N;
        tex2Dstore(stKernelB, int2((int)k4, (int)row), float4(b.x, b.y, 0.0, 0.0));
    }
    barrier();
}

[shader("compute")]
void KernelFFTYCS(uint3 dtid : SV_DispatchThreadID, uint3 gtid : SV_GroupThreadID)
{
    if (!KernelNeeded())
        return;

    uint col  = dtid.x;
    uint lane = gtid.y;

    for (uint k = lane; k < FFT_SIZE; k += FFT_THREADS)
    {
        float4 v = tex2Dfetch(stKernelA, int2((int)col, (int)k));
        g_fft0[GIDX(BitRev(k))] = v.xy;
        g_fft1[GIDX(BitRev(k))] = v.zw;
    }
    barrier();

    FFTStages2(lane, true);

    for (uint k2 = lane; k2 < FFT_SIZE; k2 += FFT_THREADS)
    {
        float2 r  = g_fft0[GIDX(k2)] * INV_SQRT_N;
        float2 gg = g_fft1[GIDX(k2)] * INV_SQRT_N;
        tex2Dstore(stKernelA, int2((int)col, (int)k2), float4(r.x, r.y, gg.x, gg.y));
    }
    barrier();

    for (uint k3 = lane; k3 < FFT_SIZE; k3 += FFT_THREADS)
        g_fft0[GIDX(BitRev(k3))] = tex2Dfetch(stKernelB, int2((int)col, (int)k3)).xy;
    barrier();

    FFTStages1(lane, true);

    for (uint k4 = lane; k4 < FFT_SIZE; k4 += FFT_THREADS)
    {
        float2 b = g_fft0[GIDX(k4)] * INV_SQRT_N;
        tex2Dstore(stKernelB, int2((int)col, (int)k4), float4(b.x, b.y, 0.0, 0.0));
    }
    barrier();

    // The signature commit lives in its own pass (KernelCommitCS) so this one never writes the
    // 1x1 texel that KernelNeeded() reads.
}

#if KERNEL_MODE == 1

/*==============================================================================
    Aperture bake
==============================================================================*/

[shader("compute")]
void BakeApertureCS(uint3 dtid : SV_DispatchThreadID, uint3 gtid : SV_GroupThreadID)
{
    if (!BakeNeeded() || dtid.x >= BAKE_SIZE || dtid.y >= BAKE_SIZE)
        return;

    int2 p = int2((int)dtid.x, (int)dtid.y);
    // Put the pupil at the FFT origin (wrapped across the corners) so its Fourier spectrum has no
    // (-1)^(kx+ky) sign alternation; bilinear resampling of that alternating spectrum carved a
    // checkerboard of zero lines through the baked PSF. stPupil stays centred for DebugView 3 and DustSum.
    int2 pShift = int2((p.x + (BAKE_SIZE / 2)) & (BAKE_SIZE - 1),
                       (p.y + (BAKE_SIZE / 2)) & (BAKE_SIZE - 1));
    float2 d = ((float2)pShift + 0.5) * RCP_BAKE_SIZE - 0.5;

    // Once for the whole texel: the pupil is a lens property, and the mask below is evaluated four times.
    ApertureState pupil = LoadAperture();
    float catEye = HCCam_CatEye();

    // Dirt is inside the mask already - it comes from the shared field, which the link bakes - so it is stored
    // beside the bare geometric mask, where the veiling wing reads how much light the dust blocked.
    float dirt = PupilDirt(d);

    float2 o = RCP_BAKE_SIZE * 0.25;
    float2 dA = d + float2(-o.x, -o.y);
    float2 dB = d + float2( o.x, -o.y);
    float2 dC = d + float2(-o.x,  o.y);
    float2 dD = d + float2( o.x,  o.y);

    // One mask, four sub-texel taps. The three channels used to be computed separately with identical inputs and
    // then transformed as two identical complexes, of which only the first was ever read.
    float mA, mB, mC, mD;
    float m = (ApertureMask(dA, catEye, pupil, mA) + ApertureMask(dB, catEye, pupil, mB)
             + ApertureMask(dC, catEye, pupil, mC) + ApertureMask(dD, catEye, pupil, mD)) * 0.25;
    float geom = (mA + mB + mC + mD) * 0.25;

    tex2Dstore(stBakeA, p, float4(m, 0.0, 0.0, 0.0));

    // x is the geometric mask on its own, y the dust: DustSumCS needs the pupil's shape without the dirt in it,
    // and the light that dirt blocks separately, because that light has to reappear as the veiling wing.
    tex2Dstore(stPupil, pShift, float4(geom, dirt, 0.0, 0.0));
}

// One reduction for every bake statistic. Both callers dispatch a single group, so the sum lands on
// thread 0 and the tree is written once rather than twice.
groupshared float4 g_bake_stats[DUST_SUM_THREADS];

float4 BakeStatsSum(uint tid, float4 v)
{
    g_bake_stats[tid] = v;
    barrier();

    for (uint s = DUST_SUM_THREADS / 2u; s > 0u; s >>= 1)
    {
        if (tid < s)
            g_bake_stats[tid] += g_bake_stats[tid + s];
        barrier();
    }

    return g_bake_stats[0];
}

// Mean fraction of the aperture that dust blocks. Scatter is incoherent, so the veiling wing needs
// a global figure - a per-texel value has no meaning in PSF space, which is the whole point of the
// transform. Reduced here, once per bake, so it costs nothing per frame.
[shader("compute")]
void DustSumCS(uint3 dtid : SV_DispatchThreadID, uint3 gtid : SV_GroupThreadID)
{
    if (!BakeNeeded())
        return;

    uint tid = gtid.x;

    if (LensDirtScatter <= 0.0)
    {
        if (tid == 0)
            tex2Dstore(stDustMean, int2(0, 0), float4(0.0, 0.0, 0.0, 0.0));
        return;
    }

    float blocked = 0.0;
    float weight  = 0.0;

    const uint count = BAKE_SIZE * BAKE_SIZE;
    for (uint i = tid; i < count; i += DUST_SUM_THREADS)
    {
        int2   p   = int2((int)(i % BAKE_SIZE), (int)(i / BAKE_SIZE));
        float4 pup = tex2Dfetch(stPupil, p);                  // x = geometric mask, y = dirt

        // The mask straight out of the bake, not divided back out of the attenuated mask. The
        // division was impossible where the dust is opaque - an opaque speck and the outside of the
        // pupil both read zero - and a speck is exactly the dust that blocks the most light, so the
        // figure that sizes the veiling wing ignored all of it.
        float mask = saturate(pup.x);

        blocked += (1.0 - pup.y) * mask;
        weight  += mask;
    }

    float2 sums = BakeStatsSum(tid, float4(blocked, weight, 0.0, 0.0)).xy;

    if (tid == 0)
    {
        float mean = (sums.y > 1e-6) ? (sums.x / sums.y) : 0.0;
        tex2Dstore(stDustMean, int2(0, 0), float4(saturate(mean), 0.0, 0.0, 0.0));
    }
}

// Mean of the finished PSF, which is what the veiling wing has to be a share of. Folded in here
// rather than in BakePSFCS because the wing needs the whole grid's mean, and one texel cannot know
// another's value. Bake-time only, like the rest of the bake.
[shader("compute")]
void WingSumCS(uint3 dtid : SV_DispatchThreadID, uint3 gtid : SV_GroupThreadID)
{
    if (!BakeNeeded())
        return;

    uint tid = gtid.x;

    if (LensDirtScatter <= 0.0)
    {
        if (tid == 0)
        {
            float4 stat = tex2Dfetch(stDustMean, int2(0, 0));
            tex2Dstore(stDustMean, int2(0, 0), float4(stat.x, 0.0, 0.0, 0.0));
        }
        return;
    }

    float sum = 0.0;

    const uint count = BAKE_SIZE * BAKE_SIZE;
    for (uint i = tid; i < count; i += DUST_SUM_THREADS)
    {
        int2  p = int2((int)(i % BAKE_SIZE), (int)(i / BAKE_SIZE));
        float2 v = tex2Dfetch(stAperture, p).rg;              // the red and green spectra, as complex pairs
        sum += 0.5 * (v.x + v.y);
    }

    float total = BakeStatsSum(tid, float4(sum, 0.0, 0.0, 0.0)).x;

    if (tid == 0)
    {
        float4 stat = tex2Dfetch(stDustMean, int2(0, 0));
        float mean = total * RCP_BAKE_SIZE * RCP_BAKE_SIZE;
        tex2Dstore(stDustMean, int2(0, 0), float4(stat.x, 0.0, max(mean, 0.0), 0.0));
    }
}

// The dust wing, as a diffraction lobe. Particles far larger than the wavelength extinguish twice their geometric area
// (Q_ext = 2): half absorbed, half diffracted into a forward lobe whose first zero is at sin(theta) = 1.22 lambda / D.
// The PSF grid spans the frame, so the whole lobe is inside it and the wing carries half the blocked light. A
// Gaussian of sigma = 0.53 r1 puts 84 % of its energy inside the Airy core, and its normalisation is exact.

[shader("compute")]
void BakeWingCS(uint3 dtid : SV_DispatchThreadID, uint3 gtid : SV_GroupThreadID)
{
    if (!BakeNeeded() || LensDirtScatter <= 0.0 || dtid.x >= BAKE_SIZE || dtid.y >= BAKE_SIZE)
        return;

    int2   o  = int2((int)dtid.x, (int)dtid.y);
    float2 dC = (float2(o) - (float)(BAKE_SIZE / 2)) * RCP_BAKE_SIZE;

    float4 stat    = tex2Dfetch(stDustMean, int2(0, 0));
    float  blocked = saturate(stat.x);
    float  meanPsf = max(stat.z, 1e-8);

    // First zero of the lobe: sin(theta1) = 1.22 lambda / D, the image displacement is f * theta1, and the gate is
    // whatever the link publishes - the same dust covers a larger fraction of a crop sensor. That displacement is
    // a fraction of the frame width, and ContentSize().x is the fraction of the grid the frame occupies, so the
    // product is in the grid units dC uses. Resolution drops out either way: the grid and the radius both scale
    // with the buffer, so 30 um behind a 50 mm on full frame is 0.031 of a frame, i.e. 60 px at 1080p.
    float theta1 = 1.22 * 0.00055 / (max(DustSize, 2.0) * 0.001);
    float r1     = max(HCCam_FocalMm() * theta1 / HCCam_GateW() * ContentSize().x, 2.0 * RCP_BAKE_SIZE);

    // sigma = 0.53 r1 puts 84 % of a Gaussian's energy inside that first ring, which is what the Airy core holds.
    // The amplitude is exact rather than tuned: the 2D sum of exp(-r^2 / 2 sigma^2) over the grid is
    // 2 pi sigma^2 / step^2, and the target is half the blocked light in kernel-energy units.
    float sigma = max(0.53 * r1, 1.5 * RCP_BAKE_SIZE);
    float amp   = 0.5 * blocked * meanPsf / (6.2831853 * sigma * sigma);

    float r2   = dot(dC, dC);
    float wing = amp * exp(-r2 / (2.0 * sigma * sigma));

    float4 psf = tex2Dfetch(stAperture, o);
    psf.rgb += LensDirtScatter * wing;
    tex2Dstore(stAperture, o, psf);
}

[shader("compute")]
void BakeFFTXCS(uint3 dtid : SV_DispatchThreadID, uint3 gtid : SV_GroupThreadID)
{
    if (!BakeNeeded())
        return;

    uint row  = dtid.y;
    uint lane = gtid.x;

    for (uint k = lane; k < BAKE_SIZE; k += BAKE_THREADS)
        g_bake[GIDX(BitRevBake(k))] = tex2Dfetch(stBakeA, int2((int)k, (int)row)).xy;
    barrier();

    FFTStages1Bake(lane, true);

    for (uint k2 = lane; k2 < BAKE_SIZE; k2 += BAKE_THREADS)
    {
        float2 r = g_bake[GIDX(k2)] * INV_SQRT_BAKE;
        tex2Dstore(stBakeA, int2((int)k2, (int)row), float4(r.x, r.y, 0.0, 0.0));
    }
    barrier();
}

[shader("compute")]
void BakeFFTYCS(uint3 dtid : SV_DispatchThreadID, uint3 gtid : SV_GroupThreadID)
{
    if (!BakeNeeded())
        return;

    uint col  = dtid.x;
    uint lane = gtid.y;

    for (uint k = lane; k < BAKE_SIZE; k += BAKE_THREADS)
        g_bake[GIDX(BitRevBake(k))] = tex2Dfetch(stBakeA, int2((int)col, (int)k)).xy;
    barrier();

    FFTStages1Bake(lane, true);

    for (uint k2 = lane; k2 < BAKE_SIZE; k2 += BAKE_THREADS)
    {
        float2 r = g_bake[GIDX(k2)] * INV_SQRT_BAKE;
        tex2Dstore(stBakeA, int2((int)col, (int)k2), float4(r.x, r.y, 0.0, 0.0));
    }
    barrier();
}

float3 DispWeight(float t)
{
    float3 w = float3(saturate(1.0 - 2.0 * abs(t - 1.0)),
                      saturate(1.0 - 2.0 * abs(t - 0.5)),
                      saturate(1.0 - 2.0 * abs(t)));
    return w / max(w.r + w.g + w.b, 1e-3);
}

[shader("compute")]
void BakePSFCS(uint3 dtid : SV_DispatchThreadID, uint3 gtid : SV_GroupThreadID)
{
    if (!BakeNeeded() || dtid.x >= BAKE_SIZE || dtid.y >= BAKE_SIZE)
        return;

    int2   o   = int2((int)dtid.x, (int)dtid.y);
    // Center the grid on the DC texel, whose center is at uv 0.5 / BAKE_SIZE, so dC = 0 lands on it for every
    // dispersion scale. Measured from uvC - 0.5 this would be a half-texel off, and a bilinear fetch of DC would
    // then blend it with its neighbours.
    float2 dC  = (float2(o) - (float)(BAKE_SIZE / 2)) * RCP_BAKE_SIZE;

    float  disp = saturate(ApertureDispersion);
    float3 acc  = 0.0;
    float3 wSum = 0.0;

    int steps = BAKE_DISP_STEPS;
    for (int i = 0; i < steps; i++)
    {
        // Dispersion is a radial rescale of the PSF, so the finished pattern is
        // resampled instead of recomputed per wavelength.
        float t = (steps > 1) ? ((float)i / (float)(steps - 1)) : 0.5;
        float s = 1.0 + disp * (2.0 * t - 1.0);
        s = max(s, 0.05);

        // APERTURE_PSF_SCALE maps the core across several FFT texels; without it the physical scale is
        // sub-texel and the kernel collapses to almost a delta. Dispersion still stretches radially by s.
        float2 uvS = frac(dC / (s * APERTURE_PSF_SCALE) + 0.5 * RCP_BAKE_SIZE);

        // Linear, not a truncated texel fetch: this is a fractional resample of a periodic spectrum, and
        // truncating it printed stair-steps across the spectral fan.
        float4 a  = tex2Dlod(sBakeSpecLinear, float4(uvS, 0.0, 0.0));
        float  m2 = dot(a.xy, a.xy) / (s * s);
        float3 w  = DispWeight(t);

        acc  += w * m2;
        wSum += w;
    }

    // Normalize by the accumulated weight *per channel*. The three tents sum to one at every step but integrate
    // to (0.25, 0.50, 0.25): green owns the whole range while red and blue only own a half each, so without this
    // the kernel came out of the bake with twice the green energy and tinted the bloom.
    acc /= max(wSum, 1e-6);

    float3 psf = pow(max(acc, 0.0), 1.0 / ApertureRayGain());

    // The dust-scatter wing is not added here: it is a share of the mean of what this pass just wrote,
    // and no texel can see the others. WingSumCS reduces the grid and BakeWingCS adds the wing.

    tex2Dstore(stAperture, o, float4(psf, 1.0));
}

[shader("compute")]
void BakeCommitCS(uint3 dtid : SV_DispatchThreadID, uint3 gtid : SV_GroupThreadID)
{
    // Writes unconditionally. Gating this on BakeNeeded() means reading the very 1x1 texel the pass
    // writes, which is undefined in D3D11; re-writing an unchanged signature is a no-op anyway.
    tex2Dstore(stBakeState, int2(0, 0), float4(BakeSignature(), 0.0, 0.0, 0.0));
}
#endif

/*==============================================================================
    Kernel commit
==============================================================================*/

[shader("compute")]
void KernelCommitCS(uint3 dtid : SV_DispatchThreadID, uint3 gtid : SV_GroupThreadID)
{
    // Energy, peak, and the signature - all from texels nothing here writes.
    //
    // The energy used to come from KernelSum, a 262,144-iteration reduction with a 256-wide groupshared tree, and
    // it was computing a number the transform had already produced: the transform is normalized by 1/sqrt(N) per
    // axis, so the DC bin *is* the mean times FFT_SIZE, and the divisor this pass wants is
    // FFT_SIZE * mean == that bin. One fetch per channel instead of a grid pass. The peak comes from the PSF
    // centre, which is where a pupil puts its energy, so the same texel read covers both.
    float4 dcA = tex2Dfetch(stKernelA, int2(0, 0));
    float4 dcB = tex2Dfetch(stKernelB, int2(0, 0));

    // Per channel, not per kernel: a chromatic kernel deliberately has different energy in each channel -
    // dispersion spends red outward and blue inward - so dividing all three by their mean would both rescale a
    // neutral kernel and unbalance a colored one.
    float3 dc     = float3(dcA.x, dcA.z, dcB.x);
    float3 energy = 1.0 / max(dc, 1e-8);
    energy = lerp(energy, float3(1.0, 1.0, 1.0), step(dc, float3(1e-8, 1e-8, 1e-8)));

    // Grid UV 0.5 is halfway between the two centre samples; the inverse-shift origin is the integer
    // texel at FFT_SIZE/2, whose centre is 0.5 + 0.5/FFT_SIZE.
    float2 centerGrid = float2(0.5 + 0.5 * RCP_FFT_SIZE, 0.5 + 0.5 * RCP_FFT_SIZE);
    float3 centre = SampleKernel(centerGrid);
    float  peak   = max(max(centre.r, centre.g), max(centre.b, 1e-8));

    tex2Dstore(stKernelEnergy, int2(0, 0), float4(energy, peak));
    tex2Dstore(stKernelState,  int2(0, 0), float4(KernelSignature(), 0.0, 0.0, 0.0));

    // Publish this effect to the other bloom, from the pass that already writes two 1x1 texels every frame.
    tex2Dstore(stHC_BloomSlot, int2(0, 0), float4((float)(HC_FRAMECOUNT & HC_BLOOM_STAMP_MASK), 1.0, 0.0, 0.0));
}

// The four image FFT passes only produce something the composite actually reads when the glow is
// visible, or when a debug view shows the spectrum. Every one of them is compute, so returning
// early is safe: the previous frame's spectrum simply stays in the buffers, unread.
bool BloomNeeded()
{
    // 5 is the quadrant view, which shows the spectra themselves - leaving it out left two of its four
    // quadrants reading whatever was in the buffers when the chain last ran.
    return BloomIntensity > 0.0 || DebugView == 1 || DebugView == 4 || DebugView == 5;
}

/*==============================================================================
    Image fft
==============================================================================*/

[shader("compute")]
void ImageFFTXCS(uint3 dtid : SV_DispatchThreadID, uint3 gtid : SV_GroupThreadID)
{
    if (!BloomNeeded())
        return;
    uint row  = dtid.y;
    uint lane = gtid.x;

    // No early-out for the rows the frame does not cover, and that is deliberate: this pass calls
    // GroupMemoryBarrierWithGroupSync(), and the row test is a function of SV_DispatchThreadID - so a return
    // here puts a barrier inside thread-varying flow. D3DCompiler refuses that outright (X3663, "thread sync
    // operation found in varying flow control"), which made this effect fail to compile in a Microsoft-compiled
    // runtime while quietly working under drivers that accept it. It is also why the vertical pass below never
    // had the same shortcut. An empty row transforms to an empty row anyway - the per-sample screen test in the
    // loop already yields zero outside the band - so the result is identical and the mirroring is now symmetric.
    // Recovering the 61% of rows this used to skip needs the row band computed from uniforms and the dispatch
    // narrowed to it; that is a dispatch change, not a branch inside the shader.

    // One sampling pass for all three channels; blue waits in registers until the shared array is free.
    // Two scalars rather than an array, which a runtime index would spill to local memory.
    float blue0 = 0.0, blue1 = 0.0;
    bool  second = false;

    // GridToScreen divides by ContentSize, so one grid cell covers RCP_FFT_SIZE / ContentSize in screen UV.
    float2 cell = RCP_FFT_SIZE / ContentSize();
    float2 quarter = cell * 0.25;

    for (uint k = lane; k < FFT_SIZE; k += FFT_THREADS)
    {
        float2 g = float2(((float)k + 0.5) * RCP_FFT_SIZE, ((float)row + 0.5) * RCP_FFT_SIZE);
        float2 s = GridToScreen(g);

        // One cell covers several screen pixels, so a single center tap misses small glints between grid
        // centers. Average the four quarter-cell taps instead: this is a 2x2 prefilter of the bright pass.
        float3 c = float3(0.0, 0.0, 0.0);
        float valid = 0.0;
        [unroll]
        for (int qy = 0; qy < 2; ++qy)
        {
            [unroll]
            for (int qx = 0; qx < 2; ++qx)
            {
                float2 s2 = s + float2((qx == 0) ? -quarter.x : quarter.x,
                                       (qy == 0) ? -quarter.y : quarter.y);
                if (s2.x >= 0.0 && s2.x <= 1.0 && s2.y >= 0.0 && s2.y <= 1.0)
                {
                    c += PrefilterLinear(SceneLinear(s2), s2);
                    valid += 1.0;
                }
            }
        }
        if (valid > 0.0)
            c /= valid;

        g_fft0[GIDX(BitRev(k))] = float2(c.r, c.g);
        if (second) blue1 = c.b; else blue0 = c.b;
        second = true;
    }
    barrier();

    // Red and green travel as one complex sequence, real part red and imaginary green, so a single
    // transform does the work of two. Because a real signal's spectrum is conjugate-symmetric, both
    // spectra come back out of Z and its conjugate mirror:
    //     X = (Z[k] + conj(Z[N-k])) / 2,   Y = (Z[k] - conj(Z[N-k])) / 2i
    FFTStages1(lane, true);

    for (uint k2 = lane; k2 < FFT_SIZE; k2 += FFT_THREADS)
    {
        float2 zk = g_fft0[GIDX(k2)];
        float2 zm = g_fft0[GIDX((FFT_SIZE - k2) & (FFT_SIZE - 1))];
        float2 zc = float2(zm.x, -zm.y);
        float2 r  = (zk + zc) * (0.5 * INV_SQRT_N);
        float2 gg = float2(zk.y - zc.y, zc.x - zk.x) * (0.5 * INV_SQRT_N);
        tex2Dstore(stImageA, int2((int)k2, (int)row), float4(r.x, r.y, gg.x, gg.y));
    }
    barrier();


    second = false;
    for (uint k3 = lane; k3 < FFT_SIZE; k3 += FFT_THREADS)
    {
        g_fft0[GIDX(BitRev(k3))] = float2(second ? blue1 : blue0, 0.0);
        second = true;
    }
    barrier();

    FFTStages1(lane, true);

    for (uint k4 = lane; k4 < FFT_SIZE; k4 += FFT_THREADS)
    {
        float2 b = g_fft0[GIDX(k4)] * INV_SQRT_N;
        tex2Dstore(stImageB, int2((int)k4, (int)row), float4(b.x, b.y, 0.0, 0.0));
    }
    barrier();
}

[shader("compute")]
void ImageFFTYCS(uint3 dtid : SV_DispatchThreadID, uint3 gtid : SV_GroupThreadID)
{
    if (!BloomNeeded())
        return;
    uint col  = dtid.x;
    uint lane = gtid.y;

    for (uint k = lane; k < FFT_SIZE; k += FFT_THREADS)
    {
        float4 v = tex2Dfetch(stImageA, int2((int)col, (int)k));
        g_fft0[GIDX(BitRev(k))] = v.xy;
        g_fft1[GIDX(BitRev(k))] = v.zw;
    }
    barrier();

    FFTStages2(lane, true);

    for (uint k2 = lane; k2 < FFT_SIZE; k2 += FFT_THREADS)
    {
        float2 r  = g_fft0[GIDX(k2)] * INV_SQRT_N;
        float2 gg = g_fft1[GIDX(k2)] * INV_SQRT_N;
        tex2Dstore(stImageA, int2((int)col, (int)k2), float4(r.x, r.y, gg.x, gg.y));
    }
    barrier();

    for (uint k3 = lane; k3 < FFT_SIZE; k3 += FFT_THREADS)
        g_fft0[GIDX(BitRev(k3))] = tex2Dfetch(stImageB, int2((int)col, (int)k3)).xy;
    barrier();

    FFTStages1(lane, true);

    for (uint k4 = lane; k4 < FFT_SIZE; k4 += FFT_THREADS)
    {
        float2 b = g_fft0[GIDX(k4)] * INV_SQRT_N;
        tex2Dstore(stImageB, int2((int)col, (int)k4), float4(b.x, b.y, 0.0, 0.0));
    }
    barrier();
}

[shader("compute")]
void IFFTXCS(uint3 dtid : SV_DispatchThreadID, uint3 gtid : SV_GroupThreadID)
{
    if (!BloomNeeded())
        return;

    // The spectrum views read TexImageA/B, so the inverse passes must leave them alone on the frame that shows one.
    if (DebugView == 4)
        return;

    uint row  = dtid.y;
    uint lane = gtid.x;

    float3 energy = tex2Dlod(sKernelEnergy, float4(0.5, 0.5, 0.0, 0.0)).rgb;

    for (uint k = lane; k < FFT_SIZE; k += FFT_THREADS)
    {
        float4 ia = tex2Dfetch(stImageA, int2((int)k, (int)row));
        float4 ka = tex2Dfetch(stKernelA, int2((int)k, (int)row));
        float4 ib = tex2Dfetch(stImageB, int2((int)k, (int)row));
        float4 kb = tex2Dfetch(stKernelB, int2((int)k, (int)row));

        float sgn = (((k + row) & 1u) == 0u) ? 1.0 : -1.0;

        float2 rk = ComplexMul(ia.xy, ka.xy) * (energy.r * sgn);
        float2 gk = ComplexMul(ia.zw, ka.zw) * (energy.g * sgn);

        // Red and green ride one complex sequence: both fields are real, so both spectra are Hermitian, and the inverse
        // of (R*K_R + i*G*K_G) has red in its real part and green in its imaginary part. Measured against the two
        // separate transforms this replaced, the difference is 5.7e-14 on a field peaking at 261, and it is one
        // transform of two instead of two transforms plus a third for blue - a third of the inverse work.
        g_fft0[GIDX(BitRev(k))] = float2(rk.x - gk.y, rk.y + gk.x);
        g_fft1[GIDX(BitRev(k))] = ComplexMul(ib.xy, kb.xy) * (energy.b * sgn);
    }
    barrier();

    // Both arrays in one pass, and both intermediates fit in TexImageA - the blue spectrum is consumed here, so
    // nothing has to be written back for the column pass to read.
    FFTStages2(lane, false);

    for (uint k2 = lane; k2 < FFT_SIZE; k2 += FFT_THREADS)
    {
        float2 z = g_fft0[GIDX(k2)] * INV_SQRT_N;
        float2 b = g_fft1[GIDX(k2)] * INV_SQRT_N;
        tex2Dstore(stImageA, int2((int)k2, (int)row), float4(z.x, z.y, b.x, b.y));
    }
    barrier();
}

[shader("compute")]
void IFFTYCS(uint3 dtid : SV_DispatchThreadID, uint3 gtid : SV_GroupThreadID)
{
    if (!BloomNeeded())
        return;

    // Same reason as the row pass: the inverse is what destroys the spectrum the debug view is showing.
    if (DebugView == 4)
        return;

    uint col  = dtid.x;
    uint lane = gtid.y;

    // TexImageA carries (red, green) as one pack and blue beside it, straight from the row pass.
    for (uint k = lane; k < FFT_SIZE; k += FFT_THREADS)
    {
        float4 v = tex2Dfetch(stImageA, int2((int)col, (int)k));
        g_fft0[GIDX(BitRev(k))] = v.xy;
        g_fft1[GIDX(BitRev(k))] = v.zw;
    }
    barrier();

    FFTStages2(lane, false);

    // The column inverse finishes both: the real part of the pack is red, its imaginary part green, and the second
    // array blue - so the bloom lands in one texel as (r, g, b) and the composite reads one texture instead of two.
    for (uint k2 = lane; k2 < FFT_SIZE; k2 += FFT_THREADS)
    {
        float2 z = g_fft0[GIDX(k2)] * INV_SQRT_N;
        float2 b = g_fft1[GIDX(k2)] * INV_SQRT_N;
        tex2Dstore(stImageA, int2((int)col, (int)k2), float4(z.x, z.y, b.x, 0.0));
    }
    barrier();
}

/*==============================================================================
    Composite
==============================================================================*/


float3 BloomAt(float2 gridUV)
{
    // One fetch: the inverse leaves all three channels in TexImageA, as (red, green, blue).
    return tex2D(sImageA, gridUV).xyz;
}

// Four box taps at half a source texel: a plain 2x reduction, so level i is twice the width of level i-1.
// The veil this effect should add after any front glass has already scattered one of its own: a diffusion filter and the
// lens's own glare are the same kind of light, so leaving both at full strength reads as two fogs. The diffraction core
// and the ghost chain are untouched - this only backs off the far wing. See HCFilterVeil in HC_Camera.fxh.
float VeilWithGlass()
{
    return VeilingGlare * lerp(1.0, 0.35, saturate(HCFilterVeil() * 2.0));
}

float3 GlareBox(sampler src, float2 uv, float2 texel)
{
    return 0.25 * (tex2Dlod(src, float4(uv + float2(-0.5, -0.5) * texel, 0.0, 0.0)).rgb
                 + tex2Dlod(src, float4(uv + float2( 0.5, -0.5) * texel, 0.0, 0.0)).rgb
                 + tex2Dlod(src, float4(uv + float2(-0.5,  0.5) * texel, 0.0, 0.0)).rgb
                 + tex2Dlod(src, float4(uv + float2( 0.5,  0.5) * texel, 0.0, 0.0)).rgb);
}

// Level 0 thresholds the scene with the same Threshold and Soft Knee the glow uses, so haze and glow agree
// on what a light is. The rest box the level above, which is what gives the sum a heavy tail for free.
[shader("compute")]
void GlareLevel0CS(uint3 tid : SV_DispatchThreadID)
{
    if (VeilingGlare <= 0.0 || tid.x >= GLARE0_W || tid.y >= GLARE0_H)
        return;

    float2 uv = (float2(tid.xy) + 0.5) * float2(1.0 / (float)GLARE0_W, 1.0 / (float)GLARE0_H);
    float2 t  = float2(BUFFER_RCP_WIDTH, BUFFER_RCP_HEIGHT) * 2.0;

    float2 a = uv + float2(-0.5, -0.5) * t;
    float2 b = uv + float2( 0.5, -0.5) * t;
    float2 c = uv + float2(-0.5,  0.5) * t;
    float2 d = uv + float2( 0.5,  0.5) * t;

    float3 sum = PrefilterLinear(SceneLinear(a), a) + PrefilterLinear(SceneLinear(b), b)
               + PrefilterLinear(SceneLinear(c), c) + PrefilterLinear(SceneLinear(d), d);

    tex2Dstore(stGlare0, int2(tid.xy), float4(sum * 0.25, 1.0));
}

[shader("compute")]
void GlareLevel1CS(uint3 tid : SV_DispatchThreadID)
{
    if (VeilingGlare <= 0.0 || tid.x >= GLARE1_W || tid.y >= GLARE1_H)
        return;

    float2 uv = (float2(tid.xy) + 0.5) * float2(1.0 / (float)GLARE1_W, 1.0 / (float)GLARE1_H);
    tex2Dstore(stGlare1, int2(tid.xy),
               float4(GlareBox(sGlare0, uv, float2(1.0 / (float)GLARE0_W, 1.0 / (float)GLARE0_H)), 1.0));
}

[shader("compute")]
void GlareLevel2CS(uint3 tid : SV_DispatchThreadID)
{
    if (VeilingGlare <= 0.0 || tid.x >= GLARE2_W || tid.y >= GLARE2_H)
        return;

    float2 uv = (float2(tid.xy) + 0.5) * float2(1.0 / (float)GLARE2_W, 1.0 / (float)GLARE2_H);
    tex2Dstore(stGlare2, int2(tid.xy),
               float4(GlareBox(sGlare1, uv, float2(1.0 / (float)GLARE1_W, 1.0 / (float)GLARE1_H)), 1.0));
}

[shader("compute")]
void GlareLevel3CS(uint3 tid : SV_DispatchThreadID)
{
    if (VeilingGlare <= 0.0 || tid.x >= GLARE3_W || tid.y >= GLARE3_H)
        return;

    float2 uv = (float2(tid.xy) + 0.5) * float2(1.0 / (float)GLARE3_W, 1.0 / (float)GLARE3_H);
    tex2Dstore(stGlare3, int2(tid.xy),
               float4(GlareBox(sGlare2, uv, float2(1.0 / (float)GLARE2_W, 1.0 / (float)GLARE2_H)), 1.0));
}

// The weighted sum, in linear light. Each level is twice as wide and 0.55^p as strong, and Spread moves p,
// so the falloff is heavy-tailed like a glare spread function rather than a disc of a fixed size.
float3 GlareAt(float2 uv)
{
    float p  = clamp(1.0 / max(GlareSpread, 0.05), 0.5, 2.0);
    float w1 = pow(0.55, p);
    float w2 = pow(0.55, 2.0 * p);
    float w3 = pow(0.55, 3.0 * p);
    float ws = 1.0 + w1 + w2 + w3;

    return (tex2Dlod(sGlare0, float4(uv, 0.0, 0.0)).rgb
          + tex2Dlod(sGlare1, float4(uv, 0.0, 0.0)).rgb * w1
          + tex2Dlod(sGlare2, float4(uv, 0.0, 0.0)).rgb * w2
          + tex2Dlod(sGlare3, float4(uv, 0.0, 0.0)).rgb * w3) / ws;
}

void CompositeInner(float4 vpos : SV_Position, float2 uv : TEXCOORD0, out float4 o : SV_Target0)
{
    float3 scene = SceneLinear(uv);

    // Intensity 0 with no spectrum debug view means the image chain skipped its passes, so those
    // buffers hold stale data. Return the scene - and write it, never return without a value.
    if (!BloomNeeded() && DebugView == 0)
    {
        // Glare does not need the bloom's chain, so it still applies here. The scene is linear and the
        // swapchain is not, which this path used to forget.
        if (VeilingGlare > 0.0)
            scene += GlareTint * (GlareAt(uv) * VeilWithGlass());

        o = float4(LinearToDisplay(scene), 1.0);
        return;
    }

    float2 gridUV = ScreenToGrid(uv);

    float3 bloom = BloomAt(gridUV);
    bloom *= BloomTint;

    float3 outc;

    // Mode 0 is the default and the physical one; an out-of-range value - a preset that stored the removed mode 3 -
    // lands here rather than on a lerp that no longer exists.
    if (BlendMode <= 0 || BlendMode > 2)
    {
        // Conserving scatter: the glow is the PSF spread of the *prefiltered* scene P (the threshold, shoulder and
        // boost are applied before the FFT), so the light this pixel put into the spread is P, not the raw scene.
        // Add the spread and take P back out - a flat field has h*P = P, so it is unchanged at any Threshold, and at
        // Threshold -1 (P == S) this is exactly (1-t)*S + t*(h*S), the physical mix. Subtracting `scene` instead is
        // the old lerp, which dims everything below the threshold by (1-t).
        float3 src = PrefilterLinear(scene, uv) * BloomTint;
        outc = scene + saturate(BloomIntensity) * (bloom - src);
    }
    else if (BlendMode == 1)
        outc = scene + bloom * BloomIntensity;
    else if (BlendMode == 2)
        // Clamped on both sides: this is a display formula, and in linear light a scene above 1.0 would make
        // (1 - scene) negative and *subtract* the glow from the brightest objects.
        outc = 1.0 - (1.0 - saturate(scene)) * (1.0 - saturate(bloom * BloomIntensity));

    if (DebugView == 1)
    {
        outc = bloom;
    }
    else if (DebugView == 2)
    {
        float2 s = GridToScreen(uv);
        outc = (s.x >= 0.0 && s.x <= 1.0 && s.y >= 0.0 && s.y <= 1.0)
             ? PrefilterLinear(SceneLinear(s), s)
             : float3(0.0, 0.0, 0.0);
    }
    else if (DebugView == 3)
    {
        // Pupil and kernel side by side. Each half is a square window in kernel space, so the
        // frame's aspect cannot stretch the pattern; both are normalized to their own peak. The kernel
        // half shows the baked PSF (including Beam Emphasis and Kernel Dehaze), matching what is convolved.
        float2 px     = uv * float2(BUFFER_WIDTH, BUFFER_HEIGHT);
        float  side   = min(BUFFER_WIDTH * 0.5, BUFFER_HEIGHT);
        bool   right  = uv.x >= 0.5;
        float2 center = float2(right ? BUFFER_WIDTH * 0.75 : BUFFER_WIDTH * 0.25, BUFFER_HEIGHT * 0.5);
        float2 k      = (px - center) / side + 0.5;
        float  inside = (k.x >= 0.0 && k.x <= 1.0 && k.y >= 0.0 && k.y <= 1.0) ? 1.0 : 0.0;

        float3 v = float3(0.0, 0.0, 0.0);

#if KERNEL_MODE == 1
        if (right)
        {
            float2 centerK = float2(0.5 + 0.5 * RCP_BAKE_SIZE, 0.5 + 0.5 * RCP_BAKE_SIZE);
            float3 ks = tex2Dlod(sApertureKernelPoint, float4(k + (centerK - 0.5), 0.0, 0.0)).rgb;
            float3 kc = tex2Dlod(sApertureKernelPoint, float4(centerK, 0.0, 0.0)).rgb;
            float  kp = max(max(kc.r, max(kc.g, kc.b)), 1e-12);
            v = DehazeKernel(saturate(ks / kp));
        }
        else
        {
            // The pupil is a scalar mask, not a per-channel bake: dispersion is a frequency-domain step in
            // BakePSFCS, so it cannot show up here as color. The view is the mask, faded where dirt blocks it.
            float4 pup = tex2Dlod(sPupil, float4(k, 0.0, 0.0));
            v = saturate(float3(pup.x, pup.x, pup.x) * pup.y);
        }
#else
        // A DDS kernel has no pupil: full PSF on the left, its core at 2x on the right.
        float2 kk = right ? (0.5 + (k - 0.5) * 0.5) : k;
        float  kp = max(tex2Dlod(sKernelEnergy, float4(0.5, 0.5, 0.0, 0.0)).a, 1e-12);
        v = saturate(max(SampleKernel(kk), 0.0) / kp);
#endif

        outc = pow(saturate(v), 1.0 / 2.2) * inside;
        if (abs(uv.x - 0.5) * BUFFER_WIDTH < 1.5)
            outc = float3(0.08, 0.08, 0.08);
    }
    else if (DebugView == 4)
    {
        // Normalized to its own DC, so black means "the spectrum is empty" rather than "the numbers
        // are small": an unnormalized view reads as a dead pipeline even when it is working.
        float  m  = length(tex2D(sImageA, uv).xy) + length(tex2D(sImageA, uv).zw)
                  + length(tex2D(sImageB, uv).xy);
        float4 a0 = tex2Dlod(sImageA, float4(0.001, 0.001, 0.0, 0.0));
        float4 b0 = tex2Dlod(sImageB, float4(0.001, 0.001, 0.0, 0.0));
        float  m0 = max(length(a0.xy) + length(a0.zw) + length(b0.xy), 1e-20);
        outc = saturate(log(1.0 + 200.0 * (m / m0)) / log(201.0)).xxx;
    }
#if KERNEL_MODE == 1
    else if (DebugView == 6)
    {
        float2 uv8 = frac(uv + 0.5);
        float4 s8  = tex2Dlod(sBakeSpec, float4(uv8, 0.0, 0.0));
        float  m8  = length(s8.xy) + length(s8.zw);
        outc = saturate(log(1.0 + 200.0 * m8) / log(201.0)).xxx;
    }
#endif
    else if (DebugView == 5)
    {

        float2 q5 = uv * 2.0;
        float2 l = frac(q5);

        if (q5.x < 1.0 && q5.y < 1.0)
        {
#if KERNEL_MODE == 1

            float2 centerK = float2(0.5 + 0.5 * RCP_BAKE_SIZE, 0.5 + 0.5 * RCP_BAKE_SIZE);
            float2 kuv5 = centerK + (l - 0.5) * 0.5;
            float3 ks5  = tex2Dlod(sApertureKernelPoint, float4(kuv5, 0.0, 0.0)).rgb;
            float3 kc5  = tex2Dlod(sApertureKernelPoint, float4(centerK, 0.0, 0.0)).rgb;
            float  kp5  = max(max(kc5.r, max(kc5.g, kc5.b)), 1e-12);
            float3 kv5  = DehazeKernel(saturate(ks5 / kp5));
            outc = pow(saturate(kv5), 1.0 / 2.2);
#else
            outc = pow(saturate(max(SampleKernel(l), 0.0)), 1.0 / 2.2);
#endif
        }
        else if (q5.x >= 1.0 && q5.y < 1.0)
            outc = max(BloomAt(l), 0.0);
        else if (q5.x < 1.0 && q5.y >= 1.0)
        {
            // The inverse pass has already overwritten TexImageA with the spatial (R, G, B) bloom; only
            // TexImageB still holds a frequency spectrum (blue), so reading A here mixed the scene into the tile.
            float4 b = tex2D(sImageB, l);
            float m = length(b.xy);
            outc = log(1.0 + 5.0 * m).xxx;
        }
        else
        {

            float pk5 = tex2Dlod(sKernelEnergy, float4(0.5, 0.5, 0.0, 0.0)).a;
            outc = saturate((log10(max(pk5, 1e-3)) + 3.0) / 9.0).xxx;
        }
    }

    // Veiling glare is light the lens scattered, not part of the glow, so it does not belong in the
    // Blend Mode choice - added in linear light, after the blend, and never over a debug view.
    if (VeilingGlare > 0.0 && DebugView == 0)
        outc += GlareTint * (GlareAt(uv) * VeilWithGlass());

    outc = max(outc, 0.0);
    outc = LinearToDisplay(outc);

    o = float4(outc, 1.0);
}

#if KERNEL_MODE == 1
    #define TECHNIQUE_NAME  HC_FFTBloom_Aperture
    #define TECHNIQUE_LABEL "HC FFT Bloom - Procedural Aperture"
    #define TECHNIQUE_TIP \
        "Bloom whose glow shape is baked from the aperture in HC Camera Link,\n" \
        "so blades, dust and cat-eye reach it. Cost does not grow with the glow size.\n" \
        "Threshold -1 makes everything glow.\n" \
        "Debug view 3 shows the pupil and glow shape."
#else
    #define TECHNIQUE_NAME  HC_FFTBloom
    #define TECHNIQUE_LABEL "HC FFT Convolution Bloom - Kernel Texture"
    #define TECHNIQUE_TIP \
        "Bloom whose glow shape comes from the kernel texture in Textures/Kernels.\n" \
        "Cost does not grow with the glow size. Threshold -1 makes everything glow.\n" \
        "Debug views 3 and 5 check kernel and padding.\n" \
        "For a procedural shape use HC FFT Bloom - Procedural Aperture."
#endif

/*==============================================================================
    Passes
==============================================================================*/


void CompositePS(float4 vpos : SV_Position, float2 uv : TEXCOORD0, out float4 o : SV_Target0)
{
    float4 c;
    CompositeInner(vpos, uv, c);
    // The third argument is the two-blooms warning: this effect is one of the two that can raise it.
    o = HCWarn(c, uv, HCBloomTwice(KERNEL_MODE));
}

technique TECHNIQUE_NAME <
    ui_label = TECHNIQUE_LABEL;
    ui_tooltip = TECHNIQUE_TIP;
>
{
#if KERNEL_MODE == 1
    pass BakeAperture { ComputeShader = BakeApertureCS<16, 16, 1>; DispatchSizeX = BAKE_SIZE / 16; DispatchSizeY = BAKE_SIZE / 16; DispatchSizeZ = 1; }
    pass DustSum      { ComputeShader = DustSumCS<DUST_SUM_THREADS, 1, 1>; DispatchSizeX = 1; DispatchSizeY = 1; DispatchSizeZ = 1; }
    pass BakeFFTX     { ComputeShader = BakeFFTXCS<BAKE_THREADS, 1, 1>; DispatchSizeX = 1;         DispatchSizeY = BAKE_SIZE; DispatchSizeZ = 1; }
    pass BakeFFTY     { ComputeShader = BakeFFTYCS<1, BAKE_THREADS, 1>; DispatchSizeX = BAKE_SIZE; DispatchSizeY = 1;         DispatchSizeZ = 1; }
    pass BakePSF      { ComputeShader = BakePSFCS<16, 16, 1>; DispatchSizeX = BAKE_SIZE / 16; DispatchSizeY = BAKE_SIZE / 16; DispatchSizeZ = 1; }
    pass WingSum      { ComputeShader = WingSumCS<DUST_SUM_THREADS, 1, 1>; DispatchSizeX = 1; DispatchSizeY = 1; DispatchSizeZ = 1; }
    pass BakeWing     { ComputeShader = BakeWingCS<16, 16, 1>; DispatchSizeX = BAKE_SIZE / 16; DispatchSizeY = BAKE_SIZE / 16; DispatchSizeZ = 1; }
    pass BakeCommit   { ComputeShader = BakeCommitCS<1, 1, 1>; DispatchSizeX = 1; DispatchSizeY = 1; DispatchSizeZ = 1; }
#endif


    pass KernelFFTX  { ComputeShader = KernelFFTXCS<FFT_THREADS, 1, 1>; DispatchSizeX = 1;         DispatchSizeY = FFT_SIZE; DispatchSizeZ = 1; }
    pass KernelFFTY  { ComputeShader = KernelFFTYCS<1, FFT_THREADS, 1>; DispatchSizeX = FFT_SIZE;   DispatchSizeY = 1;        DispatchSizeZ = 1; }
    pass KernelCommit { ComputeShader = KernelCommitCS<1, 1, 1>; DispatchSizeX = 1; DispatchSizeY = 1; DispatchSizeZ = 1; }

    pass ImageFFTX   { ComputeShader = ImageFFTXCS<FFT_THREADS, 1, 1>;  DispatchSizeX = 1;         DispatchSizeY = FFT_SIZE; DispatchSizeZ = 1; }
    pass ImageFFTY   { ComputeShader = ImageFFTYCS<1, FFT_THREADS, 1>;  DispatchSizeX = FFT_SIZE;   DispatchSizeY = 1;        DispatchSizeZ = 1; }

    pass IFFTX       { ComputeShader = IFFTXCS<FFT_THREADS, 1, 1>;      DispatchSizeX = 1;         DispatchSizeY = FFT_SIZE; DispatchSizeZ = 1; }
    pass IFFTY       { ComputeShader = IFFTYCS<1, FFT_THREADS, 1>;      DispatchSizeX = FFT_SIZE;   DispatchSizeY = 1;        DispatchSizeZ = 1; }

    pass Glare0      { ComputeShader = GlareLevel0CS<8, 8, 1>; DispatchSizeX = (GLARE0_W + 7) / 8; DispatchSizeY = (GLARE0_H + 7) / 8; DispatchSizeZ = 1; }
    pass Glare1      { ComputeShader = GlareLevel1CS<8, 8, 1>; DispatchSizeX = (GLARE1_W + 7) / 8; DispatchSizeY = (GLARE1_H + 7) / 8; DispatchSizeZ = 1; }
    pass Glare2      { ComputeShader = GlareLevel2CS<8, 8, 1>; DispatchSizeX = (GLARE2_W + 7) / 8; DispatchSizeY = (GLARE2_H + 7) / 8; DispatchSizeZ = 1; }
    pass Glare3      { ComputeShader = GlareLevel3CS<8, 8, 1>; DispatchSizeX = (GLARE3_W + 7) / 8; DispatchSizeY = (GLARE3_H + 7) / 8; DispatchSizeZ = 1; }

    pass Composite   { VertexShader = PostProcessVS; PixelShader = CompositePS; }
}
