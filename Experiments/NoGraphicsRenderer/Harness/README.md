# Renderer test and benchmark harness

For a single original GLB, see the [default renderer command](../README.md#render-an-original-glb). The separate GPU smoke test exercises descriptor indexing on Apple silicon. It uploads a single RGBA texel, stores the texture at descriptor index 1 and draws a triangle with that index in its GPU-addressed draw arguments. The fragment shader reads green and blue from the same packed image, as a glTF material would for roughness and metallic. The probe checks the rendered center pixel and a background pixel after GPU completion.

The experiment uses the native Metal 4 backend and its root-argument and texture-pool conventions. The generated Metal library is embedded in the executable. [Pinned NoGraphicsAPI source](https://github.com/sebbbi/NoGraphicsAPI/tree/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89)

## Verify original GLB files

Build the `glb-model-frame` target. The verifier reads one GLB path per line and emits one JSON record per file. It fits the viewer camera, uploads geometry and textures, renders with the viewer effects, waits for GPU completion, and counts foreground pixels separately from the ground shadow. The device and pipelines stay warm across files. Each GLB is loaded afresh. First-frame timing excludes pixel readback.

```sh
find /path/to/models -iname '*.glb' | build/renderer/bin/glb-model-frame verify-models > build/models.jsonl
```

For a single path on stdin, pass a PNG filename after `verify-models` to save its light-background preview.

## Run on the MacBook Pro

Use an Apple silicon Mac running macOS 26 or later. Building from source requires Xcode 26 with the Metal compiler, Git, CMake 3.24 or newer, and network access for the pinned dependency. From the repository root:

```sh
cmake -S Experiments/NoGraphicsRenderer -B build/renderer -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_ARCHITECTURES=arm64
cmake --build build/renderer --target glb-renderer-probe --parallel
ctest --test-dir build/renderer --output-on-failure
```

A prebuilt executable can also run directly on a supported Mac. Success prints `Packed material triangle passed foreground and background readback.`

## First model comparison

The model CLI renders the full-detail ABO sofa to a 768 × 512 sRGB PNG. It uses the shared viewer preflight and budget, GLTFKit2 scene and meshopt decoding, and the existing accessor conversion functions. The standalone Metal renderer owns texture conversion, indexed drawing, depth testing and metallic/roughness shading. The RealityKit mode runs the application's shared loader and renders offscreen with the same camera and two light directions. [M2 Max measurements](../../../Benchmarks/2026-11-29-m2-max-sofa.md)

Build the pinned GLTFKit2 framework first using the [handoff](../HANDOFF.md). Xcode 27 requires an override for the fork's deployment target. For the offline checkout, run from the repository root:

```sh
mkdir -p build
printf '%s\n' 'MACOSX_DEPLOYMENT_TARGET = 12.0' > build/renderer-vendor.xcconfig
XCODE_XCCONFIG_FILE="$PWD/build/renderer-vendor.xcconfig" make vendor GLTFKIT2_LOCAL="$PWD/build/gltfkit2-source"
cmake -S Experiments/NoGraphicsRenderer -B build/renderer \
  -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DFETCHCONTENT_SOURCE_DIR_NOGRAPHICSAPI="$PWD/build/nographics-source"
cmake --build build/renderer --target glb-model-frame --parallel

frame=build/renderer/bin/glb-model-frame
sofa="$HOME/Downloads/_Furniture_abo_glb/objects_ktx2/B07QFP4T8V/B07QFP4T8V.glb"
mkdir -p build/sofa-frames
"$frame" "$sofa" build/sofa-frames/sofa.png
python3 Experiments/NoGraphicsRenderer/Harness/profile_frames.py "$frame" "$sofa" build/sofa-frames --rounds 24
```

| Mode | ETC1S RGB maps | UASTC map |
| --- | --- | --- |
| `direct` (default) | Official Basis, concurrent textures and mip ranges | Metal compute to ASTC 4×4 |
| `astc` | CPU to ASTC 4×4 | CPU to ASTC 4×4 |
| `hybrid` | CPU to ASTC 4×4 | Metal compute to ASTC 4×4 |
| `etc-astc` | CPU to ETC2 RGB | CPU to ASTC 4×4 |
| `etc-hybrid` | CPU to ETC2 RGB | Metal compute to ASTC 4×4 |
| `rgba8` | CPU to RGBA8 | CPU to RGBA8 |
| `realitykit` | GLTFKit2 device policy | GLTFKit2 device policy |

For `KHR_texture_basisu`, libktx loads the encoded image and inflates Zstd where applicable. ETC1-compatible RGB blocks can be sampled by an ETC2 RGB Metal texture. The model target applies a small [format patch](../Runtime/NoGraphics/etc2-metal.patch) to its build copy of the pinned Metal backend. The default route can discard unused alpha from opaque base color and keep those maps in ETC2 RGB. The single-texture reference modes preserve alpha in ASTC. The GPU path stages inflated UASTC blocks, converts them in place, and copies the resulting ASTC blocks into a sampled texture. The shader samples base color as sRGB, reads roughness and metallic from the linear green and blue channels, and reconstructs the normal-map basis from position and UV derivatives.

The CLI expects the sofa's feature set, including one static indexed triangle primitive, UV set zero, repeat addressing and three embedded texture maps. Append `base`, `packed` or `normal` after the output path for diagnostic views. The normal view visualizes the final world-space normal. The explicit codec diagnostic modes check the uploaded bytes of every mip after the timed frame. In compute modes it also transcodes the UASTC input independently with libktx and compares those reference bytes to the GPU texture readback.

## Furniture corpus comparison

The corpus driver samples 48 full-detail products across six file-size bands, checks the corpus extremes, and measures three lower LODs on matched products. It fits the same camera to each product on both backends. Validation uses a contrasting clear color to compare silhouettes, checks that the complete object fits in frame, and compares the CPU and GPU transcode images. The timed runs use the gray studio background. A full run requires the local CodePawl ABO export, Python 3 and ImageMagick 7.

```sh
python3 Experiments/NoGraphicsRenderer/Harness/profile_corpus.py \
  build/renderer/bin/glb-model-frame \
  "$HOME/Downloads/_Furniture_abo_glb" build/furniture-corpus
```

The output directory contains the selection and exclusions in `manifest.json`, per-process timings in `observations.jsonl`, and the rendered PNGs for each product and LOD. [M2 Max corpus results](../../../Benchmarks/2026-11-29-m2-max-corpus.md)

## Warm renderer for the complete furniture library

The `furniture-corpus` target draws every full-detail product in the local ABO export at 768 × 512. It uses native Metal, the pinned meshoptimizer and libktx, and the studio lighting function shared with the NoGraphicsAPI experiment. It supports the corpus’s indexed static geometry, node transforms, multiple primitives, optional material maps, opaque/masked/blended materials, and both mip filters found in the export. It uses the catalog’s fitted camera distance for each product.

Use the same vendor checkout and CMake configuration as the model comparison above. To draw directly from the original GLBs with a warm renderer, run:

```sh
cmake --build build/renderer --target furniture-corpus --parallel
runner=Experiments/NoGraphicsRenderer/Harness/Furniture/corpus.py
dataset="$HOME/Downloads/_Furniture_abo_glb"
out=build/whole-furniture
bin=build/renderer/bin
python3 "$runner" stream "$dataset" "$out" --bin "$bin"
```

The stream uses five preparation workers by default. Each decodes meshopt streams in their original quantized vertex formats, validates index bounds, and transcodes the source KTX2 mips into native ETC2 RGB or ASTC 4×4 blocks. The GPU draws each product as its data becomes available. The stream removes its transient prepared files after readback. `source-frames.jsonl` records source-open through verified pixels, including waiting for the shared renderer.

For repeated browsing or the fastest full sweep, retain the prepared files and reuse them:

```sh
python3 "$runner" prepare "$dataset" "$out" --bin "$bin"
python3 "$runner" render "$dataset" "$out" --bin "$bin" --input pipeline
python3 "$runner" render "$dataset" "$out" --bin "$bin" --input buffered --save-frames
```

Preparation writes each product atomically and checks its source SHA-256 and camera distance on subsequent preparation runs. The reader takes locally generated prepared files. Run preparation again after changing the source catalog. The prepared geometry and every texture mip occupy about 58.5 GiB for this export. Buffer offsets, image dimensions, and draw ranges are checked when opened.

| Reader | Use |
| --- | --- |
| `pipeline` (default) | Sweep a list with one model reading ahead into a second shared Metal buffer while the current model draws. |
| `buffered` | Open one model on demand using a reusable shared Metal buffer. |
| `mapped` | Wrap each prepared file with a page-aligned Metal buffer using `mmap` and `bytesNoCopy`. |

Each reader reuses the device, render targets, pipelines, and a bounded pool of compressed destination textures. It loads and uploads every mip for each model. The reported per-model time starts when the reader requests the file and ends after GPU completion, including any queue wait. The overall sweep also includes process initialization, one priming draw, and readback, foreground checks and pixel checksums for every product. Add `--save-frames` to write JPEGs to `frames/` after the timed draw. The per-product log is `frames-<reader>.jsonl` and the elapsed time for the sweep is in `run-<reader>.json`. The experiment runs offscreen on macOS and is separate from the shipping Quick Look extension.

[Full-corpus M2 Max results](../../../Benchmarks/2026-11-29-m2-max-full-furniture.md)

## Direct GLB load and draw on warm renderers

`compare-direct` opens the original GLB for each renderer and measures through the first completed GPU draw. It retains the devices, render targets, and pipelines between models. Each request runs preflight, decodes geometry and materials, and creates fresh model resources. The NoGraphicsAPI path consumes embedded KTX2 bytes directly, selects ETC2/ASTC, and runs the UASTC normal-map transcode on the GPU. RealityKit uses the same `loadViewerEntity` as Quick Look.

Use the screening manifest produced by the furniture corpus comparison above. To restore the same sample from the recorded benchmark on a fresh checkout, run

```sh
mkdir -p build/furniture-corpus
python3 -c 'import gzip,json; print(json.dumps(json.load(gzip.open("Benchmarks/2026-11-29-m2-max-corpus.json.gz"))["cases"]))' > build/furniture-corpus/manifest.json
```

Each compatible full-detail sample is measured six times per renderer after a separate warm-up pair. Each product gets both backend orders. The harness checks the silhouettes after timing.

```sh
build/renderer/bin/glb-model-frame compare-direct \
  build/furniture-corpus/manifest.json "$HOME/Downloads/_Furniture_abo_glb" \
  > build/direct-glb-timings.jsonl
```

## Geometry in the original furniture GLBs

`compare-mapped` opens each product's supplied `engine/<id>/<id>.glb` for both routes. One route uses GLTFKit2 and the other binds the validated interleaved mesh directly from a Metal file mapping. Both render all three maps and all mips. The harness checks silhouette overlap and RGB error after GPU completion. Use `glb-model-frame mapped input.glb frame.png` for one frame.

`meshopt-compare` measures reconstruction inside the matching `objects_ktx2` GLBs. It runs serial meshoptimizer, one CPU task per compressed view, and a Metal attribute decoder with concurrent CPU topology decoding. This stage benchmark reuses allocations and checks reconstructed buffers after each measurement.

```sh
cmake --build build/renderer --config Release --target glb-model-frame meshopt-compare --parallel
bin=build/renderer/bin
dataset="$HOME/Downloads/_Furniture_abo_glb"
manifest=build/furniture-corpus/manifest.json
"$bin/glb-model-frame" compare-mapped "$manifest" "$dataset" > build/mapped-frames.jsonl
python3 Experiments/NoGraphicsRenderer/Harness/Meshopt/compare.py "$manifest" "$dataset" \
    --bin "$bin" > build/meshopt-stages.jsonl
```

## Material and texture profiling

Use the paired furniture manifest and original dataset directory. The first command compares normal draws with instrumented draws and validates their rendered pixels. The second compares serial and concurrent libktx preparation of the same embedded images and validates every output mip.

```sh
bin=build/renderer/bin/glb-model-frame
manifest=build/furniture-corpus/manifest.json
dataset="$HOME/Downloads/_Furniture_abo_glb"
"$bin" profile-textures "$manifest" "$dataset" > build/texture-profile.jsonl
"$bin" profile-texture-workers "$manifest" "$dataset" > build/texture-workers.jsonl
```

[M2 Max stage and worker measurements](../../../Benchmarks/2026-11-29-m2-max-texture-preparation.md)

## Split ETC1S packing

This opt-in experiment builds the low-level Basis decoder from the KTX-Software v4.2.1 source. The bundled libktx serves as the reference. The runtime decodes indices into anonymous shared pages and imports them into Metal. Compute packs ETC blocks into aligned mip storage before the normal texture blits and draw. The competing libktx route also prepares the three embedded maps concurrently.

```sh
git clone --depth 1 --branch v4.2.1 --filter=blob:none --sparse \
  https://github.com/KhronosGroup/KTX-Software.git build/ktx-split-src
git -C build/ktx-split-src sparse-checkout set lib/basisu/transcoder
cmake -S Experiments/NoGraphicsRenderer -B build/mapped-release -DCMAKE_BUILD_TYPE=Release \
  '-DCMAKE_CXX_FLAGS_RELEASE=-O3 -DNDEBUG' -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DETC1S_BASIS_SOURCE="$PWD/build/ktx-split-src/lib/basisu/transcoder"
cmake --build build/mapped-release --target glb-model-frame --parallel
build/mapped-release/bin/glb-model-frame compare-split \
  build/furniture-corpus/manifest.json "$HOME/Downloads/_Furniture_abo_glb" > build/split-frames.jsonl
```

[Results on the original compressed furniture GLBs](../../../Benchmarks/2026-11-29-m2-max-etc1s-split.md)

### ARM64 index recovery

With the same Release build, `compare-indices` pairs the generic and specialized still-image loops. Both use the opaque-material RGB policy and Metal packing. The warm-up verifies all mips against libktx and compares the two rendered frames. The following eight rounds alternate route order per model and reopen the original GLB for every request.

```sh
dataset="$HOME/Downloads/_Furniture_abo_glb"
manifest=build/furniture-corpus/manifest.json
source_dir=build/ktx-split-src/lib/basisu/transcoder
probe=Experiments/NoGraphicsRenderer/Harness/ETC1S/profile.py
mkdir -p build/indices-study
build/mapped-release/bin/glb-model-frame compare-indices "$manifest" "$dataset" > build/indices-study/frames.jsonl
python3 "$probe" verify "$source_dir" build/indices-study/verify "$manifest" "$dataset"
python3 "$probe" counts "$source_dir" build/indices-study/counts "$manifest" "$dataset" 2>build/indices-study/counts.csv
```

The standalone probe reads both ETC1S RGB slices directly from each GLB. The verification pass compares the two complete index planes and palettes across every mip. The counting pass patches a private copy of KTX-Software v4.2.1 and emits a `map` record followed by one `slice` per mip. The slice fields are level, blocks, left/upper/upper-left/delta endpoint counts, selector run starts, run continuations, explicit history references, selector literals, Huffman symbols, long codes, refill events and actual refill bytes. For instruction sampling, use `sample` in place of `verify` with `--rounds 40` and attach Instruments to the printed PID. That mode runs only the original decoder with debug symbols and optimization.

[ARM64 measurements and instruction samples](../../../Benchmarks/2026-11-29-m2-max-etc1s-indices.md)

### Selector Huffman table widths

The harness compares the specialized ETC1S decoder at 10, 12, 14 and 16 lookup bits against the bundled libktx transcoder. Only the selector-symbol table changes. The script builds private source copies for the three wider variants. Each width runs four times in balanced order, with two paired rounds per invocation and a fresh warm-up that checks every uploaded mip and the rendered frame.

```sh
mkdir -p build/selector-study
python3 Experiments/NoGraphicsRenderer/Harness/ETC1S/selector_tables.py \
  build/ktx-split-src/lib/basisu/transcoder build/selector-study \
  build/furniture-corpus/manifest.json "$HOME/Downloads/_Furniture_abo_glb" \
  > build/selector-study/pairs.jsonl
```

Use `--nographics-source /path/to/NoGraphicsAPI` to reuse a local source tree. To measure lookup coverage separately, run the standalone index probe in `lengths` mode on the original Basis source. After each `map` record, stderr contains one `lengths` record per mip with the mip level and counts for code lengths 0 through 31.

[Selector table measurements and library decision](../../../Benchmarks/2026-11-29-m2-max-selector-tables.md)

### ETC1S entropy decoding within one model

With the split decoder enabled, the following comparison reopens one original GLB per request. The three routes are concurrent libktx, a Metal entropy dispatch per ETC1S texture, and a single Metal entropy dispatch over the same model’s ETC1S mip slices. Each GPU route also converts the UASTC normal map. The warm-up compares every uploaded mip against libktx and checks rendered pixels. Three measured rounds rotate route order for every product.

```sh
build/mapped-release/bin/glb-model-frame compare-entropy \
  build/furniture-corpus/manifest.json "$HOME/Downloads/_Furniture_abo_glb" > build/within-model-frames.jsonl
python3 Experiments/NoGraphicsRenderer/Harness/ETC1S/inventory.py "$HOME/Downloads/_Furniture_abo_glb"
```

[Within-model measurements and corpus inventory](../../../Benchmarks/2026-11-29-m2-max-within-model-entropy.md)

### Official Basis mip scheduling

Use the standard Release build. It includes the matching Basis headers. The harness compares whole-texture libktx, serial mip calls into the bundled Basis decoder, and two concurrent mip ranges per ETC1S texture. Each measured row includes the logical CPUs at the beginning and end of both parallel mip ranges and the signed difference between their decode completion times. Positive values mean the smaller mips finished later. Use the device tree on the machine running the benchmark to identify the cluster for each logical CPU.

```sh
build/renderer/bin/glb-model-frame compare-mip-scheduling \
  build/furniture-corpus/manifest.json "$HOME/Downloads/_Furniture_abo_glb" > build/mip-scheduling.jsonl
ioreg -p IODeviceTree -r -n cpus -l | rg 'cpu[0-9]+@|cluster-type|logical-cpu-id'
```

[M2 Max timings and core observations](../../../Benchmarks/2026-11-29-m2-max-mip-scheduling.md)
