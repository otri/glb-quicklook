# Core GLB geometry and material performance on M2 Max

Release builds at `1eb3546` and `ce8d072` ran on the same Apple M2 Max. Each opened the original GLB with warm file caches and a reusable Metal device. The first-frame timer includes validation, conversion, texture preparation and GPU completion at 768 × 512 with all viewer effects. It ends before readback and excludes window presentation. There were two warmups and 24 measured loads per file per build, with interleaved order. The two redraw cases each used eight paired profiles of 50 measured GPU frames with a stationary camera.

| Model | Stage | Before median / p95 (ms) | After median / p95 (ms) | Foreground pixels before / after |
| --- | --- | ---: | ---: | ---: |
| ABO collision | first-frame | 2.37 / 2.76 | 2.36 / 2.65 | 78014 / 78013 |
| ABO WebP art | first-frame | 86.44 / 92.99 | 86.10 / 91.90 | 97717 / 97717 |
| ABO KTX2 sofa | first-frame | 14.17 / 15.30 | 13.56 / 14.55 | 88173 / 88173 |
| ABO KTX2 light | first-frame | 444.29 / 459.91 | 431.99 / 448.19 | 9430 / 9430 |
| Monocle JPEG model | first-frame | 169.19 / 178.82 | 168.45 / 172.34 | 46174 / 46174 |
| Monocle WebP cup | first-frame | 43.02 / 48.08 | 42.88 / 45.61 | 53701 / 53701 |
| Bare triangle | first-frame | 1.83 / 2.77 | 1.77 / 3.62 | 36539 / 36539 |
| ABO KTX2 sofa | redraw | 0.5445 / 0.5900 | 0.3730 / 0.4480 | — |
| Monocle JPEG model | redraw | 0.4710 / 0.5810 | 0.4420 / 0.5435 | — |

0 threshold exceedances across 7 load and 2 redraw cases. The median gate requires both a 5% increase and an absolute increase of 0.5 ms for loads or 0.030 ms for redraws. The p95 values are descriptive. The new renderer applies authored tangent frames and material sidedness, which can change foreground coverage.

The first implementation increased the Monocle redraw median from 0.479 to 0.567 ms (+18.2%). This model uses a normal map and a double-sided material without authored tangents. Specializing the common triangle shaders for built-in samplers and derivative tangent frames brought the final pair to 0.471 and 0.442 ms. Both runs are included in the raw measurements. Among the seven first-frame cases, the bare triangle had a higher p95 in the final comparison (2.77 to 3.62 ms).

To reproduce the eight redraw pairs per model, pass `--redraw-pairs 8` to the linked command.

[Raw paired measurements](2026-11-30-m2-max-core-geometry.jsonl.gz) · [Reproduction command](2026-11-30-m2-max-compatibility.md#reproduce)
