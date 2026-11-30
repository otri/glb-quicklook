# GLTFKit2 RealityKit converter source overlay

The app builds its arm64 macOS framework from the fork revision pinned in the Makefile. A sibling GLTFKit2 checkout containing the commit can supply it locally. The app and Finder extension use the accessor helpers in this directory with the custom Metal renderer. The historical RealityKit comparison harness builds the local converter named `ViewerGLTFRealityKitLoader`. [Pinned fork](https://github.com/otri/GLTFKit2)

Upstream repository: <https://github.com/warrenm/GLTFKit2>  
Converter overlay base revision: `e69e354c4f31ea07b7816b8cbe2ddb28e897d073` (tag `0.5.15`)

License: MIT; see `LICENSE` in this directory.

Original source paths and SHA-256 before local modifications:

| Source path | SHA-256 |
| --- | --- |
| `GLTFKit2/GLTFKit2/GLTFRealityKit.swift` | `b533a23b74d8a9eb9d6d48869c4121b65952ede62d0be229592d5ea66deff1e2` |
| `GLTFKit2/GLTFKit2/impl/GLTFAnimationHelpers.swift` | `fc37929cbb3e8f6e9dc9b425c0f39c0aeb7cccf5df7813c04ad655611fa73727` |

Local changes:

- The Makefile applies `avif-source.patch` to the pinned reader so embedded
  `EXT_texture_avif` sources reach the viewer’s ImageIO texture decoder.

- Import the framework's public types; rename the loader to avoid calling the
  binary's original converter.
- Validate GLB container, resource ranges, references, finite accessor data, and
  node hierarchy before native parsing (`Sources/Renderer/Loading/GLBPreflight.swift`).
- Propagate scene, mesh, and Metal initialization errors instead of trapping.
- Check native accessor ranges/alignment before unsafe reads, including buffers
  supplied by resource decoders. Validate triangle indices before mesh creation.
- Avoid a forced unwrap for unnamed animated joints and a zero animation sample
  interval. Other unsupported animation conversions retain upstream's optional
  animation fallback.

This is a focused hardening pass, not a full glTF validator or a guarantee that
all malformed inputs are safe. Sparse accessors are explicitly rejected because
this converter reads dense data and does not apply sparse overrides. Hierarchies
deeper than 128 edges are rejected before recursive conversion. Local and base64
buffer resources remain supported; remote resources are unsupported.

Build the viewer with `make build`. Xcode embeds GLTFKit2 in the host app, and the extension links to that copy. When upgrading the historical converter, verify the source hashes, review the local changes and rerun the comparison harness.
