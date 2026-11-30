add_custom_command(OUTPUT packed_shader.h
    COMMAND "${XCRUN}" -sdk macosx metal -std=metal4.0 -mmacosx-version-min=26.0
        -c "${CMAKE_CURRENT_SOURCE_DIR}/Probe/PackedMaterial.metal" -o packed.air
    COMMAND "${XCRUN}" -sdk macosx metallib packed.air -o packed.metallib
    COMMAND "${XXD}" -i -n packed_shader packed.metallib packed_shader.h
    BYPRODUCTS packed.air packed.metallib
    DEPENDS Probe/PackedMaterial.metal VERBATIM)
add_executable(glb-renderer-probe Probe/Probe.cpp packed_shader.h)
target_include_directories(glb-renderer-probe PRIVATE "${CMAKE_CURRENT_BINARY_DIR}")
target_link_libraries(glb-renderer-probe PRIVATE NoGraphicsAPI::NoGraphicsAPI)
set_target_properties(glb-renderer-probe PROPERTIES RUNTIME_OUTPUT_DIRECTORY "${PROJECT_BINARY_DIR}")
add_test(NAME packed-material-readback COMMAND glb-renderer-probe)
set_tests_properties(packed-material-readback PROPERTIES TIMEOUT 30)

if(TARGET model_gpu AND EXISTS "${VENDOR}/GLTFKit2.framework")
    add_library(frame_diagnostics STATIC Frames/FrameDiagnostics.cpp)
    target_link_libraries(frame_diagnostics PRIVATE model_gpu)
    target_include_directories(frame_diagnostics PRIVATE "${KTX}/Headers")
    set(SWIFT_SOURCES Frames/ModelCLI.swift Frames/VerifyModels.swift Frames/RealityFrame.swift Frames/DirectComparison.swift Frames/TextureProfile.swift Frames/SplitComparison.swift
        "${REPO}/Sources/Renderer/Loading/ViewerModelError.swift" "${REPO}/Sources/Renderer/Loading/GLBPreflight.swift" "${REPO}/Sources/Renderer/Loading/ModelLoadBudget.swift"
        "${REPO}/Shared/ModelTransform.swift" "${REPO}/Shared/ModelLoadStage.swift" Frames/RealityModelLoader.swift "${REPO}/Shared/EntityFraming.swift"
        "${REPO}/ThirdParty/GLTFKit2/GLTFAccessorArrays.swift" "${REPO}/ThirdParty/GLTFKit2/GLTFRealityKit.swift" "${REPO}/ThirdParty/GLTFKit2/GLTFAnimationHelpers.swift")
    list(TRANSFORM SWIFT_SOURCES PREPEND "${CMAKE_CURRENT_SOURCE_DIR}/" REGEX "^[^/]")
    add_custom_command(OUTPUT "${RENDERER_BIN}/glb-model-frame"
        COMMAND ${CMAKE_COMMAND} -E make_directory "${RENDERER_BIN}"
        COMMAND "${XCRUN}" -sdk macosx swiftc -O -target arm64-apple-macos26.0 -parse-as-library
            -import-objc-header "${CMAKE_CURRENT_SOURCE_DIR}/Frames/FrameDiagnostics.h" -I "${RUNTIME_SOURCE}/NoGraphics"
            -I "${RUNTIME_BUILD}" -F "${VENDOR}" -Xlinker -rpath -Xlinker "${VENDOR}" -framework GLTFKit2
            ${SWIFT_SOURCES} "${RUNTIME_BUILD}/libGLBModelRuntime.a" "${RUNTIME_BUILD}/libMappedGLB.a" $<TARGET_FILE:frame_diagnostics> $<TARGET_FILE:model_gpu> $<TARGET_FILE:model_metal> "${KTX}/libktx.a"
            -lc++ -framework Metal -framework MetalKit -framework ImageIO -framework IOSurface -framework QuartzCore -o "${RENDERER_BIN}/glb-model-frame"
        DEPENDS glb_model mapped_geometry "${RUNTIME_BUILD}/libGLBModelRuntime.a" "${RUNTIME_BUILD}/libMappedGLB.a" ${SWIFT_SOURCES} Frames/FrameDiagnostics.h "${RUNTIME_SOURCE}/NoGraphics/ModelGPU.h" $<TARGET_FILE:frame_diagnostics> $<TARGET_FILE:model_gpu> $<TARGET_FILE:model_metal> "${KTX}/libktx.a"
        VERBATIM)
    add_custom_target(glb-model-frame DEPENDS "${RENDERER_BIN}/glb-model-frame")
endif()

add_custom_command(OUTPUT "${RENDERER_BIN}/furniture-render"
    COMMAND ${CMAKE_COMMAND} -E make_directory "${RENDERER_BIN}"
    COMMAND "${XCRUN}" -sdk macosx swiftc -O -parse-as-library -target arm64-apple-macos26.0
        -I "${RUNTIME_BUILD}" "${CMAKE_CURRENT_SOURCE_DIR}/Furniture/CorpusCLI.swift"
        "${RUNTIME_BUILD}/libPreparedMetal.a" -o "${RENDERER_BIN}/furniture-render"
    DEPENDS Furniture/CorpusCLI.swift prepared_metal "${RUNTIME_BUILD}/libPreparedMetal.a"
        "${RUNTIME_BUILD}/PreparedMetal.swiftmodule" VERBATIM)
add_custom_target(furniture-render DEPENDS "${RENDERER_BIN}/furniture-render")
if(TARGET model_blocks)
    add_custom_target(furniture-corpus DEPENDS model_blocks furniture-render)
endif()

set(MESHOPT "${VENDOR}/source/GLTFKit2/deps/meshoptimizer")
if(EXISTS "${MESHOPT}/vertexcodec.cpp")
    add_custom_command(OUTPUT "${RENDERER_BIN}/meshopt.metallib"
        COMMAND ${CMAKE_COMMAND} -E make_directory "${RENDERER_BIN}"
        COMMAND "${XCRUN}" -sdk macosx metal -std=metal4.0 -c "${RUNTIME_SOURCE}/Meshopt/AttributeV0.metal" -o meshopt.air
        COMMAND "${XCRUN}" -sdk macosx metallib meshopt.air -o "${RENDERER_BIN}/meshopt.metallib"
        DEPENDS "${RUNTIME_SOURCE}/Meshopt/AttributeV0.metal" BYPRODUCTS meshopt.air VERBATIM)
    add_executable(meshopt-compare Meshopt/Compare.mm "${RENDERER_BIN}/meshopt.metallib"
        "${MESHOPT}/vertexcodec.cpp" "${MESHOPT}/indexcodec.cpp" "${MESHOPT}/vertexfilter.cpp")
    set_target_properties(meshopt-compare PROPERTIES OBJCXX_STANDARD 20 RUNTIME_OUTPUT_DIRECTORY "${RENDERER_BIN}")
    target_compile_features(meshopt-compare PRIVATE cxx_std_20)
    # Set optimization explicitly so custom Release cache flags cannot skew the codec comparison.
    target_compile_options(meshopt-compare PRIVATE "$<$<CONFIG:Release>:-O3>" "$<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>")
    target_compile_definitions(meshopt-compare PRIVATE "$<$<CONFIG:Release>:NDEBUG>")
    target_include_directories(meshopt-compare PRIVATE "${MESHOPT}" "${RUNTIME_SOURCE}/Meshopt")
    target_link_libraries(meshopt-compare PRIVATE "-framework Metal" "-framework Foundation")
endif()
