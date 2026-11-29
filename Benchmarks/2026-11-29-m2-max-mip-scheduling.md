# ETC1S mip scheduling on the M2 Max

Keeping mip 0 on each texture’s worker and giving mips 1 through the end to one helper reduced median time from opening the original GLB to a completed, fully textured frame from **9.91 ms to 8.28 ms**. All 37 models improved on their own six-run median. The median of the 37 paired improvements was 1.39 ms.

| Texture preparation | Median frame | p95 frame |
| --- | ---: | ---: |
| One bundled libktx C API call per ETC1S texture | 9.91 ms | 12.52 ms |
| Bundled Basis C++ API, serial mips per texture | 10.04 ms | 12.35 ms |
| Same Basis API, mip 0 plus one concurrent helper per texture | 8.28 ms | 11.54 ms |

Each route prepares independent textures concurrently. The two C++ routes use the upstream implementation linked from the bundled libktx archive and its matching headers. They initialize the codebooks once per ETC1S texture. For the concurrent route, the two workers share those codebooks and use separate decoder state and output ranges. The renderer uploads ETC2 RGB blocks for the color and material maps. The normal map uses the same UASTC-to-ASTC GPU path in all three routes.

## Which cores handled the work?

The host is a 12-core M2 Max. The I/O device tree identifies logical CPUs 0–3 as efficiency and 4–11 as performance. Workers used the existing user-initiated dispatch queue. The harness recorded the logical CPU at the start and end of each range’s block decoding using `pthread_cpu_number_np`.

| ETC1S work | P at both samples | E at start, P at end |
| --- | ---: | ---: |
| Mip 0 | 444 | 0 |
| Mips 1 through the end | 443 | 1 |

Every helper finished decoding ahead of its texture’s mip 0. The median lead was 2.40 ms and the smallest lead was 0.77 ms. These are decode completion timestamps. The two CPU observations per job leave migrations between samples unobserved. This run measures the M2 Max under the available system load and provides no super-core measurements.

## Measurement

The Release harness ran one model at a time, reopened the original full-detail GLB on a warm OS file cache, prepared geometry and materials, and waited for GPU completion of a 768 × 512 frame. The GPU device and render targets were warm. One validation round across 37 compatible products checked every uploaded mip against bundled libktx byte for byte. The largest rendered channel difference was one 8-bit level. Six measured rounds rotated route order and model order, yielding 222 measured frames per route. Table percentiles use the 37 per-model medians and nearest-rank p95. All 222 measured frames on the parallel mip route exceeded 5 ms.

[Reproduction commands](../Experiments/NoGraphicsRenderer/Harness/README.md#official-basis-mip-scheduling) · [Frame timings and CPU observations](2026-11-29-m2-max-mip-scheduling.jsonl.gz)
