/*==============================================================================

    shader_source.h - locating the pack's shader source from inside an add-on.

    The shader can answer "what gate does this body have" and "what glass is that body sold with" because those are
    compile-time tables beside it. An add-on cannot ask the shader - a uniform is a number, not a table, and the one
    texture carrying the resolved body index cannot be read back - so it reads the same source the shader does.

    That is deliberately not a second copy of the data: it is the shader's own file, and shader_tables.h parses it in
    a form that _dev/tools/addon_tables_test.cpp checks against the shipped shaders.

    Discovery, in order:
      1. ReShade's own EffectSearchPaths from [GENERAL] (relative entries resolve against the game executable);
      2. the two layouts the pack ships in, beside that executable.
    When nothing is found the caller keeps its previous answer instead of inventing a number.

==============================================================================*/

#pragma once

#include <reshade.hpp>

#include <cstddef>
#include <filesystem>
#include <fstream>
#include <sstream>
#include <string>

#include "shader_tables.h"

namespace hc {

inline std::string read_whole_file(const std::filesystem::path &path)
{
    std::ifstream file(path, std::ios::binary);
    if (!file)
        return std::string();

    std::ostringstream stream;
    stream << file.rdbuf();
    return stream.str();
}

inline std::filesystem::path find_shader_file(reshade::api::effect_runtime *runtime, const char *file_name)
{
    if (runtime == nullptr)
        return {};

    // [GENERAL], not [GENERIC]. Getting that wrong is what made this reader find nothing at all for a day.
    char        paths[4096] = {};
    std::size_t size = sizeof(paths);
    if (!reshade::get_config_value(runtime, "GENERAL", "EffectSearchPaths", paths, &size))
        return {};

    // Relative entries (`.\reshade-shaders\Shaders\**`) are relative to the game's executable, which is the process
    // image; an add-on has no other anchor.
    wchar_t     exe_path[MAX_PATH * 2] = {};
    const DWORD exe_length = GetModuleFileNameW(nullptr, exe_path, static_cast<DWORD>(std::size(exe_path)));
    const std::filesystem::path exe_dir = exe_length != 0
        ? std::filesystem::path(std::wstring(exe_path, exe_length)).parent_path()
        : std::filesystem::path();

    const auto try_base = [&](std::string candidate) -> std::filesystem::path
    {
        while (!candidate.empty() &&
               (candidate.back() == '*' || candidate.back() == '\\' || candidate.back() == '/'))
            candidate.pop_back();

        if (candidate.empty())
            return {};

        std::filesystem::path base(candidate);
        if (base.is_relative() && !exe_dir.empty())
            base = exe_dir / base;

        // Both layouts a pack can be installed in: the folder itself, and one level down under its own name.
        for (const std::filesystem::path &option : { base / file_name, base / "HCamphicsPhotoTools" / file_name })
        {
            std::error_code ec;
            if (std::filesystem::is_regular_file(option, ec))
                return option;
        }

        return {};
    };

    std::string entry;

    for (const char letter : std::string(paths))
    {
        if (letter == ';' || letter == ',')
        {
            if (const std::filesystem::path found = try_base(entry); !found.empty())
                return found;
            entry.clear();
            continue;
        }

        entry.push_back(letter);
    }

    if (const std::filesystem::path found = try_base(entry); !found.empty())
        return found;

    // No usable config entry: try where the pack actually ships, relative to the executable.
    if (!exe_dir.empty())
    {
        for (const std::filesystem::path &base : { exe_dir / "reshade-shaders" / "Shaders" / "HCamphicsPhotoTools",
                                                   exe_dir / "reshade-shaders" / "Shaders" })
        {
            std::error_code ec;
            if (std::filesystem::is_regular_file(base / file_name, ec))
                return base / file_name;
        }
    }

    return {};
}

} // namespace hc
