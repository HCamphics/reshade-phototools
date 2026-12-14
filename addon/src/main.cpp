/*==============================================================================

    HC Phototools Helper - a ReShade 6.8+ add-on for the HCamphicsPhotoTools pack.

    Two jobs, both of which ReShade FX cannot do for itself:

      Lens presets. The link's lens table is compiled into the shader, so a user's own lens has no way in.
      This reads .ini files from LensPresets/ beside the add-on and writes the values into the uniforms
      HC_CameraLink already exposes.

      Stack check. The link has to be first and enabled or the whole suite silently renders with fallbacks.
      This says so, and offers the pack's own recommended order.

    Everything here goes through reshade::api::effect_runtime. No command lists, no swapchains, no GPU
    resources: those are the layers where an add-on starts fighting the driver for a living.

    ReShade 6.8.0 / API 20. Single-player titles only - this is an injected DLL.

==============================================================================*/

#include <imgui.h>
#include <reshade.hpp>

#include <algorithm>
#include <cctype>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <string>
#include <vector>

#include "hc_controls.h"
#include "lens_file.h"
#include "shader_source.h"

namespace {

using namespace reshade::api;

struct resolved_control
{
    const hc::control      *spec = nullptr;
    effect_uniform_variable var {};
};

struct technique_row
{
    effect_technique handle {};
    std::string      name;
    bool             enabled = false;
};

// One labelled control of the pack, discovered at load time rather than listed by hand: the annotation
// vocabulary is already there (`ui_label`), and a uniform without one is a number the runtime supplies - the
// frame counter is a uniform too, and a look that saved it would be saving nonsense.
struct look_control
{
    std::string             effect;   // HC_DoF.fx
    std::string             name;     // MaxBlurFar
    effect_uniform_variable var {};
    uint32_t                count = 1;   // components: 1 for a scalar, 3 for a colour
    bool                    is_float = true;
};

bool is_float_format(format base)
{
    return base == format::r32_float || base == format::r32g32_float
        || base == format::r32g32b32_float || base == format::r32g32b32a32_float
        || base == format::r16_float || base == format::r16g16_float;
}

struct state
{
    HMODULE         module = nullptr;
    effect_runtime *runtime = nullptr;

    std::vector<resolved_control> lens;       // rebuilt on every reload
    std::vector<resolved_control> status;
    std::vector<technique_row>    techniques; // HC_* only, in execution order
    std::vector<std::string>      lens_files; // file names, not paths

    std::vector<look_control>     look_controls;   // every labelled uniform of the pack
    std::vector<std::string>      look_files;      // Looks/*.ini, file names only
    int                           selected_look = -1;
    char                          look_name[64] = "My look";

    std::vector<resolved_control> dirt;            // the Lens Dirt section, resolved from kDirtControls
    effect_texture_variable       dirt_field {};   // HC_PupilField: previewed, never re-implemented
    int                           preview_mode = 0;   // 0 iris, 1 the bloom's kernel
    std::vector<hc::body_gate>    body_gates;        // HC_CAM_GATE, one row per body
    std::vector<int>              body_lenses;       // HC_BODY_LENS, body row -> lens row
    std::vector<hc::lens_profile> lens_profiles;     // HC_PROFILE_A, one row per lens: focal and f-number

    // The OSD line's numbers, resolved like every other handle so a reload cannot leave one dangling.
    effect_uniform_variable osd_focal {}, osd_fstop {}, osd_iso {}, osd_comp {};
    bool                    osd = true;

    // The FOV link. IGCS Connector 2.4+ publishes the game camera as named uniforms; when one is present the
    // panel can keep the lens focal length tied to the game's field of view, and `fov_ref` is the pair captured
    // when the user switched it on - see update_fov_link for why the ratio is the whole trick.
    effect_uniform_variable igcs_fov {};
    bool                    fov_follow = false;
    float                   fov_ref_degrees = 0.0f;
    float                   fov_ref_focal   = 0.0f;

    int         selected_lens = -1;
    char        save_name[64] = "My lens";
    std::string message;
    bool        dirty = true;

    // The mockup's own selections. They are indexes into the pack's combo uniforms, so the panel shows what the
    // shaders hold rather than a second copy that can drift: `setup` is the only one that is purely the add-on's.

