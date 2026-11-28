import Foundation
import RealityKit

@MainActor
final class ModelTransformController {
    let root = Entity()
    let camera = PerspectiveCamera()
    let groundShadow = PreviewGroundShadow()
    private(set) var zoom: Float = 1
    private(set) var yaw: Float = 0
    private(set) var pitch: Float = 0
    private var pan = SIMD2<Float>.zero

    static let radiansPerPoint: Float = 0.01
    static let panUnitsPerPoint: Float = 0.003

    init() {
        updateCamera()
    }

    func applyMagnification(delta: CGFloat) {
        zoom = min(max(zoom * Float(1 + delta), 0.1), 20)
        updateCamera()
    }

    func applyOrbit(deltaX: Float, deltaY: Float) {
        yaw += deltaX * Self.radiansPerPoint
        pitch = min(max(pitch + deltaY * Self.radiansPerPoint, -.pi / 2), .pi / 2)
        updateCamera()
    }

    func applyPan(deltaX: Float, deltaY: Float) {
        pan += SIMD2<Float>(-deltaX, deltaY) * Self.panUnitsPerPoint
        updateCamera()
    }

    private func updateCamera() {
        let orientation = simd_quatf(angle: -yaw, axis: [0, 1, 0])
            * simd_quatf(angle: -pitch, axis: [1, 0, 0])
        camera.orientation = orientation
        camera.position = orientation.act(SIMD3<Float>(pan.x, pan.y, 2) / zoom)
    }
}
