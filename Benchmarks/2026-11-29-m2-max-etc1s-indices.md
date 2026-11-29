# Specializing ETC1S index recovery on the M2 Max

Specializing the Basis decoder for contiguous four-byte index pairs reduced median time from the original GLB to the first completed frame from **9.59 to 8.66 ms**. All 37 products improved on their eight-run median. One product, B01LONQ3TS, finished under 5 ms in all eight runs (median **4.63 ms**). A second product crossed 5 ms once. Overall, 9 of 296 specialized frames and 0 of 296 reference frames crossed that threshold.

| Warm measurement | Generic median | Specialized median | Generic p95 | Specialized p95 |
| --- | ---: | ---: | ---: | ---: |
| Original GLB through GPU completion | 9.59 ms | 8.66 ms | 11.93 ms | 11.35 ms |
| CPU index recovery, slowest RGB map per request | 5.78 ms | 4.95 ms | 6.69 ms | 5.71 ms |
| Largest mip, slower of the two RGB maps | 4.32 ms | 3.66 ms | 5.01 ms | 4.29 ms |

The median paired frame saving was **0.91 ms**. Each row first takes eight measurements per product and reduces them to a median, then takes the median or nearest-rank p95 across products. The fastest single specialized frame took 4.55 ms.

## What changed

The experimental runtime compiles a small caller in the same translation unit as the pinned Basis decoder and explicitly inlines the slice decoder at that call site. Clang can propagate the destination format, row layout, stride and still-image flags through the block loop. This removes the runtime output-format switch and unused video and conversion paths from that loop. The source bitstream, decoding rules and validation come from the same upstream function on both routes. The new route is selectable as `ModelBatchStillIndicesMetal`. It uses scalar ARM64 and the existing Metal block packer.

## Where the original loop spends time

The standalone probe counted 12,932,499 RGB blocks per material role, including every mip of 37 textures in each role. A run start still consumes a Huffman selector symbol. Subsequent blocks in that run reuse the head of the history without decoding a selector symbol.

| Share of RGB blocks or Huffman calls | Base color | Metallic/roughness |
| --- | ---: | ---: |
| Selector run continuation, as a share of blocks | 26.3% | 63.3% |
| All blocks in selector runs, including starts | 28.1% | 64.9% |
| Explicit history reference outside a run | 24.7% | 16.4% |
| Literal selector | 47.2% | 18.7% |
| Left endpoint predictor | 52.7% | 85.1% |
| Huffman calls that refill | 81.4% | 75.3% |
| Huffman calls that traverse the tree beyond the 10-bit lookup | 39.4% | 32.8% |

A separate five-second Instruments trace sampled the uninstrumented generic decoder, with both RGB maps processed serially. Among **4,676** timer-sampled program counters inside the ARM64 slice function, **42.3%** landed in inlined Huffman decoding. The selector-symbol call alone accounted for **33.4%** of all slice samples. The refill lines accounted for **4.7%**, and the long-code tree walk for **8.6%**. Outside the Huffman calls, **24.2%** landed on endpoint prediction or state updates and **6.2%** on selector run/history handling. The remainder included bounds checks, format dispatch, output and instructions with no assigned source line. Source attribution uses each sampled instruction and its inline frames. These percentages estimate time statistically. Hardware cycle counts for individual branches were unavailable from the trace.

On this sample, a run shortcut would apply much more often to metallic/roughness. Base color spends more of its block budget reading fresh symbols. A wider first-level lookup for selector symbols is a candidate for another paired test, including the cost of constructing the larger table per texture.

## Measurement and verification

Each route reopens the same original full-detail GLB and includes validation, parsing, geometry, all material maps and mip levels, upload, draw and GPU completion at 768 × 512. The renderer and OS file cache were warm. The comparison covers 37 compatible models from the furniture sample, eight paired rounds per product, and both routes going first four times per product. Both routes use RGB for opaque base color, GPU conversion for UASTC normals and Metal packing for ETC1S. All diagnostics and readbacks ran outside the timed rounds.

All 888 ETC1S RGB mip index planes and their per-map palettes matched byte-for-byte. All three GPU textures for every model matched libktx mip readbacks on both routes. For 36 models the two warm-up frames matched exactly. The remaining model differed by at most one 8-bit channel level.

[Harness and commands](../Experiments/NoGraphicsRenderer/Harness/README.md#arm64-index-recovery) · [Paired frames](2026-11-29-m2-max-etc1s-indices.jsonl.gz) · [Per-mip counts](2026-11-29-m2-max-etc1s-indices-counts.csv.gz) · [Sampled instructions and inline source lines](2026-11-29-m2-max-etc1s-indices-samples.csv.gz)