    // The Optics section reads three more uniforms; every one falls back when the effect is not installed.
    effect_uniform_variable focus_distance {};
    effect_uniform_variable lens_amount {};      // HC_LensDistortion Amount
    effect_uniform_variable lens_k1 {}, lens_k2 {};
    effect_uniform_variable ca_amount {};        // HC_ChromaticAberration Amount
    effect_uniform_variable read_noise {}, full_well {};

};

state g;

// Resolve an indirection to the row the shader actually renders with: HC_DigitalSensor's body choice, the link's
// CameraModel, and HC_BODY_LENS/HC_LENS_ROW_FROM_ITEM. Declared here because the lens capture, the optics read-out
// and the panel sections all need them, and they are defined with the sections.
int resolved_body_row(effect_runtime *runtime);
int resolved_lens_row(effect_runtime *runtime);

std::filesystem::path addon_directory()
{
    if (g.module == nullptr)
        return std::filesystem::current_path();

    wchar_t buffer[MAX_PATH * 2] = {};
    const DWORD length = GetModuleFileNameW(g.module, buffer, static_cast<DWORD>(std::size(buffer)));
    if (length == 0)
        return std::filesystem::current_path();

    return std::filesystem::path(std::wstring(buffer, length)).parent_path();
}

std::filesystem::path lens_directory()
{
    return addon_directory() / "LensPresets";
}

// A look is a preset for the whole pack, so it lives in its own folder rather than among the lenses: one file
// next to the add-on that a user can copy to another machine without also copying a lens.
std::filesystem::path look_directory()
{
    return addon_directory() / "Looks";
}

bool has_prefix(const std::string &text, const char *prefix)
{
    const std::size_t length = std::strlen(prefix);
    return text.size() >= length && text.compare(0, length, prefix) == 0;
}

void set_message(const std::string &text)
{
    g.message = text;
}

// A lens name becomes a file name, and the user types it. Anything that is not a plain word character becomes
// an underscore: that stops "..\..\" from writing outside LensPresets, and stops a name that Windows cannot
// represent from producing a file nobody can open. An empty name falls back to something findable.
std::string sanitise_name(const char *typed)
{
    std::string out;

    for (const char *c = typed; c != nullptr && *c != '\0' && out.size() < 48; ++c)
    {
        const unsigned char u = static_cast<unsigned char>(*c);
        const bool plain = (u >= 'a' && u <= 'z') || (u >= 'A' && u <= 'Z') || (u >= '0' && u <= '9')
                           || u == ' ' || u == '-' || u == '_';
        out.push_back(plain ? static_cast<char>(u) : '_');
    }

    while (!out.empty() && (out.front() == ' ' || out.front() == '.'))
        out.erase(out.begin());
    while (!out.empty() && out.back() == ' ')
        out.pop_back();

    return out.empty() ? std::string("My lens") : out;
}

// A technique identifier is not a label. `HC_CameraLink` reads as code; the pack's own list calls it
// "Camera Link", and UI-STYLE.md asks for Title Case noun phrases. Underscores become spaces and the camel
// humps become word breaks - including the acronym-to-word one, so `HC_FFTBloom` is "FFT Bloom" while `HC_DoF`
// stays "DoF" instead of becoming "Do F".
std::string technique_label(const std::string &name)
{
    std::string text = has_prefix(name, "HC_") ? name.substr(3) : name;
    std::string label;

    for (std::size_t i = 0; i < text.size(); ++i)
    {
        const char current = text[i];
        if (current == '_')
        {
            label.push_back(' ');
            continue;
        }

        const bool upper           = current >= 'A' && current <= 'Z';
        const bool next_lower      = i + 1 < text.size() && text[i + 1] >= 'a' && text[i + 1] <= 'z';
        const bool prev_lower      = !label.empty() && label.back() >= 'a' && label.back() <= 'z';
        const bool prev_upper      = !label.empty() && label.back() >= 'A' && label.back() <= 'Z';
        const bool word_start      = upper && next_lower && (prev_lower || prev_upper);

        if (word_start && !label.empty())
            label.push_back(' ');

        label.push_back(current);
    }

    return label;
}

// A lens file is a manual configuration by definition, so the link has to be on Manual or its built-in table
// overrides every value the file just set. This is the difference between "apply did nothing" and "apply worked",
// and it is why LensPreset is both captured and applied as 0 rather than as whatever the slider happened to be.
effect_uniform_variable manual_switch()
{
    for (const resolved_control &control : g.lens)
        if (std::strcmp(control.spec->uniform, "LensPreset") == 0)
            return control.var;

    return {};
}

// ---------------------------------------------------------------------------------------- enumeration
//
// Diagnosis only: appends a line to hc-trace.txt, which is how the three crashes this add-on had were located.
void trace(const char *what);
//
// Every enumeration here goes through the explicit callback-pointer overload with a *plain static function*, never
// ReShade's lambda convenience template. Measured on this runtime (ReShade 6.8.0.2, API 20, x86_64, add-on built with
// clang-mingw): the template overload crashes the process inside its trampoline on the first call, while the same
// virtual call through a static function pointer runs cleanly. The template is only a wrapper around the pointer, so
// the wrapper is what breaks, and nothing here needs it.
//
// Handles themselves come from these scans, not from find_uniform_variable / find_texture_variable: the named lookups
// are what crashed the game once every effect was loaded and settled, and the enumerations answer the same question
// without naming anything.

std::vector<technique_row> *s_technique_sink = nullptr;   // points at g.techniques for the duration of a scan
std::vector<effect_technique> *s_order_sink  = nullptr;
effect_uniform_variable s_igcs_found {};

void scan_techniques_cb(effect_runtime *runtime, effect_technique technique, void *)
{
    char name[256] = {};
    std::size_t size = sizeof(name);
    runtime->get_technique_name(technique, name, &size);
    name[sizeof(name) - 1] = '\0';

    // Not `size - 1`: ReShade reports the length without the terminator, so subtracting one here shortened every
    // technique name by its last letter and made the link read as missing.
    std::string text(name);
    if (!has_prefix(text, "HC_") || s_technique_sink == nullptr)
        return;


    s_technique_sink->push_back({ technique, std::move(text), runtime->get_technique_state(technique) });
}

void collect_techniques_cb(effect_runtime *, effect_technique technique, void *)
{
    if (s_order_sink != nullptr)
        s_order_sink->push_back(technique);
}

std::size_t s_technique_probe = 0;

// How many techniques the runtime reported last frame, and for how many frames that number has held still. A reload
// that is still building effects changes the count on its way up; one that has finished does not.
std::size_t s_effects_seen   = 0;
std::size_t s_effects_stable = 0;
constexpr std::size_t kSettleFrames = 20;

void count_techniques_cb(effect_runtime *, effect_technique, void *)
{
    ++s_technique_probe;
}

// Whether anything has compiled yet, and how much. Asked through the null scan, which visits what is there instead of
// naming what may not be: every named lookup - find_uniform_variable included - reads an effect that does not exist
// yet as a null module and takes the game down with it. This is the question worth asking before any of them.
std::size_t count_effects(effect_runtime *runtime)
{
    s_technique_probe = 0;
    runtime->enumerate_techniques(nullptr, &count_techniques_cb, nullptr);
    return s_technique_probe;
}

bool any_effect_loaded(effect_runtime *runtime)
{
    return count_effects(runtime) != 0;
}

void scan_igcs_cb(effect_runtime *runtime, effect_uniform_variable var, void *)
{
    char name[128] = {};
    runtime->get_uniform_variable_name(var, name);
    if (std::strcmp(name, "IGCS_cameraFoV") == 0)
        s_igcs_found = var;
}

// Effects are identified by file name, but a pack can sit in a subfolder of the search path and Windows writes
// either separator, so both sides are reduced to a lower-case file name before they are compared.
std::string lower_file_name(const char *path)
{
    std::string text = path != nullptr ? path : "";

    const std::size_t cut = text.find_last_of("\\/");
    if (cut != std::string::npos)
        text.erase(0, cut + 1);

    for (char &letter : text)
        letter = static_cast<char>(std::tolower(static_cast<unsigned char>(letter)));

    return text;
}

// A pack that grows an effect grows this test with the same edit. Matching on the file name rather than on a full
// path is what lets one build run from a wrapper launcher that copies the shaders somewhere else.
bool is_pack_effect(const char *effect_name)
{
    const std::string name = lower_file_name(effect_name);
    if (name.empty())
        return false;

    for (std::size_t i = 0; i < hc::kRecommendedCount; ++i)
        if (name == lower_file_name((std::string(hc::kRecommendedOrder[i]) + ".fx").c_str()))
            return true;

    return false;
}

void scan_look_uniform_cb(effect_runtime *runtime, effect_uniform_variable var, void *)
{
    // Which effect owns the uniform, asked of the runtime instead of assumed: this scan visits every uniform of
    // every loaded effect, and the pack's own are the only ones a look may carry.
    char effect[260] = {};
    std::size_t effect_size = sizeof(effect);
    runtime->get_uniform_variable_effect_name(var, effect, &effect_size);
    effect[sizeof(effect) - 1] = '\0';

    char name[128] = {};
    runtime->get_uniform_variable_name(var, name);

    char label[128] = {};
    const bool labelled = runtime->get_annotation_string_from_uniform_variable(var, "ui_label", label);

    format   base   = format::unknown;
    uint32_t rows   = 1;
    uint32_t cols   = 1;
    uint32_t length = 1;
    runtime->get_uniform_variable_type(var, &base, &rows, &cols, &length);


    if (!is_pack_effect(effect))
        return;

    if (!labelled)
        return;

    // array_length is zero for a uniform that is not an array, not one. Reading it literally made every scalar
    // control a zero-length matrix, which is how the look scan came back with nothing at all.
    const uint32_t count = std::max<uint32_t>(rows * cols * std::max<uint32_t>(length, 1), 1);
    if (count > 4)
        return;   // a matrix uniform is not something a look should carry

    // Everything that is not a float is treated as a 32-bit integer, which covers bools: ReShade stores a bool uniform
    // in four bytes, so 0 and 1 read back as false and true.
    const bool floats = is_float_format(base) || base == format::unknown;
    if (!floats && count != 1)
        return;

    g.look_controls.push_back({ effect, name, var, count, floats });
}

// ---------------------------------------------------------------------------------------- trace

// Diagnosis only. A crash takes the log with it, so the last line left in hc-trace.txt beside the game says where the
// add-on had got to. Compiled out of a release build (HC_TRACE is never defined there).
#if defined(HC_TRACE) && HC_TRACE
void trace(const char *what)
{
    if (FILE *file = std::fopen("hc-trace.txt", "a"))
    {
        std::fprintf(file, "%s\n", what);
        std::fflush(file);
        std::fclose(file);
    }
}
#else
void trace(const char *) {}
#endif

// ---------------------------------------------------------------------------------------- index

// Every uniform and texture the loaded effects declare, captured in one pass. ReShade's own way to reach a handle is
// find_uniform_variable, which names the effect and lets the runtime confirm it; that call is what has been taking
// this game down, so the panel asks the opposite question instead - "what do you have?" - and reads the answer. It
// is also the cheaper arrangement: one scan per reload rather than a linear search per control.
struct uniform_entry
{
    std::string             effect;
    std::string             name;
    effect_uniform_variable var;
};

struct texture_entry
{
    std::string             effect;
    std::string             name;
    effect_texture_variable var;
};

std::vector<uniform_entry> s_uniforms;
std::vector<texture_entry> s_textures;

void index_uniform_cb(effect_runtime *runtime, effect_uniform_variable var, void *)
{
    char effect[260] = {};
    std::size_t effect_size = sizeof(effect);
    runtime->get_uniform_variable_effect_name(var, effect, &effect_size);

    char name[128] = {};
    runtime->get_uniform_variable_name(var, name);

    if (name[0] != '\0')
        s_uniforms.push_back({ lower_file_name(effect), name, var });
}

void index_texture_cb(effect_runtime *runtime, effect_texture_variable var, void *)
{
    char effect[260] = {};
    std::size_t effect_size = sizeof(effect);
    runtime->get_texture_variable_effect_name(var, effect, &effect_size);

    char name[128] = {};
    runtime->get_texture_variable_name(var, name);

    if (name[0] != '\0')
        s_textures.push_back({ lower_file_name(effect), name, var });
}

void index_effects(effect_runtime *runtime)
{
    s_uniforms.clear();
    s_textures.clear();

    runtime->enumerate_uniform_variables(nullptr, &index_uniform_cb, nullptr);
    runtime->enumerate_texture_variables(nullptr, &index_texture_cb, nullptr);
}

effect_uniform_variable lookup_uniform(const char *effect, const char *name)
{
    const std::string wanted = lower_file_name(effect);

    for (const uniform_entry &entry : s_uniforms)
        if (entry.effect == wanted && entry.name == name)
            return entry.var;

    return {};
}

effect_texture_variable lookup_texture(const char *effect, const char *name)
{
    const std::string wanted = lower_file_name(effect);

    for (const texture_entry &entry : s_textures)
        if (entry.effect == wanted && entry.name == name)
            return entry.var;

    return {};
}

// ---------------------------------------------------------------------------------------- cache

void refresh_lens_files()
{
    g.lens_files.clear();

    std::error_code ec;
    const std::filesystem::path directory = lens_directory();

    if (!std::filesystem::exists(directory, ec))
        return;

    for (const auto &item : std::filesystem::directory_iterator(directory, ec))
    {
        if (!item.is_regular_file(ec) || item.path().extension() != ".ini")
            continue;

        g.lens_files.push_back(item.path().filename().string());
    }

    std::sort(g.lens_files.begin(), g.lens_files.end());

    if (g.selected_lens >= static_cast<int>(g.lens_files.size()))
        g.selected_lens = g.lens_files.empty() ? -1 : 0;
}

void refresh_look_files()
{
    g.look_files.clear();

    std::error_code ec;
    const std::filesystem::path directory = look_directory();

    if (std::filesystem::exists(directory, ec))
        for (const auto &item : std::filesystem::directory_iterator(directory, ec))
            if (item.is_regular_file(ec) && item.path().extension() == ".ini")
                g.look_files.push_back(item.path().filename().string());

    std::sort(g.look_files.begin(), g.look_files.end());

    if (g.selected_look >= static_cast<int>(g.look_files.size()))
        g.selected_look = g.look_files.empty() ? -1 : 0;
}

// Defined further down, next to the machinery they belong to: the panel fills them from a runtime that has
// already been enumerated.
void rebuild_controls(effect_runtime *runtime);

// The Lens section shows the game's field of view next to the FOV link's switch; the function itself lives with
// the FOV link at the end, so it is declared here.
bool game_fov(effect_runtime *runtime, float &degrees);

void rebuild(effect_runtime *runtime)
{
    trace("rebuild: start");

    g.runtime = runtime;
    g.lens.clear();
    g.status.clear();
    g.dirt.clear();
    g.dirt_field = {};
    g.osd_focal = g.osd_fstop = g.osd_iso = g.osd_comp = {};
    g.focus_distance = g.lens_amount = g.lens_k1 = g.lens_k2 = {};
    g.ca_amount = g.read_noise = g.full_well = {};
    g.igcs_fov = {};
    g.techniques.clear();
    g.look_controls.clear();   // cleared here, not in rebuild_controls(): the early return below leaves it otherwise

    // The two profile tables, read from the pack's own shader source: a uniform cannot carry a table, and the index
    // the link resolves from lives in a texture an add-on cannot read. If the file cannot be found the vectors stay
    // empty and the panel keeps saying "gate from body" instead of inventing a number.
    if (const std::filesystem::path profiles = hc::find_shader_file(runtime, "HC_SensorProfiles.fxh"); !profiles.empty())
        hc::read_body_gates(hc::read_whole_file(profiles), g.body_gates);
    if (const std::filesystem::path link = hc::find_shader_file(runtime, "HC_CameraLink.fx"); !link.empty())
    {
        const std::string source = hc::read_whole_file(link);
        hc::read_body_lenses(source, g.body_lenses);
        hc::read_lens_profiles(source, g.lens_profiles);
    }

    // Set, not cleared: this pass may well return before it has rebuilt anything (see below), and the flag is what
    // makes the next present try again.
    g.dirty = true;

    if (runtime == nullptr)
        return;

    // A reload that arrives with nothing compiled is ReShade clearing the effects ahead of the new ones, and every
    // lookup below would be naming an effect that is not there - which is a null module to ReShade, not an error
    // code. The next reload arrives once the effects are in; an empty panel until then is what an empty panel is for.
    if (!any_effect_loaded(runtime))
        return;

    // Handles only live until the next reload, so the index behind every one of them is rebuilt here rather than kept
    // across frames: a handle from before an F5 is a dangling opaque id, not an error code.
    index_effects(runtime);
    trace("rebuild: index");

    trace("rebuild: lens");
    for (const hc::control &spec : hc::kLensControls)
    {
        const effect_uniform_variable var = lookup_uniform(spec.effect, spec.uniform);
        if (var != 0)
            g.lens.push_back({ &spec, var });
    }
    trace("rebuild: lens done");

    for (const hc::control &spec : hc::kStatusControls)
    {
        const effect_uniform_variable var = lookup_uniform(spec.effect, spec.uniform);
        if (var != 0)
            g.status.push_back({ &spec, var });
    }

    for (const hc::control &spec : hc::kDirtControls)
    {
        const effect_uniform_variable var = lookup_uniform(spec.effect, spec.uniform);
        if (var != 0)
            g.dirt.push_back({ &spec, var });
    }

    g.dirt_field = lookup_texture(hc::kDirtFieldEffect, hc::kDirtFieldTexture);
    trace("rebuild: dirt field");

    // The OSD line. Three different effects own these numbers, which is the reason the line exists at all: no
    // single panel in the pack shows focal length, aperture, ISO and exposure compensation together.
    g.osd_focal = lookup_uniform("HC_CameraLink.fx",    "FocalLength");
    g.osd_fstop = lookup_uniform("HC_CameraLink.fx",    "ApertureNumber");
    g.osd_iso   = lookup_uniform("HC_DigitalSensor.fx", "ISO");
    g.osd_comp  = lookup_uniform("HC_AutoExposure.fx",  "AeCompensation");

    // The optics the Optics section draws. Each is optional: a pack without the effect loses that one graph.
    g.focus_distance = lookup_uniform("HC_DoF.fx",                 "FocusDistance");
    g.lens_amount    = lookup_uniform("HC_LensDistortion.fx",       "Amount");
    g.lens_k1        = lookup_uniform("HC_LensDistortion.fx",       "K1");
    g.lens_k2        = lookup_uniform("HC_LensDistortion.fx",       "K2");
    g.ca_amount      = lookup_uniform("HC_ChromaticAberration.fx",  "Amount");
    g.read_noise     = lookup_uniform("HC_DigitalSensor.fx",        "ReadNoise");
    g.full_well      = lookup_uniform("HC_DigitalSensor.fx",        "FullWell");

    // IGCS Connector publishes its camera uniforms from whichever shader declares them, so they are found by name
    // across every loaded effect instead of by guessing an effect file that may not be installed. Nothing else in
    // ReShade exposes the game's field of view to a shader, and this is the only place the pack can learn it.
    s_igcs_found = {};
    runtime->enumerate_uniform_variables(nullptr, &scan_igcs_cb, nullptr);
    g.igcs_fov = s_igcs_found;
    trace("rebuild: igcs");

    s_technique_sink = &g.techniques;
    runtime->enumerate_techniques(nullptr, &scan_techniques_cb, nullptr);
    s_technique_sink = nullptr;
    trace("rebuild: techniques");

    refresh_lens_files();
    trace("rebuild: lens files");

    // The selection is remembered in ReShade.ini beside the add-on's other preferences. Read after the list is
    // built, so a file that has since been deleted is not re-selected into a slot that does not exist.
    if (g.selected_lens < 0 && !g.lens_files.empty())
    {
        char remembered[128] = {};
        std::size_t size = sizeof(remembered);

        if (reshade::get_config_value(runtime, "HC_PHOTOTOOLS_HELPER", "SelectedLens", remembered, &size))
            for (std::size_t i = 0; i < g.lens_files.size(); ++i)
                if (g.lens_files[i] == remembered)
                {
                    g.selected_lens = static_cast<int>(i);
                    break;
                }

        if (g.selected_lens < 0)
            g.selected_lens = 0;
    }

    // Nothing has compiled on the first init pass, so this waits for the reload event that ReShade sends once the
    // effects are in: a scan before that finds no uniforms at all, and the event is the signal that there are some.
    if (!g.techniques.empty())
        rebuild_controls(runtime);

    refresh_look_files();
    g.dirty = false;
    trace("rebuild: done");

#if defined(HC_TRACE) && HC_TRACE
    char summary[192] = {};
    std::snprintf(summary, sizeof(summary),
                  "counts: lens %d status %d dirt %d controls %d techniques %d lenses %d looks %d",
                  static_cast<int>(g.lens.size()), static_cast<int>(g.status.size()),
                  static_cast<int>(g.dirt.size()), static_cast<int>(g.look_controls.size()),
                  static_cast<int>(g.techniques.size()), static_cast<int>(g.lens_files.size()),
                  static_cast<int>(g.look_files.size()));
    trace(summary);
#endif
}

// ---------------------------------------------------------------------------------------- look

// Every labelled uniform of the pack, discovered rather than listed. The alternative - a hand-written table of a
// hundred and fifty controls - is a table that goes stale the first time a shader gains a slider. Annotations
// cannot go stale, and a uniform with no label is a number the runtime supplies: the frame counter is a uniform
// too, and a look that saved it would be saving nonsense.
void rebuild_controls(effect_runtime *runtime)
{
    g.look_controls.clear();

    if (runtime == nullptr)
        return;

    // One pass over every uniform the runtime holds, filtered to the pack's own effects. Enumerating one effect at a
    // time by name was tried first and is what crashed: when this runs before the effects have compiled, ReShade is
    // asked about an effect that does not exist yet, and an empty scan is not the worst thing that answers.
    runtime->enumerate_uniform_variables(nullptr, &scan_look_uniform_cb, nullptr);
}

// A look captures what the shaders hold, not what the files say, so a value a preset or the camera link wrote is
// captured as the number it became.
std::vector<hc::preset_entry> capture_look(effect_runtime *runtime)
{
    std::vector<hc::preset_entry> entries;
    entries.reserve(g.look_controls.size());

    for (const look_control &control : g.look_controls)
    {
        std::string value;

        if (control.is_float)
        {
            float components[4] = {};
            runtime->get_uniform_value_float(control.var, components, control.count);

            for (uint32_t i = 0; i < control.count; ++i)
            {
                if (i > 0)
                    value += ',';
                value += hc::from_float(components[i]);
            }
        }
        else
        {
            int32_t number = 0;
            runtime->get_uniform_value_int(control.var, &number, 1);
            value = std::to_string(number);
        }

        entries.push_back({ control.effect, control.name, value });
    }

    return entries;
}

// Applied by name rather than through the handles the panel holds, so a look written for a pack with a control this
// build has never heard of still applies everything else and says what it skipped.
bool apply_look(effect_runtime *runtime, const std::vector<hc::preset_entry> &entries)
{
    int written = 0;
    int missing = 0;
    int refused = 0;

    for (const hc::preset_entry &entry : entries)
    {
        const effect_uniform_variable var = lookup_uniform(entry.section.c_str(), entry.key.c_str());
        if (var == 0)
        {
            ++missing;
            continue;
        }

        format   base   = format::unknown;
        uint32_t rows   = 1;
        uint32_t cols   = 1;
        uint32_t length = 1;
        runtime->get_uniform_variable_type(var, &base, &rows, &cols, &length);

        // `length` is zero for a non-array uniform, so it needs the same max() the scan uses, and the result is
        // capped at the four floats `components` actually has: a key that names a matrix would otherwise make the
        // setter read past the array.
        const uint32_t count  = std::min<uint32_t>(
            std::max<uint32_t>(rows * cols * std::max<uint32_t>(length, 1), 1), 4);
        const bool     floats = is_float_format(base) || base == format::unknown;

        if (floats)
        {
            float       components[4] = {};
            uint32_t    parsed = 0;
            std::size_t start  = 0;

            while (start <= entry.value.size() && parsed < count && parsed < 4)
            {
                const std::size_t comma = entry.value.find(',', start);
                const std::string part  = entry.value.substr(
                    start, comma == std::string::npos ? std::string::npos : comma - start);

                double number = 0.0;
                if (!hc::to_number(part, number))
                    break;

                components[parsed++] = static_cast<float>(number);

                if (comma == std::string::npos)
                    break;
                start = comma + 1;
            }

            if (parsed == 0)
            {
                ++refused;
                continue;
            }

            // A short list keeps its last value rather than turning the tail of a colour black.
            for (uint32_t i = parsed; i < count && i < 4; ++i)
                components[i] = components[parsed - 1];

            runtime->set_uniform_value_float(var, components, count);
            ++written;
            continue;
        }

        double number = 0.0;
        if (!hc::to_number(entry.value, number))
        {
            ++refused;
            continue;
        }

        const int32_t value = static_cast<int32_t>(number);
        runtime->set_uniform_value_int(var, &value, 1);
        ++written;
    }

    if (written == 0)
    {
        set_message("Nothing applied: no key in that file matches a control this build knows.");
        return false;
    }

    std::string text = "Applied " + std::to_string(written) + " controls.";
    if (missing > 0)
        text += " " + std::to_string(missing) + " skipped: this build has no such control.";
    if (refused > 0)
        text += " " + std::to_string(refused) + " skipped: not a number.";

    set_message(text);
    return true;
}

// ---------------------------------------------------------------------------------------- stack

int link_index()
{
    for (std::size_t i = 0; i < g.techniques.size(); ++i)
        if (g.techniques[i].name == "HC_CameraLink")
            return static_cast<int>(i);

    return -1;
}

int recommended_rank(const std::string &name)
{
    for (std::size_t i = 0; i < hc::kRecommendedCount; ++i)
        if (name == hc::kRecommendedOrder[i])
            return static_cast<int>(i);

    return static_cast<int>(hc::kRecommendedCount);
}

// The pack's order, applied only to the slots the HC techniques already occupy. A user who has interleaved
// another pack between them keeps that arrangement: this never lifts an HC technique over somebody else's.
void apply_recommended_order(effect_runtime *runtime)
{
    if (g.techniques.empty())
        return;

    std::vector<effect_technique> all;
    std::vector<std::size_t>      slots;

    s_order_sink = &all;
    runtime->enumerate_techniques(nullptr, &collect_techniques_cb, nullptr);
    s_order_sink = nullptr;

    // Which slots the HC techniques already occupy, so the sort below can be written back without moving anybody
    // else's technique.
    for (std::size_t i = 0; i < all.size(); ++i)
        for (const technique_row &row : g.techniques)
            if (row.handle == all[i])
            {
                slots.push_back(i);
                break;
            }

    std::vector<effect_technique> ordered;
    ordered.reserve(slots.size());
    for (std::size_t slot : slots)
        ordered.push_back(all[slot]);

    effect_runtime *self = runtime;
    std::stable_sort(ordered.begin(), ordered.end(), [self](effect_technique a, effect_technique b) {
        char name_a[256] = {}, name_b[256] = {};
        std::size_t size_a = sizeof(name_a), size_b = sizeof(name_b);
        self->get_technique_name(a, name_a, &size_a);
        self->get_technique_name(b, name_b, &size_b);
        return recommended_rank(name_a) < recommended_rank(name_b);
    });

    for (std::size_t i = 0; i < slots.size(); ++i)
        all[slots[i]] = ordered[i];

    runtime->reorder_techniques(all.size(), all.data());

    set_message("Applied the recommended order.");
    g.dirty = true;
}

// ---------------------------------------------------------------------------------------- lens

// Only the keys the file names are written, and only into controls the table knows. A file written for a
// newer pack, naming a control this build has never heard of, reads fine and simply does not set it.
bool apply_lens(effect_runtime *runtime, const hc::lens &lens)
{
    int written = 0, skipped = 0;

    for (const resolved_control &control : g.lens)
    {
        const std::string *text = lens.find(control.spec->uniform);
        if (text == nullptr)
            continue;

        double number = 0.0;
        if (!hc::to_number(*text, number))
        {
            ++skipped;
            continue;
        }

        switch (control.spec->kind)
        {
        case hc::type::f32:
        {
            const float value = static_cast<float>(number);
            runtime->set_uniform_value_float(control.var, &value, 1);
            break;
        }
        case hc::type::i32:
        {
            const int32_t value = static_cast<int32_t>(number);
            runtime->set_uniform_value_int(control.var, &value, 1);
            break;
        }
        case hc::type::boolean:
        {
            const bool value = number != 0.0;
            runtime->set_uniform_value_bool(control.var, &value, 1);
            break;
        }
        }

        ++written;
    }

    if (written == 0)
    {
        set_message("Nothing applied: no key in that file matches a control the link exposes.");
        return false;
    }

    // Always Manual, whether the file said so or not: see manual_switch().
    const effect_uniform_variable preset = manual_switch();
    if (preset != 0)
    {
        const int32_t manual = 0;
        runtime->set_uniform_value_int(preset, &manual, 1);
    }

    set_message(skipped > 0 ? "Applied, but some values were not numbers." : "Applied " + lens.name + ".");
    return true;
}

hc::lens capture_current(effect_runtime *runtime, const char *name)
{
    hc::lens lens;
    lens.name = (name != nullptr && *name != '\0') ? name : "Untitled lens";

    // While a lens preset is published the sliders hold whatever the user last dragged, not the lens on screen
    // (`preset ? a.x : FocalLength` in HC_CameraLink). Saving those sliders produced a file that, applied, swapped a
    // 58 mm f/2 for the 50 mm f/2.8 nobody had chosen. The published row is what gets written instead.
    const int  published = resolved_lens_row(runtime);
    const bool use_published = published > 0 && published < static_cast<int>(g.lens_profiles.size());
    const hc::lens_profile shot = use_published ? g.lens_profiles[published] : hc::lens_profile{};

    for (const resolved_control &control : g.lens)
    {
        // A saved lens is a manual configuration: capturing the built-in preset index would produce a file that
        // overrides its own values the moment it is applied.
        if (std::strcmp(control.spec->uniform, "LensPreset") == 0)
        {
            lens.entries.push_back({ control.spec->uniform, "0" });
            continue;
        }

        if (use_published && std::strcmp(control.spec->uniform, "FocalLength") == 0)
        {
            lens.entries.push_back({ control.spec->uniform, hc::from_float(shot.focal_mm) });
            continue;
        }

        if (use_published && std::strcmp(control.spec->uniform, "ApertureNumber") == 0)
        {
            lens.entries.push_back({ control.spec->uniform, hc::from_float(shot.fnumber) });
            continue;
        }

        double number = 0.0;

        switch (control.spec->kind)
        {
        case hc::type::f32:
        {
            float value = 0.0f;
            runtime->get_uniform_value_float(control.var, &value, 1);
            number = value;
            break;
        }
        case hc::type::i32:
        {
            int32_t value = 0;
            runtime->get_uniform_value_int(control.var, &value, 1);
            number = value;
            break;
        }
        case hc::type::boolean:
        {
            bool value = false;
            runtime->get_uniform_value_bool(control.var, &value, 1);
            number = value ? 1.0 : 0.0;
            break;
        }
        }

        lens.entries.push_back({ control.spec->uniform, hc::from_float(number) });
    }

    return lens;
}


// ---------------------------------------------------------------------------------------- palette

const ImVec4 kBad    = ImVec4(1.00f, 0.45f, 0.40f, 1.00f);
const ImVec4 kNotice = ImVec4(1.00f, 0.80f, 0.35f, 1.00f);
const ImVec4 kGood   = ImVec4(0.55f, 0.90f, 0.60f, 1.00f);

// Wrapped, coloured prose. `TextColored` does not wrap and this panel is a ~295 px column, so any sentence past
// about 42 characters was clipped rather than read - and the clipped ones are the explanations of why a control
// looks inert. A warning nobody can finish reading is the worst possible thing to clip.
//
// The disabled colour is read through `GetStyle().Colors` rather than `GetStyleColorVec4`: the accessor returns a
// struct, and this build only makes the reference-returning calls (see content_width()).
void text_wrapped(const ImVec4 &colour, const char *text)
{
    ImGui::PushStyleColor(ImGuiCol_Text, colour);
    ImGui::TextWrapped("%s", text);
    ImGui::PopStyleColor();
}

void text_dim_wrapped(const char *text)
{
    ImGui::PushStyleColor(ImGuiCol_Text, ImGui::GetStyle().Colors[ImGuiCol_TextDisabled]);
    ImGui::TextWrapped("%s", text);
    ImGui::PopStyleColor();
}

// ---------------------------------------------------------------------------------------- dirt

// A control's label, range and tooltip come from the annotations in the shader that declares it, never from a copy
// here: a slider retuned in the source then draws at its new range, and the panel cannot become a second, staler
// contract. The fallbacks only cover a uniform that somehow lost its annotations, which harness section 3 forbids.
float annotation_float(effect_runtime *runtime, effect_uniform_variable var, const char *name, float fallback)
{
    if (var == 0)
        return fallback;

    float value = fallback;
    return runtime->get_annotation_float_from_uniform_variable(var, name, &value, 1) ? value : fallback;
}

int annotation_int(effect_runtime *runtime, effect_uniform_variable var, const char *name, int fallback)
{
    if (var == 0)
        return fallback;

    int32_t value = fallback;
    return runtime->get_annotation_int_from_uniform_variable(var, name, &value, 1) ? static_cast<int>(value) : fallback;
}

std::string annotation_text(effect_runtime *runtime, effect_uniform_variable var, const char *name)
{
    // A handle that lookup never found is 0, and asking the runtime about it dereferences nothing. Every other read
    // in this file checks; this one did not, and it is now called on a uniform the link may not declare.
    if (var == 0)
        return std::string();

    char        text[1024] = {};
    std::size_t size = sizeof(text);

    if (!runtime->get_annotation_string_from_uniform_variable(var, name, text, &size) || size == 0)
        return std::string();

    // The reported size includes the terminator, and a `ui_items` list carries NULs through its middle, so the length
    // is taken from the runtime instead of from strlen - a C-string constructor here loses every item after the first.
    // It is clamped to the buffer all the same: a size that came back larger than the space offered would turn every
    // read after it into heap garbage, which is exactly what it did.
    if (size > sizeof(text))
        size = sizeof(text);

    if (text[size - 1] == '\0')
        --size;

    return std::string(text, size);
}

// A `ui_items` list arrives NUL-separated and ImGui walks it until an empty string, so one trailing NUL is a read
// past the buffer - not a hypothetical, it took the game down once. Rebuilt here as the packed string ImGui wants.
std::string pack_items(const std::string &items)
{
    std::string packed;
    std::string item;

    for (const char letter : items)
    {
        if (letter != '\0')
        {
            item.push_back(letter);
            continue;
        }

        if (!item.empty())
        {
            packed += item;
            packed.push_back('\0');
            item.clear();
        }
    }

    if (!item.empty())
    {
        packed += item;
        packed.push_back('\0');
    }

    packed.push_back('\0');
    return packed;
}

// The nth entry of a `ui_items` list, or empty. The list is NUL-separated; the name of a combo item is the only
// place the pack spells a body or a lens out, so resolving an index means asking the shader for its own words.
std::string item_at(const std::string &items, int index)
{
    if (index < 0)
        return std::string();

    int at = 0;
    std::string item;

    for (const char letter : items)
    {
        if (letter != '\0')
        {
            item.push_back(letter);
            continue;
        }

        if (at++ == index)
            return item;

        item.clear();
    }

    return at == index ? item : std::string();
}

float dirt_value(effect_runtime *runtime, const char *uniform, float fallback)
{
    for (const resolved_control &control : g.dirt)
        if (std::strcmp(control.spec->uniform, uniform) == 0)
        {
            float value = fallback;
            runtime->get_uniform_value_float(control.var, &value, 1);
            return value;
        }

    return fallback;
}

void set_dirt_int(effect_runtime *runtime, const char *uniform, int value)
{
    for (const resolved_control &control : g.dirt)
        if (std::strcmp(control.spec->uniform, uniform) == 0)
        {
            const int32_t number = value;
            runtime->set_uniform_value_int(control.var, &number, 1);
            return;
        }
}




// One widget per control, written straight through the handle. The return value is unused: every control here
// re-bakes the field through its signature, so there is nothing on this side to invalidate.
bool draw_dirt_control(effect_runtime *runtime, const resolved_control &control)
{
    const std::string label = annotation_text(runtime, control.var, "ui_label");
    if (label.empty())
        return false;

    bool changed = false;

    if (control.spec->kind == hc::type::f32)
    {
        float value = 0.0f;
        runtime->get_uniform_value_float(control.var, &value, 1);

        const float lo = annotation_float(runtime, control.var, "ui_min", 0.0f);
        const float hi = annotation_float(runtime, control.var, "ui_max", 1.0f);

        if (ImGui::SliderFloat(label.c_str(), &value, lo, hi, "%.2f"))
        {
            runtime->set_uniform_value_float(control.var, &value, 1);
            changed = true;
        }
    }
    else
    {
        int32_t stored = 0;
        runtime->get_uniform_value_int(control.var, &stored, 1);

        int value = static_cast<int>(stored);
        const int lo = annotation_int(runtime, control.var, "ui_min", 0);
        const int hi = annotation_int(runtime, control.var, "ui_max", 100);

        if (ImGui::SliderInt(label.c_str(), &value, lo, hi))
        {
            const int32_t number = value;
            runtime->set_uniform_value_int(control.var, &number, 1);
            changed = true;
        }
    }

    const std::string tip = annotation_text(runtime, control.var, "ui_tooltip");
    if (!tip.empty())
        ImGui::SetItemTooltip("%s", tip.c_str());

    return changed;
}


// The panel's usable width, without asking ImGui for an ImVec2. Every struct-returning ImGui call goes through
// ReShade's function table, and a table whose return conventions do not match this build's turns a widget call into a
// crash a few frames later; float-returning accessors do not.
float content_width()
{
    const float padding = ImGui::GetStyle().WindowPadding.x;
    return std::max(ImGui::GetWindowWidth() - padding * 2.0f - 16.0f, 120.0f);
}

// The preview is a resource view handed to the overlay, not a readback: `get_texture_binding` is an effect_runtime
// call, so this stays inside the one architectural rule (no command list, no copy, no staging buffer) and shows
// exactly the texels the bloom, the depth of field and the flare sample this frame.

// One section, as a tab in the add-on's own window and as a collapsing header on ReShade's add-on settings
// page - that page is a narrow scrolling column with no room for a tab bar, so the same sections appear in the
// form that fits each surface. `EndSection` is only called when this returned true.
bool begin_section(const char *name, bool open)
{
    const bool shown = ImGui::CollapsingHeader(name, open ? ImGuiTreeNodeFlags_DefaultOpen : 0);

    // ImGui puts a widget's label to the right of it, and a full-width widget leaves that label no room at all -
    // "Highlight Rolloff" printed as "Highlight Rollof". The label column is reserved here, once, rather than at
    // every call site: 42 % of the column is text, 58 % is the control.
    if (shown)
        ImGui::PushItemWidth(content_width() * 0.58f);

    return shown;
}

void end_section()
{
    ImGui::PopItemWidth();
}

// Sub-sections: a label and a rule inside a group, not a thirteenth collapsing header. `sub_section` always
// answers true so a caller written for a collapsible block keeps its shape.
bool sub_section(const char *name)
{
    ImGui::Spacing();
    ImGui::TextDisabled("%s", name);
    ImGui::Separator();
    ImGui::PushItemWidth(content_width() * 0.58f);
    return true;
}

void sub_end()
{
    ImGui::PopItemWidth();
}


void draw_dirt(effect_runtime *runtime)
{
    if (!sub_section("Lens Dirt - Advanced"))
        return;

    if (g.dirt.empty())
    {
        text_wrapped(kBad, "HC Camera Link is not loaded, so the dirt has nowhere to be baked.");
    }
    else
    {
        ImGui::Spacing();

        for (const resolved_control &control : g.dirt)
            draw_dirt_control(runtime, control);

        ImGui::Spacing();
        if (ImGui::Button("New Seed"))
        {
            // A different pattern with every other control where it is. Mixed from the host clock and a local
            // counter, so two presses cannot land on the same value and nothing needs a random device.
            static uint32_t roll = 0x9e3779b9u;
            roll ^= roll << 13;
            roll ^= roll >> 17;
            roll ^= roll << 5;

            const int seed = 1 + static_cast<int>((roll ^ static_cast<uint32_t>(ImGui::GetTime() * 1000.0)) % 999u);
            set_dirt_int(runtime, "LensDirtSeed", seed);
        }
        ImGui::SetItemTooltip("Rolls the seed: a different lens of dirt with every other control untouched.");

        ImGui::SameLine();
        ImGui::TextDisabled("a change here re-bakes the field");

        // Two settings make this section look broken rather than subtle, and each is one line to say so.
        if (dirt_value(runtime, "LensDirtStrength", 1.0f) <= 0.0f)
            text_wrapped(kNotice, "Lens Dirt is 0: the map bakes, but nothing is applied to the pupil.");

        const float layers = dirt_value(runtime, "LensDirtDensity", 1.0f)
                           + dirt_value(runtime, "LensDirtSmudge", 1.0f)
                           + dirt_value(runtime, "LensDirtSpots", 1.0f)
                           + dirt_value(runtime, "LensDirtFibers", 1.0f)
                           + dirt_value(runtime, "LensDirtScratches", 1.0f)
                           + dirt_value(runtime, "LensDirtWipe", 1.0f);

        if (layers <= 0.0f)
            text_wrapped(kNotice, "Every layer is at 0, so the preview is clean glass.");
    }

    sub_end();
}


// ---------------------------------------------------------------------------------------- controls by name

// Every section below is the same shape: one of the pack's own uniforms, drawn with the range, the label and the
// tooltip the shader declared. A uniform that is not loaded draws nothing and says nothing, because a control for
// an effect that is not installed is a control that lies about what the frame will look like.
bool draw_slider(effect_runtime *runtime, const char *effect, const char *uniform, const char *label_override = nullptr)
{
    const effect_uniform_variable var = lookup_uniform(effect, uniform);
    if (var == 0)
        return false;

    // A panel label can be clearer than the shader's own, and one is: HC_Mastering's "Amount" blends the whole
    // grade, so this panel calls it Master Mix rather than leaving it ambiguous next to a Look control.
    const std::string label = label_override != nullptr ? label_override
                                                        : annotation_text(runtime, var, "ui_label");
    if (label.empty())
        return false;

    format   base   = format::unknown;
    uint32_t rows   = 1;
    uint32_t cols   = 1;
    uint32_t length = 1;
    runtime->get_uniform_variable_type(var, &base, &rows, &cols, &length);
    if (rows * cols > 1)
        return false;   // a colour belongs in a colour widget, not in a slider that would move one channel

    bool changed = false;

    if (is_float_format(base) || base == format::unknown)
    {
        float value = 0.0f;
        runtime->get_uniform_value_float(var, &value, 1);

        const float lo = annotation_float(runtime, var, "ui_min", 0.0f);
        const float hi = annotation_float(runtime, var, "ui_max", 1.0f);

        // Two decimals unless the range is too fine to read at that: a gain of 1.00 is a number, +0.0030 is not,
        // and three decimals on every slider made multiplicative controls look like signed offsets.
        const char *format = (hi - lo) > 0.5f ? "%.2f" : "%.3f";

        // ClampOnInput: Ctrl+Click turns a slider into an entry box, and typed input is NOT clamped by default, so
        // 45000 into a 0..1000 control would reach the uniform and the shader would render nonsense.
        if (ImGui::SliderFloat(label.c_str(), &value, lo, hi, format, ImGuiSliderFlags_ClampOnInput))
        {
            runtime->set_uniform_value_float(var, &value, 1);
            changed = true;
        }
    }
    else
    {
        int32_t stored = 0;
        runtime->get_uniform_value_int(var, &stored, 1);

        int value = static_cast<int>(stored);
        const int lo = annotation_int(runtime, var, "ui_min", 0);
        const int hi = annotation_int(runtime, var, "ui_max", 100);

        if (ImGui::SliderInt(label.c_str(), &value, lo, hi))
        {
            const int32_t number = value;
            runtime->set_uniform_value_int(var, &number, 1);
            changed = true;
        }
    }

    const std::string tip = annotation_text(runtime, var, "ui_tooltip");
    if (!tip.empty())
        ImGui::SetItemTooltip("%s", tip.c_str());

    return changed;
}

// A combo drawn from the shader's own `ui_items`, so the names are the pack's names and a new camera body or sensor
// gate is a shader edit rather than a second list in the add-on that goes stale.
bool draw_choice(effect_runtime *runtime, const char *effect, const char *uniform)
{
    const effect_uniform_variable var = lookup_uniform(effect, uniform);
    if (var == 0)
        return false;

    const std::string label = annotation_text(runtime, var, "ui_label");
    const std::string items = annotation_text(runtime, var, "ui_items");
    if (label.empty() || items.empty())
        return false;

    int32_t stored = 0;
    runtime->get_uniform_value_int(var, &stored, 1);
    int value = static_cast<int>(stored);

    const std::string packed = pack_items(items);
    const bool changed = ImGui::Combo(label.c_str(), &value, packed.c_str());
    if (changed)
    {
        const int32_t number = value;
        runtime->set_uniform_value_int(var, &number, 1);
    }

    const std::string tip = annotation_text(runtime, var, "ui_tooltip");
    if (!tip.empty())
        ImGui::SetItemTooltip("%s", tip.c_str());

    // True means the combo was drawn, not that the user moved it: the callers use the return value to decide whether
    // to say "this effect is not loaded", and reporting an unchanged value as missing was saying exactly that.
    return true;
}

// The third widget the pack's annotations describe: a bool with a label and a tooltip, which a checkbox draws.
// ReShade stores a bool uniform in four bytes, so it is read and written as one.
bool draw_toggle(effect_runtime *runtime, const char *effect, const char *uniform)
{
    const effect_uniform_variable var = lookup_uniform(effect, uniform);
    if (var == 0)
        return false;

    const std::string label = annotation_text(runtime, var, "ui_label");
    if (label.empty())
        return false;

    bool value = false;
    runtime->get_uniform_value_bool(var, &value, 1);

    if (ImGui::Checkbox(label.c_str(), &value))
        runtime->set_uniform_value_bool(var, &value, 1);

    const std::string tip = annotation_text(runtime, var, "ui_tooltip");
    if (!tip.empty())
        ImGui::SetItemTooltip("%s", tip.c_str());

    return true;
}

int read_int_default(effect_runtime *runtime, effect_uniform_variable var, int fallback)
{
    if (var == 0)
        return fallback;

    int32_t value = fallback;
    runtime->get_uniform_value_int(var, &value, 1);
    return static_cast<int>(value);
}

float read_float_default(effect_runtime *runtime, effect_uniform_variable var, float fallback)
{
    if (var == 0)
        return fallback;

    float value = fallback;
    runtime->get_uniform_value_float(var, &value, 1);
    return value;
}

// The seven gates `SensorGate` offers, in millimetres and in the shader's order. The last entry follows the sensor
// body, whose gate the link keeps in a texture rather than a uniform, so full frame stands in for it here.
//
// This is a copy of `HC_GATES` in HC_CameraLink.fx, and copies drift: APS-C and Medium Format were both wrong here
// (23.60x15.70 and 53.40x40.00 against the shader's 23.50x15.60 and 43.80x32.90), which made the sensor diagram's
// millimetre labels and the "stops under full frame" line disagree with the shader that renders the frame. The
// shader is the source: when a gate changes there, this table changes in the same commit.
struct gate_size
{
    float width_mm;
    float height_mm;
};

gate_size gate_mm(int index)
{
    static constexpr gate_size kGates[] =
    {
        { 36.00f, 24.00f },   // Full Frame 36x24
        { 24.89f, 18.66f },   // Super 35
        { 23.50f, 15.60f },   // APS-C
        { 17.30f, 13.00f },   // Micro Four Thirds
        { 43.80f, 32.90f },   // Medium Format
        { 12.52f,  7.41f },   // Super 16
        { 36.00f, 24.00f },   // From Sensor Body
    };

    constexpr int kCount = static_cast<int>(sizeof(kGates) / sizeof(kGates[0]));
    return kGates[std::clamp(index, 0, kCount - 1)];
}

void draw_gate_diagram(gate_size gate, float canvas_w, bool known = true)
{
    constexpr float kBaseWidth  = 156.0f;
    constexpr float kBaseHeight = 108.0f;

    const float  scale  = std::clamp(canvas_w / kBaseWidth, 0.7f, 1.5f);
    const ImVec2 canvas(kBaseWidth * scale, kBaseHeight * scale);

    // Drawn with widgets, not with a draw list. Every primitive here is placed by ImGui in window-local coordinates -
    // a child region, a cursor offset, a colour button - so the diagram scrolls with the panel, inherits the theme,
    // and never asks this runtime for a cursor or screen position. The draw-list version asked for those: it drew
    // over the section above it and crashed on the call that returns a position.
    if (!ImGui::BeginChild("hc_gate", canvas, ImGuiChildFlags_Borders))
    {
        ImGui::EndChild();
        return;
    }

    const ImVec4 fill    = ImGui::GetStyle().Colors[ImGuiCol_Text];
    const ImVec4 outline = ImGui::GetStyle().Colors[ImGuiCol_TextDisabled];

    const ImGuiColorEditFlags flat = ImGuiColorEditFlags_NoTooltip | ImGuiColorEditFlags_NoDragDrop;

    const auto rect = [](const char *id, ImVec2 pos, ImVec2 size, ImVec4 colour)
    {
        ImGui::SetCursorPos(pos);
        ImGui::ColorButton(id, colour, flat, size);
    };

    const float  band  = 16.0f * scale;
    const float  inset = 5.0f * scale;

    const float  ppm = std::min((canvas.x - 2.0f * inset) / 43.80f,
                                (canvas.y - band - 2.0f * inset) / 32.90f) * 0.92f;
    const ImVec2 centre(canvas.x * 0.5f, (canvas.y - band) * 0.5f);

    const ImVec2 ref_size(36.0f * ppm, 24.0f * ppm);
    const ImVec2 ref_pos(centre.x - ref_size.x * 0.5f, centre.y - ref_size.y * 0.5f);

    const ImVec2 gate_size(std::min(gate.width_mm * ppm, canvas.x - 2.0f * inset),
                           std::min(gate.height_mm * ppm, canvas.y - band - 2.0f * inset));
    const ImVec2 gate_pos(centre.x - gate_size.x * 0.5f, centre.y - gate_size.y * 0.5f);

    if (known)
    {
        ImVec4 sensor = fill;
        sensor.w = 0.82f;
        rect("##gate", gate_pos, gate_size, sensor);
    }

    // The 36x24 reference as four hairlines, after the gate so a gate that fills the frame cannot hide it.
    const float thin = std::max(1.0f, scale);
    rect("##ref_top",    ImVec2(ref_pos.x, ref_pos.y),                     ImVec2(ref_size.x, thin), outline);
    rect("##ref_bottom", ImVec2(ref_pos.x, ref_pos.y + ref_size.y - thin), ImVec2(ref_size.x, thin), outline);
    rect("##ref_left",   ImVec2(ref_pos.x, ref_pos.y),                     ImVec2(thin, ref_size.y), outline);
    rect("##ref_right",  ImVec2(ref_pos.x + ref_size.x - thin, ref_pos.y), ImVec2(thin, ref_size.y), outline);

    ImGui::SetCursorPos(ImVec2(inset, canvas.y - band + 1.0f * scale));
    if (known)
        ImGui::TextDisabled("%.2f x %.2f mm", gate.width_mm, gate.height_mm);
    else
        ImGui::TextDisabled("gate from body");

    ImGui::SetCursorPos(ImVec2(inset, canvas.y - band - 11.0f * scale));
    ImGui::TextDisabled("36x24 ref");

    ImGui::EndChild();
}



// The aperture / psf preview from the mockup. Aperture comes from the link's baked pupil field when it has one - the
// red channel is the pupil radius - and from the blade count when it does not. The psf is a kernel the pack ships,
// which is the shape the bokeh is convolved with.
// The iris, drawn the way the shader builds it: `sides` blades whose edges bow toward the circumscribed circle by
// the blade curvature, narrowed by the cat's eye the way mechanical vignetting closes an off-axis pupil. It replaces
// a bar that encoded one number and a sentence that encoded two more, in twice the height.
void draw_aperture_widget(effect_runtime *runtime, float panel_w)
{
    const int   sides   = std::clamp(read_int_default(runtime, lookup_uniform("HC_CameraLink.fx", "ApertureSides"), 7), 3, 32);
    const float curve   = std::clamp(read_float_default(runtime, lookup_uniform("HC_CameraLink.fx", "ApertureBladeCurvature"), 0.0f), 0.0f, 1.0f);
    const float catseye = std::clamp(read_float_default(runtime, lookup_uniform("HC_CameraLink.fx", "CatEye"), 0.0f), 0.0f, 1.0f);
    const float fstop   = std::max(read_float_default(runtime, lookup_uniform("HC_CameraLink.fx", "ApertureNumber"), 2.8f), 0.1f);
    const float focal   = std::max(read_float_default(runtime, lookup_uniform("HC_CameraLink.fx", "FocalLength"), 50.0f), 1.0f);

    ImGui::SetNextItemWidth(-1.0f);
    ImGui::Combo("View", &g.preview_mode, "Iris\0PSF (kernel)\0");
    ImGui::SetItemTooltip("The point spread function the bloom convolves with, or the iris read-out.");

    if (g.preview_mode == 1)
    {
        const float size = std::clamp(panel_w * 0.46f, 96.0f, 140.0f);

        // Both views are written by the runtime, so both need somewhere to go.
        resource_view bound {}, bound_srgb {};
        const effect_texture_variable kernel = lookup_texture("HC_FFTBloom.fx", "TexBloomKernel0");
        if (kernel != 0)
            runtime->get_texture_binding(kernel, &bound, &bound_srgb);

        if (bound.handle == 0)
        {
            if (kernel == 0)
                text_dim_wrapped("No TexBloomKernel0 in the loaded effects: HC FFT Bloom is not in this preset.");
            else
                text_dim_wrapped("The bloom declares its kernel but has bound no view this frame: enable the bloom's "
                                 "technique, then reload.");
            return;
        }

        // `Image` is a widget: ImGui positions it, so it scrolls with the panel and needs no coordinates at all.
        ImGui::Image(ImTextureRef(static_cast<ImTextureID>(bound.handle)), ImVec2(size, size),
                     ImVec2(0.0f, 0.0f), ImVec2(1.0f, 1.0f));
        ImGui::SetItemTooltip("The kernel from Textures/Kernels, sampled by the bloom this frame.");
        return;
    }

    // The iris is a read-out, not a drawing. The polygon needs a screen position, and `GetCursorScreenPos` takes the
    // game down on this runtime even with the matching table. The drawing waits for the answer the pack already has
    // in mind: HC_CameraLink bakes its pupil into a texture (spec 3.3), and a texture is one `ImGui::Image` away
    // from being correct for free.
    ImGui::Text("%.0f mm  f/%.1f  %d blades", focal, fstop, sides);
    ImGui::TextDisabled("curvature %.2f, cat eye %.2f", curve, catseye);
}



// ---------------------------------------------------------------------------------------- optics

// What the Optics section needs from the pack, worked out once per frame from uniforms that are all optional: a pack
// missing an effect reads a fallback for that number and the graph still draws.
struct optics_snapshot
{
    float focal_mm     = 50.0f;
    float fstop        = 2.8f;
    float focus_m      = 3.0f;
    float sensor_w     = 36.0f;
    float sensor_h     = 24.0f;
    float coc_mm       = 0.029f;
    float hyperfocal_m = 30.0f;
    float near_m       = 2.7f;
    float far_m        = 3.3f;
    bool  far_infinite = false;
    float fov_h_deg    = 39.6f;
    float fov_v_deg    = 27.0f;
    float eq35_mm      = 50.0f;
    float stops_vs_ff  = 0.0f;
};

optics_snapshot compute_optics(effect_runtime *runtime)
{
    optics_snapshot out;

    out.focal_mm = std::max(read_float_default(runtime, g.osd_focal,       50.0f), 1.0f);
    out.fstop    = std::max(read_float_default(runtime, g.osd_fstop,        2.8f), 0.1f);

    // A published lens row is what the shader renders with, and the sliders below it are ignored while it is active
    // (`preset ? a.x : FocalLength` in HC_CameraLink). Reading the sliders anyway is how the OSD, the equivalent
    // focal and the depth window ended up describing a 50 mm f/2.8 lens while the frame was a 58 mm f/2.
    const int lens_row = resolved_lens_row(runtime);
    if (lens_row > 0 && lens_row < static_cast<int>(g.lens_profiles.size()))
    {
        out.focal_mm = std::max(g.lens_profiles[lens_row].focal_mm, 1.0f);
        out.fstop    = std::max(g.lens_profiles[lens_row].fnumber, 0.1f);
    }
    out.focus_m  = std::max(read_float_default(runtime, g.focus_distance,   3.0f), 0.05f);

    const gate_size gate = gate_mm(read_int_default(runtime, lookup_uniform("HC_CameraLink.fx", "SensorGate"), 0));
    out.sensor_w = std::max(gate.width_mm, 1.0f);
    out.sensor_h = std::max(gate.height_mm, 1.0f);

    // The circle of confusion the whole industry uses: the gate diagonal over 1500, which is the "0.03 mm on full
    // frame" rule stated in a way that follows whatever gate is selected.
    const float diagonal_mm = std::sqrt(out.sensor_w * out.sensor_w + out.sensor_h * out.sensor_h);
    const float full_frame  = std::sqrt(36.0f * 36.0f + 24.0f * 24.0f);

    out.coc_mm  = diagonal_mm / 1500.0f;
    out.eq35_mm = out.focal_mm * (full_frame / diagonal_mm);

    // Area, not diameter: a bigger gate gathers more light, so the ratio is squared.
    out.stops_vs_ff = 2.0f * std::log2(diagonal_mm / full_frame);

    const float focal_m = out.focal_mm * 0.001f;
    const float coc_m   = out.coc_mm   * 0.001f;

    out.hyperfocal_m = (focal_m * focal_m) / std::max(out.fstop * coc_m, 1e-9f) + focal_m;
    out.near_m = (out.focus_m * (out.hyperfocal_m - focal_m))
               / std::max(out.hyperfocal_m + out.focus_m - 2.0f * focal_m, 1e-5f);

    if (out.focus_m >= out.hyperfocal_m)
    {
        out.far_infinite = true;
        out.far_m        = 1.0e6f;
    }
    else
    {
        out.far_infinite = false;
        out.far_m = (out.focus_m * (out.hyperfocal_m - focal_m)) / std::max(out.hyperfocal_m - out.focus_m, 1e-5f);
    }

    constexpr float kRadToDeg = 57.2957795f;
    out.fov_h_deg = 2.0f * std::atan(out.sensor_w / (2.0f * out.focal_mm)) * kRadToDeg;
    out.fov_v_deg = 2.0f * std::atan(out.sensor_h / (2.0f * out.focal_mm)) * kRadToDeg;

    return out;
}

// A log distance scale, because a depth-of-field ruler that spends half its length between ten and a hundred metres
// says nothing about the three metres the shot is framed at.


// Brown-Conrady on one axis: white is the distortion curve the shader applies, red and blue are how far the lateral
// chromatic aberration pulls the two ends of the spectrum. Reading a curve beats reading two numbers.


// The sensor's usable range as a stop bar: the shadow end where read noise swallows the signal, middle grey, and the
// clipping point above it, with the frame's own exposure needle. Everything is derived from the pack's own numbers.


// ---------------------------------------------------------------------------------------- main sections


// Which body row the camera is really on: the sensor's own choice, or the link's model when the sensor follows it.
// Both mappings are the shader's, not guesses: HC_BODY_ROW_FROM_ITEM(i) is (i - 2) in HC_DigitalSensor.fx, and the
// link's CameraModel is one-based over the same rows.
int resolved_body_row(effect_runtime *runtime)
{
    const int preset = read_int_default(runtime, lookup_uniform("HC_DigitalSensor.fx", "CameraPreset"), -1);

    if (preset == 1)
    {
        const int model = read_int_default(runtime, lookup_uniform("HC_CameraLink.fx", "CameraModel"), -1);
        return model >= 1 ? model - 1 : -1;
    }

    return preset >= 2 ? preset - 2 : -1;
}

// Whether a pack effect's technique is on right now. The handle comes from the reload scan and the state is asked of
// the runtime every time: a technique can be switched in ReShade's own list, so a cached copy is what makes a panel
// claim a section is live when it has been off for an hour.
bool effect_active(effect_runtime *runtime, const char *technique)
{
    for (const technique_row &row : g.techniques)
        if (row.name == technique)
            return runtime->get_technique_state(row.handle);

    return false;
}

// Which lens row is in force, using the shader's own mapping: LensPreset item 0 is Manual (row 0), item 1 is the
// body's bundled lens (HC_BODY_LENS), and every later item names a row directly. Returns -1 when it cannot say.
int resolved_lens_row(effect_runtime *runtime)
{
    const int item = read_int_default(runtime, lookup_uniform("HC_CameraLink.fx", "LensPreset"), 0);

    if (item == 1)
    {
        const int body_row = resolved_body_row(runtime);
        if (body_row < 0 || body_row >= static_cast<int>(g.body_lenses.size()))
            return -1;

        return g.body_lenses[body_row];
    }

    return item >= 2 ? item - 1 : 0;   // HC_LENS_ROW_FROM_ITEM(i) = i - 1
}

void draw_body(effect_runtime *runtime)
{
    if (!sub_section("Camera Body"))
        return;

    draw_choice(runtime, "HC_DigitalSensor.fx", "CameraPreset");

    const int preset = read_int_default(runtime, lookup_uniform("HC_DigitalSensor.fx", "CameraPreset"), -1);

    // "From Camera Link" is an indirection, not an answer: the sensor is following whatever HC_CameraLink.CameraModel
    // holds, and that uniform is readable. So the panel says which body is actually on the camera instead of naming
    // the pointer. The name comes from the link's own ui_items, so a body added there appears here unedited.
    if (preset == 1)
    {
        const effect_uniform_variable model = lookup_uniform("HC_CameraLink.fx", "CameraModel");
        const int index = read_int_default(runtime, model, -1);
        const std::string items = annotation_text(runtime, model, "ui_items");

        const std::string resolved = item_at(items, index);

        if (!resolved.empty())
            text_dim_wrapped(("Following the camera link: " + resolved + ".").c_str());
        else if (index >= 0)
            text_dim_wrapped("Following the camera link. HC Camera Link is not loaded to say which body that is.");
    }
    if (preset < 0)
    {
        text_wrapped(kBad, "HC Digital Sensor is not loaded, so there is no body to describe.");
        sub_end();
        return;
    }

    // A published body sets its own figures, so the sliders are hidden rather than shown disabled: a control that
    // cannot do anything is worse than no control.
    if (preset == 0)
    {
        draw_slider(runtime, "HC_DigitalSensor.fx", "ISO");
        draw_slider(runtime, "HC_DigitalSensor.fx", "ReadNoise");
        draw_slider(runtime, "HC_DigitalSensor.fx", "FullWell");
        draw_slider(runtime, "HC_DigitalSensor.fx", "Exposure");
    }
    else
        text_dim_wrapped("A published body sets these itself. Choose Manual to edit them.");

    sub_end();
}

void draw_lens_section(effect_runtime *runtime, float panel_w)
{
    if (!sub_section("Lens and Aperture"))
        return;

    if (g.lens.empty())
    {
        text_wrapped(kBad, "HC Camera Link is not loaded: there is no lens to drive.");
        sub_end();
        return;
    }

    // The lens choice belongs here, above the sliders it governs, the way the body sits above its own numbers and
    // the gate above its diagram. It was listed under a diagnostics section, one floor away from everything it
    // controls.
    draw_choice(runtime, "HC_CameraLink.fx", "LensPreset");

    // "From Camera" is the glass the body is sold with. HC_BODY_LENS maps the body row to a lens row, and a lens row
    // names an item in the combo directly above, so the panel can say which lens is actually on the camera instead
    // of leaving the selector pointing at itself. Both tables come from the pack's source.
    if (read_int_default(runtime, lookup_uniform("HC_CameraLink.fx", "LensPreset"), 0) == 1)
    {
        const int body_row = resolved_body_row(runtime);
        if (body_row >= 0 && body_row < static_cast<int>(g.body_lenses.size()))
        {
            const std::string items = annotation_text(runtime, lookup_uniform("HC_CameraLink.fx", "LensPreset"), "ui_items");
            // Row 0 is the manual lens, whose combo item (index 0) is "Manual" - row + 1 would name "From Camera",
            // i.e. the selector pointing at itself, which this line exists to avoid.
            const int row = g.body_lenses[body_row];
            const std::string lens = row > 0 ? item_at(items, row + 1) : std::string();
            if (!lens.empty())
                text_dim_wrapped(("Following the body: " + lens + ".").c_str());
            else if (row == 0)
                text_dim_wrapped("Following the body: its manual lens, driven by the sliders below.");
        }
    }

    draw_aperture_widget(runtime, panel_w);

    ImGui::Spacing();

    // A preset lens made these sliders inert while looking and feeling live: the warning underneath them was the
    // only thing saying so, and a warning that arrives after the drag is not a warning. Dragging any of them now
    // selects Manual first, so the control a person touched is the control that takes effect - the failure the
    // panel was reporting instead of preventing.
    const int before = read_int_default(runtime, lookup_uniform("HC_CameraLink.fx", "LensPreset"), 0);

    bool moved = draw_slider(runtime, "HC_CameraLink.fx", "FocalLength");
    moved = draw_slider(runtime, "HC_CameraLink.fx", "ApertureNumber") || moved;
    moved = draw_slider(runtime, "HC_CameraLink.fx", "ApertureSides") || moved;
    moved = draw_slider(runtime, "HC_CameraLink.fx", "ApertureBladeCurvature") || moved;
    moved = draw_slider(runtime, "HC_CameraLink.fx", "CatEye") || moved;

    if (moved && before != 0)
    {
        const int32_t manual = 0;
        const effect_uniform_variable preset = lookup_uniform("HC_CameraLink.fx", "LensPreset");
        if (preset != 0)
            runtime->set_uniform_value_int(preset, &manual, 1);

        set_message("Lens Preset is Manual now: the sliders drive the lens.");
    }
    else if (before != 0)
    {
        // While a preset is published these numbers describe the preset, not the sliders. Saying that is the whole
        // difference between "the slider is broken" and "a preset owns this right now".
        text_dim_wrapped("A preset lens is published: these three show what it publishes. Moving one switches to "
                         "Manual and keeps the value you set.");
    }

    sub_end();
}

void draw_sensor(effect_runtime *runtime, float panel_w)
{
    if (!sub_section("Sensor"))
        return;

    // The selector sits directly above the diagram it changes. It used to live in a separate group, which is the
    // pairing problem: a control one floor away from the only thing that shows what it did.
    if (!draw_choice(runtime, "HC_CameraLink.fx", "SensorGate"))
    {
        text_wrapped(kBad, "HC Camera Link is not loaded: there is no gate to draw.");
        sub_end();
        return;
    }

    const int gate_index = read_int_default(runtime, lookup_uniform("HC_CameraLink.fx", "SensorGate"), 0);

    // "From Sensor Body" is not a size the runtime publishes as a uniform: the link resolves it from the sensor's
    // body row and its own HC_CAM_GATE table, both compile-time. That table is read from the pack's source, so the
    // diagram draws the body's real gate. Without the file it says "gate from body" instead of standing a full frame
    // in for it - which is what made the drawing look stale every time the body changed.
    const bool from_body = (gate_index == 6);
    const int  body_row  = from_body ? resolved_body_row(runtime) : -1;

    gate_size gate       = gate_mm(gate_index);
    bool      gate_known = !from_body;

    if (from_body && body_row >= 0 && body_row < static_cast<int>(g.body_gates.size()))
    {
        gate = { g.body_gates[body_row].width_mm, g.body_gates[body_row].height_mm };
        gate_known = true;
    }

    ImGui::Spacing();

    // Drawn at one millimetre scale with the 36x24 reference inside it, so a larger gate visibly overflows the frame
    // it is being compared with. The anchor is assembled without `GetCursorScreenPos`, which this build cannot call.
    draw_gate_diagram(gate, panel_w, gate_known);

    const float diagonal = std::sqrt(gate.width_mm * gate.width_mm + gate.height_mm * gate.height_mm);

    // Stops follow area, not diagonal: the light a gate gathers scales with the square of its size, so the ratio is
    // doubled. Reading it from the diagonal alone (the half-strength version) reported medium format as +0.34 stops
    // when a bigger gate at the same f-stop is worth about +0.68. Positive means "more than full frame", which is
    // why the line no longer says "under" - a gate can be over it, and "-0.68 under" read as a double negative.
    const float stops_vs_full_frame = 2.0f * std::log2(diagonal / 43.2666f);
    const float stops_shown = std::fabs(stops_vs_full_frame) < 0.005f ? 0.0f : stops_vs_full_frame;

    if (gate_known)
        ImGui::TextWrapped("%.2f x %.2f mm | %.2f mm diagonal | %+.2f stops vs full frame",
                           gate.width_mm, gate.height_mm, diagonal, stops_shown);
    else
        text_dim_wrapped("Gate follows the body: its size is in a texture the add-on cannot read, so pick a named gate "
                         "to see it drawn. The optics below still use the numbers the link publishes.");

    sub_end();
}

// The glass in front of the lens: diffusion and the ND stack. Every control is drawn from the shader's own
// annotations, so a filter the pack adds appears here without an edit, and a retuned range cannot be drawn stale.
void draw_lens_filters(effect_runtime *runtime)
{
    if (!sub_section("Lens Filters - Advanced"))
        return;

    if (lookup_uniform("HC_LensFilters.fx", "DiffMode") == 0)
    {
        text_wrapped(kBad, "HC Lens Filters is not loaded, so there is no glass in front of this lens.");
        sub_end();
        return;
    }

    // A section whose effect is switched off in ReShade is still worth configuring - the values apply the moment the
    // technique is enabled - so it is dimmed and explained rather than hidden.
    const bool filters_live = effect_active(runtime, "HC_LensFilters");
    if (!filters_live)
        text_dim_wrapped("HC Lens Filters is switched off: these values apply when you enable it.");
    ImGui::BeginDisabled(!filters_live);

    ImGui::TextDisabled("Diffusion");
    draw_choice(runtime, "HC_LensFilters.fx", "DiffMode");
    draw_choice(runtime, "HC_LensFilters.fx", "DiffGrade");

    if (read_int_default(runtime, lookup_uniform("HC_LensFilters.fx", "DiffMode"), 0) == 0)
        text_dim_wrapped("Mode is Off, so Grade is not doing anything yet.");

    ImGui::Spacing();
    ImGui::TextDisabled("Neutral Density");
    draw_slider(runtime, "HC_LensFilters.fx", "NdStops");
    draw_toggle(runtime, "HC_LensFilters.fx", "NdCompensate");
    draw_choice(runtime, "HC_LensFilters.fx", "NdPreset");
    draw_slider(runtime, "HC_LensFilters.fx", "VndIntensity");
    draw_slider(runtime, "HC_LensFilters.fx", "VndRotation");
    draw_slider(runtime, "HC_LensFilters.fx", "SpotStops");

    // The variable ND's X only exists once there is density to make it, and saying so beats a slider that
    // appears to do nothing.
    if (read_float_default(runtime, lookup_uniform("HC_LensFilters.fx", "NdStops"), 0.0f) <= 0.0f
        && read_float_default(runtime, lookup_uniform("HC_LensFilters.fx", "VndIntensity"), 0.0f) > 0.0f)
        text_dim_wrapped("Density is 0, so the cross has nothing to darken against.");

    ImGui::EndDisabled();
    sub_end();
}

void draw_mastering(effect_runtime *runtime)
{
    if (!sub_section("Mastering"))
        return;

    const bool mastering_live = effect_active(runtime, "HC_Mastering");
    if (!mastering_live)
        text_dim_wrapped("HC Mastering is switched off: these values apply when you enable it.");
    ImGui::BeginDisabled(!mastering_live);

    if (!draw_choice(runtime, "HC_Mastering.fx", "WorkingSpace"))
        ImGui::TextColored(kBad, "HC Mastering is not loaded.");

    draw_slider(runtime, "HC_Mastering.fx", "Amount", "Master Mix");
    draw_slider(runtime, "HC_Mastering.fx", "BleachBypass");
    draw_choice(runtime, "HC_Mastering.fx", "GamutCompress");
    draw_slider(runtime, "HC_Mastering.fx", "Rolloff");

    ImGui::Separator();

    // The last stretch of the chain is the body's, not the grade's, and it lives one effect upstream.
    draw_slider(runtime, "HC_DigitalSensor.fx", "Contrast");
    draw_slider(runtime, "HC_DigitalSensor.fx", "Saturation");

    ImGui::EndDisabled();
    sub_end();
}

// The viewfinder mattes and guides, drawn on the background list so they sit over the frame without a window of their
// own. They are guides for composing a shot, so they follow the gate the lens is computed for unless asked otherwise.


void draw_optics(effect_runtime *runtime)
{
    if (!sub_section("Optics"))
        return;

    const optics_snapshot optics = compute_optics(runtime);

    // The equivalent is what the frame would be shot at on full frame, so it is the smaller number on a larger gate:
    // a 50 mm on medium format frames like a 39.5 mm on 35 mm. Printing the focal twice made it look like a no-op.
    ImGui::Text("%.1f mm (%.1f mm on full frame)  f/%.1f  focus %.2f m",
                optics.focal_mm, optics.eq35_mm, optics.fstop, optics.focus_m);

    ImGui::TextWrapped("%+.2f stops vs full frame", optics.stops_vs_ff);

    if (optics.far_infinite)
        ImGui::TextWrapped("CoC %.3f mm | hyperfocal %.2f m | depth %.2f m to infinity",
                           optics.coc_mm, optics.hyperfocal_m, optics.near_m);
    else
        ImGui::TextWrapped("CoC %.3f mm | hyperfocal %.2f m | depth %.2f to %.2f m",
                           optics.coc_mm, optics.hyperfocal_m, optics.near_m, optics.far_m);

    ImGui::Spacing();

    const float amount = read_float_default(runtime, g.lens_amount, 0.0f);
    const float k1     = read_float_default(runtime, g.lens_k1,     0.0f);
    const float k2     = read_float_default(runtime, g.lens_k2,     0.0f);
    const float ca     = read_float_default(runtime, g.ca_amount,   0.0f);

    ImGui::TextWrapped("distortion %+.3f (k1 %+.3f, k2 %+.3f) | lateral CA %+.3f", amount, k1, k2, ca);

    const int   iso    = read_int_default(runtime, g.osd_iso, 400);
    const float noise  = std::max(read_float_default(runtime, g.read_noise, 2.2f), 0.1f);
    const float well   = std::max(read_float_default(runtime, g.full_well, 45000.0f), 100.0f);
    const float stops  = std::clamp(std::log2(well / noise), 4.0f, 16.0f);

    ImGui::TextWrapped("%.1f stops at ISO %d: floor %+.1f EV, clip %+.1f EV", stops, iso, 2.5f - stops, 2.5f);

    sub_end();
}

// A combo over a list of file names, built as the packed string ImGui::Combo wants. The manual BeginCombo/Selectable
// pair is not used anywhere in this add-on: the popup path is what took the game down, and the plain combo never goes
// near it. Returns the new selection, or -1 when the list is empty.
int file_combo(const char *label, const std::vector<std::string> &files, int selected)
{
    if (files.empty())
    {
        ImGui::BeginDisabled(true);
        int none = 0;
        ImGui::Combo(label, &none, "(no files)\0");
        ImGui::EndDisabled();
        return -1;
    }

    std::string packed;
    for (const std::string &file : files)
    {
        packed += file;
        packed.push_back('\0');
    }
    packed.push_back('\0');

    int index = std::clamp(selected, 0, static_cast<int>(files.size()) - 1);
    ImGui::Combo(label, &index, packed.c_str());

    return index;
}

// ---------------------------------------------------------------------------------------- reflection
//
// The sections above are hand-written because a rig is a specific thing: one lens, one body and one gate belong
// together even though different effects own them. Everything else the pack ships follows the shaders, which is the
// point of this section. Any uniform carrying a `ui_label` is drawn here, in the category the shader put it in, with
// the widget its annotations describe - so a control the pack gains appears in the panel without an edit to this
// file, and a range it retunes cannot be drawn stale. That failure is not hypothetical: two hand-copied gate sizes
// disagreed with the shader for a release.
//
// The cost is a handful of annotation reads per control per frame, which is why the effects are collapsed by
// default: an overlay that is open is a person looking, not a frame being measured.

bool same_effect(const std::string &stored, const std::string &wanted)
{
    return lower_file_name(stored.c_str()) == lower_file_name(wanted.c_str());
}

void draw_reflected_control(effect_runtime *runtime, const look_control &control)
{
    const std::string label  = annotation_text(runtime, control.var, "ui_label");
    const std::string tip    = annotation_text(runtime, control.var, "ui_tooltip");
    const std::string items  = annotation_text(runtime, control.var, "ui_items");
    const std::string ui_type = annotation_text(runtime, control.var, "ui_type");

    if (label.empty())
        return;

    // Whether the shader gave this a range at all, which is the difference between a slider and a drag field.
    float lo = 0.0f, hi = 0.0f;
    const bool has_range = runtime->get_annotation_float_from_uniform_variable(control.var, "ui_min", &lo, 1)
                        && runtime->get_annotation_float_from_uniform_variable(control.var, "ui_max", &hi, 1);

    if (control.is_float && control.count > 2)
    {
        float components[4] = {};
        runtime->get_uniform_value_float(control.var, components, control.count);
        if (ImGui::ColorEdit3(label.c_str(), components))
            runtime->set_uniform_value_float(control.var, components, control.count);
    }
    else if (control.is_float && control.count == 2)
    {
        float components[4] = {};
        runtime->get_uniform_value_float(control.var, components, control.count);
        if (ImGui::DragFloat2(label.c_str(), components, 0.001f))
            runtime->set_uniform_value_float(control.var, components, control.count);
    }
    else if (control.is_float)
    {
        float value = 0.0f;
        runtime->get_uniform_value_float(control.var, &value, 1);

        const bool moved = has_range ? ImGui::SliderFloat(label.c_str(), &value, lo, hi,
                                                          (hi - lo) > 0.5f ? "%.2f" : "%.3f")
                                     : ImGui::DragFloat(label.c_str(), &value, 0.001f);
        if (moved)
            runtime->set_uniform_value_float(control.var, &value, 1);
    }
    else
    {
        int32_t stored = 0;
        runtime->get_uniform_value_int(control.var, &stored, 1);

        int value = static_cast<int>(stored);
        const bool picker = !items.empty() || ui_type == "combo" || ui_type == "list" || ui_type == "radio";

        if (picker)
        {
            const std::string packed = pack_items(items);
            if (!packed.empty() && ImGui::Combo(label.c_str(), &value, packed.c_str()))
            {
                const int32_t number = value;
                runtime->set_uniform_value_int(control.var, &number, 1);
            }
        }
        else if (has_range)
        {
            if (ImGui::SliderInt(label.c_str(), &value, static_cast<int>(lo), static_cast<int>(hi)))
            {
                const int32_t number = value;
                runtime->set_uniform_value_int(control.var, &number, 1);
            }
        }
        else if (stored == 0 || stored == 1)
        {
            // An unannotated int holding 0 or 1 is a bool: ReShade stores a bool in four bytes and reports the same
            // format as an int, so this is the only signal available for it.
            bool value_bool = stored != 0;
            if (ImGui::Checkbox(label.c_str(), &value_bool))
                runtime->set_uniform_value_bool(control.var, &value_bool, 1);
        }
        else if (ImGui::DragInt(label.c_str(), &value))
        {
            const int32_t number = value;
            runtime->set_uniform_value_int(control.var, &number, 1);
        }
    }

    if (!tip.empty())
        ImGui::SetItemTooltip("%s", tip.c_str());
}

void draw_reflection(effect_runtime *runtime)
{
    if (!sub_section("Effect Controls - Advanced"))
        return;

    if (g.look_controls.empty())
    {
        text_wrapped(kBad, "No pack effect has enumerated a labelled control yet: enable an HC effect, then reload.");
        sub_end();
        return;
    }

    ImGui::TextDisabled("%d labelled controls across the loaded pack", static_cast<int>(g.look_controls.size()));

    for (std::size_t order = 0; order < hc::kRecommendedCount; ++order)
    {
        const std::string effect = std::string(hc::kRecommendedOrder[order]) + ".fx";

        bool present = false;
        for (const look_control &control : g.look_controls)
            if (same_effect(control.effect, effect))
            {
                present = true;
                break;
            }

        if (!present)
            continue;

        const std::string title = technique_label(hc::kRecommendedOrder[order]);
        ImGui::PushID(title.c_str());
        if (ImGui::CollapsingHeader(title.c_str()))
        {
            std::string category;

            for (const look_control &control : g.look_controls)
            {
                if (!same_effect(control.effect, effect))
                    continue;

                const std::string declared = annotation_text(runtime, control.var, "ui_category");
                if (!declared.empty() && declared != category)
                {
                    category = declared;
                    ImGui::TextDisabled("%s", category.c_str());
                }

                draw_reflected_control(runtime, control);
            }
        }
        ImGui::PopID();
    }

    text_dim_wrapped("Drawn from each shader's own annotations: a control the pack gains shows up here without the "
                     "add-on knowing its name.");

    sub_end();
}

// ---------------------------------------------------------------------------------------- panel


void draw_stack_check(effect_runtime *runtime)
{
    sub_section("Stack Check - Advanced");

    const int link = link_index();

    if (g.techniques.empty())
        ImGui::TextColored(kBad, "No HC techniques are loaded.");
    else if (link < 0)
        ImGui::TextColored(kBad, "HC Camera Link is not loaded: the rest of the pack runs on fallbacks.");
    else
    {
        if (!g.techniques[link].enabled)
            ImGui::TextColored(kBad, "HC Camera Link is disabled: the rest of the pack runs on fallbacks.");
        if (link != 0)
            ImGui::TextColored(kNotice, "HC Camera Link is technique %d, not first.", link + 1);
        if (g.techniques[link].enabled && link == 0)
            ImGui::TextColored(kGood, "The link is first and enabled.");
    }

    ImGui::Spacing();

    // One checkbox per technique: the pack's effects are meant to be switched from one place, and a user
    // hunting for HC_DoF in a list of forty effects is the reason this exists.
    for (technique_row &row : g.techniques)
    {
        // Read the live state, not the one captured at rebuild: a technique can be switched in ReShade's own list or
        // by a preset load, and a checkbox showing the old value would restore it on the next click.
        bool enabled = runtime->get_technique_state(row.handle);
        row.enabled = enabled;

        const std::string label = technique_label(row.name);
        if (ImGui::Checkbox(label.c_str(), &enabled))
        {
            runtime->set_technique_state(row.handle, enabled);
            row.enabled = enabled;
        }
    }

    ImGui::Spacing();
    ImGui::BeginDisabled(g.techniques.empty());
    if (ImGui::Button("Apply Recommended Order"))
        apply_recommended_order(runtime);
    ImGui::EndDisabled();

    // The tooltip belongs to the button it describes; placed after SameLine it attaches to Re-check instead.
    ImGui::SetItemTooltip("Reorders only the HC techniques, inside the slots they already occupy.");

    ImGui::SameLine();
    if (ImGui::Button("Re-check"))
        g.dirty = true;
    sub_end();

}

void draw_lens_presets(effect_runtime *runtime)
{
    sub_section("Lens Presets - Advanced");

    if (g.lens.empty())
    {
        ImGui::TextColored(kBad, "HC Camera Link is not loaded, so there is nothing to write to.");
    }
    else
    {
        const int chosen = file_combo("File", g.lens_files, g.selected_lens);
        if (chosen >= 0 && chosen != g.selected_lens)
        {
            g.selected_lens = chosen;
            reshade::set_config_value(runtime, "HC_PHOTOTOOLS_HELPER", "SelectedLens",
                                      g.lens_files[chosen].c_str());
        }

        ImGui::BeginDisabled(g.selected_lens < 0);
        if (ImGui::Button("Apply"))
        {
            hc::lens lens;
            std::string error;
            const std::filesystem::path path = lens_directory() / g.lens_files[g.selected_lens];

            if (!hc::load_lens(path, lens, error))
                set_message(error);
            else if (apply_lens(runtime, lens))
                set_message("Applied " + lens.name + " from " + path.filename().string() + ".");
        }
        ImGui::EndDisabled();

        ImGui::SameLine();
        if (ImGui::Button("Reload List"))
        {
            refresh_lens_files();
            set_message("Re-read LensPresets.");
        }

        ImGui::Spacing();
        ImGui::InputText("Name", g.save_name, sizeof(g.save_name));
        if (ImGui::IsItemActive())
            runtime->block_input_next_frame();   // the name is typed, not played

        if (ImGui::Button("Save Lens Preset"))
        {
            std::string error;
            const std::string stem = sanitise_name(g.save_name);
            const std::string file = stem + ".ini";
            const hc::lens current = capture_current(runtime, stem.c_str());

            if (!hc::save_lens(lens_directory() / file, current.name, "HC_CameraLink.fx",
                               current.entries, error))
            {
                set_message(error);
            }
            else
            {
                refresh_lens_files();

                // Select what was just written, rather than leaving the panel pointing at whatever was
                // selected before and making the user hunt for the file they created.
                for (std::size_t i = 0; i < g.lens_files.size(); ++i)
                    if (g.lens_files[i] == file)
                    {
                        g.selected_lens = static_cast<int>(i);
                        break;
                    }

                set_message("Wrote LensPresets/" + file + ".");
            }
        }

        ImGui::SetItemTooltip("Writes the link's current controls as a lens file. It is a text file next "
                              "to this add-on; hand editing is expected.");

        ImGui::Spacing();
        ImGui::Separator();

        // The FOV link lives here rather than in the status section because it *drives* the lens: with it on,
        // the focal length above is no longer the user's to set.
        // The link publishes a preset lens from its own table and ignores FocalLength while it does, so a FOV link
        // that only writes FocalLength cannot move the image. It is offered only in Manual.
        const int lens_row = read_int_default(runtime, lookup_uniform("HC_CameraLink.fx", "LensPreset"), 0);
        const bool fov_can_drive = (lens_row == 0);

        ImGui::BeginDisabled(g.igcs_fov == 0 || !fov_can_drive);
        if (ImGui::Checkbox("Follow the game's FOV", &g.fov_follow))
        {
            // Re-calibrate to whatever the lens is at the moment it is switched on, whichever direction.
            g.fov_ref_degrees = 0.0f;
            g.fov_ref_focal   = 0.0f;
        }
        ImGui::EndDisabled();
        ImGui::SetItemTooltip("Ties the focal length to the field of view IGCS Connector reports, so zooming "
                              "the game's camera zooms the optics. The lens as it stands when this is switched "
                              "on is the reference; the Focal Length control is driven while it is on.");

        if (!fov_can_drive)
            text_dim_wrapped("Lens Preset is not Manual: the link publishes its own lens, so the FOV link cannot "
                             "drive it. Choose Manual to use this.");

        float degrees = 0.0f;
        if (g.igcs_fov == 0)
            ImGui::TextDisabled("IGCS Connector not found: it is the only thing that reports the game's FOV.");
        else if (!game_fov(runtime, degrees))
            ImGui::TextDisabled("IGCS Connector is loaded, but no camera tool is connected yet.");
        else if (g.fov_follow && g.fov_ref_focal > 0.0f)
            ImGui::TextDisabled("%.1f deg now; %.1f mm at %.1f deg is the reference.",
                                degrees, g.fov_ref_focal, g.fov_ref_degrees);
        else
            ImGui::TextDisabled("%.1f deg.", degrees);

    }

    sub_end();
}

void draw_looks(effect_runtime *runtime)
{
    sub_section("Looks - Advanced");

    // How much of the pack a look reaches, so "nothing applied" is never a mystery when an effect is not
    // installed or its uniforms have not been enumerated yet.
    int effect_count = 0;
    for (std::size_t i = 0; i < g.look_controls.size(); ++i)
        if (i == 0 || g.look_controls[i].effect != g.look_controls[i - 1].effect)
            ++effect_count;

    ImGui::TextDisabled("%d controls across %d effects", static_cast<int>(g.look_controls.size()), effect_count);

    // A look applies when it is chosen, like every other selector in this panel. The explicit None is index 0, so
    // "apply nothing" is a choice a person can make rather than a file they have to avoid. The separate Apply
    // button is gone with it: two clicks for one state change was the inconsistency.
    std::vector<std::string> look_options;
    look_options.push_back("None");
    look_options.insert(look_options.end(), g.look_files.begin(), g.look_files.end());

    const int chosen_look = file_combo("File##look", look_options, g.selected_look + 1);
    if (chosen_look >= 0 && chosen_look != g.selected_look + 1)
    {
        g.selected_look = chosen_look - 1;

        if (chosen_look == 0)
        {
            set_message("No look applied: the pack is as the shaders hold it.");
        }
        else
        {
            std::vector<hc::preset_entry> entries;
            std::string name;
            std::string error;
            const std::filesystem::path path = look_directory() / g.look_files[g.selected_look];

            if (!hc::load_preset(path, entries, name, error))
                set_message(error);
            else
                apply_look(runtime, entries);
        }
    }

    if (ImGui::Button("Reload List##look"))
    {
        refresh_look_files();
        set_message("Re-read Looks.");
    }

    ImGui::Spacing();
    ImGui::InputText("Save As", g.look_name, sizeof(g.look_name));
    if (ImGui::IsItemActive())
        runtime->block_input_next_frame();   // the name is typed, not played

    if (ImGui::Button("Save Look"))
    {
        std::string error;
        const std::string stem = sanitise_name(g.look_name);
        const std::string file = stem + ".ini";
        const std::vector<hc::preset_entry> entries = capture_look(runtime);

        if (entries.empty())
        {
            set_message("Nothing to save: no HC effect has enumerated a labelled control yet.");
        }
        else if (!hc::save_preset(look_directory() / file, stem, entries, error))
        {
            set_message(error);
        }
        else
        {
            refresh_look_files();

            for (std::size_t i = 0; i < g.look_files.size(); ++i)
                if (g.look_files[i] == file)
                    g.selected_look = static_cast<int>(i);

            set_message("Wrote Looks/" + file + " (" + std::to_string(entries.size()) + " controls).");
        }
    }

    ImGui::SetItemTooltip("Saves every labelled control of the pack as a ReShade preset: a section per "
                          "effect, one line per uniform. ReShade itself can load the file too.");
    sub_end();

}

void draw_status(effect_runtime *runtime)
{
    sub_section("Status - Advanced");

    for (const resolved_control &control : g.status)
    {
        const std::string label = std::string(control.spec->effect) + " / " + control.spec->uniform;

        if (control.spec->kind == hc::type::boolean)
        {
            bool value = false;
            runtime->get_uniform_value_bool(control.var, &value, 1);
            ImGui::Text("%s = %s", label.c_str(), value ? "on" : "off");
        }
        else
        {
            int32_t value = 0;
            runtime->get_uniform_value_int(control.var, &value, 1);
            ImGui::Text("%s = %d", label.c_str(), value);
        }
    }

    if (g.status.empty())
        ImGui::TextUnformatted("Neither the chromatic aberration nor the coating is loaded.");

    text_dim_wrapped("Follow Lens Preset off, or Coating Era on Manual, means those effects ignore "
                     "the lens and use their own sliders.");

    ImGui::Spacing();
    ImGui::Spacing();

    // Not an apology for a limitation any more: the drawing path works, these are simply not built yet.
    text_dim_wrapped("Viewport overlays (DoF ruler, frame guides) are not built yet - the drawing path they need "
                     "works now, so this is scheduling rather than a limitation.");

    ImGui::Checkbox("Camera line in the OSD", &g.osd);
    ImGui::SetItemTooltip("Adds focal length, aperture, ISO and exposure compensation to ReShade's "
                          "on-screen display. Read-only.");

    sub_end();
}

void draw_panel(effect_runtime *runtime)
{
    if (runtime == nullptr)
        return;


    // Never rebuild from here. The panel draws while ReShade is inside its own frame, and a rebuild enumerates every
    // effect and texture in the runtime - doing that between two ImGui calls is how this add-on took the game down.
    // The present hook does the same work a frame later, on its own thread of control.
    if (g.dirty || g.runtime != runtime)
    {
        g.runtime = runtime;
        g.dirty = true;
    }


    // Every handle this panel reads is dead until rebuild() has re-resolved it, and rebuild() is driven from the
    // present hook, not from here. Drawing in between is what a post-reload crash looks like.
    if (g.dirty)
    {
        ImGui::TextDisabled("The effects reloaded: re-reading them...");
        return;
    }

    const float panel_w = content_width();


    // Five groups, in the order the frame travels: the rig, what it sees, the glass, the filters, the grade, then
    // the machinery. Thirteen collapsing headers made a person hunt through accordions, and a selector one group
    // away from its own preview was the same problem wearing a different hat.
    if (begin_section("Body and Sensor", true))
    {
        ImGui::PushID("body_sensor");
        draw_body(runtime);
        draw_sensor(runtime, panel_w);
        ImGui::PopID();
        end_section();
    }

    if (begin_section("Lens and Optics", true))
    {
        ImGui::PushID("lens_optics");
        draw_lens_section(runtime, panel_w);
        draw_optics(runtime);
        ImGui::PopID();
        end_section();
    }

    if (begin_section("Filters and Dirt", false))
    {
        ImGui::PushID("filters_dirt");
        draw_lens_filters(runtime);
        draw_dirt(runtime);
        ImGui::PopID();
        end_section();
    }

    if (begin_section("Mastering and Looks", true))
    {
        ImGui::PushID("mastering_looks");
        draw_mastering(runtime);
        draw_looks(runtime);
        ImGui::PopID();
        end_section();
    }

    if (begin_section("Diagnostics", false))
    {
        ImGui::PushID("diagnostics");
        draw_stack_check(runtime);
        draw_lens_presets(runtime);
        draw_status(runtime);
        draw_reflection(runtime);
        ImGui::PopID();
        end_section();
    }

    // The footer is outside the tabs on purpose: every section above writes uniforms, and since ReShade 5.8 a
    // write from an add-on does not mark the preset dirty, so a look that lives only in this panel evaporates on
    // the next preset switch. `save_current_preset` is the only way to make it stick, and it has to be the user's
    // decision - silently writing their preset file on every slider drag would be worse than forgetting.
    ImGui::Separator();

    // Which file the button is about to write. Without it, "save" is an act of faith in a folder full of .ini files.
    char preset_path[512] = {};
    runtime->get_current_preset_path(preset_path);
    const std::filesystem::path preset_file(preset_path);
    ImGui::TextDisabled("Preset: %s", preset_file.empty() ? "(none loaded)"
                                                          : preset_file.filename().string().c_str());

    ImGui::BeginDisabled(g.runtime == nullptr);
    if (ImGui::Button("Save ReShade Preset"))
    {
        runtime->save_current_preset();
        set_message("Saved the current preset, including anything this panel changed.");
    }
    ImGui::EndDisabled();


    if (!g.message.empty())
    {
        ImGui::Separator();
        ImGui::TextWrapped("%s", g.message.c_str());
    }
}

// ---------------------------------------------------------------------------------------- add-on

void on_init_effect_runtime(effect_runtime *runtime)
{
    // Deliberately nothing but bookkeeping. This event arrives when ReShade has a device and a swap chain, and it
    // arrives *before* the effects are compiled: every handle lookup here would be a question about an effect that
    // does not exist yet, which is a null module to ReShade and an immediate crash for the game. The handles come
    // from the reload event below, or from the first present after that.
    trace("event: init_effect_runtime");
    g.runtime = runtime;
    g.dirty = true;
}

void on_reloaded_effects(effect_runtime *runtime)
{
    trace("event: reloaded_effects");
    rebuild(runtime);
}

// ReShade's add-on settings page: a narrow scrolling column, so the sections stay collapsing headers there.
void draw_settings(effect_runtime *runtime)
{
    draw_panel(runtime);
}

// The add-on's own window (Overlay -> HC Phototools): one scrolling column of the same sections ReShade's settings
// page shows, which is the layout the mockup draws.
void draw_window(effect_runtime *runtime)
{
    draw_panel(runtime);
}

// One line of camera state in ReShade's OSD. Read-only, silent unless the link is loaded, and switchable, because
// the OSD is shared with ReShade and every other add-on and nobody wants a stranger's line in their frame counter.
void draw_osd(effect_runtime *runtime)
{
    if (runtime == nullptr)
        return;

    if (!g.osd || g.osd_focal == 0)
        return;

    // These handles were resolved for one runtime and die on a reload or a device reset. Until rebuild() has
    // re-resolved them, reading one is a call on an opaque id that no longer means anything.
    if (g.dirty || g.runtime != runtime)
        return;

    float focal = 0.0f, fstop = 0.0f, comp = 0.0f;
    int32_t iso = 0;

    runtime->get_uniform_value_float(g.osd_focal, &focal, 1);
    if (focal <= 0.0f)
        return;

    if (g.osd_fstop != 0)
        runtime->get_uniform_value_float(g.osd_fstop, &fstop, 1);
    if (g.osd_comp != 0)
        runtime->get_uniform_value_float(g.osd_comp, &comp, 1);
    if (g.osd_iso != 0)
        runtime->get_uniform_value_int(g.osd_iso, &iso, 1);

    ImGui::Text("%.0f mm  f/%.1f  ISO %d  %+.1f EV", focal, fstop, static_cast<int>(iso), comp);
}

// ---------------------------------------------------------------------------------------- fov link

// The game's field of view in degrees, straight out of IGCS Connector's named uniform. False when the connector
// is not installed, which is the normal case: nothing else in ReShade exposes the game's camera to a shader.
bool game_fov(effect_runtime *runtime, float &degrees)
{
    if (g.igcs_fov == 0)
        return false;

    float value = 0.0f;
    runtime->get_uniform_value_float(g.igcs_fov, &value, 1);

    // IGCS publishes the uniform whether or not a camera tool is driving it, and a zero would divide the lens by
    // zero. Anything outside this range is a camera that is not connected yet rather than a real field of view.
    if (!(value > 1.0f && value < 179.0f))
        return false;

    degrees = value;
    return true;
}

// Keep the lens focal length tied to the game's field of view.
//
// The conversion is a *ratio*, not an absolute. `focal = gate_height / 2 / tan(fov / 2)` would need the sensor
// gate in millimetres - which the link keeps in a texture an add-on cannot read - and it would need to know
// whether IGCS reports the vertical or the horizontal field. The ratio between two focals at two fields needs
// neither: for a fixed gate, focal * tan(fov / 2) is constant. So the pair measured when the user switches this on
// is the whole calibration, and moving the game's FOV afterwards moves the lens exactly as racking a zoom would.
void update_fov_link(effect_runtime *runtime)
{
    if (!g.fov_follow || g.osd_focal == 0)
        return;

    // Same rule as the OSD: a handle that has not been re-resolved for this runtime is not a handle.
    if (g.dirty || g.runtime != runtime)
        return;

    float degrees = 0.0f;
    if (!game_fov(runtime, degrees))
        return;

    const double kDegToHalfRad = 3.14159265358979323846 / 360.0;

    if (g.fov_ref_degrees <= 0.0f || g.fov_ref_focal <= 0.0f)
    {
        // The first frame after the switch: the lens as it stands is the calibration point.
        float focal = 0.0f;
        runtime->get_uniform_value_float(g.osd_focal, &focal, 1);

        g.fov_ref_degrees = degrees;
        g.fov_ref_focal   = focal;
        return;
    }

    const double reference = std::tan(static_cast<double>(g.fov_ref_degrees) * kDegToHalfRad);
    const double current   = std::max(std::tan(static_cast<double>(degrees) * kDegToHalfRad), 1e-4);

    const float target = static_cast<float>(static_cast<double>(g.fov_ref_focal) * reference / current);

    float actual = 0.0f;
    runtime->get_uniform_value_float(g.osd_focal, &actual, 1);

    // Only on a real change: writing a uniform every frame is cheap but pointless, and it makes the value
    // impossible to inspect in the panel while the camera is still.
    if (std::fabs(target - actual) > 0.01f)
        runtime->set_uniform_value_float(g.osd_focal, &target, 1);
}

// Present fires once per frame whether or not the overlay is open, which is what a link that follows the camera
// needs: closing the panel must not freeze the lens at the last field of view it saw.
void on_present(effect_runtime *runtime)
{
    // Effects compile over several frames, and this event runs in between them: a rebuild that starts early reads
    // effects that are still being built. So the panel waits for the technique count to stop changing and then for
    // a moment of quiet, which is the cheap version of a lock this API does not offer.
    const std::size_t effects = count_effects(runtime);

    if (effects != 0 && effects == s_effects_seen)
        s_effects_stable = std::min(s_effects_stable + 1, kSettleFrames);
    else
        s_effects_stable = 0;
    s_effects_seen = effects;

    if (g.dirty && s_effects_stable >= kSettleFrames)
        rebuild(runtime);

    update_fov_link(runtime);
}

// Everything that talks to ReShade, in the order ReShade documents: the add-on first, then events, then overlays.
// `register_overlay(nullptr, ...)` is the Add-ons tab, a named overlay is a window of its own, and "OSD" appends a
// line to the one ReShade already draws. Three surfaces, one panel body.
bool register_surfaces(HMODULE addon_module, HMODULE reshade_module)
{
    if (!reshade::register_addon(addon_module, reshade_module))
        return false;

    g.module = addon_module;

    reshade::register_event<reshade::addon_event::init_effect_runtime>(on_init_effect_runtime);
    reshade::register_event<reshade::addon_event::reshade_reloaded_effects>(on_reloaded_effects);
    reshade::register_event<reshade::addon_event::reshade_present>(on_present);

    reshade::register_overlay(nullptr, draw_settings);
    reshade::register_overlay("Phototools Helper", draw_window);
    reshade::register_overlay("OSD", draw_osd);
    return true;
}

} // namespace

extern "C" __declspec(dllexport) const char *NAME = "HC Phototools Helper";
extern "C" __declspec(dllexport) const char *DESCRIPTION =
    "Lens presets and stack checks for the HC phototools pack. Requires ReShade 6.8+ with add-on support. "
    "Single-player titles only.";

// DllMain runs under the loader lock, where allocating, touching the filesystem or calling into ReShade is a
// hazard rather than a shortcut. ReShade calls these two immediately after the load and before the unload, which
// is the window they exist for: the registration lives here, and DllMain keeps only the module handle.
extern "C" __declspec(dllexport) bool AddonInit(HMODULE addon_module, HMODULE reshade_module)
{
    return register_surfaces(addon_module, reshade_module);
}

extern "C" __declspec(dllexport) void AddonUninit(HMODULE addon_module, HMODULE reshade_module)
{
    reshade::unregister_addon(addon_module, reshade_module);
}

BOOL APIENTRY DllMain(HMODULE hModule, DWORD reason, LPVOID)
{
    // The handle is kept here because addon_directory() may be asked for it before AddonInit has run; nothing
    // else belongs under the loader lock.
    if (reason == DLL_PROCESS_ATTACH)
        g.module = hModule;
    return TRUE;
}
