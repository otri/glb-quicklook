# GLB Quick Look

English | [日本語](README-ja.md)

A macOS Quick Look extension that previews .glb (glTF Binary) files with the spacebar in Finder.
The app and Finder extension use a custom Metal 4 renderer on Apple silicon running macOS 26 or later. Models open in a three-quarter view with ambient occlusion and soft ground shadows. The renderer draws points, lines and triangle surfaces. The viewer supports solid materials, embedded BasisU/KTX2 and raster textures, and opaque, masked, or blended surfaces.

- With GLBQuickLook set as the default GLB viewer, double-click the model in Finder’s preview pane or Quick Look to open it in the app. In the app, double-click to ease back to the centered three-quarter view. Dragging, panning or zooming interrupts the reset. New models remember the last orbit angle and fit their own bounds.
- Drag to orbit. Right-drag, Shift-drag, or Command-drag to pan.
- On a trackpad, slide two fingers to pan and pinch to dolly closer or farther away. On a Magic Mouse, scroll to zoom or hold Command while scrolling to pan.
- Choose **Follow System**, **Light Mode**, or **Dark Mode** from the circle in the upper-right corner of any preview or from **View → Preview Background** in the app. The app and Finder share the choice across open previews and remember it for the next model.
- Broken files fall back to the standard Quick Look file info view
- Opening a .glb with the app (Finder's "Open With" / Cmd+O) shows it in a standalone viewer window
  - To make it the default app for double-click: select a .glb in Finder → "Get Info" → "Open with:" → choose GLBQuickLook → "Change All…"

## Install (Homebrew)

```bash
brew install trapple/tap/glb-quicklook
open /Applications/GLBQuickLook.app   # first time only: registers the Quick Look extension
```

## Build from source

Building requires an Apple silicon Mac, Xcode 26 or later with the Metal toolchain, CMake and XcodeGen (`brew install cmake xcodegen`). The built viewer supports macOS 26 and later.

```bash
make install   # fetch vendor deps → xcodegen → xcodebuild → copy to /Applications → register
```

If previews don't show up, try `make reset` (resets the qlmanage cache) and `killall Finder`.
Still nothing? Check the registration with `pluginkit -m | grep GLBQuickLook`.

## Development

```bash
make fixtures  # download sample .glb files (Khronos samples) into fixtures/
make fuzz-fixtures-check  # verify the checked-in targeted malformed/boundary GLBs
make test      # unit tests
make compatibility-test  # fetch pinned Khronos GLBs and verify their rendered frames or expected errors
make stress-test  # generate a 501 MB grid in build/load-stress and exercise the Release loader
make ql        # open a preview directly via qlmanage -p fixtures/Box.glb
```

The [targeted fuzz corpus](Tests/Fixtures/Fuzz/README.md) includes intentional parser,
mesh, texture, and framing cases plus valid recovery controls. Regenerate it with
`make fuzz-fixtures`; run the isolated loader and recovery checks with `make fuzz-test`.

The app, extension and offscreen harness share [GLB loading and feature checks](Sources/Renderer/Loading/) and the [Metal renderer](Experiments/NoGraphicsRenderer/README.md). The renderer supports all seven core primitive modes, sparse accessors, vertex colors, independent material UV sets and `KHR_texture_transform`. PNG and JPEG textures can come from embedded buffer views, data URIs or accessible relative files. The viewer honors glTF sampler modes, authored tangents, mirrored transforms and material sidedness. Emissive materials add light from a constant color or an sRGB texture. Materials using `KHR_materials_unlit` display their base color, texture and vertex colors independently of scene lighting. Rigid animated meshes open at their authored pose. See the [pinned sample suite](scripts/compatibility/README.md) for tested assets and known gaps.

For renderer changes, compare Release builds on the same Mac with the [paired first-frame and redraw benchmark](Benchmarks/2026-11-30-m2-max-compatibility.md#reproduce). Its optional regression check measures the original GLB through GPU completion and reports per-model median and p95.

## License

[MIT](LICENSE)
