import CoreGraphics
import Metal
import RealityKit

@MainActor
final class RealityStudio {
    private let renderer: RealityRenderer
    private let camera: PerspectiveCamera
    private let done: MTLSharedEvent
    private let texture: MTLTexture
    private let output: RealityRenderer.CameraOutput
    private var serial: UInt64 = 0
    private let subject = Entity()

    init(studio: Studio) throws {
        renderer = try RealityRenderer()
        guard let device = MTLCreateSystemDefaultDevice(), let event = device.makeSharedEvent()
        else { throw FrameError("Metal device unavailable") }
        done = event
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm_srgb, width: Studio.width,
                                                             height: Studio.height, mipmapped: false)
        desc.usage = [.renderTarget, .shaderRead, .shaderWrite]
        desc.storageMode = .shared
        guard let target = device.makeTexture(descriptor: desc) else { throw FrameError("Color target unavailable") }
        texture = target
        output = try RealityRenderer.CameraOutput(.singleProjection(colorTexture: texture))
        camera = PerspectiveCamera()
        camera.camera.fieldOfViewInDegrees = Studio.fov
        camera.camera.fieldOfViewOrientation = .vertical
        camera.camera.near = 0.01
        camera.camera.far = 10
        camera.look(at: .zero, from: studio.eye, relativeTo: nil)
        renderer.entities.append(camera)
        renderer.activeCamera = camera
        let bg = studio.background
        renderer.cameraSettings.colorBackground = .color(CGColor(colorSpace: CGColorSpace(name: CGColorSpace.linearSRGB)!,
                                                                 components: [CGFloat(bg.x), CGFloat(bg.y), CGFloat(bg.z), 1])!)
        renderer.cameraSettings.isToneMappingEnabled = false
        renderer.cameraSettings.antialiasing = .none
        renderer.lighting.intensityExponent = -100
        for direction in [Studio.key, Studio.fill] {
            let light = DirectionalLight()
            light.light.intensity = direction.w * 1000
            light.look(at: .zero, from: direction.xyz, relativeTo: nil)
            renderer.entities.append(light)
        }
        renderer.entities.append(subject)
    }

    func reset(eye: SIMD3<Float>) {
        subject.children.removeAll()
        camera.look(at: .zero, from: eye, relativeTo: nil)
    }

    func draw(_ model: Entity) async throws {
        subject.addChild(model)
        serial += 1
        try renderer.updateAndRender(deltaTime: 1.0 / 60, cameraOutput: output, actionsAfterRender: [.signal(done, value: serial)])
        await done.valueSignaled(serial)
    }

    func pixels() -> [UInt8] {
        var pixels = [UInt8](repeating: 0, count: Studio.width * Studio.height * 4)
        pixels.withUnsafeMutableBytes {
            texture.getBytes($0.baseAddress!, bytesPerRow: Studio.width * 4, from: MTLRegionMake2D(0,0,Studio.width,Studio.height), mipmapLevel: 0)
        }
        return pixels
    }
}

@MainActor
func renderReality(_ url: URL, studio: Studio) async throws -> [UInt8] {
    var clock = FrameClock()
    let model = try await loadViewerEntity(from: url)
    clock.mark("viewer_load")
    var nodes = [model]
    var verified = false
    while let node = nodes.popLast() {
        nodes.append(contentsOf: node.children)
        for case let mat as PhysicallyBasedMaterial in node.components[ModelComponent.self]?.materials ?? [] {
            verified = verified || (mat.baseColor.texture != nil && mat.roughness.texture != nil &&
                                    mat.metallic.texture != nil && mat.normal.texture != nil)
        }
    }
    guard verified else { throw FrameError("The RealityKit model is missing a comparison texture") }
    let scene = try RealityStudio(studio: studio)
    clock.mark("pipeline_scene")
    try await scene.draw(model)
    clock.finish()
    clock.mark("draw_wait")
    return scene.pixels()
}
