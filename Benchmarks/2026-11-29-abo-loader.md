# RealityKit furniture loader baseline

Revision `e21cc65`, native arm64 Release optimization, M1 Ultra with 64 GiB, macOS 15.8.3. The shared app and Quick Look loader returned a framed entity with at least one mesh for all 55,671 GLBs (7,953 products, 42.99 GB). The timer ends before drawing a frame or baking a shadow.

For single-file latency, 64 products were selected with seed 20261129. All seven variants were loaded serially in shuffled order, with a small warm-up model per worker process and uncontrolled filesystem caches. The other 55,223 files were loaded with ten concurrent workers to check coverage. The table uses only the serial pass.

| Variant | Median load (ms) | 95th percentile (ms) |
| --- | ---: | ---: |
| Full WebP | 160.4 | 265.9 |
| Full KTX2 | 98.4 | 125.7 |
| Engine KTX2, plain geometry | 97.4 | 124.3 |
| KTX2 LOD1 | 72.8 | 90.8 |
| KTX2 LOD2 | 68.9 | 87.5 |
| KTX2 LOD3 | 67.6 | 86.5 |
| Collision hulls | 161.2 | 529.4 |

## What the timings explain

- Full KTX2 saved 61.6 ms over WebP at the within-product median. These variants also differ in normal-map resolution.
- In a separate serial pass on 32 products, full KTX2 spent median totals of 28.2 ms obtaining source textures, 3.3 ms allocating destinations and copying, and 66.4 ms awaiting RealityKit texture creation. Async intervals include scheduling. These independently calculated medians need not sum to median load time.
- GLTFKit2 cached source Metal textures. The 30 repeat requests among 122 source requests took a median 0.019 ms to look up, followed by 17.7 ms to create a RealityKit resource. In an isolated prototype, one resource served both roughness and metallic via per-binding channel swizzles. Across the same 32 products with two runs per variant, the paired median saving was 17.3 ms. Rendered material equivalence still needs verification.
- A serial comparison with temporary quantized, meshopt-decoded copies held textures and accessors constant. Adding meshopt cost 0.14 ms in parsing at the paired median. With meshopt removed, quantized geometry cost 0.36 ms more to pack than the engine float export.
- Collision models had no textures or supplied normals. The converter awaited one mesh resource per hull, taking a median of 15.4 ms per hull.

For renderer comparisons, add an equivalent **file open to first correctly textured frame** measurement to both paths. Use the same model, camera, viewport, cache conditions and hardware. Measure peak memory and check packed channels and color space against a reference render.

Dataset: [Amazon Berkeley Objects GLB by CodePawl](https://huggingface.co/datasets/codepawl/abo-glb), derived from Amazon Berkeley Objects (CC BY 4.0).
