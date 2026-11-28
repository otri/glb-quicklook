import AppKit
import CoreImage
import Metal
import RealityKit

/// The preview owns one floor texture. Only the model and the light determine its contents.
@MainActor
final class PreviewGroundShadow {
    let entity = ModelEntity()
    private weak var source: Entity?
    private(set) var bakeTask: Task<Void, Never>?

    private var revealModel: (() -> Void)?
    private(set) var publishedSamples = 0
    private static let firstResolution = 16
    private static let finalSamples = 256
    // XZ displacement of a ground projection per unit of caster height.
    private static let projectionCenter = SIMD2<Float>(0.5, -0.5)
    private static let projectionRadius: Float = 0.45
    private static let passes: [(samples: Int, resolution: Int)] = [
        (4, firstResolution), (16, 64), (64, 128), (finalSamples, 256)
    ]

    init() {
        entity.isEnabled = false
    }

    func prepare(for model: Entity, onReady: (() -> Void)? = nil) {
        if source !== model {
            cancel()
            entity.model = nil
            publishedSamples = 0
            source = model
        }
        if entity.isEnabled, publishedSamples == 0, model.availableAnimations.isEmpty, bakeTask == nil {
            revealModel = onReady
        } else {
            onReady?()
        }
        startIfNeeded()
    }

    func setVisible(_ visible: Bool) {
        entity.isEnabled = visible
        if !visible { finishInitialPreview() }
        startIfNeeded()
    }

    func cancel() {
        bakeTask?.cancel()
        bakeTask = nil
        finishInitialPreview()
    }

    deinit { bakeTask?.cancel() }

    private func finishInitialPreview() {
        let reveal = revealModel
        revealModel = nil
        reveal?()
    }

    private func startIfNeeded() {
        guard entity.isEnabled, bakeTask == nil, publishedSamples < Self.finalSamples,
              let source, source.availableAnimations.isEmpty else { return }
        bakeTask = Task(priority: .utility) { [weak self] in
            defer { if !Task.isCancelled { self?.finishInitialPreview() } }
            try? await Self.renderShadow(of: source) { image, center, side, count in
                try self?.install(image, center: center, side: side, samples: count)
            }
        }
    }

    private func install(_ image: CGImage, center: SIMD3<Float>, side: Float, samples: Int) throws {
        guard samples > publishedSamples else { return }
        let texture = try TextureResource(image: image, options: .init(semantic: .color))
        var material = UnlitMaterial()
        var map = MaterialParameters.Texture(texture)
        map.sampler.modify {
            $0.magFilter = .linear
            $0.sAddressMode = .clampToEdge
            $0.tAddressMode = .clampToEdge
        }
        material.color = .init(tint: .white, texture: map)
        material.blending = .transparent(opacity: 1.0)
        material.faceCulling = .back
        if entity.model == nil {
            entity.position = center
            entity.model = ModelComponent(mesh: .generatePlane(width: side, depth: side), materials: [material])
        } else {
            entity.model?.materials = [material]
        }
        publishedSamples = samples
        finishInitialPreview()
    }

