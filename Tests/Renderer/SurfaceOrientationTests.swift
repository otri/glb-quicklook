import CModelGPU
import simd
import XCTest

final class SurfaceOrientationTests: XCTestCase {
    func testTangentFramesAndBackFaces() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Fixtures/SurfaceOrientation.glb")
        let side = 192
        let gpu = try XCTUnwrap(model_create(UInt32(side), UInt32(side)))
        defer { model_destroy(gpu) }
        var material = try GLBModel(url).prepare(on: gpu, material: ModelMaterial())
        material.slots.w = 3 // display world normal as sRGB
        material.clipFromWorld = matrix_identity_float4x4
        material.clipFromWorld.columns.1.y = -1
        material.clipFromWorld.columns.3.z = 0.5
        func samples(fromBack: Bool) -> [[Int]] {
            let sign: Float = fromBack ? -1 : 1
            material.clipFromWorld.columns.0.x = sign
            material.clipFromWorld.columns.2.z = -sign
            XCTAssertTrue(model_draw(gpu, &material, [0, 0, 0, 1]))
            var pixels = [UInt8](repeating: 0, count: side * side * 4)
            XCTAssertTrue(model_readback(gpu, &pixels))
            return (0..<6).map { i in
                let x = Float(side) * (0.5 + sign * (Float(i) - 2.5) / 11.6)
                let offset = 4 * (side / 2 * side + Int(x))
                return pixels[offset..<offset + 3].map(Int.init)
            }
        }
        // A +Y tangent-space texel follows the bitangent. Authored +Y tangents with
        // opposite signs produce -X and +X. Reflecting the first mesh also produces +X.
        // The next two use the UV derivatives and a constant UV, respectively.
        let expected = [[0,188,188], [255,188,188], [255,188,188], [188,255,188], [188,188,255], [188,188,255]]
        for (pixel, target) in zip(samples(fromBack: false), expected) {
            for (actual, wanted) in zip(pixel, target) {
                XCTAssertEqual(Double(actual), Double(wanted), accuracy: 3, "Expected \(target), observed \(pixel)")
            }
        }
        let back = samples(fromBack: true)
        XCTAssertEqual(Array(back.prefix(5)), Array(repeating: [0,0,0], count: 5))
        XCTAssertEqual(back.last, [188,188,0])
    }
}
