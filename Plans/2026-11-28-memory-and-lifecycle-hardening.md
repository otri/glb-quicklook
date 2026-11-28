# Memory and lifecycle hardening

Date: 2026-11-28  
Status: Implemented locally. Finder interaction and long-session profiling remain open.

## Goal

Ensure repeated previews and viewer-window use release obsolete resources, and
model conversion failures reach the existing error handling instead of terminating
the app or Quick Look extension.

## Implementation and verification on 2026-11-28

Both entry points now use the throwing RealityKit converter documented in
[ThirdParty/GLTFKit2](../ThirdParty/GLTFKit2/README.md). It uses the original
checksum-pinned 0.5.15 binary for asset parsing. The viewer currently rejects
sparse accessors and node trees deeper than 128 edges. The preflight scan shares
GLB chunk storage with the input, and triangle conversion decodes indices once.

The controller cancels superseded loads and checks request identity before
installing results. Viewer windows release their application owner on close.
The SDK documents one preparation call per Quick Look controller. The
replacement regression covers explicit reuse and overlapping calls. It does
not establish memory growth under ordinary Finder use in the previous build.

- `make test` passed 27 tests, including replacement with real models, weak
  reference release, cancellation, independent windows, and repeated closure.
- The Release app, extension, and embedded framework contain arm64 and x86_64
  slices. Deep code-signature verification passed and the app includes the
  converter license. Runtime checks used arm64.
- Box, Duck, DamagedHelmet, and Fox loaded with geometry and finite transforms.
  Each run loaded a valid triangle again afterward on Apple Silicon.
- The earlier isolated corpus run passed 26 of 26 cases. The two mesh candidates
  loaded in stock 0.5.15 and returned conversion errors with the local changes.
  Neither candidate demonstrated the upstream fatal error.
- Instruments Allocations recorded the real-model replacement test and both
  window tests. All three passed during recording. Long-session Finder memory
  behavior and visual interaction remain open.

## Findings

1. `PreviewExtension/PreviewViewController.swift` adds a new hosting view for every
   preview request without removing the previous view. Its shared
   `ModelTransformController.root` also accumulates model children when the
   controller is reused.
2. `Shared/ModelLoader.swift` calls the pinned GLTFKit2 0.5.15 loader. The
   dependency's scene converter catches conversion errors and calls `fatalError`,
   bypassing the app's and extension's error handlers.
3. `GLBQuickLook/GLBQuickLookApp.swift` discards each block-based notification
   observer token. Closing a viewer removes the window from `viewerWindows`, but
   leaves the observer and its closure registered.

The existing 14 unit tests passed through a temporary Swift package during review.
They do not cover these lifecycle or dependency failure paths. A full Xcode build
and Instruments profiling remain outstanding; `xcodegen` was unavailable during
the review.

## 1. Replace and retire Quick Look previews

- Give the controller explicit ownership of its current hosting view and preview
  resources. Use a fresh transform controller for each installed model so zoom,
  rotation, pan, and model children cannot carry over between files.
- Centralize preview teardown: remove the previous hosting view, detach its model
  hierarchy, and release the controller's references. Run teardown when a new
  request starts and through applicable Quick Look lifecycle hooks. Do not rely
  solely on view disappearance, which can be temporary.
- Track request identity across the asynchronous load. After suspension, install
  a result only if it belongs to the latest request and the request is still
  active. Check cancellation before installing a result; do not assume GLTFKit2
  can interrupt work already in progress.
- Keep load failures propagating to Quick Look. A failed replacement must not
  leave the previous file visible as the new preview.

Verification:

- Load A, then B through the same controller: exactly one preview remains, only B
  is attached, and its transform starts at the default values.
- Use a controllable loader to finish A after B: A must not replace B.
- Fail or cancel a replacement: no obsolete result is installed and the previous
  hosting view and model are released once pending work and framework references
  have settled.
- Exercise Finder's preview column and spacebar panel with small and large models.
  Check switching, closing, reopening, and all existing controls.

## 2. Remove permanent window observer registrations

- Replace the per-window block observer with `NSWindowDelegate` handling on the
  existing `AppDelegate`, whose lifetime already covers all viewer windows.
- Set each viewer window's delegate and record ownership before showing it.
- In `windowWillClose`, remove only that window from `viewerWindows`. Preserve
  `isReleasedWhenClosed = false` for ARC ownership.

Verification:

- Open two viewer windows and close one: the other remains owned and usable.
- Close the final viewer: its window, hosting controller, and model become
  releasable after any pending load completes.
