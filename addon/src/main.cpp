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
#include <cstdio>
#include <cstring>
#include <filesystem>
#include <string>
#include <vector>

#include "hc_controls.h"
#include "lens_file.h"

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

    int         selected_lens = -1;
    char        save_name[64] = "My lens";
    std::string message;
    bool        dirty = true;
};

state g;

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

void rebuild(effect_runtime *runtime)
{
    g.runtime = runtime;
    g.lens.clear();
    g.status.clear();
    g.techniques.clear();
    g.dirty = false;

    if (runtime == nullptr)
        return;

    // Handles only live until the next reload. This runs from init and from reshade_reloaded_effects, and
    // every handle is re-derived here rather than held across frames.
    for (const hc::control &spec : hc::kLensControls)
    {
        const effect_uniform_variable var = runtime->find_uniform_variable(spec.effect, spec.uniform);
        if (var != 0)
            g.lens.push_back({ &spec, var });
    }

    for (const hc::control &spec : hc::kStatusControls)
    {
        const effect_uniform_variable var = runtime->find_uniform_variable(spec.effect, spec.uniform);
        if (var != 0)
            g.status.push_back({ &spec, var });
    }

    effect_runtime *self = runtime;
    runtime->enumerate_techniques(nullptr, [self](effect_runtime *, effect_technique technique) {
        char name[256] = {};
        std::size_t size = sizeof(name);
        self->get_technique_name(technique, name, &size);

        std::string text(name, size > 1 ? size - 1 : 0);
        if (!has_prefix(text, "HC_"))
            return;

        g.techniques.push_back({ technique, std::move(text), self->get_technique_state(technique) });
    });

    refresh_lens_files();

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

    rebuild_controls(runtime);
    refresh_look_files();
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

    effect_runtime *self = runtime;

    for (std::size_t i = 0; i < hc::kRecommendedCount; ++i)
    {
        // The technique names in the recommended order are the effect file stems, so the effect a look writes to
        // is one suffix away. A pack that grows an effect grows this list with the same edit.
        const std::string effect = std::string(hc::kRecommendedOrder[i]) + ".fx";

        self->enumerate_uniform_variables(effect.c_str(), [self, effect](effect_runtime *,
                                                                        effect_uniform_variable var) {
            char label[128] = {};

            if (!self->get_annotation_string_from_uniform_variable(var, "ui_label", label))
                return;

            char name[128] = {};
            self->get_uniform_variable_name(var, name);

            format   base   = format::unknown;
            uint32_t rows   = 1;
            uint32_t cols   = 1;
            uint32_t length = 1;
            self->get_uniform_variable_type(var, &base, &rows, &cols, &length);

            const uint32_t count = rows * cols * length;
            if (count == 0 || count > 4)
                return;   // a matrix uniform is not something a look should carry

            // Everything that is not a float is treated as a 32-bit integer, which covers bools: ReShade stores a
            // bool uniform in four bytes, so 0 and 1 read back as false and true.
            const bool floats = is_float_format(base) || base == format::unknown;
            if (!floats && count != 1)
                return;

            g.look_controls.push_back({ effect, name, var, count, floats });
        });
    }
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
        const effect_uniform_variable var = runtime->find_uniform_variable(entry.section.c_str(),
                                                                          entry.key.c_str());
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

        const uint32_t count  = std::max<uint32_t>(rows * cols * length, 1);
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

    runtime->enumerate_techniques(nullptr, [&](effect_runtime *, effect_technique technique) {
        for (const technique_row &row : g.techniques)
            if (row.handle == technique)
            {
                slots.push_back(all.size());
                break;
            }

        all.push_back(technique);
    });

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

    for (const resolved_control &control : g.lens)
    {
        // A saved lens is a manual configuration: capturing the built-in preset index would produce a file that
        // overrides its own values the moment it is applied.
        if (std::strcmp(control.spec->uniform, "LensPreset") == 0)
        {
            lens.entries.push_back({ control.spec->uniform, "0" });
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


// ---------------------------------------------------------------------------------------- panel

const ImVec4 kBad    = ImVec4(1.00f, 0.45f, 0.40f, 1.00f);
const ImVec4 kNotice = ImVec4(1.00f, 0.80f, 0.35f, 1.00f);
const ImVec4 kGood   = ImVec4(0.55f, 0.90f, 0.60f, 1.00f);

void draw_panel(effect_runtime *runtime)
{
    if (runtime == nullptr)
        return;

    if (g.dirty || g.runtime != runtime)
        rebuild(runtime);

    ImGui::TextUnformatted("HC Phototools Helper");
    ImGui::Separator();

    // ---- the pack's order and state
    if (ImGui::CollapsingHeader("Stack", ImGuiTreeNodeFlags_DefaultOpen))
    {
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
            bool enabled = row.enabled;
            if (ImGui::Checkbox(row.name.c_str(), &enabled))
            {
                runtime->set_technique_state(row.handle, enabled);
                row.enabled = enabled;
            }
        }

        ImGui::Spacing();
        ImGui::BeginDisabled(g.techniques.empty());
        if (ImGui::Button("Apply recommended order"))
            apply_recommended_order(runtime);
        ImGui::EndDisabled();
        ImGui::SameLine();
        if (ImGui::Button("Re-check"))
            g.dirty = true;

        ImGui::SetItemTooltip("Reorders only the HC techniques, inside the slots they already occupy.");
    }

    // ---- lens presets
    if (ImGui::CollapsingHeader("Lens", ImGuiTreeNodeFlags_DefaultOpen))
    {
        if (g.lens.empty())
        {
            ImGui::TextColored(kBad, "HC Camera Link is not loaded, so there is nothing to write to.");
        }
        else
        {
            const std::string preview =
                (g.selected_lens >= 0 && g.selected_lens < static_cast<int>(g.lens_files.size()))
                    ? g.lens_files[g.selected_lens]
                    : std::string("(no files in LensPresets)");

            if (ImGui::BeginCombo("File", preview.c_str()))
            {
                for (std::size_t i = 0; i < g.lens_files.size(); ++i)
                {
                    const bool selected = static_cast<int>(i) == g.selected_lens;
                    if (ImGui::Selectable(g.lens_files[i].c_str(), selected))
                    {
                        g.selected_lens = static_cast<int>(i);
                        reshade::set_config_value(runtime, "HC_PHOTOTOOLS_HELPER", "SelectedLens",
                                                  g.lens_files[i].c_str());
                    }
                }

                ImGui::EndCombo();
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
            if (ImGui::Button("Reload list"))
            {
                refresh_lens_files();
                set_message("Re-read LensPresets.");
            }

            ImGui::Spacing();
            ImGui::InputText("Name", g.save_name, sizeof(g.save_name));
            if (ImGui::IsItemActive())
                runtime->block_input_next_frame();   // the name is typed, not played

            if (ImGui::Button("Save current settings"))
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
        }
    }


    // ---- a look: every control of the pack in one file
    if (ImGui::CollapsingHeader("Look"))
    {
        // How much of the pack a look reaches, so "nothing applied" is never a mystery when an effect is not
        // installed or its uniforms have not been enumerated yet.
        int effect_count = 0;
        for (std::size_t i = 0; i < g.look_controls.size(); ++i)
            if (i == 0 || g.look_controls[i].effect != g.look_controls[i - 1].effect)
                ++effect_count;

        ImGui::TextDisabled("%d controls across %d effects", static_cast<int>(g.look_controls.size()), effect_count);

        const std::string preview =
            (g.selected_look >= 0 && g.selected_look < static_cast<int>(g.look_files.size()))
                ? g.look_files[g.selected_look]
                : std::string("(no files in Looks)");

        if (ImGui::BeginCombo("File##look", preview.c_str()))
        {
            for (std::size_t i = 0; i < g.look_files.size(); ++i)
                if (ImGui::Selectable(g.look_files[i].c_str(), static_cast<int>(i) == g.selected_look))
                    g.selected_look = static_cast<int>(i);

            ImGui::EndCombo();
        }

        ImGui::BeginDisabled(g.selected_look < 0);
        if (ImGui::Button("Apply look"))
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
        ImGui::EndDisabled();

        ImGui::SameLine();
        if (ImGui::Button("Reload list##look"))
        {
            refresh_look_files();
            set_message("Re-read Looks.");
        }

        ImGui::Spacing();
        ImGui::InputText("Look name", g.look_name, sizeof(g.look_name));
        if (ImGui::IsItemActive())
            runtime->block_input_next_frame();   // the name is typed, not played

        if (ImGui::Button("Save look"))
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
    }

    // ---- what the downstream effects are doing with the lens
    if (ImGui::CollapsingHeader("Status"))
    {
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

        ImGui::TextDisabled("Follow Lens Preset off, or Coating Era on Manual, means those effects ignore "
                            "the lens and use their own sliders.");
    }

    if (!g.message.empty())
    {
        ImGui::Separator();
        ImGui::TextWrapped("%s", g.message.c_str());
    }
}

// ---------------------------------------------------------------------------------------- add-on

void on_init_effect_runtime(effect_runtime *runtime)
{
    rebuild(runtime);
}

void on_reloaded_effects(effect_runtime *runtime)
{
    rebuild(runtime);
}

} // namespace

extern "C" __declspec(dllexport) const char *NAME = "HC Phototools Helper";
extern "C" __declspec(dllexport) const char *DESCRIPTION =
    "Lens presets and stack checks for the HC phototools pack. Requires ReShade 6.8+ with add-on support. "
    "Single-player titles only.";

BOOL APIENTRY DllMain(HMODULE hModule, DWORD reason, LPVOID)
{
    switch (reason)
    {
    case DLL_PROCESS_ATTACH:
        if (!reshade::register_addon(hModule))
            return FALSE;

        g.module = hModule;

        reshade::register_event<reshade::addon_event::init_effect_runtime>(on_init_effect_runtime);
        reshade::register_event<reshade::addon_event::reshade_reloaded_effects>(on_reloaded_effects);
        reshade::register_overlay(nullptr, draw_panel);
        break;

    case DLL_PROCESS_DETACH:
        reshade::unregister_addon(hModule);
        break;
    }

    return TRUE;
}
