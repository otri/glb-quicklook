import CModelGPU
import simd
import XCTest

final class GroundShadowTests: XCTestCase {
    // The ground lies behind the shadow camera's far plane. An occupied texel
    // must still cast a shadow there, and the adjacent clear texels must stay lit.
    func testDistantReceiverKeepsCasterSilhouetteAndClearBackground() throws {
        let width = 256
        let gpu = try XCTUnwrap(model_create(UInt32(width), UInt32(width)))
        defer { model_destroy(gpu) }
        let vertices = [SIMD2<Float>(-0.25, -0.25), [0.25, -0.25], [0.25, 0.25], [-0.25, 0.25]].map {
            ModelVertex(position: [$0.x, 0, $0.y, 1], normal: [0,1,0,0], uv: [1,0], solidColor: .one)
        }
        XCTAssertTrue(model_geometry(gpu, vertices, 4, [0,2,1,0,3,2], 6))
        let light = simd_normalize(SIMD3<Float>(-0.5, 0.85, 1))
        let receiver = -light / light.y
        let eye = receiver + SIMD3<Float>(0, 3, 0)
        // Look straight down at the expected shadow center.
        let camera = simd_float4x4(columns: ([1,0,0,0], [0,0,-1,0], [0,1,0,0], SIMD4(eye, 1)))
        let projection = simd_float4x4(columns: ([2,0,0,0], [0,-2,0,0], [0,0,-1.01,-1], [0,0,-0.101,0]))
        var mat = ModelMaterial()
        mat.clipFromWorld = projection * camera.inverse
        mat.eye = SIMD4(eye, 1)
        mat.keyLight = SIMD4(light, 3)
        mat.slots = [.max,.max,.max,0]
        mat.solid = 1
        mat.effects = UInt32(ModelSoftShadows)
        mat.factors.w = receiver.y
        XCTAssertTrue(model_draw(gpu, &mat, .one))
        var pixels = [UInt8](repeating: 0, count: width * width * 4)
        XCTAssertTrue(model_readback(gpu, &pixels))
        let center = width / 2
        func red(_ x: Int) -> UInt8 { pixels[(width * center + x) * 4] }
        XCTAssertLessThan(red(center), 230)
        XCTAssertEqual(red(center - 54), 255)
        XCTAssertEqual(red(center + 54), 255)

        // The same caster faces away from the light. Only a double-sided
        // material should retain its silhouette in the light depth pass.
        for doubleSided: UInt32 in [0, 1] {
            XCTAssertTrue(model_clear_scene(gpu))
            XCTAssertTrue(model_geometry(gpu, vertices, 4, [0,1,2,0,2,3], 6))
            mat.doubleSided = doubleSided
            XCTAssertTrue(model_draw(gpu, &mat, .one))
            XCTAssertTrue(model_readback(gpu, &pixels))
            if doubleSided == 0 { XCTAssertEqual(red(center), 255) }
            else { XCTAssertLessThan(red(center), 230) }
        }
    }
}
