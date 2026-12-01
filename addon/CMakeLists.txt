cmake_minimum_required(VERSION 3.20)

# The MSVC / clang-cl build. Linux users can call build.sh instead, which fetches the same pinned SDK and
# cross-compiles with clang; this file is for the toolchain the add-on actually ships from.
project(HCPhototoolsHelper CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

# deps/ is produced by build.sh (pinned ReShade tag + the Dear ImGui headers that tag pins). Point the
# variables somewhere else to build against a different runtime.
set(RESHADE_SDK "${CMAKE_CURRENT_SOURCE_DIR}/deps/include" CACHE PATH "ReShade SDK include directory")
set(IMGUI_SDK   "${CMAKE_CURRENT_SOURCE_DIR}/deps/imgui"  CACHE PATH "Dear ImGui header directory")

add_library(HCPhototoolsHelper SHARED src/main.cpp)

target_compile_definitions(HCPhototoolsHelper PRIVATE UNICODE _UNICODE NOMINMAX WIN32_LEAN_AND_MEAN)

# The Windows.h shim only exists for the mingw cross build; MSVC's filesystem is case-insensitive.
if(EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/deps/shim")
    target_include_directories(HCPhototoolsHelper PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}/deps/shim")
endif()

target_include_directories(HCPhototoolsHelper PRIVATE "${RESHADE_SDK}" "${IMGUI_SDK}")

if(MSVC)
    target_compile_options(HCPhototoolsHelper PRIVATE /W4 /permissive- /EHsc)
    # Static CRT: nothing to ship beside the add-on.
    set_property(TARGET HCPhototoolsHelper PROPERTY MSVC_RUNTIME_LIBRARY "MultiThreaded$<$<CONFIG:Debug>:Debug>")
else()
    target_compile_options(HCPhototoolsHelper PRIVATE -Wall -Wextra)
endif()

# ReShade only loads *.addon / *.addon64, and the suffix has to carry the bitness.
set_target_properties(HCPhototoolsHelper PROPERTIES SUFFIX ".addon64" PREFIX "")
