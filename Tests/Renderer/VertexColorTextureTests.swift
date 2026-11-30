import CModelGPU
import simd
import XCTest

final class VertexColorTextureTests: XCTestCase {
    func testVertexRGBAAndIndependentMaterialTextureCoordinates() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Fixtures/VertexColorRoleUV.glb")
        let width = 128
        let gpu = try XCTUnwrap(model_create(UInt32(width), UInt32(width)))
        defer { model_destroy(gpu) }
        var mat = try GLBModel(url).prepare(on: gpu, material: ModelMaterial())
        mat.clipFromWorld = matrix_identity_float4x4
        mat.clipFromWorld.columns.1.y = -1
        mat.clipFromWorld.columns.3.z = 0.5
        let background: SIMD4<Float> = [0, 0, 0, 1]

        func renderedSamples(_ mode: UInt32) throws -> [SIMD3<Int>] {
            mat.slots.w = mode
            XCTAssertTrue(model_draw(gpu, &mat, background))
            var pixels = [UInt8](repeating: 0, count: width * width * 4)
            XCTAssertTrue(model_readback(gpu, &pixels))
            return [42, 64, 86].map { x in
                let i = (width * 64 + x) * 4
                return SIMD3(Int(pixels[i]), Int(pixels[i + 1]), Int(pixels[i + 2]))
            }
        }

        let base = try renderedSamples(1)
        // Float RGB red multiplied by a 0.25 material factor, stored as sRGB.
        XCTAssertEqual(Double(base[0].x), 137, accuracy: 2)
        XCTAssertEqual(base[0].y, 0)
        XCTAssertEqual(base[0].z, 0)
        // The override selects UV1 (0.25, 0.75). A positive quarter turn in glTF's
        // downward-V space gives (0.75, -0.25). Adding (0.5, 0.5) and wrapping
        // selects yellow, which cyan vertex color and the material factor turn green.
        // Reversing the rotation would select the blue texel instead.
        XCTAssertEqual(base[1].x, 0)
        XCTAssertEqual(Double(base[1].y), 188, accuracy: 2)
        XCTAssertEqual(base[1].z, 0)
        // The third quad uses the same material. Its vertex alpha of 160/255 times
        // the material alpha of 0.75 places it below the mask cutoff of 0.5.
        XCTAssertEqual(base[2], .zero)

        // The metallic/roughness texture keeps TEXCOORD_0 and samples blue.
        // The diagnostic displays roughness in green and metallic in blue.
        let surface = try renderedSamples(2)
        XCTAssertEqual(surface[1], SIMD3(0, 0, 255))
    }
}
