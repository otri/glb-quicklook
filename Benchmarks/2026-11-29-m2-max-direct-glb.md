# Original GLB to first completed frame on warm renderers

On the M2 Max, the NoGraphicsAPI ETC2/ASTC hybrid reached its first fully textured frame in **17.63 ms**. The shared GLBQuickLook RealityKit loader and offscreen renderer took **97.45 ms**. NoGraphicsAPI was faster on all 37 paired products, with a median within-product speedup of **5.52×** and a median saving of **79.37 ms**.

| Metric | NoGraphicsAPI ETC2/ASTC | GLBQuickLook RealityKit |
| --- | ---: | ---: |
| Load and prepare, median | 16.78 ms | 95.44 ms |
| Submit and wait, median | 0.86 ms | 2.05 ms |
| End to end, median | **17.63 ms** | **97.45 ms** |
| End to end, p95 across products | 41.50 ms | 106.02 ms |
| Range of product medians | 11.30–45.66 ms | 85.53–112.37 ms |

Each request opens the original full-detail KTX2 GLB. Both backends run their normal validation and rebuild geometry, materials and textures. NoGraphicsAPI consumes embedded image bytes in memory. It transcodes eligible color and metallic/roughness maps to ETC2, stages geometry and texture data, and submits the UASTC normal transcode, mip upload and draw in a single GPU submission. RealityKit uses the application's shared `loadViewerEntity` function, attaches the entity and renders it with `RealityRenderer`. Neither path reads or writes a prepared model file. The phase split follows each API's boundary. Submit-and-wait is wall time, and includes work the backend defers until the draw.

Both renderers were primed once and reused their devices and render targets. Previous scenes were cleared and the camera set before each request. Models were requested serially with ordinary warm OS file caches. The timer starts before model loading and ends when the GPU signals frame completion. Readback, silhouette verification and JSON reporting are outside the interval. This measures the offscreen renderer and shared viewer loader. Finder extension launch, window compositing and presentation are outside the measurement.

The comparison uses the 37 compatible full-detail models in the existing stratified 48-product sample. The direct NoGraphicsAPI loader currently supports one opaque indexed triangle primitive with the three expected maps. Both renderers used the same fitted camera, 768 × 512 target and contrasting studio background. Six measured opens per backend per model yielded 222 pairs. Each backend went first three times per product. Figures use one median per product, and p95 is the nearest-rank percentile of those medians. The minimum silhouette intersection-over-union was 99.9978%. The two lighting implementations differ.

[Run the direct benchmark](../Experiments/NoGraphicsRenderer/Harness/README.md#direct-glb-load-and-draw-on-warm-renderers) · [Per-pair results](2026-11-29-m2-max-direct-glb.jsonl)
