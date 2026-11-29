# ETC1S selector Huffman tables on the M2 Max

Use the bundled libktx transcoder for ETC1S in the renderer. The fastest custom build used a 14-bit first-level selector table. Its median original-GLB-to-frame time was **7.35 ms**, compared with **9.95 ms** for concurrent libktx. This saves **2.27 ms** on the median paired product, and 1 of 37 products reached a median below the 5 ms target. The wider tables live in private benchmark builds.

| ETC1S route | Median frame | p95 frame | Setup, slower map | Index recovery, slower map | Models below 5 ms |
| --- | ---: | ---: | ---: | ---: | ---: |
| Bundled libktx | 9.95 ms | 12.51 ms | — | — | 0/37 |
| 10-bit selector | 8.64 ms | 11.08 ms | 0.41 ms | 4.88 ms | 1/37 |
| 12-bit selector | 8.07 ms | 10.08 ms | 0.39 ms | 4.31 ms | 1/37 |
| 14-bit selector | 7.35 ms | 9.72 ms | 0.39 ms | 3.73 ms | 1/37 |
| 16-bit selector | 7.96 ms | 10.29 ms | 0.56 ms | 4.11 ms | 1/37 |

The 14-bit build improved the model median over its paired official control on 37 of 37 models. Widening the selector table alone saved **1.05 ms** on the median product versus the existing specialized 10-bit build. The full difference from libktx also includes still-image specialization and ETC block packing on Metal. The fastest individual 14-bit frame took 4.32 ms. Ten of its 296 timed frames completed below 5 ms.

## Why 14 bits helped

The earlier 33.4% sample share covers the entire selector Huffman call, including bit-buffer management and symbol consumption. A wider first lookup removes the tree walk for codes that now fit. An untimed pass recorded the lengths of all 9,529,051 decoded base-color selector symbols and all 4,751,484 metallic/roughness selector symbols across 888 RGB mips. Blocks continuing a selector run consume no selector symbol.

| Lookup width | First-level storage per ETC1S texture | Base-color symbols resolved on first lookup | Metallic/roughness symbols resolved on first lookup |
| --- | ---: | ---: | ---: |
| 10 bits | 4 KiB | 40.7% | 52.9% |
| 12 bits | 16 KiB | 67.5% | 74.3% |
| 14 bits | 64 KiB | 98.5% | 97.5% |
| 16 bits | 256 KiB | 100% | 100% |

At 16 bits, each table has four times as many 32-bit entries as at 14 bits. The few extra direct hits came with higher measured setup and index recovery times. The setup timer includes codebooks and workspace preparation.

## What was timed

The harness reopens each original full-detail furniture GLB on a warm renderer and OS file cache. Both routes run one worker per texture, use RGB for opaque base color, keep the existing UASTC normal-map conversion on Metal, and upload all compressed mips. The official comparison uses the bundled `ktxTexture2_TranscodeBasis` for ETC1S. The custom builds use the same KTX-Software v4.2.1 Basis source and still-image specialization. Only the selector-symbol table width varies among those builds. The renderer validates and parses the GLB, prepares geometry and materials, draws at 768 × 512, and waits for GPU completion in every timed request.

Four passes used a balanced width order. Each width occupied every position once. Two paired loads per model per pass alternated which decoder ran first. The resulting 1,184 pairs contain 2,368 timed frames. The table reports the median and nearest-rank p95 of 37 per-model medians. Each custom median uses eight loads per model. The pooled libktx control uses 32 per model. Setup and index recovery each take the slower of the two ETC1S maps per load, then the same median reduction. They can refer to different maps.

Before timing each executable, both routes checked every uploaded texture mip against libktx bytes for all 37 models. Paired rendered frames differed by at most 1 level per 8-bit channel. These measurements apply to the compatible full-detail sample on this M2 Max.

[Reproduction commands](../Experiments/NoGraphicsRenderer/Harness/README.md#selector-huffman-table-widths) · [Paired measurements](2026-11-29-m2-max-selector-tables.jsonl.gz)
