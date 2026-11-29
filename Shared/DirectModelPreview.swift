import AppKit
import CModelGPU
import Metal
import QuartzCore
import SwiftUI

// Only opt in when the complete visible material and geometry can be represented.
private func supportsDirectPreview(_ doc: [String: Any]) -> Bool {
    typealias Object = [String: Any]
    let supportedExtensions = Set(["KHR_texture_basisu", "KHR_mesh_quantization", "EXT_meshopt_compression"])
    let used = (doc["extensionsUsed"] as? [String] ?? []) + (doc["extensionsRequired"] as? [String] ?? [])
    guard Set(used).isSubset(of: supportedExtensions),
          doc["animations"] == nil, doc["skins"] == nil,
          let meshes = doc["meshes"] as? [Object], meshes.count == 1,
          let primitives = meshes[0]["primitives"] as? [Object], primitives.count == 1,
          let primitive = primitives.first, primitive["targets"] == nil, primitive["extensions"] == nil,
          primitive["indices"] != nil, (primitive["mode"] as? Int ?? 4) == 4,
          let attributes = primitive["attributes"] as? [String: Int],
          Set(attributes.keys) == Set(["POSITION", "NORMAL", "TEXCOORD_0"]),
          let materials = doc["materials"] as? [Object], let id = primitive["material"] as? Int,
          materials.indices.contains(id) else { return false }
    let m = materials[id]
    guard let pbr = m["pbrMetallicRoughness"] as? Object,
          pbr["baseColorTexture"] != nil, pbr["metallicRoughnessTexture"] != nil, m["normalTexture"] != nil,
          (m["alphaMode"] as? String ?? "OPAQUE") == "OPAQUE", m["extensions"] == nil,
          m["doubleSided"] as? Bool != true, m["occlusionTexture"] == nil, m["emissiveTexture"] == nil,
          (m["emissiveFactor"] as? [Double] ?? []).allSatisfy({ $0 == 0 }) else { return false }
    return true
}

// This function runs on the generic executor. The GPU and its unattached layer are
// handed to the main actor only after the synchronous upload workers have joined.
private func prepareDirect(_ url: URL, budget: ModelLoadBudget, progress: ModelLoadReporter) async throws -> DirectModelPreview? {
    let document = try GLBPreflight.validate(url: url, budget: budget)
    try Task.checkCancellation()
    guard #available(macOS 26, *), supportsDirectPreview(document),
          DirectModelPreview.libraryAvailable else { return nil }
    progress(.parsing)
    do {
        let model = try GLBModel(validatedURL: url, budget: budget)
        progress(.conversion)
        let result = try DirectModelPreview(model: model, budget: budget)
        try Task.checkCancellation()
        return result
    } catch is GLBModelError {
        return nil
    }
}

@MainActor
func loadPreview(_ url: URL, progress: @escaping ModelLoadReporter) async throws -> ModelLoadSession.Phase {
    let budget = ModelLoadBudget()
    progress(.preflight)
    if let direct = try await prepareDirect(url, budget: budget, progress: progress) {
        progress(.finished)
        return .direct(direct)
    }
    try Task.checkCancellation()
    let entity = try await ViewerGLTFRealityKitLoader.loadValidated(from: url, budget: budget, progress: progress)
    return .loaded(try finishViewerEntity(entity, progress: progress))
}

final class DirectModelPreview {
    private static let bundle = Bundle(for: DirectModelPreview.self)
    static let libraryAvailable: Bool = {
        // An appex shares its containing app's private Frameworks directory.
        let host = bundle.bundleURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        var folders = [bundle.privateFrameworksURL]
        if bundle.bundleURL.pathExtension == "appex" { folders.append(Bundle(url: host)?.privateFrameworksURL) }
        return folders.compactMap { $0 }.contains { viewer_load_gpu_library($0.appendingPathComponent("libmodel_gpu.dylib").path) }
    }()

    let layer = CAMetalLayer()
    private let gpu: OpaquePointer
    let extents: SIMD3<Float>
    private var material: ModelMaterial

    private var loadBudget: ModelLoadBudget?
    var hasPresentedFrame: Bool { loadBudget == nil }

