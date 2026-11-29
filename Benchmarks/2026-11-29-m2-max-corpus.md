# First textured frame across the furniture corpus

On the M2 Max, preferring ETC2 RGB for eligible ETC1S maps saved a paired median **16.1 ms** at full detail. Moving normal-map transcoding to Metal compute saved another **6.1 ms**. The ETC2/ASTC hybrid reached its first textured frame in **65.3 ms**, compared with **264.6 ms** through the shared RealityKit viewer loader. The paired median latency ratio was 4.09×.

## Full-detail KTX2 models

37 of the 48 sampled products passed the paired comparison. Each product contributes one median from six fresh Release processes per mode. The p95 column describes the variation among product medians. Peak resident memory is the median of the per-product median process high-water marks at GPU completion. The texture payload includes every mip before staging alignment and heap padding.

| Mode | Median first frame (ms) | p95 across products (ms) | Product range (ms) | Peak RSS (MiB) | Median texture payload (MiB) |
| --- | ---: | ---: | ---: | ---: | ---: |
| `etc-hybrid` | 65.3 | 86.9 | 59.1–90.8 | 35.7 | 6.7 |
| `etc-astc` | 71.4 | 93.2 | 59.9–96.7 | 36.5 | 6.7 |
| `hybrid` | 80.3 | 101.0 | 64.5–105.1 | 43.7 | 12.0 |
| `astc` | 87.4 | 107.0 | 68.5–113.9 | 44.5 | 12.0 |
| `rgba8` | 90.3 | 95.3 | 78.4–97.7 | 101.0 | 48.0 |
| `realitykit` | 264.6 | 271.7 | 254.9–288.7 | 85.4 | — |

The ETC2/ASTC hybrid had the lowest median among all six modes on every matched product. All 37 packed maps and 33 base-color maps used ETC2 RGB. Four base-color maps used ASTC under the format policy. All 37 normal maps used ASTC. Its median GPU compute interval was 0.49 ms. The median CPU UASTC conversion was 6.79 ms. The first-frame comparison also includes shared preflight, mesh decoding, image inflation, staging, pipeline setup, upload, draw and synchronization. The measured GPU path still runs Zstd inflation and ETC1S transcoding on the CPU.

## Matched levels of detail

One passing product from each size band was followed through LOD1, LOD2 and LOD3. The rows below use only products that passed every level, with six fresh processes per product and mode. The saving is the median of the within-product CPU-minus-hybrid differences. A negative value favors CPU conversion. The normal maps measured 1024² at full detail, 512² at LOD1, 256² at LOD2 and 128² at LOD3.

| Level | Products | CPU ETC2/ASTC (ms) | Hybrid ETC2/ASTC (ms) | RealityKit (ms) | Paired saving (ms) | Hybrid wins | CPU normal transcode (ms) | GPU compute (ms) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Full | 6 | 69.7 | 65.0 | 264.1 | +5.96 | 6/6 | 6.80 | 0.49 |
| LOD1 | 6 | 57.1 | 56.2 | 258.1 | +1.06 | 5/6 | 1.60 | 0.47 |
| LOD2 | 6 | 53.2 | 53.4 | 258.0 | -0.46 | 2/6 | 0.38 | 0.46 |
| LOD3 | 6 | 52.0 | 52.1 | 257.7 | -0.13 | 2/6 | 0.10 | 0.47 |

The GPU interval stayed near 0.5 ms as the normal maps shrank. CPU conversion dropped below that interval at 256² and 128². At those sizes the paired median end-to-end differences were under half a millisecond, and the winning path varied by product.

## Coverage and correctness

The sampling frame comprised 7,953 product IDs from the local full-detail KTX2 export. The driver sorted them by file size and ID, divided them into six equal-count bands, and took eight products per band by seeded hash. Selection covered 17 catalog categories, 252–158,820 triangles and files from 0.23 to 1.99 MiB. The original sofa was outside this draw. The performance statistics describe the subset compatible with the experiment's material and geometry support.

