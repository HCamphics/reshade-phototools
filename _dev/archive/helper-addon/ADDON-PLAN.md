# The phototools add-on - scope, features, and what is deliberately not in it

A companion Windows DLL for the pack, built against **ReShade 6.8.0 (API 20)**, confined to `effect_runtime`
and the overlay. The blueprint is `_dev/addon guide.txt`; this file turns it into a build order and records the
decisions the blueprint left open.

Output: `HCPhototoolsHelper.addon64`, dropped beside the game executable.

## The one architectural rule

**Nothing in v1 touches a command list, a swapchain or a GPU resource.** Every feature goes through
`reshade::api::effect_runtime`, which is API-agnostic - the same code works on D3D11, D3D12, Vulkan and OpenGL
because ReShade is the thing talking to the driver. The moment an add-on starts rewriting swapchains or hooking
command lists it inherits every problem those layers have, and none of the pack's needs require it.

Two corollaries the blueprint is explicit about, and this plan keeps:

- **Never `set_preprocessor_definition` at runtime.** It recompiles every loaded effect. Uniform writes are
  free; a preprocessor change is a stutter the user sees.
- **Re-bind every handle on reload.** `reshade_reloaded_effects` fires on F5 and after any shader edit; stale
  `effect_uniform_variable` handles are dangling opaque handles, and using one is undefined, not an error code.

## What the add-on is for

ReShade FX has three limitations the pack keeps running into, in order of how much they cost the user:

1. **A combo list is compile-time.** `LensPreset` in `HC_CameraLink.fx` is a fixed table of eight lenses inside
   the `.fx`. A user's own lens cannot be added without editing shader source, and doing it through a global
   ReShade `.ini` preset drags in every other effect's settings.
2. **Ordering is invisible until it is wrong.** `HC_CameraLink.fx` must be first and enabled; if it is not, the
   stack renders with fallback defaults and nothing says why.
3. **The kernel list is compile-time too.** `HC_FFTBloom.fx` reads `Textures/Kernels/*.dds` through a combo.

## Features, in build order

### v1.0 - Stack Check (this drop)

The cheapest feature with the largest payoff, and the one that needs no user data model.

| | |
|---|---|
| does | Lists every loaded `HC_*` technique in execution order and flags the three failures that break the stack silently: `HC Camera Link` missing, disabled, or not first. One button applies the pack's own recommended order. |
| API | `enumerate_techniques`, `get_technique_name`, `get_technique_state`, `set_technique_state`, `reorder_techniques` |
| guardrail | Never reorders on its own - a user may have a reason. It reports, and offers. Re-validated on every `reshade_reloaded_effects`. |
| failure it prevents | A user installs the pack, enables techniques in the wrong order, gets flat colours out of `HC_Mastering` and no lens control, and posts a bug report. |

### v1.1 - Lens Presets (this drop)

The pack's `Planned` item, and the reason the add-on exists.

| | |
|---|---|
| does | Reads `LensPresets/*.ini` from beside the add-on, lists them in the panel, applies one to `HC_CameraLink.fx`, and writes the current settings out as a new file. |
| API | `find_uniform_variable`, `get_uniform_value_*`, `set_uniform_value_*`, `get_uniform_variable_type` |
| file format | One `[HC_CameraLink.fx]` section of `Uniform=value` lines - the same shape as a ReShade preset, so a user can hand-edit it and can lift values straight out of one. Parsed by `lens_file.h`, no dependency. |
| guardrail | Applying a preset writes only the controls the file names. A missing key means "leave it alone", not "reset to zero". |
| why not annotations | The blueprint suggests scanning for `source = "hc_..."` annotations. That is the right long-term design, but every shader would need a second annotation vocabulary first. Until then the control list is one table in `hc_controls.h`, which has a property annotations do not: `run_tests.py` can check every name in it against the shipped shaders, so a rename cannot rot the add-on silently. |

### v1.2 - Status readout (this drop, small)

