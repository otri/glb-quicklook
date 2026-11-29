# Meshopt reconstruction on the M2 Max

For a single furniture model, four CPU tasks reconstructed the geometry into GPU-visible buffers in **0.042 ms** at the corpus median. A Metal compute prototype reconstructed the three attribute streams while the CPU decoded the triangle stream in **0.627 ms**. Parallel CPU decoding won all 37 comparisons against this hybrid. On 10 models the serial CPU decoder also beat dispatching four CPU tasks.

| Geometry reconstruction | Median | p95 | Largest mesh, 158,820 triangles |
| --- | ---: | ---: | ---: |
| Serial CPU, optimized meshoptimizer | 0.059 ms | 0.622 ms | 0.897 ms |
| CPU, one task per compressed view | 0.042 ms | 0.297 ms | 0.468 ms |
| GPU attributes and CPU triangles, wall time | 0.627 ms | 1.321 ms | 1.528 ms |

Each GLB contained four independently compressed views. The CPU routes use the project's pinned meshoptimizer 0.25 with arm64 SIMD and Release optimization. Across models, the serial medians were 0.029 ms for indices and 0.031 ms for attributes including the octahedral filter. The CPU writes directly into shared Metal buffers at the original quantized strides and index widths.

The GPU prototype reads the file-backed Metal buffer. Attribute group offsets depend on preceding variable-length payloads. The CPU scans headers and escape lengths and builds a fresh directory on every timed request. The GPU unpacks groups of 16 vertices in parallel, combines delta sums across groups and tiles, then reconstructs octahedral normals. The triangle decoder maintains recent-edge and recent-vertex state. The prototype runs that stream on the CPU after committing the attribute work. At the median the directory took 0.034 ms and the submitted GPU commands took 0.143 ms. Wall time also includes command encoding, submission, CPU index decoding and waiting for completion. [Khronos bitstream specification](https://github.com/KhronosGroup/glTF/blob/main/extensions/2.0/Vendor/EXT_meshopt_compression/README.md)

The sample comprises the 37 paired full-detail `objects_ktx2` originals. Each model ran one warm-up and 18 measured rounds, rotating route order, with warm inputs and allocated destinations. Verification followed each route. Positions, UVs, indices and the fourth normal byte matched the CPU reference exactly. Reconstructed signed 8-bit normal components differed by at most one unit. Figures report medians per model followed by median or nearest-rank p95 across models. The stage timer excludes file opening, GLB metadata validation, buffer allocation, texture processing and rendering. A renderer that encodes compute and draw together could avoid a standalone wait. This experiment measures single-model latency with a separately submitted compute workload.

## Cost in a complete frame

A separate warm-renderer run reopened the same 37 compressed GLBs and timed through the first fully textured GPU frame. The existing NoGraphicsAPI loader with GLTFKit2 took **18.1 ms** at the median. Open, validation, scene import and geometry binding together took **1.88 ms**. Material and texture preparation took **14.86 ms**, and submission through GPU completion took **0.88 ms**. Six balanced NoGraphicsAPI/RealityKit pairs per product used the same camera and silhouette check as the original comparison. RealityKit took 110.2 ms at the median in this run. Phase medians are calculated independently. These frame timings use the existing renderer. The compute prototype and direct-to-buffer CPU decoder were timed in the reconstruction experiment above. [Full-frame stage measurements](2026-11-29-m2-max-compressed-frame-stages.jsonl.gz)

[Run instructions](../Experiments/NoGraphicsRenderer/Harness/README.md#geometry-in-the-original-furniture-glbs) · [All 666 measured rounds](2026-11-29-m2-max-meshopt.jsonl.gz) · [Original compressed GLB to completed frame](2026-11-29-m2-max-direct-glb.md)
