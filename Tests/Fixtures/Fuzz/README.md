# Targeted GLB fuzz corpus

These small, deterministic files exercise specific parsing, conversion, cleanup,
and framing paths. They are generated from scratch, require no downloads, and
remain separate from the downloaded Khronos samples in the ignored `fixtures/`
directory. The generator uses only Python 3's standard library.

```sh
make fuzz-fixtures        # regenerate GLBs and manifest
make fuzz-fixtures-check  # compare checked-in bytes and manifest; no model loading
```

`manifest.json` records each case's mutation, intended stage, expected outcome,
byte count, and SHA-256. These are test intentions, not observed GLTFKit2 results.
`runtime_status: not_run` is the initial status in the generated manifest. Each run writes its observations to `build/fuzz-results.json`.
Keep runtime reports separate so regeneration does not erase observations.

## Coverage

| Area | Inputs | Intended check |
| --- | --- | --- |
| Recovery control | `valid_triangle` | Render a known-good model before and after each fault. |
| Framing | `empty_scene`, `zero_extent`, `tiny_extent` | Handle empty bounds and avoid nonfinite transforms, including reciprocal overflow. |
| Sanitization/traversal | `nested_camera`, `deep_hierarchy` | Remove imported cameras and traverse a bounded 64-parent hierarchy. |
| Scene selection | `no_default_scene`, `no_scenes` | Select the first scene if the optional default is omitted; report no previewable scene when none exist. Both are legal glTF. |
| Container/JSON | `empty_file`, `short_header`, `bad_magic`, `unsupported_glb_version`, `wrong_total_length`, `oversized_json_chunk`, `invalid_json`, `bin_before_json` | Reject malformed headers, lengths, ordering, and JSON. |
| Buffers/accessors | `short_binary_buffer`, `buffer_view_outside_buffer`, `accessor_overrun`, `excessive_accessor_count` | Validate ranges/counts before copying, iterating, or allocating. |
| References/traversal | `invalid_node_reference`, `node_cycle` | Reject invalid references and cycles before unsafe traversal. |
| Mesh conversion | `out_of_range_mesh_index`, `incomplete_triangle` | Reach or reject invalid mesh data without a conversion-time process exit. |
| Geometry | `nan_vertex_position` | Reject nonfinite binary geometry values. |
| Image decoding | `corrupt_embedded_texture` | Reject the image or omit the texture while retaining usable geometry. |

Container and schema rules are based on the
[Khronos glTF 2.0 specification](https://registry.khronos.org/glTF/specs/2.0/glTF-2.0.html).
Most inputs preserve a valid GLB container so they can exercise deeper layers.
The two mesh inputs reached conversion and returned errors with the local
converter. Stock 0.5.15 loaded both on the test Mac.

An independent format check on 2026-11-28 used Khronos `gltf-validator`
`2.0.0-dev.3.10`: all seven controls/boundary files had zero errors and warnings.
Sixteen malformed cases produced errors or format rejection. The incomplete
triangle produced `MESH_PRIMITIVE_INCOMPATIBLE_MODE`, and the corrupt image
produced `IMAGE_UNRECOGNIZED_FORMAT`, both warnings. Format validation does not
establish safe application-loader behavior or successful image decoding.

Expected outcomes:

- `render`: successfully show finite geometry.
- `render_without_imported_camera`: render with no imported camera components.
- `reject`: report an error through the existing viewer/Quick Look error path.
- `empty_or_reject`: show an intentional empty state or report no renderable
  content, with finite transforms.
- `finite_or_reject`: render with finite transforms or report an unsupported
  geometry range. A successful return containing NaN/infinity does not pass.
- `reject_or_omit_texture`: report an error or render with an explicit texture
  fallback; the process must remain usable.

## Runtime checks

Run `make fuzz-test` to build the macOS probe and run the corpus. Each child loads
the valid triangle, the selected case, and the valid triangle again. The report
records the stages reached, exit status, elapsed time, and sampled resident memory.
The parent enforces a wall-clock timeout and checks memory at polling intervals.
See `build/fuzz-results.json` for the latest run.

Use `make test` for preview replacement, cancellation, window closure, and
framing checks. Finder presentation and long-session memory profiling require
separate verification.
