/*==============================================================================

    lens_file.h - reading and writing the .ini files in LensPresets/.

    The format is deliberately the same shape as a ReShade preset, because that is the format the users of
    this pack already read and hand-edit:

        [HC_CameraLink.fx]
        FocalLength=58.0
        ApertureNumber=2.0

    Values are kept as text and converted when they are applied, so a file written by hand survives a round
    trip through this add-on byte for byte, including whatever precision the author chose to write.

    No dependency, no exceptions, no iostream: 120 lines that can be read in one sitting, which is the only
    reason a user should trust an injected DLL with their settings.

==============================================================================*/

#pragma once

#include <cmath>

#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <string>
#include <vector>

namespace hc {

struct entry
{
    std::string key;    // uniform name, without the section
    std::string value;  // as written in the file
};

struct lens
{
    std::string        name;     // human name, from the `name=` comment line or the file stem
    std::vector<entry> entries;  // in file order

    const std::string *find(const std::string &key) const
    {
        for (const entry &e : entries)
            if (e.key == key)
                return &e.value;
        return nullptr;
    }
};

// A `name ` line inside the section renames the lens in the panel; without one the file stem is the name.
inline bool load_lens(const std::filesystem::path &path, lens &out, std::string &error)
{
    std::ifstream file(path, std::ios::binary);
    if (!file)
    {
        error = "cannot open " + path.filename().string();
        return false;
    }

    out = lens {};
    out.name = path.stem().string();

    std::string line;
    bool in_section = false;

    while (std::getline(file, line))
    {
        if (!line.empty() && line.back() == '\r')
            line.pop_back();

        const std::size_t first = line.find_first_not_of(" \t");
        if (first == std::string::npos || line[first] == ';' || line[first] == '#')
            continue;

        if (line[first] == '[')
        {
            // Any section is accepted: the pack may grow a second effect that a lens writes to, and the
            // section is then the effect name, which is what the control table already carries.
            in_section = true;
            continue;
        }

        const std::size_t eq = line.find('=', first);
        if (eq == std::string::npos)
            continue;

        std::string key = line.substr(first, eq - first);
        std::string value = line.substr(eq + 1);

        while (!key.empty() && (key.back() == ' ' || key.back() == '\t'))
            key.pop_back();
        const std::size_t vfirst = value.find_first_not_of(" \t");
        value = (vfirst == std::string::npos) ? std::string() : value.substr(vfirst);
        while (!value.empty() && (value.back() == ' ' || value.back() == '\t'))
            value.pop_back();

        if (!in_section)
        {
            // Keys before any section are the file's own: `name` is the only one that exists today, and an
            // unknown one is ignored rather than rejected, so an older add-on reads a newer file.
            if (key == "name")
                out.name = value;
            continue;
        }

        if (!key.empty())
            out.entries.push_back({ key, value });
    }

    if (out.entries.empty())
    {
        error = path.filename().string() + " has no values";
        return false;
    }

    return true;
}

inline bool save_lens(const std::filesystem::path &path, const std::string &name,
                      const std::string &effect, const std::vector<entry> &entries, std::string &error)
{
    std::error_code ec;
    std::filesystem::create_directories(path.parent_path(), ec);

    std::ofstream file(path, std::ios::binary | std::ios::trunc);
    if (!file)
    {
        error = "cannot write " + path.filename().string();
        return false;
    }

    file << "; HC phototools lens. Every value is a uniform of the effect named by the section.\n";
    file << "; Hand editing is expected: the add-on reads this file back as written.\n";
    file << "name=" << name << "\n\n";
    file << "[" << effect << "]\n";

    for (const entry &e : entries)
        file << e.key << "=" << e.value << "\n";

    return file.good();
}

// Strict enough to reject garbage, loose enough to accept "2", "2.", "-0.015" and "1e-3".
inline bool to_number(const std::string &text, double &out)
{
    if (text.empty())
        return false;

    char *end = nullptr;
    const double value = std::strtod(text.c_str(), &end);
    if (end == text.c_str() || (end != nullptr && *end != '\0'))
        return false;

    // strtod accepts "inf", "nan" and "1e999": the first two pass every later comparison, and an infinity reaching
    // the pupil or CoC maths renders black or NaN, while the float->int cast downstream is undefined.
    if (!std::isfinite(value))
        return false;

    out = value;
    return true;
}

// Float formatting that survives a round trip without turning 2 into 2.000000: what the user typed is what
// the file says on the next save, as far as the shader cares.
inline std::string from_float(double value)
{
    char buffer[32];
    std::snprintf(buffer, sizeof(buffer), "%.6g", value);
    return buffer;
}

/*==============================================================================
    Presets that cover the whole pack

    A look is a ReShade preset, not a new format: one section per effect, one line per uniform. Keeping the
    shape means a look can be pasted into ReShade's own preset box and back, and it means this reader is the
    lens reader with the section kept instead of dropped.
==============================================================================*/

struct preset_entry
{
    std::string section;   // effect file name, e.g. HC_DoF.fx
    std::string key;       // uniform name, without the section
    std::string value;     // as written in the file
};

inline bool load_preset(const std::filesystem::path &path, std::vector<preset_entry> &out,
                        std::string &name, std::string &error)
{
    std::ifstream file(path, std::ios::binary);
    if (!file)
    {
        error = "cannot open " + path.filename().string();
        return false;
    }

    out.clear();
    name = path.stem().string();

    std::string line;
    std::string section;

    while (std::getline(file, line))
    {
        if (!line.empty() && line.back() == '\r')
            line.pop_back();

        const std::size_t first = line.find_first_not_of(" \t");
        if (first == std::string::npos || line[first] == ';' || line[first] == '#')
            continue;

        if (line[first] == '[')
        {
            const std::size_t close = line.find(']', first);
            section = line.substr(first + 1,
                                  (close == std::string::npos ? line.size() : close) - first - 1);
            continue;
        }

        const std::size_t eq = line.find('=', first);
        if (eq == std::string::npos)
            continue;

        std::string key = line.substr(first, eq - first);
        std::string value = line.substr(eq + 1);

        while (!key.empty() && (key.back() == ' ' || key.back() == '\t'))
            key.pop_back();
        const std::size_t vfirst = value.find_first_not_of(" \t");
        value = (vfirst == std::string::npos) ? std::string() : value.substr(vfirst);
        while (!value.empty() && (value.back() == ' ' || value.back() == '\t'))
            value.pop_back();

        // Keys before any section are the file's own: `name` is the only one, and an unknown one is ignored
        // rather than rejected, so an older add-on reads a newer file.
        if (section.empty())
        {
            if (key == "name")
                name = value;
            continue;
        }

        if (!key.empty())
            out.push_back({ section, key, value });
    }

    if (out.empty())
    {
        error = path.filename().string() + " has no values";
        return false;
    }

    return true;
}

inline bool save_preset(const std::filesystem::path &path, const std::string &name,
                        const std::vector<preset_entry> &entries, std::string &error)
{
    std::error_code ec;
    std::filesystem::create_directories(path.parent_path(), ec);

    std::ofstream file(path, std::ios::binary | std::ios::trunc);
    if (!file)
    {
        error = "cannot write " + path.filename().string();
        return false;
    }

    file << "; HC phototools look. A ReShade preset covering every labelled control of the pack.\n";
    file << "; Hand editing is expected: the add-on reads this back as written.\n";
    file << "name=" << name << "\n";

    std::string section;
    for (const preset_entry &e : entries)
    {
        if (e.section != section)
        {
            section = e.section;
            file << "\n[" << section << "]\n";
        }

        file << e.key << "=" << e.value << "\n";
    }

    return file.good();
}

} // namespace hc
