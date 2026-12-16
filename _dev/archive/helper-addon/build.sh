#!/usr/bin/env bash
# Build HCPhototoolsHelper.addon64.
#
#   ./build.sh              build with the cross compiler into build/
#   CXX=g++ ./build.sh      build with a native compiler (syntax check only on Linux)
#   RESHADE_REF=v6.9.0 ./build.sh
#
# The SDK is fetched, not vendored, and pinned to the same tag the pack's effects are compiled against:
# a stale copy in the repository can drift from the runtime, a pinned fetch cannot. deps/ is git-ignored.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
# The ReShade 6.9.0 pair: API 21, and the Dear ImGui 1.93.1 headers that build pins. This is not cosmetic.
# An API-20 build still registers on a 6.9 runtime, but it is served ReShade's *compatibility* ImGui table rather
# than the one the runtime uses, and the mismatch is silent: ordinary widgets work, while the cursor accessors
# return nothing and the screen-position call takes the game down. That is exactly what this add-on did.
REF="${RESHADE_REF:-dc744a0c73d8a0b98e99e88199b9b341f0830833}"
IMGUI_SHA="${IMGUI_SHA:-}"
DEPS="$ROOT/deps"
CXX="${CXX:-clang++}"

# The reshade-addon skill vendors the exact pair offline. Preferred over the network: a pinned fetch is only as
# reproducible as the day it runs, and this pair is the difference between a working overlay and a crashing one.
SKILL_REF="${RESHADE_SKILL:-$HOME/.dsh/skills/reshade-addon/references}"

fetch_reshade() {
    if [ -f "$DEPS/include/reshade.hpp" ]; then
        return
    fi

    if [ -f "$SKILL_REF/reshade-sdk/reshade.hpp" ]; then
        echo "using the skill's vendored 6.9.0 headers ($SKILL_REF)"
        mkdir -p "$DEPS"
        cp -r "$SKILL_REF/reshade-sdk" "$DEPS/include"
        return
    fi

    # A local checkout is used when one exists, so repeated builds do not re-download.
    if [ -f /tmp/reshade-sdk/include/reshade.hpp ]; then
        echo "using /tmp/reshade-sdk ($(git -C /tmp/reshade-sdk describe --tags --always 2>/dev/null || echo unknown))"
        mkdir -p "$DEPS"
        cp -r /tmp/reshade-sdk/include "$DEPS/include"
        return
    fi

    echo "fetching ReShade $REF headers"
    rm -rf "$DEPS/reshade-src"
    git clone --depth 1 --branch "$REF" --filter=blob:none --sparse \
        https://github.com/crosire/reshade.git "$DEPS/reshade-src"
    git -C "$DEPS/reshade-src" sparse-checkout set include
    mkdir -p "$DEPS"
    cp -r "$DEPS/reshade-src/include" "$DEPS/include"
    rm -rf "$DEPS/reshade-src"
}

fetch_imgui() {
    if [ -f "$DEPS/imgui/imgui.h" ]; then
        return
    fi

    if [ -z "$IMGUI_SHA" ]; then
        echo "no ImGui headers: neither $DEPS/imgui nor $SKILL_REF/imgui exists." >&2
        echo "Point RESHADE_SKILL at the reshade-addon skill's references/, or set IMGUI_SHA to the FULL" >&2
        echo "40-character commit ReShade pins (a short sha does not resolve over raw.githubusercontent)." >&2
        exit 1
    fi

    if [ -f "$SKILL_REF/imgui/imgui.h" ]; then
        echo "using the skill's vendored ImGui 1.93.1 headers"
        mkdir -p "$DEPS/imgui"
        cp "$SKILL_REF/imgui/imgui.h" "$SKILL_REF/imgui/imgui_internal.h" "$SKILL_REF/imgui/imconfig.h" \
           "$DEPS/imgui/"
        return
    fi

    echo "fetching Dear ImGui $IMGUI_SHA headers"
    mkdir -p "$DEPS/imgui"
    for header in imgui.h imgui_internal.h imconfig.h; do
        curl -fsSL "https://raw.githubusercontent.com/ocornut/imgui/$IMGUI_SHA/$header" \
            -o "$DEPS/imgui/$header"
    done
}

fetch_reshade
fetch_imgui

mkdir -p "$ROOT/build"

# ReShade's headers include <Windows.h>; MSVC's filesystem is case-insensitive and mingw's is not, so a
# cross build needs a one-line shim in front of the system headers. Harmless under MSVC too, which never
# searches this directory first.
mkdir -p "$DEPS/shim"
cat > "$DEPS/shim/Windows.h" <<'SHIM'
#pragma once
#include <windows.h>

// mingw's __uuidof() macro accepts an expression, but two ReShade templates call it with a *type*
// (__uuidof(T)), which MSVC allows and g++ does not. Nothing in this add-on instantiates them, so a zero
// GUID is enough to make the declarations parse and lets the cross compiler type-check the whole thing.
// This shim exists only on that path; an MSVC or clang-cl build never includes it.
#if defined(__MINGW32__) && defined(__cplusplus) && !defined(__clang__)
#undef __uuidof
[[maybe_unused]] static const GUID hc_zero_guid = { 0, 0, 0, { 0, 0, 0, 0, 0, 0, 0, 0 } };
#define __uuidof(x) (hc_zero_guid)
#endif
SHIM

# -static: no libstdc++/libgcc DLLs to ship beside the add-on.
# -Wall -Wextra with no exceptions: a warning here is a bug worth looking at.
# clang with the mingw target is the cross-check that matters: unlike g++, it implements MSVC's
# __uuidof(type), which ReShade's headers use inside a template.
CXXFLAGS=(-std=c++17 -O2 -Wall -Wextra -shared -static
          -DUNICODE -D_UNICODE -DNOMINMAX -DWIN32_LEAN_AND_MEAN)
case "$CXX" in
    *clang*) CXXFLAGS+=(--target=x86_64-w64-mingw32 -fms-extensions) ;;
esac

# --export-all-symbols is not decoration. With AddonInit/AddonUninit exported, this ld drops the
# __declspec(dllexport) data exports out of .drectve ("corrupt .drectve at end of def file") and NAME and
# DESCRIPTION vanish from the export table - the add-on then loads with no name at all. Exporting everything
# keeps them, and the extra C++ symbols are harmless: ReShade looks up four names and ignores the rest.
# addon_check.py asserts the registered name, so this cannot regress unseen.
set -x
"$CXX" "${CXXFLAGS[@]}" \
    -isystem "$DEPS/include" -isystem "$DEPS/imgui" -I "$DEPS/shim" \
    "$ROOT/src/main.cpp" \
    -Wl,--exclude-libs,ALL -Wl,--export-all-symbols -o "$ROOT/build/HCPhototoolsHelper.dll"

set +x
echo
echo "built $ROOT/build/HCPhototoolsHelper.dll"
echo "install: copy it beside the game executable and rename it HCPhototoolsHelper.addon64"