    fileprivate init?(model: GLBModel, budget: ModelLoadBudget) throws {
        guard let device = model_create_presenter(Unmanaged.passUnretained(layer).toOpaque()) else { return nil }
        // Store ownership only once all throwing work has succeeded.
        do {
            var size = SIMD3<Float>.zero
            try model.uploadGeometry(to: device) { _, _, lo, hi in
                size = (hi - lo) * framingTransform(center: (lo + hi) * 0.5, extents: hi - lo).scale
            }
            var lights = ModelMaterial()
            lights.keyLight = .init(simd_normalize(SIMD3<Float>(-0.5, 0.85, 1)), 3)
            lights.fillLight = .init(simd_normalize(SIMD3<Float>(0.8, 0.5, -0.4)), 1)
            let textures = try model.textures(for: lights)
            try textures.upload(to: device)
            extents = size
            material = textures.bindings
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
    func draw(camera: ModelTransformController, light: Bool) -> Bool {
        let size = layer.drawableSize
        guard size.width > 0, size.height > 0 else { return false }
        let focal = 1 / tan(camera.camera.camera.fieldOfViewInDegrees * .pi / 360)
        let near: Float = 0.01, far: Float = 100, depth = far / (near - far)
        let projection = simd_float4x4(columns: (
            [focal * Float(size.height / size.width), 0, 0, 0], [0, -focal, 0, 0],
            [0, 0, depth, -1], [0, 0, near * depth, 0]))
        material.clipFromWorld = projection * camera.camera.transform.matrix.inverse
        material.eye = .init(camera.camera.position, 1)
        let gray: Float = light ? 0.693872 : 0.019382 // sRGB 217 and 38 in linear space.
        guard model_draw(gpu, &material, [gray, gray, gray, 1]) else { return false }
        loadBudget = nil
        return true
    }
}

struct DirectPreviewContent: View {
    let preview: DirectModelPreview
    let transform: ModelTransformController
    let unavailable: () -> Void
    @Environment(\.colorScheme) private var scheme
    @AppStorage(PreviewBackgroundPreference.key, store: PreviewBackgroundPreference.shared)
    private var mode = PreviewBackgroundPreference.dark

    var body: some View {
        let light = mode == .light || (mode == .system && scheme == .light)
        PreviewAppearance(scene: DirectSurface(preview: preview, transform: transform, light: light, unavailable: unavailable)
            .overlay { InteractionLayer(transform: transform) }, mode: $mode, systemIsLight: scheme == .light,
                          floorShadow: transform.groundShadow)
    }
}

private struct DirectSurface: NSViewRepresentable {
    let preview: DirectModelPreview
    let transform: ModelTransformController
    let light: Bool
    let unavailable: () -> Void

    func makeNSView(context: Context) -> Surface {
        Surface(preview: preview, transform: transform)
    }
    func updateNSView(_ view: Surface, context: Context) {
        view.unavailable = unavailable
        view.light = light
        view.requestDraw()
    }

    final class Surface: NSView {
        let preview: DirectModelPreview
        let transform: ModelTransformController
        var light = false
        var unavailable: (() -> Void)?
        private var scheduled = false
        private var consecutiveFailures = 0

        init(preview: DirectModelPreview, transform: ModelTransformController) {
            self.preview = preview
            self.transform = transform
            super.init(frame: .zero)
            wantsLayer = true
            layer?.addSublayer(preview.layer)
            transform.cameraDidChange = { [weak self] in self?.requestDraw() }
        }
        required init?(coder: NSCoder) { nil }

        override func layout() {
            super.layout()
            let size = convertToBacking(bounds).size
            guard size.width >= 1, size.height >= 1 else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            preview.layer.frame = bounds
            preview.layer.contentsScale = window?.backingScaleFactor ?? 1
            preview.layer.drawableSize = CGSize(width: size.width.rounded(), height: size.height.rounded())
            CATransaction.commit()
            transform.fit(extents: preview.extents, in: bounds.size)
            requestDraw()
        }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            needsLayout = true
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
                guard window != nil, !isHiddenOrHasHiddenAncestor else { return }
                if preview.draw(camera: transform, light: light) {
                    consecutiveFailures = 0
                } else {
                    consecutiveFailures += 1
                    if consecutiveFailures >= 3 {
                        unavailable?()
                        return
                    }
                    // A layer can temporarily have no drawable during attachment or resize.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.requestDraw() }
                }
            }
        }
    }
}
