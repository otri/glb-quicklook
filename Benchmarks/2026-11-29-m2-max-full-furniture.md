# Every full-detail furniture model on a warm M2 Max renderer

One persistent Metal renderer drew all 7,953 products from the local CodePawl ABO full-detail KTX2 export at 768 × 512. The fastest prepared-file sweep took **16.07 seconds (494.7 models/s)**. Starting with the original GLBs and no prepared inputs took **39.52 seconds (201.2 models/s)** with five preparation workers. Both measurements include frame readback and verification for every asset.

| Input and reader | Whole sweep | Models/s | Median request | p95 | p99 | Under 5 ms |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Original GLBs, five preparation workers | 39.52 s | 201.2 | 26.03 ms | 49.64 ms | 57.24 ms | 13 / 7,953 |
| Prepared files, GPU wraps each file mapping | 39.41 s | 201.8 | 3.70 ms | 5.50 ms | 8.07 ms | 7,304 / 7,953 |
| Prepared files, one reusable shared Metal buffer | 28.54 s | 278.7 | **2.45 ms** | **3.38 ms** | **5.45 ms** | **7,868 / 7,953** |
| Prepared files, two buffers with one read ahead | **16.07 s** | **494.7** | 2.69 ms | 3.89 ms | 6.26 ms | 7,775 / 7,953 |

The single-buffer reader gave the lowest individual request latency. Reading the next model while the GPU finished the current one gave the highest sustained throughput. Prepared request time begins before opening the file and ends when the GPU completes the draw. The two-buffer timer includes time waiting behind the preceding model. The original-GLB timer begins when a preparation worker starts the product and ends when the driver receives its verified frame, including queueing, temporary-file I/O, readback and the interprocess response. The percentiles use one observation per product per sweep.

The slowest product in every path was chandelier `B07B4Z98R6`, with 11,540,224 triangles and a 231 MiB prepared file. It took 47.34 ms on demand with the shared buffer, 46.60 ms in the pipelined sweep, and 206.72 ms from the original GLB. Its on-demand GPU interval was 4.02 ms.

## Work and coverage

The source path expands meshopt streams into compact, quantized vertex and index buffers and uses libktx on the CPU to transcode every Basis mip once, including UASTC normals. Eligible RGB images use native ETC2 and the others use ASTC 4×4. Prepared files carry those blocks, geometry, material bindings and per-draw transforms. Metal uploads compressed mips directly into private textures. Each model draws fresh geometry and texture content. Only renderer state, input buffers and reusable texture allocations persist. The complete prepared library occupies **58.49 GiB**, compared with **8.60 GiB** of source GLBs. Median prepared file size was 6.97 MiB.

The run covered **8,042 draws and 340,137,126 triangles**. Every product’s submitted triangle count matched its catalog entry. Every frame had visible foreground, and no foreground reached an image edge. The original-GLB path and all three prepared readers produced identical RGBA CRC-32 values for each of the 7,953 products. A separate export pass saved one JPEG per product. For 49 models, including material variants excluded from the previous benchmark and the largest chandelier, the minimum silhouette intersection-over-union against the shared RealityKit viewer was **99.9978%**. This checks geometry and framing. The two renderers use different studio shading.

## Measurement conditions

Apple M2 Max, 64 GiB unified memory, macOS 27.0.1, optimized arm64 build. Every mode primes the renderer with one complete draw. Prepared sweep wall times include startup and priming. Original-GLB sweep wall time starts after its warm-up. The timed sweeps omit JPEG encoding. Files were read from the local SSD in seeded, shuffled order under ordinary macOS file caching, without forcing cold or resident filesystem pages. Full-resolution mips and full-detail geometry were used for every product. A preceding repeat measured 15.87 seconds for the two-buffer sweep and 39.28 seconds for the original GLBs. These measurements cover the standalone offscreen experiment.

[Reproduce the run](../Experiments/NoGraphicsRenderer/Harness/README.md#warm-renderer-for-the-complete-furniture-library) · [Per-model results and independent silhouette checks](2026-11-29-m2-max-full-furniture.json.gz) · [Earlier fresh-process comparison](2026-11-29-m2-max-corpus.md)
