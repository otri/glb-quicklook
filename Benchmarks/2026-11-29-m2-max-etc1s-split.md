# ETC1S index recovery and block packing on the M2 Max

Across 37 full-detail furniture GLBs, moving from serial libktx to one CPU worker per texture reduced median time to the first completed frame from **14.55 ms to 10.16 ms**. Letting Metal pack the recovered ETC1S indices brought it to **9.71 ms**. The within-product median saving for Metal over concurrent libktx was **0.37 ms**, with 36 wins in 37 products. The fastest individual request across all six routes took **5.19 ms**.

| Original GLB through first fully textured GPU frame | Median | p95 |
| --- | ---: | ---: |
| Original serial libktx | 14.55 ms | 35.46 ms |
| Concurrent libktx | 10.16 ms | 31.76 ms |
| Concurrent index recovery, CPU packs ETC blocks | 10.17 ms | 31.77 ms |
| Concurrent index recovery, Metal packs ETC blocks | **9.71 ms** | 31.81 ms |
| Concurrent libktx, RGB for opaque base color | 10.01 ms | 12.78 ms |
| Metal packing, RGB for opaque base color | 9.73 ms | **11.91 ms** |

Each worker reads one embedded map. For eligible ETC1S images the split route uses the pinned Basis decoder’s `cIndices` output to recover one pair of 16-bit endpoint and selector indices per block. The indices and lookup tables occupy page-aligned CPU memory imported as a shared Metal buffer. Each GPU lane reads a pair and writes an eight-byte ETC block. The ordinary frame encodes packing, UASTC normal conversion, all texture blits and the draw in the same submission. The existing serial route and the default build remain available independently of the optional Basis source.

## Where the split spends time

The median of the slowest eligible RGB map per product was **5.75 ms** in CPU index recovery across its mip chain. Its largest mip accounted for approximately **4.30 ms** (the maximum largest-mip time across eligible maps per product). Palette and table setup, including preparing the mapped workspace, took **0.41 ms** for the slowest map by that measure. Each worker decodes its mip chain serially. The workers overlap across textures.

The final packing operation across the eligible maps took **0.48 ms** on the CPU and **0.078 ms** in Metal. CPU packing was measured in the staging loop of the split CPU route. Metal packing was measured in an additional draw with timestamps bracketing just the ETC dispatches. The completed-frame numbers above come from draws without GPU markers. The CPU staging measurement and the marked GPU interval represent different execution boundaries.

## Opaque base color

Four base-color images contain alpha, and all four materials declare opaque rendering. Opting into the original RGB slice gave these results for the Metal route.

| Product | Preserve alpha via ASTC | Use RGB via ETC2 | Foreground mean absolute RGB difference (0–255) |
| --- | ---: | ---: | ---: |
| B07R1PVS26 | 14.98 ms | 8.26 ms | 0.024 |
| B08DJQRNSR | 21.08 ms | 10.47 ms | 0.158 |
| B086R3LP8H | 32.56 ms | 11.32 ms | <0.001 |
| B07QJXW4JR | 31.81 ms | 11.23 ms | 0.377 |

Rendered silhouettes matched on every comparison. The largest individual foreground channel difference was 10 levels. The material uses only RGB, but changing the compressed destination changes color rounding. The feature is an explicit caller choice for maps whose alpha can be discarded.

## Measurement

The Release harness reopened the original `objects_ktx2` files on a warm renderer and OS file cache. Every request includes GLB validation, parsing, geometry, all mips, materials and completion of the 768 × 512 frame. Each product ran six times per route in rotated order, giving 1,332 timed frames after priming. Each route occupied each position once per product. Reported medians and nearest-rank p95 use one median per product. One extra diagnostic Metal draw per measured product and round supplied the isolated pack interval.

Readbacks and comparisons followed the clock. The five batch variants each checked all three maps and every mip for all 37 products in their first measured round. All 6,475 mip readbacks matched libktx byte-for-byte for their chosen destination format. Frame RGB error for same-format routes stayed below 0.00005 levels averaged over the full image. Scope is the compatible full-detail furniture sample on this M2 Max.

[Harness instructions](../Experiments/NoGraphicsRenderer/Harness/README.md#split-etc1s-packing) · [Per-model measurements](2026-11-29-m2-max-etc1s-split.jsonl.gz)