    static func renderShadow(of model: Entity,
        publish: (CGImage, SIMD3<Float>, Float, Int) throws -> Void) async throws {
        try Task.checkCancellation()
        let bounds = model.visualBounds(relativeTo: model.parent)
        let size = bounds.extents
        let span = max(size.x, size.y, size.z)
        guard !bounds.isEmpty, span > 0, span.isFinite else { return }

        let floorY = bounds.min.y - span * 0.001
        let height = bounds.max.y - floorY
        // Bound every ray in the light disk, from ground contact to maximum height.
        let leastShift = simd_min(.zero, (projectionCenter - projectionRadius) * height)
        let mostShift = simd_max(.zero, (projectionCenter + projectionRadius) * height)
        let extent = SIMD2<Float>(size.x, size.z) + mostShift - leastShift
        let offset = (leastShift + mostShift) / 2
        let center = SIMD3<Float>(bounds.center.x + offset.x, floorY, bounds.center.z + offset.y)
        // Reserve three coarse texels per edge for the oblique silhouette filter
        // and bilinear reconstruction. The same world-space margin serves all passes.
        let side = max(extent.x, extent.y) * Float(firstResolution) / Float(firstResolution - 2 * 3)
        guard side.isFinite, side > 0 else { return }
        let renderer = try RealityRenderer()
        let camera = Entity()
        var ortho = OrthographicCameraComponent()
        ortho.scale = side * 0.75
        ortho.near = side * 0.01
        ortho.far = side * 8
        camera.components.set(ortho)
        renderer.entities.append(contentsOf: [model.clone(recursive: true), camera])
        renderer.activeCamera = camera
        renderer.cameraSettings.colorBackground = .color(NSColor.clear.cgColor)

        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let context = CIContext(mtlDevice: device, options: [.cacheIntermediates: false,
                                                             .workingFormat: CIFormat.RGBAh])
        var average = CIImage.clear
        var completed = 0
        for pass in passes {
            let resolution = pass.resolution
            let rect = CGRect(x: 0, y: 0, width: resolution, height: resolution)
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb,
                width: resolution, height: resolution, mipmapped: false)
            descriptor.usage = [.renderTarget, .shaderRead]
            descriptor.storageMode = .private

            // The plane covers the same world-space area at every resolution.
            // Carry the accumulated coverage forward with its original sample weight.
            if completed > 0 {
                let scale = rect.width / average.extent.width
                average = average.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            }
            average = average.cropped(to: rect)
            for index in completed..<pass.samples {
                guard let footprint = try await renderFootprint(sample: index, renderer: renderer,
                    camera: camera, center: center, side: side, orthoScale: ortho.scale,
                    descriptor: descriptor, device: device) else { return }
                average = average.applyingFilter("CIDissolveTransition", parameters: [
                    kCIInputTargetImageKey: footprint, kCIInputTimeKey: 1 / Double(index + 1)])

                // Flatten each completed pass before scaling it, and periodically
                // release intermediate render targets during longer passes.
                let count = index + 1
                if count == pass.samples {
                    // Anchor the outer filter taps in transparency before upsampling.
                    average = average.cropped(to: rect.insetBy(dx: 1, dy: 1))
                        .composited(over: CIImage.clear.cropped(to: rect))
                }
                if count < finalSamples && (count.isMultiple(of: 16) || count == pass.samples) {
                    guard let snapshot = await makeImage(average, rect: rect, context: context, format: .RGBAh)
                    else { return }
                    average = CIImage(cgImage: snapshot)
                }
            }
            completed = pass.samples
            try Task.checkCancellation()
            let zero = CIVector(x: 0, y: 0, z: 0, w: 0)
            let mask = average.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": zero, "inputGVector": zero, "inputBVector": zero,
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0.48)])
            guard let image = await makeImage(mask, rect: rect, context: context, format: .RGBA8)
            else { return }
            try Task.checkCancellation()
            try publish(image, center, side, completed)
        }
    }

    private static func renderFootprint(sample index: Int, renderer: RealityRenderer, camera: Entity,
                                        center: SIMD3<Float>, side: Float, orthoScale: Float,
                                        descriptor: MTLTextureDescriptor, device: MTLDevice) async throws -> CIImage? {
        try Task.checkCancellation()
        let direction = lightDirection(sample: index)
        camera.look(at: center, from: center + direction * side * 3, relativeTo: nil)
        guard let target = device.makeTexture(descriptor: descriptor) else { return nil }
        let output = try RealityRenderer.CameraOutput(.singleProjection(colorTexture: target))
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            do {
                try renderer.updateAndRender(deltaTime: 0, cameraOutput: output,
                                             onComplete: { _ in continuation.resume() })
            } catch { continuation.resume(throwing: error) }
        }

        // Rectify the light's view onto the floor. In the finished image right is +X
        // and up is -Z. Each camera sees those axes at a different angle.
        let right = camera.orientation.act([1, 0, 0])
        let up = camera.orientation.act([0, 1, 0])
        let k = CGFloat(side / (2 * orthoScale))
        let a = k * CGFloat(right.x), b = k * CGFloat(up.x)
        let c = -k * CGFloat(right.z), d = -k * CGFloat(up.z)
        let rect = CGRect(x: 0, y: 0, width: descriptor.width, height: descriptor.height)
        let mid = rect.midX
        let floorToCamera = CGAffineTransform(a: a, b: b, c: c, d: d,
            tx: mid * (1 - a - c), ty: mid * (1 - b - d))
        guard let image = CIImage(mtlTexture: target, options: [.colorSpace: NSNull()]) else { return nil }
        return image.oriented(.downMirrored).transformed(by: floorToCamera.inverted())
            .cropped(to: rect)
    }

    private static func lightDirection(sample index: Int) -> SIMD3<Float> {
        // Four quarter-turns balance the light from the first pass. Successive
        // rings bisect the remaining disk areas and rotate to fill angular gaps.
        let ring = index / 4
        var bits = ring + 1
        var fraction: Float = 0
        var weight: Float = 0.5
        while bits > 0 {
            if bits & 1 == 1 { fraction += weight }
            bits >>= 1
            weight *= 0.5
        }
        let angle = (Float(index % 4) + Float(ring) * 0.618034 + 0.25) * (.pi / 2)
        let radius = sqrt(fraction) * projectionRadius
        let light = -projectionCenter + radius * SIMD2<Float>(cos(angle), sin(angle))
        return simd_normalize(SIMD3<Float>(light.x, 1, light.y))
    }

    private nonisolated static func makeImage(_ image: CIImage, rect: CGRect, context: CIContext,
                                              format: CIFormat) async -> CGImage? {
        context.createCGImage(image, from: rect, format: format,
                              colorSpace: CGColorSpace(name: CGColorSpace.linearSRGB), deferred: false)
    }
}
