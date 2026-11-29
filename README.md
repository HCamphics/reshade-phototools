# ReShade phototools

Shaders for in-game photography that are mostly physically based. Artistic control is also important to me as much as realism is, but you can ignore artistic options have a (hopefully) entirely physically based camera effect emulation suite. 

planned/future ideas of mine:  HDR pipeline (not sure if this will even work due to hdr kinda having weird stuff when it comes to image effects and has to wait for me to get an hdr monitor). Volumetric fog shader, i think this is a big one which will take alot of work to do, but i have ideas on implementation. Possible film/digital camera color and grain emulation, not sure if ill do this since there's existing shaders that do this pretty well, probably only if i want to model specific hardware outside the bounds of those. Possible image mastering/grading shader, not exactly fitting with the camera emulation theme, but its the next logical step.

<!-- TODO: screenshots -->

## Effects

| shader | what it is | needs |
|---|---|---|
| `HC_CameraLink.fx` | the camera and the lens for the other effects | compute shaders |
| `HC_FFTBloom_Aperture.fx` | Physically based FFT bloom  | compute shaders |
| `HC_FFTBloom.fx` | the same bloom with its PSF read from a DDS kernel | compute shaders, `Textures/Kernels` |
| `HC_DoF.fx` | scatter-as-gather physically based depth of field | compute shaders, game depth buffer |
| `HC_LensVignette.fx` | physically accurate vignette | compute shaders |
| `HC_ChromaticAberration.fx` | physically accurate chromatic aberration | compute shaders, game depth buffer for the LoCA modes |
| `HC_LensFlare.fx` | physically accurate lens flare | compute shaders|
| `HC_DigitalSensor.fx` | a digital sensor emulation, CFA and noise plus the body's gamut matrix and tone | compute shaders |
| `HC_Halation.fx` | light reflecting off the backing | compute shaders |

Everything is driven by `HC_CameraLink.fx`

## HC Camera Link — read this first

**`HC_CameraLink.fx` is not optional.** It is the only shader that holds the camera and lens information. The other effects no
longer have those controls.

- **Put `HC Camera Link` above the other HC effects.**
- **`Sensor Gate` sets the sensor the lens is computed on** - full frame, Super 35, APS-C, Micro Four Thirds,
  Medium Format or Super 16. The circles of confusion, the natural falloff and the chromatic aberration's
  corner all follow it, so a smaller gate crops the field, blurs more at the same focus distance and loses its
  corners sooner. Full frame is the default and is exactly what the pack used to hardcode.


## Requirements

- ReShade 6.8 or newer.
- Any API with compute shader support: D3D11, D3D12, Vulkan, OpenGL 4.3+.

## Install

1. Merge `reshade-shaders/` into `<game>/reshade-shaders/`.


## License

[CC BY-NC 4.0](https://creativecommons.org/licenses/by-nc/4.0/) - free to use, modify and share
for non-commercial purposes, with credit and a link back. See `LICENSE`. Developed with AI
assistance. Human-authored contributions: the design, control set, kernel set, tuning, testing,
and all modifications to generated code.

## Credits

Every reference this project used is listed in [CREDITS.md](CREDITS.md).
