/*==============================================================================

    shader_tables.h - the pack's compile-time tables, parsed from its own shader source.

    Split out from the file-discovery code so it can be compiled and tested WITHOUT ReShade, Windows or a GPU: a parser
    needs nothing but the text of the file. _dev/tools/addon_tables_test.cpp compiles this header against the shipped
    shaders and checks row counts and values, which is what keeps the parse honest.

    Rules both readers follow, because these tables annotate every row:
      1. strip comments first - one annotation contains "58/2", and a reader that stops at '/' reads one row;
      2. read the values between the braces, treating any non-digit as a separator;
      3. stop at the table's closing brace, so the next table's rows cannot leak in.

==============================================================================*/

#pragma once

#include <cstdio>
#include <cstddef>
#include <string>
#include <vector>

namespace hc {

struct body_gate
{
    float width_mm = 0.0f;
    float height_mm = 0.0f;
};

struct lens_profile
{
    float focal_mm = 0.0f;
    float fnumber = 0.0f;
};

// Both comment forms. HC_BODY_LENS puts `58/2` and `35/1.4` inside its row comments, so this is not cosmetic.
inline std::string strip_comments(const std::string &source)
{
    std::string out;
    out.reserve(source.size());

    for (std::size_t i = 0; i < source.size(); ++i)
    {
        if (source[i] == '/' && i + 1 < source.size() && source[i + 1] == '/')
        {
            while (i < source.size() && source[i] != '\n')
                ++i;
            out.push_back('\n');
            continue;
        }

        if (source[i] == '/' && i + 1 < source.size() && source[i + 1] == '*')
        {
            i += 2;
            while (i + 1 < source.size() && !(source[i] == '*' && source[i + 1] == '/'))
                ++i;
            ++i;
            continue;
        }

        out.push_back(source[i]);
    }

    return out;
}

// `static const float4 HC_CAM_GATE[N] = { float4(width, height, pitch, crosstalk), ... };`
inline bool read_body_gates(const std::string &raw, std::vector<body_gate> &out)
{
    out.clear();

    const std::string source = strip_comments(raw);
    const std::size_t table = source.find("HC_CAM_GATE[");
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

        float width = 0.0f, height = 0.0f;
        if (std::sscanf(row.c_str(), " %f , %f", &width, &height) == 2 && width > 0.0f && height > 0.0f)
            out.push_back({ width, height });

        at = close;
    }

    return !out.empty();
}

// `static const float4 HC_PROFILE_A[N] = { float4(focal, f-number, max, cat-eye), ... };` - row 0 is Manual.
inline bool read_lens_profiles(const std::string &raw, std::vector<lens_profile> &out)
{
    out.clear();

    const std::string source = strip_comments(raw);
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

// `static const int HC_BODY_LENS[N] = { 0, 11, ... };` - body row to lens row. Integers, comma separated, one per
// line with a trailing comment (hence strip_comments).
inline bool read_body_lenses(const std::string &raw, std::vector<int> &out)
{
    out.clear();

    const std::string source = strip_comments(raw);
    const std::size_t table = source.find("HC_BODY_LENS[");
    if (table == std::string::npos)
        return false;

    const std::size_t end = source.find("};", table);
    std::size_t at = source.find('{', table);
    if (end == std::string::npos || at == std::string::npos)
        return false;

    while (at < end)
    {
        const char letter = source[at];

        if (letter >= '0' && letter <= '9')
        {
            int value = 0;
            while (at < end && source[at] >= '0' && source[at] <= '9')
                value = value * 10 + (source[at++] - '0');

            out.push_back(value);
            continue;
        }

        ++at;
    }

    return !out.empty();
}

} // namespace hc
