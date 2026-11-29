import simd
import XCTest

final class ModelTransformTests: XCTestCase {
    @MainActor
    func testOrbitPersistsAcrossModelsAndAnimatedResetCanBeInterrupted() async throws {
        let name = "GLBCameraTests." + UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { store.removePersistentDomain(forName: name) }
        let viewport = CGSize(width: 240, height: 340)
        let extents = SIMD3<Float>(1, 0.7, 0.2)
        let camera = ModelTransformController(poseDefaults: store)
        camera.fit(extents: extents, in: viewport)
        let defaultView = camera.viewMatrix
        camera.applyOrbit(deltaX: 110, deltaY: -35)
        camera.applyMagnification(delta: 1)
        camera.applyPan(deltaX: 140, deltaY: -70)
        let next = ModelTransformController(poseDefaults: store)
        next.fit(extents: extents, in: viewport)
        XCTAssertEqual(next.yaw, camera.yaw)
        XCTAssertEqual(next.pitch, camera.pitch)
        XCTAssertEqual(next.zoom, 1)
        let initialYaw = next.yaw
        next.reset()
        let moved = expectation(description: "intermediate orbit angle")
        next.cameraDidChange = {
            if abs(next.yaw - initialYaw) > 0.01 {
                next.cameraDidChange = nil
                moved.fulfill()
            }
        }
        await fulfillment(of: [moved], timeout: 2)
        next.applyPan(deltaX: 20, deltaY: 5)
        let stopped = next.viewMatrix
        XCTAssertNotEqual(next.yaw, initialYaw)
        XCTAssertNotEqual(next.yaw, ModelTransformController().yaw)
        XCTAssertEqual(ModelTransformController(poseDefaults: store).yaw, next.yaw)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(next.viewMatrix, stopped)
        next.reset()
        let done = expectation(description: "reset reaches the default orbit")
        next.cameraDidChange = {
            if next.zoom == 1 && next.yaw == ModelTransformController().yaw {
                next.cameraDidChange = nil
                done.fulfill()
            }
        }
        await fulfillment(of: [done], timeout: 2)
        XCTAssertEqual(next.viewMatrix, defaultView)
        let restored = ModelTransformController(poseDefaults: store)
        restored.fit(extents: extents, in: viewport)
        XCTAssertEqual(restored.viewMatrix, defaultView)
        camera.reset(animated: false)
        XCTAssertEqual(camera.viewMatrix, defaultView)
    }

    @MainActor
    func testOpeningFitUsesBothViewportAxesAndPreservesUserDollyOnResize() {
        let controller = ModelTransformController()
        let size = SIMD3<Float>(1, 0.5, 0.4)
        let tangent = tan(ModelTransformController.fieldOfViewDegrees * .pi / 360)
        XCTAssertGreaterThan(controller.position.x, 0)
        XCTAssertGreaterThan(controller.position.y, 0)
        var landscapeDistance: Float = 0
        for viewport in [CGSize(width: 900, height: 420), CGSize(width: 480, height: 640)] {
            controller.fit(extents: size, in: viewport)
            if viewport.width > viewport.height { landscapeDistance = simd_length(controller.position) }
            var maxEdge: Float = 0
            for x: Float in [-0.5, 0.5] {
                for y: Float in [-0.5, 0.5] {
                    for z: Float in [-0.5, 0.5] {
                        let p = controller.viewMatrix * SIMD4(size * SIMD3(x, y, z), 1)
                        maxEdge = max(maxEdge, abs(p.y) / (-p.z * tangent),
                                      abs(p.x) / (-p.z * tangent * Float(viewport.width / viewport.height)))
                    }
                }
            }
            XCTAssertEqual(maxEdge, 0.8, accuracy: 1e-5)
        }
        controller.applyMagnification(delta: 0.5)
        controller.applyOrbit(deltaX: 30, deltaY: 15)
        let orientation = controller.orientation
        controller.fit(extents: size, in: CGSize(width: 900, height: 420))
        XCTAssertEqual(simd_length(controller.position), landscapeDistance / 1.5, accuracy: 1e-5)
        XCTAssertEqual(controller.orientation.vector, orientation.vector)
    }

    @MainActor
    func testZoomChangesCameraDistanceAndClampsAtBothEnds() {
        let controller = ModelTransformController()
        XCTAssertEqual(simd_length(controller.position), 2, accuracy: 1e-5)
        controller.applyMagnification(delta: 1)
        XCTAssertEqual(simd_length(controller.position), 1, accuracy: 1e-5)
        controller.applyMagnification(delta: -10)
        XCTAssertEqual(simd_length(controller.position), 20, accuracy: 1e-5)
        controller.applyMagnification(delta: 1000)
        XCTAssertEqual(simd_length(controller.position), 0.1, accuracy: 1e-5)
    }

    @MainActor
    func testOrbitKeepsCameraAimedAtModelAndPreservesDragDirection() {
        let controller = ModelTransformController()
        controller.applyOrbit(deltaX: 100, deltaY: 50)
        let camera = controller
        XCTAssertEqual(simd_length(camera.position), 2, accuracy: 1e-5)
        XCTAssertLessThan(camera.position.x, 0)
        XCTAssertGreaterThan(camera.position.y, 0)
        let center = camera.viewMatrix * SIMD4<Float>(0, 0, 0, 1)
        XCTAssertEqual(simd_length(center - [0, 0, -2, 1]), 0, accuracy: 1e-5)
        controller.applyOrbit(deltaX: 0, deltaY: 10000)
        XCTAssertEqual(camera.position.y, 2, accuracy: 1e-5)
        controller.applyOrbit(deltaX: 0, deltaY: -20000)
        XCTAssertEqual(camera.position.y, -2, accuracy: 1e-5)
    }

    @MainActor
    func testPanAfterOrbitAndZoomMovesModelOnScreenWithoutMovingItInWorld() {
        let controller = ModelTransformController()
        controller.applyMagnification(delta: 1)
        controller.applyOrbit(deltaX: 50, deltaY: 30)
        controller.applyPan(deltaX: 100, deltaY: 100)
        let center = controller.viewMatrix * SIMD4<Float>(0, 0, 0, 1)
        XCTAssertEqual(simd_length(center - [0.15, -0.15, -1, 1]), 0, accuracy: 1e-5)
    }
}
