# HCamphics Photo Tools

The shader pack plus its helper add-on. The pack grades a game frame as if it had been
photographed: a lens images a scene onto a gate, a body records it, and a lab prints it. The
add-on exists because a shader cannot read or write another shader's controls.

## Capture

**Setup**:
A named combination of a **body**, a **lens** and a **gate** that the panel applies as one unit.
_Avoid_: rig, profile, configuration, camera preset

**Body**:
The digital camera body recording the frame: its **shader preset**, ISO, read noise, full well and gamut.
_Avoid_: camera, sensor body, imaging device

**Gate**:
The imaging rectangle the lens projects onto, stated in millimetres as width by height.
_Avoid_: sensor, sensor size, format, crop

**Lens**:
The glass in front of the gate: focal length, aperture number, iris shape, cat's eye and distortion.
_Avoid_: glass, optic, objective

**Iris**:
The aperture's physical opening, described by blade count, blade curvature and shape.
_Avoid_: aperture (reserved for the f-number), stop

**Aperture**:
The f-number the lens is stopped to. Not the opening itself, which is the **iris**.
_Avoid_: f-stop value, opening

## Light

**Pupil field**:
The texture the pack bakes and every optics effect samples: red is the pupil's radial distance, green is the **dirt** transmission.
_Avoid_: dirt map, aperture texture, mask

**Dirt**:
What is on the front element, taken from the **pupil field**'s green channel.
_Avoid_: smudge, grime (both name one layer of it)

**Kernel**:
The point spread function the bloom convolves the frame with, shipped as a `Textures/Kernels/*.dds` file.
_Avoid_: PSF texture, aperture shape

**PSF**:
The point spread function itself: how one point of light is spread by a given **lens** and **iris**.
_Avoid_: kernel (reserved for the shipped file), blur

## Output

**Mastering**:
The final grade: a **look** table, pre-balancing and the wet/dry amount.
_Avoid_: grading, colour grade, finishing

**Look**:
A saved value for every labelled control of the pack, stored in ReShade's preset syntax.
_Avoid_: preset (see below), grade, style

**Lens preset**:
A saved value for the **lens** and **dirt** controls only, stored in the add-on's own file beside the add-on.
_Avoid_: lens profile, lens file

**Preset**:
ReShade's own `.ini` file listing techniques and uniform values. Never a **look** and never a **lens preset**.
_Avoid_: profile, config

**Shader preset**:
A named entry inside a shader's own combo, such as the body list or the gate list.
_Avoid_: preset, camera preset

## Integration

**Link**:
`HC_CameraLink`, the one effect that publishes the camera and lens state every other effect reads.
_Avoid_: camera link effect, master effect

**Technique stack**:
The ordered list of enabled techniques ReShade executes for the frame.
_Avoid_: chain, pipeline, effect list

**Standalone**:
An effect that works correctly with the add-on absent.
_Avoid_: fallback mode, vanilla mode

**Heartbeat**:
A hidden boolean the add-on writes every frame so an effect can tell whether it is present.
_Avoid_: handshake, ping, add-on flag
