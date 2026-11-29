# Why the first frame waits for textures on M2 Max

CPU Basis transcoding used a median **84.9%** of material and texture preparation across 37 full-detail furniture models. The renderer converts the base-color and packed metallic/roughness maps serially. Both are 2048 × 2048 ETC1S/BasisLZ images with full mip chains. Even an ETC2 RGB destination requires libktx to reconstruct blocks from codebooks and entropy-coded slices. The uploaded textures stay block-compressed. An independent eight-second CPU stack sample found 3,429 samples with the ETC1S slice transcoder at the top of the stack. [KTX bitstream specification](https://github.khronos.org/KTX-Specification/ktxspec.v2.html#basislz)

| CPU work per model across the three maps | Median (ms) | p95 (ms) |
| --- | ---: | ---: |
| Inspect KTX2 metadata, check format and bounds | 0.004 | 0.007 |
| Load image data, including Zstd inflation | 1.138 | 1.714 |
| libktx Basis transcode | **10.072** | **28.766** |
| Allocate staging buffers and destination textures | 0.488 | 0.667 |
| Fill aligned mip staging buffers | 0.353 | 0.510 |
| Mip layout, compute arguments, descriptors, cleanup and material binding | 0.026 | 0.032 |
| Entire instrumented material and texture interval | **11.974** | **31.268** |

The table sums each phase across maps for every request, takes six-run medians per model, then reports median and nearest-rank p95 across models. Each row is aggregated independently. The binding and harness time outside native calls was 0.007 ms at the median. The normal map accounted for 1.113 ms of image-data loading. All 37 normals were 1024 × 1024 Zstd-compressed UASTC. The GPU converted them to ASTC in a median 0.042 ms during submission.

| Source map | CPU transcode median | CPU transcode p95 | GPU destination |
| --- | ---: | ---: | --- |
| Base color | 6.72 ms | 27.08 ms | ETC2 RGB sRGB on 33 products, ASTC 4×4 sRGB on four |
| Packed metallic/roughness | 2.85 ms | 6.71 ms | ETC2 RGB linear on all 37 |
| Normal | GPU conversion | GPU conversion | ASTC 4×4 linear on all 37 |

The four ASTC base-color maps contain an extra alpha slice. All four materials are opaque. Their base-color transcode alone took **10.28–27.68 ms**, compared with **2.82–7.58 ms** on the RGB cohort. These groups have different source images and the comparison includes both the extra input slice and the destination format. The slowest model, B07QJXW4JR, spent 27.68 ms on base color and 6.93 ms on metallic/roughness. Its material and texture preparation took 37.24 ms.

## Original GLB through first GPU completion

The Release harness reopened the same 37 original `objects_ktx2` GLBs used in the meshopt experiment. The device, pipelines and OS file cache were warm. Each draw rebuilt model assets and uploaded every mip. One warm-up pair preceded 222 measured pairs with balanced draw order and rotating model order. Readback and image comparisons followed the timer. Silhouettes matched exactly across every pair and the maximum absolute 8-bit color difference was two levels.

Ordinary draws took **14.74 ms** end to end, including **11.79 ms** for material and texture preparation and **0.74 ms** for submission through completion. Instrumented draws took **14.89 ms** end to end. The median marked GPU intervals were 0.042 ms for compute, 0.046 ms for blits and 0.052 ms for drawing. Markers can perturb scheduling. One marked blit interval reached 12.76 ms. The ordinary submit-and-wait measurement is the timing to use for the normal path. The earlier comparison interleaved this renderer with RealityKit and measured 14.86 ms for material and texture preparation. These are separate runs.

## Testing independent CPU texture work

A second experiment passed each map's original embedded KTX2 bytes to an independent libktx object. The timer covers KTX2 creation, image-data loading, ETC1S transcoding, and the dispatch and join for the parallel case. Outputs were the native color/packed blocks and inflated UASTC blocks ready for Metal. Six order-balanced pairs per model checked every output mip byte-for-byte. File opening, validation, output destruction, Metal allocation, staging and GPU work were outside this stage timer.

| CPU preparation of the same three inputs | Median (ms) | p95 (ms) |
| --- | ---: | ---: |
| Serial | 10.99 | 29.93 |
| One CPU task per texture | **6.86** | **27.07** |

Concurrent preparation was faster on all 37 products. The median within-product saving was **3.78 ms**. The largest individual map still sets a floor for each model. The worker experiment measures the CPU stage in isolation. The renderer used for the completed-frame measurements above prepares the textures serially.

[Frame and texture timings](2026-11-29-m2-max-texture-profile.jsonl.gz) · [CPU worker pairs](2026-11-29-m2-max-texture-workers.jsonl.gz) · [Run instructions](../Experiments/NoGraphicsRenderer/Harness/README.md#material-and-texture-profiling)
