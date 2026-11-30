# GLB compatibility performance on M2 Max

Release builds of the main-branch renderer at `efcc4dd` and the compatibility renderer at `e3c8a3b` ran on an Apple M2 Max with 64 GiB of unified memory and macOS 27.0.1 (26A434). Both used the same arm64 GLTFKit2 build.

## Original GLB to completed first frame

Each binary kept its own Metal device alive. The harness cleared the scene, opened the original GLB, ran preflight, parsed geometry and materials, uploaded resources, and waited for the first GPU frame with soft shadows, SSAO and FXAA at 768 × 512. Timing started after scene reset and ended before pixel readback. Each file received two excluded warmups and 24 measured loads per binary. The driver rotated file order and alternated which binary ran first for each file. These timings represent warm file caches and warm pipelines.

All 168 measured loads per binary rendered visible pixels. Counts matched for every pair. The median load time stayed inside the regression gate for all seven files. The gate flags a file when its candidate median increases by both 5% and 0.5 ms.

| Original | Baseline median / p95 (ms) | Candidate median / p95 (ms) | Visible pixels, both |
| --- | ---: | ---: | ---: |
| ABO collision · 1,544 triangles | 2.03 / 2.42 | 2.17 / 2.47 | 78,014 |
| ABO WebP art · 1,020 | 89.47 / 92.26 | 88.73 / 91.96 | 97,717 |
| ABO KTX2 sofa · 115,594 | 14.22 / 14.89 | 14.22 / 14.73 | 88,173 |
| ABO KTX2 light · 11,540,224 | 446.71 / 449.42 | 443.46 / 454.76 | 9,430 |
| Monocle JPEG model · 100,000 | 173.37 / 178.99 | 172.86 / 179.01 | 46,174 |
| Monocle WebP cup · 25,000 | 43.42 / 45.39 | 43.36 / 45.03 | 53,701 |
| Bare triangle · 1 | 1.53 / 2.47 | 1.49 / 3.25 | 36,539 |

## GPU redraw of a loaded scene

The original all-purpose shader carried three additional texture-coordinate pairs on every draw. In two paired profiles it increased median all-effects GPU time for the sofa from 0.527 to 0.615 ms and for the Monocle JPEG model from 0.476 to 0.598 ms. The revised renderer keeps the original varying count for single-UV geometry and depth passes. A scene with distinct mappings within a material uses the extended color pipeline.

Each process interleaved five effect modes, discarded five warmup frames and measured 50 draws per mode. GPU timestamps include drawing at 768 × 512 with a stationary camera and cached shadow map. File I/O, texture preparation, CPU submission, window presentation and readback fall outside the timestamps. Across eight paired profiles per file, each binary ran first four times. The table gives the median of the eight profile medians and the median of their p95s, in milliseconds.

| Original | Mode | Baseline median / p95 | Candidate median / p95 |
| --- | --- | ---: | ---: |
| ABO KTX2 sofa | No effects | 0.192 / 0.326 | 0.193 / 0.327 |
| ABO KTX2 sofa | All viewer effects | 0.532 / 0.601 | 0.528 / 0.599 |
| Monocle JPEG model | No effects | 0.179 / 0.321 | 0.162 / 0.286 |
| Monocle JPEG model | All viewer effects | 0.469 / 0.605 | 0.471 / 0.595 |

An initial two-pair check of the revised renderer flagged the Monocle redraw. One pair improved from 0.461 to 0.394 ms, while the other slowed from 0.337 to 0.468 ms. The 0.032 ms aggregate increase exceeded the 0.030 ms floor. Both cases passed the same 5% and 0.030 ms thresholds in the eight-pair run. Raw results include warmups, both initial comparisons, and every extended redraw profile. [Paired measurements](2026-11-30-m2-max-compatibility.jsonl.gz)

## Reproduce

Set `BASE` and `CANDIDATE` to the release `glb-model-frame` executables, `ABO` to the ABO GLB export directory, and `MONOCLE` to the Monocle models directory. Run from the repository root with both builds on the same device.

```sh
sofa="$ABO/objects_ktx2/B075X5VCNQ/B075X5VCNQ.glb"
python3 Tools/RenderHarness/compare-performance.py \
  --baseline "$BASE" --candidate "$CANDIDATE" --rounds 24 --warmups 2 \
  --check-regressions --redraw "$sofa" --redraw "$MONOCLE/model1.glb" \
  --output paired.jsonl \
  "$ABO/collision/B000S6N026/B000S6N026_collision.glb" \
  "$ABO/objects/B075YLSC6F/B075YLSC6F.glb" "$sofa" \
  "$ABO/objects_ktx2/B07B4Z98R6/B07B4Z98R6.glb" \
  "$MONOCLE/model1.glb" "$MONOCLE/ceramic-cup.glb" Tests/Fixtures/Fuzz/valid_triangle.glb
```
