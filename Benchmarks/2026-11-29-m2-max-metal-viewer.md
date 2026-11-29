# Metal viewer coverage and redraw performance on M2 Max

All 55,671 original GLBs in the local ABO corpus rendered visible geometry at 768 × 512. The inventory contains 7,953 products, each with three LODs and one export in each of the objects, objects_ktx2, engine and collision directories. The harness cleared the scene between files, reused the Metal device, loaded each GLB, drew the frame with soft shadows, SSAO and FXAA, and read the pixels back. A magenta background distinguished visible model pixels from the clear color and ground shadow. The check establishes a visible first frame for every file. It does not assess the visual fidelity of each model. [Per-file pixel counts](2026-11-29-m2-max-metal-viewer-coverage.csv.gz)

## Cost of FXAA during interaction

Each entry is median GPU draw time in milliseconds. Each mode received five warm-up frames and 50 measured frames. The harness interleaved the modes on the same loaded scene and camera. Both configurations include soft shadows and SSAO. The measurement excludes file I/O, mesh and texture preparation, readback and window presentation.

| GLB | 406 × 436 without AA | With FXAA | 1600 × 1200 without AA | With FXAA |
| --- | ---: | ---: | ---: | ---: |
| B00DUGZFLK, bag, LOD 2 | 0.219 | 0.230 | 0.346 | 0.375 |
| B00NUS5GXA, wire shelf, LOD 1 | 0.228 | 0.235 | 0.330 | 0.353 |
| B01DN7NFRG, office chair, engine export | 0.347 | 0.332 | 0.397 | 0.451 |

At 1600 × 1200 the additional median GPU time for FXAA was 0.023–0.054 ms. At Finder pane size the difference was within 0.015 ms in either direction. Run the frame harness with `profile-effects MODEL.glb WIDTH HEIGHT` to repeat an individual comparison.
