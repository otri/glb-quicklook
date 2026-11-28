import RealityKit
import XCTest

final class ModelTransformTests: XCTestCase {
    @MainActor
    func testOpeningFitUsesBothViewportAxesAndPreservesUserDollyOnResize() {
        let controller = ModelTransformController()
        let size = SIMD3<Float>(1, 0.5, 0.4)
        let sofa = ModelEntity(mesh: .generateBox(size: size))
        let tangent = tan(controller.camera.camera.fieldOfViewInDegrees * .pi / 360)
        for viewport in [CGSize(width: 900, height: 420), CGSize(width: 480, height: 640)] {
            controller.fit(sofa, in: viewport)
            let visibleHeight = 2 * (controller.camera.position.z - size.z / 2) * tangent
            let visibleWidth = visibleHeight * Float(viewport.width / viewport.height)
            XCTAssertEqual(max(size.x / visibleWidth, size.y / visibleHeight), 0.8, accuracy: 1e-5)
        }
        controller.applyMagnification(delta: 0.5)
        controller.applyOrbit(deltaX: 30, deltaY: 15)
        let orientation = controller.camera.orientation
        controller.fit(sofa, in: CGSize(width: 900, height: 420))
        let landscapeDistance = size.z / 2 + size.y / (2 * 0.8 * tangent)
        XCTAssertEqual(simd_length(controller.camera.position), landscapeDistance / 1.5, accuracy: 1e-5)
        XCTAssertEqual(controller.camera.orientation.vector, orientation.vector)
    }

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

    @MainActor
    func testLightPreviewRevealsModelWithFirstFourSamplesAndFinishesRefinement() async throws {
        let shadow = PreviewGroundShadow()
        let model = ModelEntity(mesh: .generateBox(size: 1))
        func shadowWidth() -> Int? {
            let material = shadow.entity.model?.materials.first as? UnlitMaterial
            return material?.color.texture?.resource.width
        }
        var readySamples: [Int] = []
        shadow.setVisible(true)
        shadow.prepare(for: model) {
            XCTAssertEqual(shadowWidth(), 16)
            readySamples.append(shadow.publishedSamples)
        }
        XCTAssertTrue(readySamples.isEmpty)
        let bake = try XCTUnwrap(shadow.bakeTask)
        await bake.value
        XCTAssertEqual(readySamples, [4])
        XCTAssertEqual(shadow.publishedSamples, 256)
        XCTAssertEqual(shadowWidth(), 256)
    }

    @MainActor
    func testProjectedShadowHasRoomForFilteringAtEveryResolution() async throws {
        let post = ModelEntity(mesh: .generateBox(size: [0.02, 1, 0.02]))
        let plate = ModelEntity(mesh: .generateBox(size: [0.5, 0.02, 0.45]))
        plate.position.y = 0.49
        post.addChild(plate)
        var widths: [Int] = []
        try await PreviewGroundShadow.renderShadow(of: post) { image, center, side, _ in
            let width = image.width
            widths.append(width)
            // The elevated plate's farthest +X projection still needs filter support.
            let farX: Float = 0.25 + 0.95 * (0.5 - center.y)
            XCTAssertGreaterThan(center.x + side / 2 - farX, side / 16)

            var rgba = [UInt8](repeating: 0, count: width * width * 4)
            try rgba.withUnsafeMutableBytes { buffer in
                let context = try XCTUnwrap(CGContext(data: buffer.baseAddress, width: width, height: width,
                    bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: width))
            }
            let alpha = stride(from: 3, to: rgba.count, by: 4).map { rgba[$0] }
            XCTAssertGreaterThan(alpha.max() ?? 0, 0)
            XCTAssertTrue((0..<width).allSatisfy { i in
                alpha[i] == 0 && alpha[(width - 1) * width + i] == 0 &&
                    alpha[i * width] == 0 && alpha[i * width + width - 1] == 0
            })
        }
        XCTAssertEqual(widths, [16, 64, 128, 256])
    }

    @MainActor
    func testDarkSwitchRevealsPendingModelAndReplacementDropsOldSamples() async throws {
        let shadow = PreviewGroundShadow()
        let model = ModelEntity(mesh: .generateBox(size: 1))
        var reveals = 0
        shadow.setVisible(true)
        shadow.prepare(for: model) { reveals += 1 }
        let original = try XCTUnwrap(shadow.bakeTask)
        shadow.setVisible(false)
        XCTAssertEqual(reveals, 1)
        let empty = Entity()
        shadow.prepare(for: empty) { reveals += 1 }
        shadow.setVisible(true)
        await original.value
        await shadow.bakeTask?.value
        XCTAssertEqual(reveals, 2)
        XCTAssertNil(shadow.entity.model)
    }

    @MainActor
    func testLightModeBakesOnceAndKeepsShadowFixedDuringInteraction() async throws {
        let controller = ModelTransformController()
        let shadow = controller.groundShadow
        let model = ModelEntity(mesh: .generateBox(size: 1))
        controller.root.addChild(model)
        shadow.prepare(for: model)
        XCTAssertNil(shadow.bakeTask)
        shadow.setVisible(true)
        let bake = try XCTUnwrap(shadow.bakeTask)
        await bake.value
        let material = try XCTUnwrap(shadow.entity.model?.materials.first as? UnlitMaterial)
        XCTAssertNotNil(material.color.texture)
        let position = shadow.entity.position
        XCTAssertLessThan(position.y, -0.5)
        controller.applyOrbit(deltaX: 50, deltaY: 20)
        controller.applyPan(deltaX: -40, deltaY: 80)
        controller.applyMagnification(delta: 1)
        shadow.setVisible(false)
        XCTAssertFalse(shadow.entity.isEnabled)
        shadow.setVisible(true)
        XCTAssertTrue(shadow.entity.isEnabled)
        XCTAssertEqual(shadow.bakeTask, bake)
        XCTAssertEqual(shadow.entity.position, position)
    }
}
