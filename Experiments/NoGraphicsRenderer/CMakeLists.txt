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

# The standalone smoke test also builds without the optional GLTFKit2 checkout.
get_filename_component(REPO "${CMAKE_CURRENT_SOURCE_DIR}/../.." ABSOLUTE)
set(VENDOR "${REPO}/vendor/otri/current")
set(KTX "${VENDOR}/source/GLTFKit2/deps/libktx/ktx.xcframework/macos-arm64_x86_64")
if(EXISTS "${VENDOR}/GLTFKit2.framework" AND EXISTS "${KTX}/libktx.a")
    add_custom_command(OUTPUT model_shader.h
        COMMAND "${XCRUN}" -sdk macosx metal -std=metal4.0 -mmacosx-version-min=26.0
            -c "${CMAKE_CURRENT_SOURCE_DIR}/Model.metal" -o model.air
        COMMAND "${XCRUN}" -sdk macosx metal -std=metal4.0 -mmacosx-version-min=26.0
            -c "${CMAKE_CURRENT_SOURCE_DIR}/UASTC/Transcode.metal" -o transcode.air
        COMMAND "${XCRUN}" -sdk macosx metallib model.air transcode.air -o model.metallib
        COMMAND "${XXD}" -i -n model_shader model.metallib model_shader.h
        BYPRODUCTS model.air transcode.air model.metallib DEPENDS Model.metal StudioLighting.metalh UASTC/Transcode.metal VERBATIM)
    # Compile the model experiment against a private, reproducibly patched copy.
    # FetchContent's pinned checkout can be shared or read-only.
    enable_language(OBJCXX)
    set(LOCAL_METAL "${CMAKE_CURRENT_BINARY_DIR}/model-metal")
    foreach(path include/NoGraphicsAPI/NoGraphicsAPI.hpp src/NoGraphicsAPIMetal.mm)
        configure_file("${nographicsapi_SOURCE_DIR}/${path}" "${LOCAL_METAL}/${path}" COPYONLY)
    endforeach()
    set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS etc2-metal.patch)
    find_program(PATCH patch REQUIRED)
    execute_process(COMMAND "${PATCH}" -s -f -p1 -i "${CMAKE_CURRENT_SOURCE_DIR}/etc2-metal.patch"
                    WORKING_DIRECTORY "${LOCAL_METAL}" COMMAND_ERROR_IS_FATAL ANY)
    add_library(model_metal STATIC "${LOCAL_METAL}/src/NoGraphicsAPIMetal.mm")
    target_include_directories(model_metal PUBLIC "${LOCAL_METAL}/include" "${nographicsapi_SOURCE_DIR}/include"
                               PRIVATE "${nographicsapi_SOURCE_DIR}/src")
    set_target_properties(model_metal PROPERTIES OBJCXX_STANDARD 20 OBJCXX_STANDARD_REQUIRED YES)
    target_compile_features(model_metal PUBLIC cxx_std_20)
    target_compile_options(model_metal PRIVATE -fno-objc-arc -fno-exceptions -fno-rtti)
    add_library(model_gpu STATIC ModelGPU.cpp model_shader.h)
    target_include_directories(model_gpu PRIVATE "${CMAKE_CURRENT_BINARY_DIR}" "${KTX}/Headers")
    target_link_libraries(model_gpu PRIVATE model_metal)
    set(SWIFT_SOURCES ModelCLI.swift RealityFrame.swift
        "${REPO}/Shared/GLBPreflight.swift" "${REPO}/Shared/ModelLoadBudget.swift"
        "${REPO}/Shared/ModelLoader.swift" "${REPO}/Shared/EntitySanitizer.swift" "${REPO}/Shared/EntityFraming.swift"
        "${REPO}/ThirdParty/GLTFKit2/GLTFRealityKit.swift" "${REPO}/ThirdParty/GLTFKit2/GLTFAnimationHelpers.swift")
    list(TRANSFORM SWIFT_SOURCES PREPEND "${CMAKE_CURRENT_SOURCE_DIR}/" REGEX "^[^/]")
    add_custom_command(OUTPUT "${CMAKE_CURRENT_BINARY_DIR}/bin/glb-model-frame"
        COMMAND ${CMAKE_COMMAND} -E make_directory bin
        COMMAND "${XCRUN}" -sdk macosx swiftc -O -target arm64-apple-macos26.0 -parse-as-library
            -import-objc-header "${CMAKE_CURRENT_SOURCE_DIR}/ModelGPU.h"
            -F "${VENDOR}" -Xlinker -rpath -Xlinker "${VENDOR}" -framework GLTFKit2
            ${SWIFT_SOURCES} $<TARGET_FILE:model_gpu> $<TARGET_FILE:model_metal> "${KTX}/libktx.a"
            -lc++ -framework Metal -framework QuartzCore -o bin/glb-model-frame
        DEPENDS ${SWIFT_SOURCES} ModelGPU.h model_gpu $<TARGET_FILE:model_metal> "${KTX}/libktx.a"
        VERBATIM)
    add_custom_target(glb-model-frame DEPENDS "${CMAKE_CURRENT_BINARY_DIR}/bin/glb-model-frame")
endif()

if(TARGET glb-model-frame)
    set(FURNITURE "${CMAKE_CURRENT_SOURCE_DIR}/Furniture")
    set(MESHOPT "${VENDOR}/source/GLTFKit2/deps/meshoptimizer")
    add_library(furniture_blocks SHARED "${FURNITURE}/Blocks.cpp"
        "${MESHOPT}/indexcodec.cpp" "${MESHOPT}/vertexcodec.cpp" "${MESHOPT}/vertexfilter.cpp")
    target_compile_features(furniture_blocks PRIVATE cxx_std_20)
    target_compile_options(furniture_blocks PRIVATE -O3)
    target_include_directories(furniture_blocks PRIVATE "${KTX}/Headers")
    target_link_libraries(furniture_blocks PRIVATE "${KTX}/libktx.a")
    set_target_properties(furniture_blocks PROPERTIES LIBRARY_OUTPUT_DIRECTORY "${CMAKE_CURRENT_BINARY_DIR}/bin")
    add_custom_command(OUTPUT "${CMAKE_CURRENT_BINARY_DIR}/bin/furniture.metallib"
        COMMAND ${CMAKE_COMMAND} -E make_directory bin
        COMMAND "${XCRUN}" -sdk macosx metal -std=metal4.0 -mmacosx-version-min=26.0
            -c "${FURNITURE}/Furniture.metal" -o furniture.air
        COMMAND "${XCRUN}" -sdk macosx metallib furniture.air -o bin/furniture.metallib
        DEPENDS "${FURNITURE}/Furniture.metal" StudioLighting.metalh BYPRODUCTS furniture.air VERBATIM)
    add_custom_command(OUTPUT "${CMAKE_CURRENT_BINARY_DIR}/bin/furniture-render"
        COMMAND ${CMAKE_COMMAND} -E make_directory bin
        COMMAND "${XCRUN}" -sdk macosx swiftc -O -parse-as-library -target arm64-apple-macos26.0
            "${FURNITURE}/Renderer.swift" -o bin/furniture-render
        DEPENDS "${FURNITURE}/Renderer.swift" VERBATIM)
    add_custom_target(furniture-corpus DEPENDS furniture_blocks
        "${CMAKE_CURRENT_BINARY_DIR}/bin/furniture.metallib" "${CMAKE_CURRENT_BINARY_DIR}/bin/furniture-render")
endif()
