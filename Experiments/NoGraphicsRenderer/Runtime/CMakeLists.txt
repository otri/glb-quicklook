if(EXISTS "${KTX}/libktx.a")
    set(ETC1S_BASIS_SOURCE "" CACHE PATH "Optional KTX-Software v4.2.1 lib/basisu/transcoder directory for the split experiment")
    if(ETC1S_BASIS_SOURCE)
        set(entropy_air entropy.air)
        add_custom_command(OUTPUT ${entropy_air}
            COMMAND "${XCRUN}" -sdk macosx metal -std=metal4.0 -mmacosx-version-min=26.0
                -c "${CMAKE_CURRENT_SOURCE_DIR}/NoGraphics/ETC1S/Entropy.metal" -o ${entropy_air}
            DEPENDS NoGraphics/ETC1S/Entropy.metal NoGraphics/ETC1S/SliceJob.h VERBATIM)
    endif()
    add_custom_command(OUTPUT model_shader.h
        COMMAND "${XCRUN}" -sdk macosx metal -std=metal4.0 -mmacosx-version-min=26.0
            -c "${CMAKE_CURRENT_SOURCE_DIR}/NoGraphics/Model.metal" -o model.air
        COMMAND "${XCRUN}" -sdk macosx metal -std=metal4.0 -mmacosx-version-min=26.0
            -c "${CMAKE_CURRENT_SOURCE_DIR}/NoGraphics/UASTC/Transcode.metal" -o transcode.air
        COMMAND "${XCRUN}" -sdk macosx metal -std=metal4.0 -mmacosx-version-min=26.0
            -c "${CMAKE_CURRENT_SOURCE_DIR}/NoGraphics/ETC1S/Pack.metal" -o etc.air
        COMMAND "${XCRUN}" -sdk macosx metallib model.air transcode.air etc.air ${entropy_air} -o model.metallib
        COMMAND "${XXD}" -i -n model_shader model.metallib model_shader.h
        BYPRODUCTS model.air transcode.air etc.air model.metallib DEPENDS ${entropy_air} NoGraphics/ETC1S/Pack.metal NoGraphics/Model.metal Shaders/StudioLighting.metalh NoGraphics/UASTC/Transcode.metal VERBATIM)
    # Compile the model experiment against a private, reproducibly patched copy.
    # FetchContent's pinned checkout can be shared or read-only.
    set(LOCAL_METAL "${CMAKE_CURRENT_BINARY_DIR}/model-metal")
    foreach(path include/NoGraphicsAPI/NoGraphicsAPI.hpp src/NoGraphicsAPIMetal.mm)
        configure_file("${nographicsapi_SOURCE_DIR}/${path}" "${LOCAL_METAL}/${path}" COPYONLY)
    endforeach()
    set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS NoGraphics/etc2-metal.patch)
    find_program(PATCH patch REQUIRED)
    execute_process(COMMAND "${PATCH}" -s -f -p1 -i "${CMAKE_CURRENT_SOURCE_DIR}/NoGraphics/etc2-metal.patch"
                    WORKING_DIRECTORY "${LOCAL_METAL}" COMMAND_ERROR_IS_FATAL ANY)
    add_library(model_metal STATIC NoGraphics/FileMapping.mm)
    target_include_directories(model_metal PUBLIC "${LOCAL_METAL}/include" "${nographicsapi_SOURCE_DIR}/include"
                               PRIVATE "${LOCAL_METAL}/src" "${nographicsapi_SOURCE_DIR}/src")
    set_target_properties(model_metal PROPERTIES OBJCXX_STANDARD 20 OBJCXX_STANDARD_REQUIRED YES)
    target_compile_features(model_metal PUBLIC cxx_std_20)
    target_compile_options(model_metal PRIVATE -fno-objc-arc -fno-exceptions -fno-rtti)
    add_library(model_gpu STATIC NoGraphics/ModelGPU.cpp model_shader.h)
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
    set(MAPPED_SOURCES NoGraphics/MappedGLB.swift
        "${REPO}/Shared/GLBPreflight.swift" "${REPO}/Shared/ModelLoadBudget.swift"
        "${REPO}/Shared/ViewerModelError.swift" "${REPO}/Shared/EntityFraming.swift")
    list(TRANSFORM MAPPED_SOURCES PREPEND "${CMAKE_CURRENT_SOURCE_DIR}/" REGEX "^[^/]")
    add_custom_command(OUTPUT libMappedGLB.a MappedGeometry.swiftmodule
        COMMAND "${XCRUN}" -sdk macosx swiftc -O -target arm64-apple-macos26.0 -parse-as-library
            -I "${CMAKE_CURRENT_SOURCE_DIR}/NoGraphics" -module-name MappedGeometry -emit-module
            -emit-module-path MappedGeometry.swiftmodule -emit-library -static ${MAPPED_SOURCES} -o libMappedGLB.a
        DEPENDS ${MAPPED_SOURCES} NoGraphics/module.modulemap NoGraphics/ModelGPU.h VERBATIM)
    add_custom_target(mapped_geometry ALL DEPENDS libMappedGLB.a MappedGeometry.swiftmodule model_gpu)
endif()

add_custom_command(OUTPUT "${RENDERER_BIN}/furniture.metallib"
    COMMAND ${CMAKE_COMMAND} -E make_directory "${RENDERER_BIN}"
    COMMAND "${XCRUN}" -sdk macosx metal -std=metal4.0 -mmacosx-version-min=26.0
        -c "${CMAKE_CURRENT_SOURCE_DIR}/PreparedMetal/Furniture.metal" -o furniture.air
    COMMAND "${XCRUN}" -sdk macosx metallib furniture.air -o "${RENDERER_BIN}/furniture.metallib"
    DEPENDS "${CMAKE_CURRENT_SOURCE_DIR}/PreparedMetal/Furniture.metal" Shaders/StudioLighting.metalh BYPRODUCTS furniture.air VERBATIM)
add_custom_command(OUTPUT libPreparedMetal.a PreparedMetal.swiftmodule
    COMMAND "${XCRUN}" -sdk macosx swiftc -O -target arm64-apple-macos26.0 -parse-as-library
        -module-name PreparedMetal -emit-module -emit-module-path PreparedMetal.swiftmodule
        -emit-library -static "${CMAKE_CURRENT_SOURCE_DIR}/PreparedMetal/Renderer.swift" -o libPreparedMetal.a
    DEPENDS PreparedMetal/Renderer.swift VERBATIM)
add_custom_target(prepared_metal ALL DEPENDS libPreparedMetal.a PreparedMetal.swiftmodule "${RENDERER_BIN}/furniture.metallib")
