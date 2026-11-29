import Foundation
import simd

@MainActor
final class ModelTransformController {
    static let fieldOfViewDegrees: Float = 35
    static let near: Float = 0.01
    private(set) var position = SIMD3<Float>(0, 0, 2)
    private(set) var orientation = simd_quatf(angle: 0, axis: [0, 1, 0])
    var viewMatrix: simd_float4x4 {
        var matrix = simd_float4x4(orientation)
        matrix.columns.3 = SIMD4(position, 1)
        return matrix.inverse
    }
    private(set) var zoom: Float = 1
    private static let defaultYaw: Float = -.pi / 5
    private static let defaultPitch: Float = .pi / 6
    private static let poseKey = "modelOrbitRadians"
    private(set) var yaw = defaultYaw
    private(set) var pitch = defaultPitch
    var cameraDidChange: (() -> Void)?
    private var pan = SIMD2<Float>.zero
    private var fittedDistance: Float = 2
    static let radiansPerPoint: Float = 0.01
    static let panUnitsPerPoint: Float = 0.003

    private let poseDefaults: UserDefaults?
    private var openingOrientation = simd_quatf(angle: 0, axis: [0, 1, 0])
    private var lastExtents = SIMD3<Float>.zero
    private var lastViewport = CGSize.zero
    private var resetTask: Task<Void, Never>?

    init(poseDefaults: UserDefaults? = nil) {
        self.poseDefaults = poseDefaults
        if let angles = poseDefaults?.array(forKey: Self.poseKey) as? [Double], angles.count == 2 {
            let y = Float(angles[0]), p = Float(angles[1])
            if y.isFinite && p.isFinite && abs(p) <= .pi / 2 {
                yaw = y
                pitch = p
            }
        }
        updateCamera()
        openingOrientation = orientation
    }

    deinit { resetTask?.cancel() }

    func cancelReset() {
        guard let resetTask else { return }
        resetTask.cancel()
        self.resetTask = nil
        savePose()
    }

    func reset(animated: Bool = true) {
        resetTask?.cancel()
        resetTask = nil
        let startPitch = pitch
        let yawOffset = atan2(sin(yaw - Self.defaultYaw), cos(yaw - Self.defaultYaw))
        let startPan = pan / zoom
        let startDistance = fittedDistance / zoom
        let startZoom = zoom
        openingOrientation = Self.rotation(yaw: Self.defaultYaw, pitch: Self.defaultPitch)
        let endDistance = fitDistance(extents: lastExtents, viewport: lastViewport)
        poseDefaults?.set([Double(Self.defaultYaw), Double(Self.defaultPitch)], forKey: Self.poseKey)

        func frame(_ camera: ModelTransformController, remaining: Float) {
            camera.yaw = Self.defaultYaw + yawOffset * remaining
            camera.pitch = Self.defaultPitch + (startPitch - Self.defaultPitch) * remaining
            camera.zoom = 1 / (1 + (1 / startZoom - 1) * remaining)
            camera.pan = startPan * (remaining * camera.zoom)
            camera.fittedDistance = (endDistance + (startDistance - endDistance) * remaining) * camera.zoom
            camera.updateCamera()
        }
        guard animated, yawOffset != 0 || pitch != Self.defaultPitch || pan != .zero || zoom != 1
                || fittedDistance != endDistance else {
            frame(self, remaining: 0)
            return
        }

        let clock = ContinuousClock()
        let start = clock.now
        resetTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let t = min(1, Float(start.duration(to: clock.now) / .milliseconds(320)))
                let remaining = 1 - t
                frame(self, remaining: remaining * remaining * remaining)
                if t == 1 { resetTask = nil; return }
                do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
            }
        }
    }

    func fit(extents: SIMD3<Float>, in viewport: CGSize) {
        guard viewport.width > 0, viewport.height > 0,
              viewport != lastViewport || extents != lastExtents else { return }
        cancelReset()
        lastViewport = viewport
        lastExtents = extents
        fittedDistance = fitDistance(extents: extents, viewport: viewport)
        updateCamera()
    }

    private func fitDistance(extents: SIMD3<Float>, viewport: CGSize) -> Float {
        guard viewport.width > 0, viewport.height > 0, extents != .zero else { return fittedDistance }
        let aspect = Float(viewport.width / viewport.height)
        let halfAngle = Self.fieldOfViewDegrees * .pi / 360
        let vertical = 0.8 * tan(halfAngle)
        let horizontal = aspect * vertical
        var distance = Self.near * 2
        for x: Float in [-0.5, 0.5] {
            for y: Float in [-0.5, 0.5] {
                for z: Float in [-0.5, 0.5] {
                    let p = openingOrientation.inverse.act(extents * SIMD3(x, y, z))
                    distance = max(distance, p.z + max(Self.near * 2, abs(p.x) / horizontal, abs(p.y) / vertical))
                }
            }
        }
        return distance.isFinite && distance > 0 ? distance : fittedDistance
    }

    func clipFromWorld(in size: CGSize) -> simd_float4x4 {
        let focal = 1 / tan(ModelTransformController.fieldOfViewDegrees * .pi / 360)
        let near: Float = 0.01, far: Float = 100, depth = far / (near - far)
        let projection = simd_float4x4(columns: (
            [focal * Float(size.height / size.width), 0, 0, 0], [0, -focal, 0, 0],
            [0, 0, depth, -1], [0, 0, near * depth, 0]))
        return projection * viewMatrix
    }

    func applyMagnification(delta: CGFloat) {
        cancelReset()
        zoom = min(max(zoom * Float(1 + delta), 0.1), 20)
        updateCamera()
    }

    func applyOrbit(deltaX: Float, deltaY: Float) {
        guard deltaX != 0 || deltaY != 0 else { return }
        cancelReset()
        yaw = (yaw + deltaX * Self.radiansPerPoint).truncatingRemainder(dividingBy: 2 * .pi)
        pitch = min(max(pitch + deltaY * Self.radiansPerPoint, -.pi / 2), .pi / 2)
        savePose()
        updateCamera()
    }

    func applyPan(deltaX: Float, deltaY: Float) {
        cancelReset()
        pan += SIMD2<Float>(-deltaX, deltaY) * Self.panUnitsPerPoint
        updateCamera()
    }

    private func savePose() {
        poseDefaults?.set([Double(yaw), Double(pitch)], forKey: Self.poseKey)
    }

    private static func rotation(yaw: Float, pitch: Float) -> simd_quatf {
        simd_quatf(angle: -yaw, axis: [0, 1, 0])
            * simd_quatf(angle: -pitch, axis: [1, 0, 0])
    }

    private func updateCamera() {
        orientation = Self.rotation(yaw: yaw, pitch: pitch)
        position = orientation.act(SIMD3<Float>(pan.x, pan.y, fittedDistance) / zoom)
        cameraDidChange?()
    }
}