| | |
|---|---|
| does | One line: what gate and focal length the link holds, and whether the downstream shaders are obeying the preset (`Follow Lens Preset` in `HC_ChromaticAberration`, `Coating Era` in `HC_LensCoating`). |
| API | `get_uniform_value_bool` / `get_uniform_value_int` on the uniforms that produce that state. |
| guardrail | Read-only. Nothing here writes. |

### v1.3 - Kernel switching (next, not this drop)

| | |
|---|---|
| does | Lists `Textures/Kernels/*.dds` and lets the user pick one at runtime instead of editing the combo. |
| API | `find_texture_variable`, `update_texture` for uncompressed 8-bit or float buffers |
| why deferred | It needs a DDS decoder (ReShade has none) and the `update_texture_bindings` path does a CPU/GPU sync. Both are fine, neither is needed to make the panel useful, and doing it second means the first two features are in users' hands sooner. |

### Explicitly out of scope

| not doing | why |
|---|---|
| mid-frame injection (REST Enhanced's job) | Walking and marking game shaders per API is a project, not a feature. The panel points users at ReshadeEffectShaderToggler instead. |
| swapchain upgrades / HDR rewrite | Requires per-game shader replacement (RenoDX and Luma territory) and breaks SDR presets and the overlay's own colour. v2 may *report* colour space; it will not change it. |
| reading the game's depth buffer | ReShade's own `07-generic_depth` add-on already does this on every API. |
| moving the camera | The pack grades what the game renders. A camera mover is a different product with anti-cheat consequences. |

## Build

| | |
|---|---|
| SDK | ReShade `v6.8.0` headers, fetched pinned by `addon/build.sh` into `addon/deps/` (git-ignored). Not vendored: a pinned fetch cannot drift from the runtime, a stale copy in the repo can. |
| compiler | MSVC 2022 x64 or clang on Windows; `x86_64-w64-mingw32-g++` cross-compiles on Linux, which is how it is checked here. |
| output | `HCPhototoolsHelper.dll`, renamed `.addon64` on install - ReShade only loads `.addon*`, and the name has to carry the bitness. |
| ImGui | headers only. ReShade supplies the implementation through its function table, so no ImGui source is compiled in or linked. |
| verify | `addon/build.sh` must exit 0 with no warnings under `-Wall -Wextra`. The load check belongs to the user: the add-on must appear in ReShade's **Add-ons** tab. |

## Requirements for the README

- ReShade **6.8.0 or newer, full add-on support, unsigned build** (the standard full build).
- **Single-player only.** An add-on is an injected DLL; anti-cheat software is right to object.
- Vulkan users: the add-on goes next to whichever executable ReShade was installed against - for Unreal titles
  that is `<Game>/Binaries/Win64/`, not the launcher folder.

## Risks, and the answer to each

| risk | answer |
|---|---|
| ImGui ABI drift between the add-on and the host | Headers come from the same pinned tag as the SDK, and `build.sh` fetches both. This is the failure that made IgcsConnector slow down under 6.4+. |
| A shader uniform gets renamed and the add-on writes nothing | `run_tests.py` gains a section that reads `hc_controls.h` and checks each pair against the `.fx` sources. A rename breaks the harness, not the user. |
| The panel reorders techniques a user arranged deliberately | It never acts on its own; the button is explicit and the check only warns. |
| Two add-ons fighting over uniforms | ReShade fires `reshade_set_uniform_value` between add-ons, so a conflict is visible rather than merged. Nothing in this add-on sets uniforms that another add-on owns. |


## What the first build actually taught us

Three things that only show up when you try, recorded so the next person does not rediscover them:

**`x86_64-w64-mingw32-g++` cannot compile ReShade's headers.** Two templates in `reshade_api_device.hpp`
call `__uuidof(T)` with a *type parameter*. MSVC accepts that; GCC's mingw `__uuidof` expands to
`__mingw_uuidof<__typeof(T)>()`, and `__typeof` of a type name is not an expression. The add-on never calls
`get_private_data` / `set_private_data`, so the code is fine - the header is simply not g++-clean.
`-fms-extensions` and `-fno-ms-extensions` both fail. The build therefore cross-checks with
**clang `--target=x86_64-w64-mingw32`**, which implements the MS extension properly, and `build.sh` says so.
Two one-line shims make that path work, both in `deps/` and neither in the shipped source:

- `deps/shim/Windows.h` - ReShade includes `<Windows.h>`, mingw's tree has `windows.h`, and Linux filesystems
  are case-sensitive.
- the same file `#undef`s and neutralises `__uuidof` **for mingw g++ only** (`!defined(__clang__)`), so a g++
  syntax check can still be attempted; it is documented as a cross-check aid, not as a supported toolchain.

**The export table needed trimming.** mingw exports every symbol by default, which put `_Unwind_*` from
libgcc into a DLL that gets injected into a game. `-Wl,--exclude-libs,ALL` leaves `NAME` and `DESCRIPTION`
plus two guard variables from ReShade's own function-local statics. Those two are harmless; ReShade looks up
`NAME`, `DESCRIPTION`, `AddonInit` and `AddonUninit` by name and ignores everything else.
`-Wl,--exclude-all-symbols` was tried and breaks the export directory with this `ld` - do not use it.

**`-static` is not optional for a cross build.** Without it the DLL wants `libstdc++-6.dll` and
`libgcc_s_seh-1.dll` beside it, and a missing one makes ReShade drop the add-on with a loader error the user
reads as "the add-on does not work".

## What was verified, and what was not

| | |
|---|---|
| verified | compiles clean with `-Wall -Wextra` (zero warnings from add-on sources), links to a PE32+ x86-64 DLL, exports `NAME` and `DESCRIPTION` by name, 18 lens controls and every recommended technique name match the shipped shaders (harness §16) |
| verified in a real runtime | `_dev/tools/addon_check.py` loads the module into the bench's Sponza scene under Wine (ReShade 6.9.0.2243) and reads `ReShade.log`: enumerated, `Registered add-on "HC Phototools Helper" … ReShade API version 20`, no `ERROR` line, effect runtime came up. So the API-20 build is accepted by 6.9 and lands beside the perf add-on without displacing it |
| not verified | whether the panel draws and how it reads: a log cannot see a window. Until a capture exists, every layout claim in this panel is a claim about source |
| first thing to check in game | enable one HC technique, open the Add-ons tab, and confirm the panel says "The link is first and enabled." If the panel is empty, the add-on loaded but no `HC_*` technique is enabled - which is itself the answer |


## Built since: looks

The panel now has a **Look** section beside the lens presets, and it is the piece the mockup was really about: a
file that covers *every* control of the pack, not just the lens.

- The controls are **discovered**, not listed: for each technique in `kRecommendedOrder` the add-on derives the
effect file name (`name + ".fx"`), enumerates its uniforms, and keeps the ones that carry a `ui_label`. A uniform
without a label is a number the runtime supplies - the frame counter is a uniform too.
- The file is a **ReShade preset**, not a new format: `name=` at the top, then a section per effect, one line per
uniform. It can be pasted into ReShade's own preset box, and ReShade's presets can be pasted into it.
- Values are captured as the shaders hold them, so what a lens preset or the camera link wrote is captured as the
number it became. On apply, keys this build has never heard of are skipped and counted, so a look written for a
newer pack still applies everything else and says what it could not.
- `run_tests.py` section 16 now checks the derivation: every technique name in the recommended order has to name
a shipped `.fx`, or a look would save nothing and nobody would know why.

## Built since: lens dirt, a real menu, and the FOV link

**Lens dirt.** A `Lens Dirt` section with the ten dirt controls as live widgets (range, label and tooltip read from
the shader's own annotations, so a retuned slider cannot be drawn with a stale range) and a preview of the map the
shaders actually sample. The preview is `get_texture_binding` on `HC_PupilField` handed to `ImGui::ImageWithBg` -
no readback, no second implementation of the generator, no shader change - cropped to the iris with `ApertureSize`
and tinted per channel (R is the pupil's radial distance, G the dirt transmission). `New seed` rolls
`LensDirtSeed`; two lines warn when the section cannot show anything (strength 0, every layer 0). Every control
re-bakes through `FieldSignature()`, which already hashes strength, gain, tiling and the layer signature, so the
preview updates with no invalidation on this side.

**Three surfaces.** The panel body is drawn three times from one function: ReShade's add-on settings page
(collapsing headers - it is a narrow column), the add-on's own `HC Phototools` window (the sections as tabs), and
one read-only line in ReShade's `OSD` (focal length, f-stop, ISO, exposure compensation - three effects own those
numbers and no single panel shows them together).

**Save preset.** Since ReShade 5.8 a uniform written by an add-on does not mark the preset dirty, so anything this
panel changes lives only in memory until the preset is saved. The footer has one button that calls
`save_current_preset()`; it is deliberately not automatic, because silently rewriting a user's preset file on
every slider drag would be worse than forgetting.

**FOV link.** `Follow the game's FOV` ties `FocalLength` to `IGCS_cameraFoV` from IGCS Connector 2.4+. The
conversion is a ratio - `focal * tan(fov / 2)` is constant for a fixed gate - so it needs neither the gate in
millimetres (which is in a texture an add-on cannot read) nor a decision about whether IGCS reports the vertical or
the horizontal field. The pair captured when the switch is turned on is the calibration.

## Backlog, researched

Ranked by value per hour, with the reason each is not done. API facts are from `reshade_api.hpp` (v6.8.0 / API 20)
and the ReShade add-on documentation, not from memory.

1. **`.cube` LUT for `HC_Mastering`.** `update_texture` uploads a 2D strip (64^3 as 8x8 tiles of 64x64 lives in a
   512x512 texture) but the byte count is the *format's* bytes per texel, so the shader's declared format and the
   buffer have to agree - `RGBA16F` means 8 bytes per texel. Needs a tetrahedral sampler and an "add-on LUT active"
   switch in the shader, which is where the work is, not in the C++.
2. **Auto-disable inactive effects.** Set a technique off when its controls make it a no-op (a pack with half its
   effects at zero wastes the draw). The research puts the recovery at up to ~40% of frame time on such a preset.
   Two reasons it is a toggle and not a default: it overrides what the preset says, and the predicate has to be a
   pure function of the *preset's* values rather than of the enabled state, or two techniques that enable each
   other oscillate.
3. **Kernel switching for `HC_FFTBloom`.** `update_texture` accepts uncompressed 8-bit or float buffers, so a user
   `.dds` needs a decoder; `update_texture_bindings` takes an SRV (never an RTV) and does a CPU/GPU sync, so it
   belongs on selection, not per frame. The pack ships eight kernels already, so the win is user kernels only.
4. **Gate and FOV preview drawn with `ImDrawList`.** A rectangle for the sensor gate and the field it covers, no
   texture involved. Needs a six-row gate table in `hc_controls.h` that harness section 16 can check against
   `HC_GATES`, which is the same pattern as the control table.
5. **Preset orphan report.** Read the active preset `.ini`, diff its keys against the uniforms this build knows and
   list what nothing reads. The pack has moved controls twice (thirteen lens sliders into the link, `Shadow Deband`
   removed); stale keys are invisible today and this is the only place they could be seen.

Explicitly not doing: `set_preprocessor_definition` for an `ADDON=1` macro (it recompiles every effect, and the pack
deliberately has no add-on-only code path), reading effect textures back to the CPU (not in `effect_runtime`, so it
means a staging resource and a command list), and anything that touches a swapchain.
