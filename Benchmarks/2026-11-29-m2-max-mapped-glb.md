# File-backed geometry from the furniture engine GLBs

NoGraphicsAPI rendered the first textured frame in **13.98 ms** with file-backed geometry, compared with **14.35 ms** using GLTFKit2 on the same source files. The mapped route won on 31 of 37 products. The median within-product saving was **0.27 ms**.

| Time on the M2 Max | File-backed geometry | GLTFKit2 geometry |
| --- | ---: | ---: |
| Open through validated, bound geometry | 0.82 ms | 1.15 ms |
| Material and texture preparation | 11.91 ms | 11.81 ms |
| Submit through GPU completion | 0.76 ms | 0.76 ms |
| End to end | 13.98 ms | 14.35 ms |
| End to end, p95 | 33.89 ms | 35.75 ms |

Both routes opened the **same supplied** `engine/<id>/<id>.glb` for each timed draw. These GLBs contain interleaved float position, normal and UV streams, native 16- or 32-bit triangle indices and KTX2 images. The mapped loader opens a private page-aligned file mapping, wraps it as a shared Metal buffer, validates the document and its accessor and index ranges, and binds offsets in the original file. The shader applies framing, the node transform and normal normalization. Both loaders rebuild textures for each frame with the same ETC2/ASTC hybrid. GPU time deferred until submission belongs to the submit-through-completion phase.

The renderer, pipelines and OS file cache were warm. One priming pair preceded six timed pairs per model in balanced order. Each frame used the same lighting, camera and 768 × 512 target. Timings are medians of the 37 product medians, with nearest-rank p95. Phase medians are calculated independently. Readback and comparison followed the timer. The lowest silhouette overlap was 99.9982%, and the largest full-frame mean absolute RGB difference was 0.003 on an 8-bit scale. The fastest individual mapped request took 7.87 ms.

[Run instructions](../Experiments/NoGraphicsRenderer/Harness/README.md#geometry-in-the-original-furniture-glbs) · [All 222 pairs](2026-11-29-m2-max-mapped-glb.jsonl.gz) · [Reconstruction on the meshopt originals](2026-11-29-m2-max-meshopt.md)
