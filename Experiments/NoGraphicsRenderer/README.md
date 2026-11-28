# NoGraphicsAPI renderer experiment

This standalone target exercises the first part of a possible glTF renderer on Apple silicon. It uploads a single RGBA texel, stores the texture at descriptor index 1 and draws a triangle with that index in its GPU-addressed draw arguments. The fragment shader reads green and blue from the same packed image, as a glTF material would for roughness and metallic. The probe checks the rendered center pixel and a background pixel after GPU completion.

The experiment uses the native Metal 4 backend and its root-argument and texture-pool conventions. The generated Metal library is embedded in the executable. [Pinned NoGraphicsAPI source](https://github.com/sebbbi/NoGraphicsAPI/tree/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89)

## Run on the MacBook Pro

Use an Apple silicon Mac running macOS 26 or later. Building from source requires Xcode 26 with the Metal compiler, Git, CMake 3.24 or newer, and network access for the pinned dependency. From the repository root:

```sh
cmake -S Experiments/NoGraphicsRenderer -B build/nographics-renderer -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_ARCHITECTURES=arm64
cmake --build build/nographics-renderer --target glb-renderer-probe --parallel
ctest --test-dir build/nographics-renderer --output-on-failure
```

A prebuilt executable can also run directly on a supported Mac. Success prints `Packed material triangle passed foreground and background readback.`

## First model comparison

The model CLI renders the full-detail ABO sofa to a 768 × 512 sRGB PNG. It uses the shared viewer preflight and budget, GLTFKit2 scene and meshopt decoding, and the existing accessor conversion functions. The standalone Metal renderer owns texture conversion, indexed drawing, depth testing and metallic/roughness shading. The RealityKit mode runs the application's shared loader and renders offscreen with the same camera and two light directions. [M2 Max measurements](../../Benchmarks/2026-11-29-m2-max-sofa.md)

Build the pinned GLTFKit2 framework first using the [handoff](HANDOFF.md). Xcode 27 requires an override for the fork's deployment target. For the offline checkout, run from the repository root:

```sh
mkdir -p build
printf '%s\n' 'MACOSX_DEPLOYMENT_TARGET = 12.0' > build/renderer-vendor.xcconfig
XCODE_XCCONFIG_FILE="$PWD/build/renderer-vendor.xcconfig" make vendor GLTFKIT2_LOCAL="$PWD/build/gltfkit2-source"
cmake -S Experiments/NoGraphicsRenderer -B build/nographics-renderer \
  -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DFETCHCONTENT_SOURCE_DIR_NOGRAPHICSAPI="$PWD/build/nographics-source"
cmake --build build/nographics-renderer --target glb-model-frame --parallel

frame=build/nographics-renderer/bin/glb-model-frame
sofa="$HOME/Downloads/_Furniture_abo_glb/objects_ktx2/B07QFP4T8V/B07QFP4T8V.glb"
mkdir -p build/sofa-frames
"$frame" etc-hybrid "$sofa" build/sofa-frames/sofa.png
python3 Experiments/NoGraphicsRenderer/profile_frames.py "$frame" "$sofa" build/sofa-frames --rounds 24
```

| Mode | ETC1S RGB maps | UASTC map |
| --- | --- | --- |
| `astc` | CPU to ASTC 4×4 | CPU to ASTC 4×4 |
| `hybrid` | CPU to ASTC 4×4 | Metal compute to ASTC 4×4 |
| `etc-astc` | CPU to ETC2 RGB | CPU to ASTC 4×4 |
| `etc-hybrid` | CPU to ETC2 RGB | Metal compute to ASTC 4×4 |
| `rgba8` | CPU to RGBA8 | CPU to RGBA8 |
| `realitykit` | GLTFKit2 device policy | GLTFKit2 device policy |

For `KHR_texture_basisu`, libktx loads the encoded image and inflates Zstd where applicable. ETC1-compatible RGB blocks can be sampled by an ETC2 RGB Metal texture. The model target applies a small [format patch](etc2-metal.patch) to its build copy of the pinned Metal backend. Alpha-bearing inputs use ASTC in the compressed modes. The GPU path stages inflated UASTC blocks, converts them in place, and copies the resulting ASTC blocks into a sampled texture. The shader samples base color as sRGB, reads roughness and metallic from the linear green and blue channels, and reconstructs the normal-map basis from position and UV derivatives.

The CLI expects the sofa's feature set, including one static indexed triangle primitive, UV set zero, repeat addressing and three embedded texture maps. Append `base`, `packed` or `normal` after the output path for diagnostic views. The normal view visualizes the final world-space normal. Each NoGraphicsAPI run checks the uploaded bytes of every mip after the timed frame. In compute modes it also transcodes the UASTC input independently with libktx and compares those reference bytes to the GPU texture readback.

## Furniture corpus comparison

The corpus driver samples 48 full-detail products across six file-size bands, checks the corpus extremes, and measures three lower LODs on matched products. It fits the same camera to each product on both backends. Validation uses a contrasting clear color to compare silhouettes, checks that the complete object fits in frame, and compares the CPU and GPU transcode images. The timed runs use the gray studio background. A full run requires the local CodePawl ABO export, Python 3 and ImageMagick 7.

```sh
python3 Experiments/NoGraphicsRenderer/profile_corpus.py \
  build/nographics-renderer/bin/glb-model-frame \
  "$HOME/Downloads/_Furniture_abo_glb" build/furniture-corpus
```

The output directory contains the selection and exclusions in `manifest.json`, per-process timings in `observations.jsonl`, and the rendered PNGs for each product and LOD. [M2 Max corpus results](../../Benchmarks/2026-11-29-m2-max-corpus.md)
