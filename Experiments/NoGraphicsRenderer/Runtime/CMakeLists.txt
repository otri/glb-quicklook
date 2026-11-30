if(EXISTS "${KTX}/libktx.a")
    set(ETC1S_BASIS_SOURCE "" CACHE PATH "Optional KTX-Software v4.2.1 lib/basisu/transcoder directory for the split experiment")
    if(ETC1S_BASIS_SOURCE)
        set(split_shaders entropy.air etc.air)
        add_custom_command(OUTPUT etc.air
            COMMAND "${XCRUN}" -sdk macosx metal -std=metal4.0 -mmacosx-version-min=26.0
                -c "${CMAKE_CURRENT_SOURCE_DIR}/NoGraphics/ETC1S/Pack.metal" -o etc.air
            DEPENDS NoGraphics/ETC1S/Pack.metal VERBATIM)
        add_custom_command(OUTPUT entropy.air
            COMMAND "${XCRUN}" -sdk macosx metal -std=metal4.0 -mmacosx-version-min=26.0
                -c "${CMAKE_CURRENT_SOURCE_DIR}/NoGraphics/ETC1S/Entropy.metal" -o entropy.air
            DEPENDS NoGraphics/ETC1S/Entropy.metal NoGraphics/ETC1S/SliceJob.h VERBATIM)
    endif()
    add_custom_command(OUTPUT model_shader.h
        COMMAND "${XCRUN}" -sdk macosx metal -std=metal4.0 -mmacosx-version-min=26.0
            -c "${CMAKE_CURRENT_SOURCE_DIR}/NoGraphics/Model.metal" -o model.air
        COMMAND "${XCRUN}" -sdk macosx metal -std=metal4.0 -mmacosx-version-min=26.0
            -c "${CMAKE_CURRENT_SOURCE_DIR}/NoGraphics/UASTC/Transcode.metal" -o transcode.air
        COMMAND "${XCRUN}" -sdk macosx metallib model.air transcode.air ${split_shaders} -o model.metallib
        COMMAND "${XXD}" -i -n model_shader model.metallib model_shader.h
        BYPRODUCTS model.air transcode.air model.metallib DEPENDS ${split_shaders} NoGraphics/Model.metal Shaders/StudioLighting.metalh NoGraphics/UASTC/Transcode.metal VERBATIM)
    # Compile the model experiment against a private, reproducibly patched copy.
    # FetchContent's pinned checkout can be shared or read-only.
    set(LOCAL_METAL "${CMAKE_CURRENT_BINARY_DIR}/model-metal")
    foreach(path include/NoGraphicsAPI/NoGraphicsAPI.hpp src/NoGraphicsAPIMetal.mm)
        configure_file("${nographicsapi_SOURCE_DIR}/${path}" "${LOCAL_METAL}/${path}" COPYONLY)
    endforeach()
    set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS NoGraphics/etc2-metal.patch NoGraphics/topology-metal.patch)
    find_program(PATCH patch REQUIRED)
    execute_process(COMMAND "${PATCH}" -s -f -p1 -i "${CMAKE_CURRENT_SOURCE_DIR}/NoGraphics/etc2-metal.patch"
                    WORKING_DIRECTORY "${LOCAL_METAL}" COMMAND_ERROR_IS_FATAL ANY)
    execute_process(COMMAND "${PATCH}" -s -f -p1 -i "${CMAKE_CURRENT_SOURCE_DIR}/NoGraphics/topology-metal.patch"
                    WORKING_DIRECTORY "${LOCAL_METAL}" COMMAND_ERROR_IS_FATAL ANY)
    add_library(model_metal STATIC NoGraphics/FileMapping.mm)
    target_link_libraries(model_metal PUBLIC "-framework CoreGraphics" "-framework IOSurface" "-framework MetalKit" "-framework ImageIO")
    target_include_directories(model_metal PUBLIC "${LOCAL_METAL}/include" "${nographicsapi_SOURCE_DIR}/include"
                               PRIVATE "${LOCAL_METAL}/src" "${nographicsapi_SOURCE_DIR}/src")
    set_target_properties(model_metal PROPERTIES OBJCXX_STANDARD 20 OBJCXX_STANDARD_REQUIRED YES)
    target_compile_features(model_metal PUBLIC cxx_std_20)
    target_compile_options(model_metal PRIVATE -fno-objc-arc -fno-exceptions -fno-rtti)
    option(GLB_VIEWER_LIBRARY "Build the on-demand Metal 4 library for the macOS viewer" OFF)
    set(model_library_kind STATIC)
    if(GLB_VIEWER_LIBRARY)
        set(model_library_kind SHARED)
    endif()
    add_library(model_gpu ${model_library_kind} NoGraphics/ModelGPU.cpp NoGraphics/ETC1S/OfficialMips.cpp model_shader.h)
    target_include_directories(model_gpu SYSTEM PRIVATE "${REPO}/ThirdParty/BasisUniversal")
    if(ETC1S_BASIS_SOURCE)
        add_library(split_decoder OBJECT NoGraphics/ETC1S/Split.cpp NoGraphics/ETC1S/IndexDecoder.cpp)
        target_compile_features(split_decoder PRIVATE cxx_std_20)
        target_include_directories(split_decoder SYSTEM PRIVATE "${ETC1S_BASIS_SOURCE}")
        # Isolate upstream C++ types and codec globals from the vendored libktx archive.
        target_compile_definitions(split_decoder PRIVATE basisu=split_basisu basist=split_basist
            BASISD_SUPPORT_KTX2=0 BASISD_SUPPORT_KTX2_ZSTD=0)
        target_sources(model_gpu PRIVATE $<TARGET_OBJECTS:split_decoder>)
        target_compile_definitions(model_gpu PRIVATE MODEL_SPLIT_ETC1S=1)
    endif()
    target_include_directories(model_gpu PUBLIC "${CMAKE_CURRENT_SOURCE_DIR}/NoGraphics" PRIVATE "${CMAKE_CURRENT_BINARY_DIR}" "${KTX}/Headers")
    target_link_libraries(model_metal PRIVATE "-framework Metal" "-framework Foundation" "-framework QuartzCore")
    target_link_libraries(model_gpu PRIVATE model_metal "${KTX}/libktx.a")
    set(GLB_SHARED_SOURCES
        "${REPO}/Sources/Renderer/Loading/GLBPreflight.swift" "${REPO}/Sources/Renderer/Loading/ModelLoadBudget.swift"
        "${REPO}/Sources/Renderer/Loading/ViewerModelError.swift" "${REPO}/Shared/EntityFraming.swift")
    set(MAPPED_SOURCES NoGraphics/MappedGLB.swift ${GLB_SHARED_SOURCES})
    list(TRANSFORM MAPPED_SOURCES PREPEND "${CMAKE_CURRENT_SOURCE_DIR}/" REGEX "^[^/]")
    add_custom_command(OUTPUT libMappedGLB.a MappedGeometry.swiftmodule
        COMMAND "${XCRUN}" -sdk macosx swiftc -O -target arm64-apple-macos26.0 -parse-as-library
            -I "${CMAKE_CURRENT_SOURCE_DIR}/NoGraphics" -module-name MappedGeometry -emit-module
            -emit-module-path MappedGeometry.swiftmodule -emit-library -static ${MAPPED_SOURCES} -o libMappedGLB.a
        DEPENDS ${MAPPED_SOURCES} NoGraphics/module.modulemap NoGraphics/ModelGPU.h VERBATIM)
    add_custom_target(mapped_geometry ALL DEPENDS libMappedGLB.a MappedGeometry.swiftmodule model_gpu)
    if(EXISTS "${VENDOR}/GLTFKit2.framework")
        set(GLB_MODEL_SOURCES "${REPO}/Sources/Renderer/Loading/GLBModel.swift"
            "${REPO}/Sources/Renderer/Loading/PrimitiveIndices.swift"
            "${REPO}/Sources/Renderer/Loading/GLBRenderCapabilities.swift"
            "${REPO}/ThirdParty/GLTFKit2/GLTFAccessorArrays.swift" ${GLB_SHARED_SOURCES})
        add_custom_command(OUTPUT libGLBModelRuntime.a GLBModelRuntime.swiftmodule
            COMMAND "${XCRUN}" -sdk macosx swiftc -O -target arm64-apple-macos26.0 -parse-as-library
                -I "${CMAKE_CURRENT_SOURCE_DIR}/NoGraphics" -F "${VENDOR}" -module-name GLBModelRuntime -emit-module
                -emit-module-path GLBModelRuntime.swiftmodule -emit-library -static ${GLB_MODEL_SOURCES} -o libGLBModelRuntime.a
            DEPENDS ${GLB_MODEL_SOURCES} NoGraphics/module.modulemap NoGraphics/ModelGPU.h VERBATIM)
        add_custom_target(glb_model ALL DEPENDS libGLBModelRuntime.a GLBModelRuntime.swiftmodule model_gpu)
    endif()
