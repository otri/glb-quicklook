import AppKit
import CModelGPU
import IOSurface
import Metal
import QuartzCore
import SwiftUI

// Prepare resources off the main actor. Only the view owns presentation after handoff.
func loadPreview(_ url: URL, progress: ModelLoadReporter) async throws -> DirectModelPreview {
    try await preparePreview(url, budget: ModelLoadBudget(), rotatingNode: nil, progress: progress)
}

func preparePreview(_ url: URL, budget: ModelLoadBudget, rotatingNode: String? = nil,
                    progress: ModelLoadReporter) async throws -> DirectModelPreview {
    progress(.preflight)
    let doc = try GLBPreflight.validate(url: url, budget: budget)
    try GLBRenderCapabilities.check(doc)
    try Task.checkCancellation()
    progress(.parsing)
    let model = try GLBModel(validatedURL: url, budget: budget)
    progress(.conversion)
    guard let preview = try DirectModelPreview(model: model, budget: budget, rotatingNode: rotatingNode) else {
        throw GLBModelError("Metal could not create the preview surface.")
    }
    try Task.checkCancellation()
    progress(.finished)
    return preview
}

final class DirectModelPreview {
    @MainActor private(set) var frame: IOSurface?
    private let gpu: OpaquePointer
    let extents: SIMD3<Float>
    private var material: ModelMaterial

    private var loadBudget: ModelLoadBudget?
    var hasPresentedFrame: Bool { loadBudget == nil }

    fileprivate init?(model: GLBModel, budget: ModelLoadBudget, rotatingNode: String?) throws {
        guard let device = model_create_presenter() else { return nil }
        // Store ownership only once all throwing work has succeeded.
        do {
            var size = SIMD3<Float>.zero
            var pivot = SIMD3<Float>.zero
            try model.uploadGeometry(to: device, rotatingNode: rotatingNode) { _, _, lo, hi in
                let frame = framingTransform(center: (lo + hi) * 0.5, extents: hi - lo)
                size = (hi - lo) * frame.scale
                pivot = frame.translation
            }
            var lights = ModelMaterial()
            lights.keyLight = .init(simd_normalize(SIMD3<Float>(-0.5, 0.85, 1)), 3)
            lights.fillLight = .init(simd_normalize(SIMD3<Float>(0.8, 0.5, -0.4)), 1)
            let textures = try model.textures(for: lights)
            try textures.upload(to: device)
            extents = size
            material = textures.bindings
            material.effects = UInt32(ModelSSAO | ModelSoftShadows | ModelFXAA)
            material.spin = .init(pivot, 0)
            material.factors.w = -size.y * 0.5 - 0.001
            loadBudget = budget
            gpu = device
        } catch {
            model_destroy(device)
            throw error
        }
    }

    deinit { model_destroy(gpu) }

    @MainActor
    func draw(size: CGSize, camera: ModelTransformController, light: Bool, spin: Float = 0, background: SIMD4<Float>? = nil) -> Bool {
        guard size.width >= 1, size.height >= 1, size.width <= 16384, size.height <= 16384,
              let output = IOSurface(properties: [.width: Int(size.width), .height: Int(size.height),
                                                  .bytesPerElement: 4, .pixelFormat: kCVPixelFormatType_32BGRA]) else { return false }
        material.clipFromWorld = camera.clipFromWorld(in: size)
        material.eye = .init(camera.position, 1)
        let gray: Float = light ? 0.693872 : 0.019382 // sRGB 217 and 38 in linear space.
        material.spin.w = spin
        guard model_draw_surface(gpu, &material, background ?? [gray, gray, gray, 1],
                                 Unmanaged.passUnretained(output).toOpaque()) else { return false }
        frame = output
        loadBudget = nil
        return true
    }
}

struct DirectPreviewContent: View {
    let preview: DirectModelPreview
    let transform: ModelTransformController
    let onDoubleClick: (() -> Void)?
    let unavailable: () -> Void
    @Environment(\.colorScheme) private var scheme
    @AppStorage(PreviewBackgroundPreference.key, store: PreviewBackgroundPreference.shared)
    private var mode = PreviewBackgroundPreference.dark

    var body: some View {
        let light = mode == .light || (mode == .system && scheme == .light)
        PreviewAppearance(scene: DirectSurface(preview: preview, transform: transform, light: light, unavailable: unavailable)
            .overlay { InteractionLayer(transform: transform, onDoubleClick: onDoubleClick) }, mode: $mode, systemIsLight: scheme == .light)
    }
}

struct DirectSurface: NSViewRepresentable {
    let preview: DirectModelPreview
    let transform: ModelTransformController
    let light: Bool
    var spin: Float = 0
    var background: SIMD4<Float>?
    let unavailable: () -> Void

    func makeNSView(context: Context) -> Surface {
        Surface(preview: preview, transform: transform)
    }
    func updateNSView(_ view: Surface, context: Context) {
        view.replace(preview: preview, transform: transform)
        view.unavailable = unavailable
        view.light = light
        view.spin = spin
        view.background = background
        view.requestDraw()
    }

    final class Surface: NSView {
        private var preview: DirectModelPreview
        private var transform: ModelTransformController
        var light = false
        var spin: Float = 0
        var background: SIMD4<Float>?
        var unavailable: (() -> Void)?
        private var scheduled = false
        private var consecutiveFailures = 0

        init(preview: DirectModelPreview, transform: ModelTransformController) {
            self.preview = preview
            self.transform = transform
            super.init(frame: .zero)
            layer = CALayer()
            wantsLayer = true
            layer?.contentsGravity = .resizeAspect
            transform.cameraDidChange = { [weak self] in self?.requestDraw() }
        }
        required init?(coder: NSCoder) { nil }

        func replace(preview: DirectModelPreview, transform: ModelTransformController) {
            guard self.preview !== preview || self.transform !== transform else { return }
            self.transform.cameraDidChange = nil
            self.preview = preview
            self.transform = transform
            transform.cameraDidChange = { [weak self] in self?.requestDraw() }
            consecutiveFailures = 0
            needsLayout = true
        }

        override func layout() {
            super.layout()
            let size = convertToBacking(bounds).size
            guard size.width >= 1, size.height >= 1 else { return }
            transform.fit(extents: preview.extents, in: bounds.size)
            requestDraw()
        }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            needsLayout = true
        }
        override func viewDidUnhide() {
            super.viewDidUnhide()
            requestDraw()
        }
        override func viewDidChangeBackingProperties() {
            super.viewDidChangeBackingProperties()
            needsLayout = true
        }
        // Coalesce resize, appearance and input notifications into one presentation.
        func requestDraw() {
            guard !scheduled, window != nil, bounds.width > 0, bounds.height > 0 else { return }
            scheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                scheduled = false
                guard window != nil, !isHiddenOrHasHiddenAncestor, bounds.width > 0, bounds.height > 0 else { return }
                layoutSubtreeIfNeeded()
                let pixels = convertToBacking(bounds).size
                if preview.draw(size: CGSize(width: pixels.width.rounded(), height: pixels.height.rounded()),
                                camera: transform, light: light, spin: spin, background: background) {
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    layer?.contents = preview.frame
                    CATransaction.commit()
                    consecutiveFailures = 0
                } else {
                    consecutiveFailures += 1
                    if consecutiveFailures >= 3 {
                        unavailable?()
                        return
                    }
                    // Retry after transient allocation or size changes.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.requestDraw() }
                }
            }
        }
    }
}
