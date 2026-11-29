# GLB Quick Look

English | [日本語](README-ja.md)

A macOS Quick Look extension that previews .glb (glTF Binary) files with the spacebar in Finder.
Runs on Apple silicon. On macOS 26 and later, compatible static models with embedded KTX2 materials load through GLTFKit2 and render directly to Metal 4. RealityKit handles other scenes, including animations, and previews on macOS 15.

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

Building requires an Apple silicon Mac, Xcode 26 or later with the Metal toolchain, CMake and XcodeGen (`brew install cmake xcodegen`). The built viewer supports macOS 15 and later.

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
make stress-test  # generate a 501 MB grid in build/load-stress and exercise the Release loader
make ql        # open a preview directly via qlmanage -p fixtures/Box.glb
```

The [targeted fuzz corpus](TestAssets/Fuzz/README.md) includes intentional parser,
mesh, texture, and framing cases plus valid recovery controls. Regenerate it with
`make fuzz-fixtures`; run the isolated loader and recovery checks with `make fuzz-test`.

The viewer shares its [GLB loader and NoGraphicsAPI renderer](Experiments/NoGraphicsRenderer/README.md) with the offscreen benchmark harness.

## License

[MIT](LICENSE)
