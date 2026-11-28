import RealityKit
import XCTest

final class ModelTransformTests: XCTestCase {
    @MainActor
    func testZoomChangesCameraDistanceAndClampsAtBothEnds() {
        let controller = ModelTransformController()
        XCTAssertEqual(controller.camera.position.z, 2)
        controller.applyMagnification(delta: 1)
        XCTAssertEqual(controller.camera.position.z, 1)
        controller.applyMagnification(delta: -10)
        XCTAssertEqual(controller.camera.position.z, 20, accuracy: 1e-5)
        controller.applyMagnification(delta: 1000)
        XCTAssertEqual(controller.camera.position.z, 0.1, accuracy: 1e-5)
    }

    @MainActor
    func testOrbitKeepsCameraAimedAtModelAndPreservesDragDirection() {
        let controller = ModelTransformController()
        controller.applyOrbit(deltaX: 100, deltaY: 50)
        let camera = controller.camera
        XCTAssertEqual(simd_length(camera.position), 2, accuracy: 1e-5)
        XCTAssertLessThan(camera.position.x, 0)
        XCTAssertGreaterThan(camera.position.y, 0)
        let center = camera.convert(position: .zero, from: nil)
        XCTAssertEqual(simd_length(center - [0, 0, -2]), 0, accuracy: 1e-5)
        controller.applyOrbit(deltaX: 0, deltaY: 10000)
        XCTAssertEqual(camera.position.y, 2, accuracy: 1e-5)
        controller.applyOrbit(deltaX: 0, deltaY: -20000)
        XCTAssertEqual(camera.position.y, -2, accuracy: 1e-5)
    }

    @MainActor
    func testPanAfterOrbitAndZoomMovesModelOnScreenWithoutMovingItInWorld() {
        let controller = ModelTransformController()
        let model = ModelEntity(mesh: .generateBox(size: 1))
        controller.root.addChild(model)
        let original = model.transformMatrix(relativeTo: nil)
        controller.applyMagnification(delta: 1)
        controller.applyOrbit(deltaX: 50, deltaY: 30)
        controller.applyPan(deltaX: 100, deltaY: 100)
        let center = controller.camera.convert(position: .zero, from: model)
        XCTAssertEqual(simd_length(center - [0.15, -0.15, -1]), 0, accuracy: 1e-5)
        XCTAssertEqual(model.transformMatrix(relativeTo: nil), original)
    }
}
