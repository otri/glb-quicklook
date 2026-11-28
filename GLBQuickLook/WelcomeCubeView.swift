import RealityKit
import SwiftUI

struct WelcomeCubeView: View {
    let viewport: CGSize
    let logoBounds: CGRect
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.self) private var environment
    @State private var playback: AnimationPlaybackController?
    @State private var useFallback = false

    var body: some View {
        if useFallback {
            ZStack(alignment: .topLeading) {
                Color(nsColor: .windowBackgroundColor)
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .scaledToFit()
                    .frame(width: logoBounds.width, height: logoBounds.height)
                    .position(x: logoBounds.midX, y: logoBounds.midY)
            }
        } else {
            RealityView { content in
                let camera = Entity()
                camera.name = "WelcomeCamera"
                camera.look(at: .zero, from: Self.cameraPosition, relativeTo: nil)
                // Opaque geometry makes MSAA resolve the silhouette against the backdrop.
                let backdrop = ModelEntity(mesh: .generatePlane(width: 1, height: 1))
                camera.addChild(backdrop)
                configure(camera: camera, backdrop: backdrop)
                content.add(camera)

                let key = DirectionalLight()
                key.light.intensity = 1800
                key.look(at: .zero, from: [-3.4, 6.2, 4.3], relativeTo: nil)
                content.add(key)

                guard let url = Bundle.main.url(forResource: "WelcomeCube", withExtension: "glb"),
                      let model = try? await ViewerGLTFRealityKitLoader.load(from: url),
                      let cube = model.findEntity(named: "Cube") else {
                    if !Task.isCancelled { useFallback = true }
                    return
                }
                guard !Task.isCancelled else { return }
                content.add(model)
                if let rotation = try? Self.spin(for: cube) {
                    playback = cube.playAnimation(rotation, startsPaused: reduceMotion)
                }
            } update: { content in
                if let camera = content.entities.first(where: { $0.name == "WelcomeCamera" }),
                   let backdrop = camera.children.first as? ModelEntity {
                    configure(camera: camera, backdrop: backdrop)
                }
            }
            .onChange(of: reduceMotion) {
                if reduceMotion { playback?.pause() } else { playback?.resume() }
            }
            .onDisappear { playback?.pause() }
            .onAppear { if !reduceMotion { playback?.resume() } }
        }
    }

    private static let cameraPosition: SIMD3<Float> = [4.5, 4.3, 7.4]

    private func configure(camera: Entity, backdrop: ModelEntity) {
        guard logoBounds.width > 0, viewport.width > 0, viewport.height > 0 else { return }
        // The Blender framing spans 4.1 scene units across the logo's layout slot.
        let unitsPerPoint = Float(4.1 / logoBounds.width)
        let width = unitsPerPoint * Float(viewport.width)
        let height = unitsPerPoint * Float(viewport.height)
        var lens = OrthographicCameraComponent()
        lens.scaleDirection = .horizontal
        lens.scale = width / 2
        camera.components.set(lens)
        let shift = SIMD3<Float>(Float(viewport.width / 2 - logoBounds.midX),
                                 Float(logoBounds.midY - viewport.height / 2), 0)
        camera.position = Self.cameraPosition + camera.orientation.act(shift * unitsPerPoint)

        backdrop.position.z = -(simd_length(Self.cameraPosition) + 3)
        backdrop.scale = [width + unitsPerPoint, height + unitsPerPoint, 1]
        var material = UnlitMaterial(applyPostProcessToneMap: false)
        let color = Color(nsColor: .windowBackgroundColor).resolve(in: environment)
        material.color = .init(tint: NSColor(Color(color)))
        backdrop.model?.materials = [material]
    }

    static func spin(for cube: Entity) throws -> AnimationResource {
        let turns = (0...4).map { step in
            var pose = cube.transform
            pose.rotation = simd_quatf(angle: Float(step) * .pi / 2, axis: [0, 1, 0]) * pose.rotation
            return pose
        }
        let spin = SampledAnimation(frames: turns, frameInterval: 3, bindTarget: .transform, trimDuration: 12)
        return try AnimationResource.generate(with: spin).repeat()
    }
}