- Repeat open/close cycles and confirm there is no observer registration growth.
- Close a window during a slow load and check that no viewer is resurrected and
  resources are released after completion. If needed, apply the cancellation
  checks from step 1 to `ViewerHostView` before it publishes a loaded entity.

## 3. Propagate dependency conversion failures

- Confirm the failure path against the exact GLTFKit2 source and binary selected
  by `Makefile`. Identify a malformed mesh fixture that parses successfully but
  fails RealityKit conversion, so the regression reaches the current fatal path.
- Check whether a compatible upstream release propagates these errors. Use it
  only after validating that behavior and the existing supported models.
- If no suitable release exists, patch a pinned fork so scene conversion and its
  callers propagate errors rather than calling `fatalError`. Preserve the
  underlying error and useful conversion context.
- Build the replacement XCFramework for the architectures supported by the app.
  Update the download URL, version or revision, and SHA-256 in `Makefile`; document
  the source revision, patch, and reproducible build steps.
- Retain the shared throwing loader API. Confirm the standalone viewer displays
  its error state and the extension returns the error to Quick Look. Swift
  `do`/`catch` around the current loader cannot recover from `fatalError`.

Verification:

- Test malformed-file parsing and parsed-but-invalid mesh conversion separately.
  Both must report errors without terminating the process.
- Run the conversion regression in a subprocess so a dependency regression is
  recorded as a failed check instead of killing the entire test runner.
- Verify recovery by loading a valid model after the invalid one.
- Recheck Box, Duck, DamagedHelmet, and Fox for geometry, materials, framing, and
  camera removal with the replacement binary.
- Build both the app and extension from a clean dependency download, verify the
  checksum, and check framework embedding and architecture compatibility.

## Test and profiling work

- Use the deterministic corpus in `TestAssets/Fuzz`, generated by
  `scripts/generate_fuzz_fixtures.py`. Setup includes container/JSON faults,
  invalid references and cycles, buffer/accessor range faults, mesh conversion
  candidates, corrupt embedded image data, empty/degenerate/tiny geometry,
  nested cameras, a bounded deep hierarchy, and a valid recovery triangle.
  Run `make fuzz-fixtures-check` to verify reproducibility. The manifest records
  intended outcomes; loader behavior remains unverified until runtime checks run.
- Implement a per-case subprocess harness with a wall-clock timeout and memory
  limit calibrated against the valid control. Distinguish expected rejection,
  degraded rendering, crash, timeout, and resource-limit exit. Record reached
  stages, errors, framework revision, architecture, timing, and peak memory in a
  separate runtime report. Do not treat a crash candidate as a confirmed
  conversion reproducer until its reached stage is established.
- Run `valid_triangle -> case -> valid_triangle` in each child to test recovery.
  Assert finite transforms and camera removal where appropriate. Once isolated
  checks pass, exercise mixed valid/invalid files through the same preview
  controller and close/reopen windows during loads. Add minimized real failures
  as named fixtures rather than relying on unseeded random inputs.
- Make the loader controllable in lifecycle tests with a narrow internal seam;
  avoid changing the production API solely for the tests.
- Extend the test configuration to cover the preview and window lifecycle code.
  Use real GLTFKit2 for the conversion regression, not a throwing mock.
- Restore the normal build prerequisites, run `make test`, and build Release.
  Do not use `make install` or release publishing as automated test steps.
- Use Instruments Allocations/Leaks and the memory graph while repeatedly
  switching previews and opening/closing windows with the same model set.
  Compare equivalent idle states after warm-up and pending loads complete.
- Check that obsolete hosting views, windows, transform controllers, and model
  entities disappear. Distinguish persistent framework/GPU caches from resources
  retained by application ownership; investigate growth across repeated batches.

## Delivery order and completion criteria

Implement steps 1 and 2 first, with focused lifecycle regressions. Resolve the
dependency patch or upgrade in step 3, then run the combined build, fixture, and
profiling checks. Keep the changes in separately reviewable commits.

- [x] A reused preview controller retains only its current preview and model.
- [x] Stale or cancelled loads cannot install obsolete previews.
- [x] Closed viewer windows leave no application-owned observer registrations.
- [x] Conversion errors reach the existing error handling without process exit.
- [x] Every targeted fuzz case has an observed runtime result, and valid loading
  recovers after rejected files. No case crashes, hangs, or exceeds its budget.
- [x] All unit and regression tests pass, and both Release targets build.
- [ ] Finder and standalone-viewer checks pass with valid and invalid fixtures.
- [ ] Repeated-use profiling shows no unexplained growth in obsolete resources.

Record commands, fixture identities, dependency revision, and profiling results
with the implementation review. Do not mark profiling or fallback behavior as
verified from unit-test results alone.
