/*==============================================================================

    shader_source.h - the two profile tables the pack keeps in its shader source, read by the add-on.

    The shader can answer "what gate does this body have" and "what glass is this body sold with" because those are
    compile-time tables beside it. The add-on cannot ask the shader - a uniform is a number, not a table, and the one
    texture that carries the resolved body index cannot be read back - so it reads the same source the shader does.

    That is deliberately not a second copy of the data: the file is the shader's own, the parse is checked against it,
    and a body added to the table appears here without an edit. Where the file cannot be found the caller keeps its
    previous behaviour, which is the honest "gate from body" rather than a made-up number.

    Rows are in the shader's own order. HC_CAM_GATE is one row per body (Neutral first); HC_BODY_LENS maps a body row
    to the lens row it is sold with. HC_BODY_ROW_FROM_ITEM(i) is (i - 2) and HC_LENS_ROW_FROM_ITEM(i) is (i - 1) -
    both read from the source above, not guessed here.

==============================================================================*/

#pragma once

#include <reshade.hpp>

#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <sstream>
#include <string>
#include <vector>

namespace hc {

struct body_gate
{
    float width_mm = 0.0f;
    float height_mm = 0.0f;
};

inline std::string read_whole_file(const std::filesystem::path &path)
{
    std::ifstream file(path, std::ios::binary);
    if (!file)
        return std::string();

    std::ostringstream stream;
    stream << file.rdbuf();
    return stream.str();
}

// ReShade's own list of effect search paths, which is where the pack's headers live. The entries are written as
// Windows paths ('\\' separators, often ending in '\\**' for recursion) and may be separated by ';' or ','.
inline std::filesystem::path find_shader_file(reshade::api::effect_runtime *runtime, const char *file_name)
{
    if (runtime == nullptr)
        return {};

    char        paths[4096] = {};
    std::size_t size = sizeof(paths);
    if (!reshade::get_config_value(runtime, "GENERIC", "EffectSearchPaths", paths, &size))
        return {};

    std::string joined(paths);
    std::string entry;

    const auto try_entry = [&](std::string candidate) -> std::filesystem::path
    {
        while (!candidate.empty() && (candidate.back() == '*' || candidate.back() == '\\' || candidate.back() == '/'))
            candidate.pop_back();

        if (candidate.empty())
            return {};

        std::filesystem::path base(candidate);

        // Both layouts a pack can be installed in: the folder itself, and one level down under its own name.
        for (const std::filesystem::path &option : { base / file_name, base / "HCamphicsPhotoTools" / file_name })
        {
            std::error_code ec;
            if (std::filesystem::is_regular_file(option, ec))
                return option;
        }

        return {};
    };

    for (const char letter : joined)
    {
        if (letter == ';' || letter == ',')
        {
            const std::filesystem::path found = try_entry(entry);
            if (!found.empty())
                return found;
            entry.clear();
            continue;
        }

        entry.push_back(letter);
    }

    return try_entry(entry);
}

// `static const float4 HC_CAM_GATE[N] = { float4(w, h, pitch, crosstalk), ... };` - the first two floats of each row.
inline bool read_body_gates(const std::string &source, std::vector<body_gate> &out)
{
    out.clear();

    const std::size_t table = source.find("HC_CAM_GATE[");
    if (table == std::string::npos)
        return false;

    std::size_t at = source.find('{', table);
    if (at == std::string::npos)
        return false;

    while (true)
    {
        at = source.find("float4(", at);
        if (at == std::string::npos)
            break;

        const std::size_t close = source.find(')', at);
        if (close == std::string::npos)
            break;

        // Stop at the end of this table: the next table's rows are not this one's.
        const std::size_t end = source.find("};", table);
        if (end != std::string::npos && close > end)
            break;

        const std::string row = source.substr(at + 7, close - at - 7);

        float width = 0.0f, height = 0.0f;
        if (std::sscanf(row.c_str(), " %f , %f", &width, &height) == 2 && width > 0.0f && height > 0.0f)
            out.push_back({ width, height });

        at = close;
    }

    return !out.empty();
}

struct lens_profile
{
    float focal_mm = 0.0f;
    float fnumber = 0.0f;
};

// `static const float4 HC_PROFILE_A[N] = { float4(focal, f-number, max, cat-eye), ... };` - the first two floats of
// each row, which are the numbers the link publishes for that lens. Row 0 is Manual, so it matches the sliders.
inline bool read_lens_profiles(const std::string &source, std::vector<lens_profile> &out)
{
    out.clear();

    const std::size_t table = source.find("HC_PROFILE_A[");
    if (table == std::string::npos)
        return false;

    const std::size_t end = source.find("};", table);
    std::size_t at = source.find('{', table);
    if (end == std::string::npos || at == std::string::npos)
        return false;

    while (at < end)
    {
        at = source.find("float4(", at);
        if (at == std::string::npos || at > end)
            break;

        const std::size_t close = source.find(')', at);
        if (close == std::string::npos || close > end)
            break;

        const std::string row = source.substr(at + 7, close - at - 7);

        float focal = 0.0f, fnumber = 0.0f;
        if (std::sscanf(row.c_str(), " %f , %f", &focal, &fnumber) == 2 && focal > 0.0f && fnumber > 0.0f)
            out.push_back({ focal, fnumber });

        at = close;
    }

    return !out.empty();
}

// `static const int HC_BODY_LENS[HC_CAM_PROFILE_COUNT] = { 0, 1, ... };` - one lens row per body row.
inline bool read_body_lenses(const std::string &source, std::vector<int> &out)
{
    out.clear();

    const std::size_t table = source.find("HC_BODY_LENS[");
    if (table == std::string::npos)
        return false;

    std::size_t at = source.find('{', table);
    const std::size_t end = source.find("};", at);
    if (at == std::string::npos || end == std::string::npos)
        return false;

    ++at;
    while (at < end)
    {
        // Commas separate rows: HC_BODY_LENS is written `{ 0, 11, 11, 3, ... }` on one line, so treating anything
        // that is not a digit as a terminator returned a single element and silently disabled body->lens resolution
        // for every body but the first.
        while (at < end && (source[at] == ' ' || source[at] == '\n' || source[at] == '\r' ||
                            source[at] == '\t' || source[at] == ','))
            ++at;

        if (at >= end || source[at] == '}' || source[at] == '/')
            break;

        if (source[at] < '0' || source[at] > '9')
            break;

        int value = 0;
        while (at < end && source[at] >= '0' && source[at] <= '9')
            value = value * 10 + (source[at++] - '0');

        out.push_back(value);
    }

    return !out.empty();
}

} // namespace hc