38 products completed all six screening renders. Inclusion required the expected material features, populated silhouettes in both renderers, no foreground at the frame edge, at least 95% silhouette intersection over union, and identical CPU/hybrid pixels for each compressed format choice. Accepted full-detail silhouettes had a minimum overlap of 99.9978%. Every successful NoGraphicsAPI run checked all uploaded mip bytes. These checks cover geometry and compressed-upload integrity. The backends use different lighting implementations.

| Excluded product | Category | Screening result |
| --- | --- | --- |
| `B079L8TCVJ` | home | Expected an opaque material with all three KTX2 maps (missing required map) |
| `B07MBFDHP1` | lamp | Expected one static indexed triangle primitive (emissive, multiple primitives) |
| `B0825DBMT7` | light fixture | Expected an opaque material with all three KTX2 maps (alpha) |
| `B075X41RLD` | desk | Expected an opaque material with all three KTX2 maps (additional material features, alpha, missing required map) |
| `B0735V67RP` | rug | Expected an opaque material with all three KTX2 maps (missing required map) |
| `B075YNL7PH` | home | Expected an opaque material with all three KTX2 maps (missing required map) |
| `B07QC76LVB` | lamp | emissive |
| `B07JKTRSSZ` | chair | This experiment supports repeat and linear mip sampling (additional material features) |
| `B07HPCBT5Z` | chair | This experiment supports repeat and linear mip sampling (additional material features) |
| `B07MBFF196` | light fixture | Expected an opaque material with all three KTX2 maps (alpha, emissive) |
| `B0732GQW2Q` | rug | Expected an opaque material with all three KTX2 maps (missing required map) |

The same chandelier, `B07B4Z98R6`, was both the largest file (42.62 MiB) and the highest-triangle asset (11,540,224) in the full-detail export. In a separate single screening pass the hybrid completed in 457 ms with 1816 MiB peak RSS. It declares an emissive texture outside the experimental shader's feature set. Its timing is a stress observation and is excluded from the paired results.

## Measurement conditions

Apple M2 Max, 64 GiB unified memory, AC power, macOS 27.0.1, Xcode 27.0, arm64 Release. Each backend rendered the same local file at 768 × 512 with the same view direction, lights, field of view and camera distance. The camera was fitted to the projected catalog bounding box with a 10% margin. Screening used a magenta clear color and each backend's actual corner pixel as the background reference, with a four-level RGB tolerance. This avoids classifying gray furniture as background. Measured renders used the standard gray studio. Process starts were fresh and OS file and shader caches were warm.

1,656 measured processes ran serially after screening. Each round shuffled product/LOD order and rotated mode order within each product. The timer spans first file access through GPU completion. PNG encoding and mip verification occur afterward. This protocol measures offscreen first frames on one machine. Filesystem cold starts, Finder extension launch, interactive frame rate and a wider corpus of material features remain separate measurements.

