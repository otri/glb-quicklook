# Within-model ETC1S entropy decoding on the M2 Max

Concurrent bundled libktx reached the first fully textured frame in **11.80 ms** at the median. The Metal slice decoder took **354.69 ms** with one dispatch per ETC1S texture and **355.11 ms** with one dispatch for the model. Combining the dispatches increased the median paired product time by 0.17 ms. The combined route was faster on 11 of 37 products. All routes opened one original GLB at a time.

| Route | Median frame | p95 frame | Median CPU load through staging | Median submit through GPU completion |
| --- | ---: | ---: | ---: | ---: |
| Concurrent libktx for ETC1S | 11.80 ms | 16.38 ms | 10.63 ms | 1.16 ms |
| Metal entropy, one dispatch per ETC1S texture | 354.69 ms | 430.45 ms | 4.43 ms | 348.76 ms |
| Metal entropy, one dispatch per model | 355.11 ms | 429.70 ms | 4.52 ms | 348.92 ms |

## What the kernel does

Each model has two ETC1S maps in the timed sample. One dispatch can carry all 24 RGB mip jobs. Each job points to its own stream, the map’s shared codebooks and four Huffman tables, and a destination range of eight-byte blocks. The CPU reads the original embedded KTX2 data, expands the codebooks and Huffman tables using Basis, and copies the compressed slices into padded shared staging storage. This packing and the copy into Metal-visible storage are timed.

One 32-lane workgroup owns a slice. All lanes initialize selector history. Lane zero reads the slice in raster order, keeping the bit cursor, predictor bits for the next row, previous-row endpoints, selector history, and run counts. It peeks at the next ten bits for a Huffman table lookup and walks the long-code tree when required. Endpoint prediction is selected for a 2 × 2 group of blocks. A block can copy a neighbor's endpoint or decode a delta. The selector can be a literal codebook index, a reference to the evolving history, or a reuse of the history head during a run.

The two recovered indices address already packed 32-bit codebook words. The shader writes both words to their fixed output position. A compute-to-transfer barrier precedes the mip blits into compressed sampled textures. The normal map uses the existing UASTC-to-ASTC GPU kernel. Blits and rendering share the submission with both conversions.

The two largest slices hold three quarters of the ETC blocks in every timed model. One reader per slice gives these long streams very little GPU parallelism. Separate dispatches already use one command buffer and a common completion wait. The results apply to this mapping of slices to workgroups. The hot loop uses one active lane out of 32 per group. A separate Metal System Trace recorded GPU execution intervals but supplied no shader samples or per-core stall counters, so the timings cannot quantify pipeline bubbles.

## How many textures are available?

An inventory of all 7,953 full-detail originals counted distinct source images referenced by mesh primitive materials. Across the corpus 15 GLBs use zero images, 84 use one, 835 use two, 6,676 use three, and 343 use four. The KTX2 header identified the following subset as BasisLZ images.

| BasisLZ images referenced per GLB | Models |
| ---: | ---: |
| 0 | 33 |
| 1 | 558 |
| 2 | 6,999 |
| 3 | 363 |

## Measurement

The Release harness warmed and validated each of the 37 compatible full-detail models before collecting three rounds with rotated route and model order. Each of the 333 measured requests includes opening the original GLB on a warm OS cache, scene and material preparation, all mip levels, and completion of a 768 × 512 frame. Routes share the opaque base-color and normal-map policies. The table summarizes the median and nearest-rank p95 of the 37 per-model medians. Phase medians are computed independently. Each warm-up route compared every uploaded mip to libktx, and both GPU frames matched the CPU control to within one 8-bit channel level.

[Reproduction commands](../Experiments/NoGraphicsRenderer/Harness/README.md#etc1s-entropy-decoding-within-one-model) · [Per-model observations](2026-11-29-m2-max-within-model-entropy.jsonl.gz) · [Metal slice decoder](../Experiments/NoGraphicsRenderer/Runtime/NoGraphics/ETC1S/Entropy.metal)
