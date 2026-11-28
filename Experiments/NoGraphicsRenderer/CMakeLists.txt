cmake_minimum_required(VERSION 3.24)
set(CMAKE_OSX_DEPLOYMENT_TARGET "26.0" CACHE STRING "Minimum Metal 4 runtime")
project(GLBRendererProbe LANGUAGES CXX)
if(NOT CMAKE_SYSTEM_NAME STREQUAL "Darwin")
    message(FATAL_ERROR "This probe uses the NoGraphicsAPI Metal 4 backend on macOS.")
endif()

include(FetchContent)
FetchContent_Declare(NoGraphicsAPI
    GIT_REPOSITORY https://github.com/sebbbi/NoGraphicsAPI.git
    GIT_TAG ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89)
FetchContent_MakeAvailable(NoGraphicsAPI)

find_program(XCRUN xcrun REQUIRED)
find_program(XXD xxd REQUIRED)
add_custom_command(OUTPUT packed_shader.h
    COMMAND "${XCRUN}" -sdk macosx metal -std=metal4.0 -mmacosx-version-min=26.0
        -c "${CMAKE_CURRENT_SOURCE_DIR}/PackedMaterial.metal" -o packed.air
    COMMAND "${XCRUN}" -sdk macosx metallib packed.air -o packed.metallib
    COMMAND "${XXD}" -i -n packed_shader packed.metallib packed_shader.h
    BYPRODUCTS packed.air packed.metallib
    DEPENDS PackedMaterial.metal VERBATIM)
add_executable(glb-renderer-probe Probe.cpp packed_shader.h)
target_include_directories(glb-renderer-probe PRIVATE "${CMAKE_CURRENT_BINARY_DIR}")
target_link_libraries(glb-renderer-probe PRIVATE NoGraphicsAPI::NoGraphicsAPI)
enable_testing()
add_test(NAME packed-material-readback COMMAND glb-renderer-probe)
set_tests_properties(packed-material-readback PROPERTIES TIMEOUT 30)