[Run the benchmark](../Experiments/NoGraphicsRenderer/Harness/README.md#furniture-corpus-comparison) · [Selection, exclusions, validation and per-process measurements](2026-11-29-m2-max-corpus.json.gz) · [CodePawl ABO GLB dataset, derived from Amazon Berkeley Objects, CC BY 4.0](https://huggingface.co/datasets/codepawl/abo-glb)

## Full-detail results by product

Times are first-frame medians in milliseconds. Products are grouped by their original size band.

| Band | Product | Category | Triangles | File (MiB) | ETC2/ASTC CPU | ETC2/ASTC hybrid | RealityKit |
| ---: | --- | --- | ---: | ---: | ---: | ---: | ---: |
| 1 | `B075YLSC6F` | wall art | 1,020 | 0.55 | 66.7 | 60.4 | 268.8 |
| 1 | `B073WQ8JNK` | wall art | 640 | 0.32 | 59.9 | 59.8 | 257.5 |
| 1 | `B01LONQ3TS` | electronic cable | 7,824 | 0.24 | 63.2 | 59.1 | 259.2 |
| 1 | `B073P5Y9LN` | home | 252 | 0.47 | 62.8 | 61.5 | 262.7 |
| 1 | `B073P1WWTQ` | picture frame | 736 | 0.46 | 62.0 | 61.8 | 260.1 |
| 1 | `B07QF9X1LH` | desk | 5,720 | 0.23 | 63.8 | 59.4 | 257.6 |
| 2 | `B07B4M6BS1` | sofa | 19,812 | 0.76 | 62.0 | 61.7 | 260.2 |
| 2 | `B073P14C4B` | wall art | 592 | 0.73 | 66.5 | 63.4 | 261.1 |
| 2 | `B07JCRRBGN` | sofa | 34,184 | 0.73 | 67.7 | 64.6 | 259.2 |
| 2 | `B07DBG26SH` | stool seating | 22,812 | 0.79 | 70.1 | 64.2 | 267.8 |
| 3 | `B0831PV6X6` | planter | 5,920 | 1.02 | 70.5 | 66.9 | 259.6 |
| 3 | `B0746GYJJD` | chair | 8,310 | 0.88 | 68.5 | 62.8 | 264.8 |
| 3 | `B07124WCSF` | chair | 10,316 | 0.99 | 71.4 | 64.5 | 264.6 |
| 3 | `B07R1PVS26` | auto accessory | 49,316 | 0.83 | 75.4 | 69.2 | 265.3 |
| 3 | `B075X4PRNS` | sofa | 41,186 | 0.86 | 67.9 | 61.8 | 259.7 |
| 4 | `B07B51XC8Z` | rug | 1,528 | 1.23 | 68.9 | 63.2 | 261.3 |
| 4 | `B08DJQRNSR` | desk | 37,628 | 1.22 | 80.7 | 75.2 | 254.9 |
| 4 | `B01LP0V4JY` | exercise mat | 10,752 | 1.12 | 72.1 | 66.4 | 262.2 |
| 4 | `B07QFP52CY` | ottoman | 9,000 | 1.15 | 72.2 | 66.0 | 268.3 |
| 4 | `B086R3LP8H` | chair | 90,073 | 1.23 | 93.2 | 86.9 | 269.7 |
| 4 | `B07CDRN3SP` | sofa | 46,260 | 1.23 | 75.8 | 69.0 | 271.7 |
| 4 | `B07QGG5LM8` | rug | 1,654 | 1.20 | 68.9 | 62.9 | 269.5 |
| 4 | `B07HSDWZ2L` | stool seating | 18,588 | 1.11 | 71.3 | 65.2 | 269.1 |
| 5 | `B084KD3LY8` | home | 13,294 | 1.42 | 74.5 | 68.4 | 268.7 |
| 5 | `B07HSM8NHQ` | rug | 752 | 1.27 | 69.9 | 63.6 | 261.8 |
| 5 | `B074VLST1P` | pillow | 8,462 | 1.52 | 74.0 | 67.0 | 264.2 |
| 5 | `B07BWK7FXP` | sofa | 52,980 | 1.55 | 76.6 | 69.0 | 264.5 |
| 5 | `B07QGWM35P` | stool seating | 12,508 | 1.44 | 73.4 | 66.7 | 270.4 |
| 5 | `B0824FS7PM` | lamp | 158,820 | 1.48 | 74.2 | 69.7 | 288.7 |
| 5 | `B075X5VCNQ` | sofa | 115,594 | 1.54 | 73.2 | 66.7 | 269.7 |
| 6 | `B072M1WJTW` | ottoman | 10,376 | 1.61 | 74.7 | 68.5 | 267.0 |
| 6 | `B07QCMB7LV` | ottoman | 44,218 | 1.67 | 76.3 | 68.9 | 262.5 |
| 6 | `B0735SFWJZ` | home furniture and decor | 3,918 | 1.77 | 72.8 | 65.3 | 267.5 |
| 6 | `B082VLYF53` | chair | 51,704 | 1.66 | 76.4 | 69.6 | 268.9 |
| 6 | `B0732HNJFH` | rug | 2,880 | 1.64 | 72.3 | 66.6 | 260.2 |
| 6 | `B07QJXW4JR` | sofa | 44,740 | 1.80 | 96.7 | 90.8 | 269.6 |
| 6 | `B07B4ZQXKT` | rug | 9,472 | 1.99 | 71.3 | 65.2 | 266.5 |
