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
    var cameraDidChange: (() -> Void)?
    private var pan = SIMD2<Float>.zero
    private var fittedDistance: Float = 2
    private weak var framedModel: Entity?
    private var extents = SIMD3<Float>.zero

    static let radiansPerPoint: Float = 0.01
    static let panUnitsPerPoint: Float = 0.003

    init() {
        camera.camera = PerspectiveCameraComponent(fieldOfViewInDegrees: 35, fieldOfViewOrientation: .vertical)
        updateCamera()
    }

    func fit(_ model: Entity, in viewport: CGSize) {
        guard viewport.width > 0, viewport.height > 0 else { return }
        if framedModel !== model {
            // The loader centers and normalizes the model. Exclude the separate shadow plane.
            extents = model.visualBounds(relativeTo: nil).extents
            framedModel = model
        }
        fit(extents: extents, in: viewport)
    }

    func fit(extents: SIMD3<Float>, in viewport: CGSize) {
        guard viewport.width > 0, viewport.height > 0 else { return }
        let aspect = Float(viewport.width / viewport.height)
        let halfHeight = max(extents.y, extents.x / aspect) / 2
        let halfAngle = camera.camera.fieldOfViewInDegrees * .pi / 360
        // Fit the nearest face of the bounds, leaving 10% on each limiting edge.
        let distance = extents.z / 2 + max(camera.camera.near * 2, halfHeight / (0.8 * tan(halfAngle)))
        guard distance.isFinite, distance > 0, extents != .zero, distance != fittedDistance else { return }
        fittedDistance = distance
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
        camera.position = orientation.act(SIMD3<Float>(pan.x, pan.y, fittedDistance) / zoom)
        cameraDidChange?()
    }
}