endif()

add_custom_command(OUTPUT "${RENDERER_BIN}/prepared-model.metallib"
    COMMAND ${CMAKE_COMMAND} -E make_directory "${RENDERER_BIN}"
    COMMAND "${XCRUN}" -sdk macosx metal -std=metal4.0 -mmacosx-version-min=26.0
        -c "${CMAKE_CURRENT_SOURCE_DIR}/PreparedMetal/PreparedModel.metal" -o prepared-model.air
    COMMAND "${XCRUN}" -sdk macosx metallib prepared-model.air -o "${RENDERER_BIN}/prepared-model.metallib"
    DEPENDS "${CMAKE_CURRENT_SOURCE_DIR}/PreparedMetal/PreparedModel.metal" Shaders/StudioLighting.metalh BYPRODUCTS prepared-model.air VERBATIM)
add_custom_command(OUTPUT libPreparedMetal.a PreparedMetal.swiftmodule
    COMMAND "${XCRUN}" -sdk macosx swiftc -O -target arm64-apple-macos26.0 -parse-as-library
        -module-name PreparedMetal -emit-module -emit-module-path PreparedMetal.swiftmodule
        -emit-library -static "${CMAKE_CURRENT_SOURCE_DIR}/PreparedMetal/Renderer.swift" -o libPreparedMetal.a
    DEPENDS PreparedMetal/Renderer.swift VERBATIM)
add_custom_target(prepared_metal ALL DEPENDS libPreparedMetal.a PreparedMetal.swiftmodule "${RENDERER_BIN}/prepared-model.metallib")
