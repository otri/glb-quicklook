import CModelGPU
import simd
import XCTest

final class EmissiveUnlitTests: XCTestCase {
    func testEmissiveAndUnlitPixels() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Fixtures/EmissiveUnlit.glb")
        let side = 192
        let gpu = try XCTUnwrap(model_create(UInt32(side), UInt32(side)))
        defer { model_destroy(gpu) }
        var material = try GLBModel(url).prepare(on: gpu, material: ModelMaterial())
        material.clipFromWorld = matrix_identity_float4x4
        material.clipFromWorld.columns.1.y = -1
        material.clipFromWorld.columns.3.z = 0.5
        material.eye = [0, 0, 2, 1]
        material.keyLight = [0, 0, 1, 0]
        material.fillLight = [0, 1, 0, 0]

        func samples() -> [[Int]] {
            XCTAssertTrue(model_draw(gpu, &material, [0, 0, 0, 1]))
            var pixels = [UInt8](repeating: 0, count: side * side * 4)
            XCTAssertTrue(model_readback(gpu, &pixels))
            return [-2, -1, 0, 1, 2].map { column in
                let x = side / 2 + Int((Float(column * side) / 9.6).rounded())
                let offset = (side / 2 * side + x) * 4
                return pixels[offset..<offset + 3].map(Int.init)
            }
        }

        // Linear green at 0.25, then an sRGB emissive texel (128,64,192) times
        // (1,0.5,0.25). That texel has zero alpha and its UV is transformed.
        // The other quads exercise unlit vertex color, blending and masking.
        let dark = samples()
        let expected = [[0, 137, 0], [128, 44, 101], [0, 137, 0], [188, 0, 0], [0, 0, 0]]
        for (observed, target) in zip(dark, expected) {
            for (channel, value) in zip(observed, target) {
                XCTAssertLessThanOrEqual(abs(channel - value), 2, "Expected \(target), got \(observed)")
            }
        }
        material.keyLight.w = 5
        let bright = samples()
        XCTAssertEqual(Array(bright[2...]), Array(dark[2...]), "Unlit color must be independent of lighting")
    }
}
