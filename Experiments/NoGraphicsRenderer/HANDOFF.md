# Building the NoGraphicsAPI GLB loader and renderer

**First deliverable:** open the full-detail KTX2 sofa on OTriProMax, render its indexed mesh with base color, metallic/roughness and tangent-space normals, save a reference image, and measure file-open to first correctly textured frame against RealityKit on the same Mac. Keep this first comparison in the standalone experiment so opening a model in Finder continues to use the production loader.

## Pick up on the MacBook

The M2 Max checkout is at `~/Projects/Experimental/glb-quicklook-renderer`, branch `experiment/nographicsapi-renderer`. Commit `2de4718` built in Release and passed `packed-material-readback` on the GPU. Its shader draws a synthetic triangle and verifies two pixels. GLB ingestion, PBR shading and the first-frame benchmark are the work ahead.

Run from the MacBook checkout. The existing offline dependency is at `build/nographics-source`. Its pin is `ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89`. If rebuilding on a fresh machine, use the [online build instructions](README.md) or extract the pinned source archive from the Monocle handoff.

```sh
cd ~/Projects/Experimental/glb-quicklook-renderer
cmake -S Experiments/NoGraphicsRenderer -B build/nographics-renderer \
  -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DFETCHCONTENT_SOURCE_DIR_NOGRAPHICSAPI="$PWD/build/nographics-source"
cmake --build build/nographics-renderer --target glb-renderer-probe --parallel
ctest --test-dir build/nographics-renderer --output-on-failure
```

Run GPU tests from a session with Metal device access. The linked agent's sandbox returned zero Metal devices on this Mac. Host execution and Terminal both passed.

For the model loader, `make vendor` builds the project's GLTFKit2 fork at `5e7ba313760399019087b68fa370f34ff4599563`, including meshopt and KTX2 support. For a first offline build, use the supplied Git bundle:

```sh
share=/Volumes/home/Monocle/GLBQuickLook-Renderer-2de4718
git clone -b quicklook-lod-support "$share/GLTFKit2-5e7ba31.bundle" build/gltfkit2-source
make vendor GLTFKIT2_LOCAL="$PWD/build/gltfkit2-source"
```

The framework is then at `vendor/otri/current/GLTFKit2.framework`. The current probe links only NoGraphicsAPI, so linking and locating the framework in the new model executable is part of the first implementation step.

## Fixture and expected result

```sh
sofa="$HOME/Downloads/_Furniture_abo_glb/objects_ktx2/B07QFP4T8V/B07QFP4T8V.glb"
shasum -a 256 "$sofa"
```

Expected SHA-256: `3227df9282a9affcaaf79cdd7c9e7c999b427438f68487b41bbf4c0ea0ce1515`. The 1,656,368-byte file has one indexed primitive, 47,168 triangles, quantized positions, normals and UVs, and three KTX2 images. Follow each glTF texture's BasisU source index. Texture indices 0, 1 and 2 refer to image indices 2, 0 and 1 respectively. The mesh has no tangent attribute. The matching `engine/B07QFP4T8V/B07QFP4T8V.glb` provides plain geometry for diagnosing decoding differences.

## Implementation sequence

1. **Load and frame the mesh.** Add a sibling CLI target that takes a GLB path. Use GLTFKit2 to parse the scene and decode meshopt buffers. Reuse the existing preflight and memory-budget policy, keeping cancellation checks between allocation and upload stages. The [converter](../../ThirdParty/GLTFKit2/GLTFRealityKit.swift) shows how to handle accessor offsets, strides, normalization and index widths. Extract only the shared decoding needed by the new target. Apply node transforms and compare bounds, triangle count, and a depth-tested silhouette with the RealityKit view. Preserve the existing triangle probe as the GPU smoke test.
2. **Upload each distinct image once.** Give each image a descriptor index and each material its texture indices, samplers and factors. Base color needs sRGB decoding; metallic/roughness and normals need linear sampling. Read green for roughness and blue for metallic. Reconstruct a tangent basis for the normal map and check handedness against a reference. Start with the existing [draw and synchronization code](Probe.cpp) and [shader bindings](PackedMaterial.metal). Keep heaps, descriptors and staging storage alive through GPU completion, including on cancellation.
3. **Resolve the texture format boundary explicitly.** GLTFKit2's KTX2 path returns an `MTLTexture`; the pinned public NoGraphicsAPI descriptor writer takes a `gpu::Texture*`. There is no public native-texture import in that pin. The Studio1 run saw ETC2 RGB, ETC2 RGB sRGB and ASTC 4×4 LDR for this sofa. Log what the M2 Max actually produces. The pin exposes ASTC 4×4 and selected BC formats but lacks matching ETC2 RGB entries. Start with a supported transcode target or a measured RGBA8 upload fallback and verify mip layout and color space. Count transcode, staging bytes and copies. Evaluate adding compatible formats or native interop after that baseline.
4. **Verify the frame and measure.** Save renders of both backends with matching viewport, camera, exposure, lights, background and output color space. Check orientation, framing, base-color detail, highlights and the normal map. Use per-channel diagnostic views if appearances differ. Record a cold-process run, then alternate repeated Release runs and report median and p95 with sample counts. Start both timers immediately before file open. Stop both at GPU completion of the first fully textured frame for an offscreen comparison, or at first presentation for a windowed comparison. Record parse, geometry preparation, texture decode/upload, shader or pipeline setup, rendering and peak memory separately. Read back or encode comparison images outside the timed interval.

The [existing benchmark](../../Benchmarks/2026-11-29-abo-loader.md) ends at a framed RealityKit entity on an M1 Ultra. Use it to identify costs. Collect a fresh M2 Max RealityKit first-frame baseline before claiming a speedup. Once the sofa passes, extend to its LODs, the WebP version and a product-matched sample before considering app or Quick Look integration.
