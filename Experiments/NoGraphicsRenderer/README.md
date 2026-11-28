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

The next milestone is one real KTX2 furniture GLB with correctly framed geometry, base color, packed roughness/metallic and a normal map. The pinned public API accepts its own texture objects for the descriptor heap. Establish a working upload path and measure copies explicitly before attempting native Metal texture interop. Compare the same file in both renderers on the same Mac, including file-open to first textured frame, peak memory and visual checks. The probe's synthetic frame is a correctness check. [RealityKit loading baseline](../../Benchmarks/2026-11-29-abo-loader.md)

The [loader and renderer handoff](HANDOFF.md) covers the verified MacBook checkout, offline dependencies, first fixture, texture-format compatibility and first-frame acceptance criteria.
