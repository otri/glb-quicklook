# Experimental rendering runtimes

The experiment has two independently consumable renderers. Both run offscreen on Apple silicon and share the studio lighting shader.

| Component | Responsibility | Entry point |
| --- | --- | --- |
| NoGraphicsAPI runtime | GPU resources, KTX2 uploads, UASTC compute, drawing and optional readback | [ModelGPU C API](Runtime/NoGraphics/ModelGPU.h) · CMake target `model_gpu` |
| Native Metal runtime | Reads prepared models, uploads compressed texture mips, and draws their materials | [PreparedMetal Swift module](Runtime/PreparedMetal/Renderer.swift) · CMake target `prepared_metal` |
| Offline asset preparation | Converts the furniture export into the prepared format | [Preparer](AssetPreparation/prepare.py) · CMake target `furniture_blocks` |
| Test and benchmark harness | Supplies fixtures, runs backend comparisons, validates frames and mips, and exports measurements | [Harness and run instructions](Harness/README.md) |
| Recorded results | Reports and per-model measurements from previous runs | [Benchmarks](../../Benchmarks/) |

Use the bundled libktx transcoder for ETC1S material maps. The wider selector tables are a harness experiment. [Library comparison](../../Benchmarks/2026-11-29-m2-max-selector-tables.md)

## Build the runtime libraries

From the repository root, on an Apple silicon Mac with Xcode 26 or later and the Metal compiler installed:

```sh
cmake -S Experiments/NoGraphicsRenderer -B build/renderer-runtime \
  -DCMAKE_BUILD_TYPE=Release -DBUILD_TESTING=OFF
cmake --build build/renderer-runtime --target model_gpu prepared_metal --parallel
```

The NoGraphicsAPI target requires the pinned libktx archive under `vendor/otri/current`. [Vendor setup](Harness/README.md#first-model-comparison). CMake fetches the pinned NoGraphicsAPI source unless an existing checkout is supplied with `-DFETCHCONTENT_SOURCE_DIR_NOGRAPHICSAPI=/path/to/checkout`.

C and C++ clients link `model_gpu` and include `ModelGPU.h`. The basic draw and frame-readback calls work independently of timing and texture inspection. Swift clients import `PreparedMetal` from the build’s `Runtime/` directory, link `libPreparedMetal.a`, and pass `bin/furniture.metallib` to `FurnitureRenderer`. Its `draw` method returns after GPU completion and exposes the color texture for the caller to use.

The harness builds by default in a separate benchmark build directory. Enable `BUILD_ASSET_TOOLS` explicitly to build the offline preparer in a runtime-only configuration.

The `mapped_geometry` runtime target adds the `MappedGeometry` Swift module and `libMappedGLB.a` to the build. It depends on `model_gpu` and the shared GLB preflight. It can load the furniture export's single-primitive interleaved float geometry without linking GLTFKit2. Create a `MappedGLB` with the URL, a cleared GPU scene, and the camera and light bindings. Retain it through the draw for memory budgeting. The Metal scene owns the mapping until reset or destruction. [Loader](Runtime/NoGraphics/MappedGLB.swift) · [Frame and codec benchmarks](Harness/README.md#geometry-in-the-original-furniture-glbs)
