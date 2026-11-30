import AppKit
import CModelGPU
import simd
import XCTest

final class SamplerImageTests: XCTestCase {
    private enum Storage { case bufferView, dataURI, relativeFile }

    private func makeImage(_ format: NSBitmapImageRep.FileType) throws -> Data {
        let image = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 1,
            bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 6, bitsPerPixel: 24))
        let bytes = try XCTUnwrap(image.bitmapData)
        for (i, byte) in [UInt8(255), 0, 0, 0, 255, 0].enumerated() { bytes[i] = byte }
        return try XCTUnwrap(image.representation(using: format, properties: [:]))
    }

    private func writeModel(_ directory: URL, image: Data, mime: String, storage: Storage,
                            s: Int, t: Int, min: Int, mag: Int, u: Float, span: Float = 0) throws -> URL {
        let template = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Fixtures/ClampAVIFOcclusion.glb")
        let original = try Data(contentsOf: template)
        let length = Int(original.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 12, as: UInt32.self) })
        var doc = try XCTUnwrap(JSONSerialization.jsonObject(with: original[20..<20 + length]) as? [String: Any])
        var bin = Data(original[(28 + length)..<(28 + length + 68)])
        for offset in stride(from: 44, to: 68, by: 8) {
            let coordinate = offset == 52 ? u + span : u
            withUnsafeBytes(of: coordinate) { bin.replaceSubrange(offset..<offset + 4, with: $0) }
        }
        var views = Array(try XCTUnwrap(doc["bufferViews"] as? [[String: Any]]).prefix(3))
        switch storage {
        case .bufferView:
            views.append(["buffer": 0, "byteOffset": bin.count, "byteLength": image.count])
            doc["images"] = [["bufferView": 3, "mimeType": mime]]
            bin.append(image)
        case .dataURI:
            doc["images"] = [["uri": "data:\(mime);base64,\(image.base64EncodedString())"]]
        case .relativeFile:
            try image.write(to: directory.appendingPathComponent("my map"))
            doc["images"] = [["uri": "my%20map"]]
        }
        var images = try XCTUnwrap(doc["images"] as? [[String: Any]])
        images.append(["uri": "https://example.invalid/unused.png"])
        doc["images"] = images
        doc["bufferViews"] = views
        doc["buffers"] = [["byteLength": bin.count]]
        doc["textures"] = [["source": 0, "sampler": 0]]
        doc["samplers"] = [["wrapS": s, "wrapT": t, "minFilter": min, "magFilter": mag]]
        doc["extensionsRequired"] = ["KHR_materials_unlit"]
        doc["extensionsUsed"] = ["KHR_materials_unlit"]
        doc["materials"] = [["doubleSided": true, "pbrMetallicRoughness": ["baseColorTexture": ["index": 0]],
                             "extensions": ["KHR_materials_unlit": [String: Any]()]]]
        var json = try JSONSerialization.data(withJSONObject: doc)
        if storage == .dataURI {
            let encoded = String(decoding: json, as: UTF8.self)
            XCTAssertTrue(encoded.contains(#"image\/"#))
            if mime == "image/jpeg" { XCTAssertTrue(encoded.contains(#"base64,\/9j\/"#)) }
        }
        while !json.count.isMultiple(of: 4) { json.append(32) }
        while !bin.count.isMultiple(of: 4) { bin.append(0) }
        var data = Data()
        func word(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        word(0x46546c67); word(2); word(UInt32(28 + json.count + bin.count))
        word(UInt32(json.count)); word(0x4e4f534a); data.append(json)
        word(UInt32(bin.count)); word(0x004e4942); data.append(bin)
        let url = directory.appendingPathComponent("sample.glb")
        try data.write(to: url)
        return url
    }

    func testPercentEncodedImageBytes() throws {
        let url = URL(fileURLWithPath: "/model.glb")
        let budget = ModelLoadBudget()
        let bytes = Data([0, 0xff, 0x2b, 0x2c, 0x25])
        for (index, uri) in [
            "data:image/png,%00%fF+%2c%25",
            "data:image/png;base64," + bytes.base64EncodedString().map { String(format: "%%%02X", $0.asciiValue!) }.joined()
        ].enumerated() {
            _ = try budget.registerImage(uri, at: index, relativeTo: url)
            XCTAssertEqual(try budget.imageResource(at: index), bytes)
        }
        for invalid in ["%f", "%0g"] {
            _ = try budget.registerImage("data:image/png," + invalid, at: 2, relativeTo: url)
            XCTAssertThrowsError(try budget.imageResource(at: 2))
        }
    }

    func testSamplerPixelsAndImageStorage() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let gpu = try XCTUnwrap(model_create(64, 64))
        defer { model_destroy(gpu) }
        let png = try makeImage(.png)
        func color(_ storage: Storage, _ wrap: Int, _ min: Int, _ mag: Int, _ u: Float, span: Float = 0) throws -> SIMD3<Int> {
            let url = try writeModel(directory, image: png, mime: "image/png", storage: storage,
                                     s: wrap, t: 33648, min: min, mag: mag, u: u, span: span)
            var m = try GLBModel(url).prepare(on: gpu, material: ModelMaterial())
            m.clipFromWorld = matrix_identity_float4x4
            m.clipFromWorld.columns.3.z = 0.5
            XCTAssertTrue(model_draw(gpu, &m, [0, 0, 0, 1]))
            var pixels = [UInt8](repeating: 0, count: 64 * 64 * 4)
            XCTAssertTrue(model_readback(gpu, &pixels))
            XCTAssertTrue(model_clear_scene(gpu))
            let offset = try XCTUnwrap(stride(from: 0, to: pixels.count, by: 4).first {
                Int(pixels[$0]) + Int(pixels[$0 + 1]) > 150
            })
            return [Int(pixels[offset]), Int(pixels[offset + 1]), Int(pixels[offset + 2])]
        }
        let wrapped = try color(.bufferView, 10497, 9728, 9728, 1.125)
        let mirrored = try color(.dataURI, 33648, 9984, 9728, 1.125)
        let clamped = try color(.relativeFile, 33071, 9986, 9728, 1.125)
        let mixed = try color(.relativeFile, 33071, 9729, 9729, 0.5)
        XCTAssertGreaterThan(wrapped.x, 245)
        XCTAssertGreaterThan(mirrored.y, 245)
        XCTAssertEqual(mirrored, clamped)
        XCTAssertGreaterThan(mixed.x, 100)
        XCTAssertGreaterThan(mixed.y, 100)

        // 26 U repeats across a 32-pixel triangle give log2(52/32) ≈ 0.7.
        // Nearest mip selects the averaged 1×1 level. Trilinear blends it
        // with a red or green base texel. A nonmipmapped sampler stays sharp.
        let noMip = try color(.dataURI, 10497, 9728, 9729, 0, span: 26)
        let nearestMip = try color(.dataURI, 10497, 9984, 9729, 0, span: 26)
        let linearMip = try color(.dataURI, 10497, 9986, 9729, 0, span: 26)
        XCTAssertGreaterThan(abs(noMip.x - noMip.y), 240)
        XCTAssertLessThan(abs(nearestMip.x - nearestMip.y), 8)
        XCTAssertGreaterThan(abs(linearMip.x - linearMip.y), 15)
        XCTAssertLessThan(abs(linearMip.x - linearMip.y), 190)

        let jpeg = try makeImage(.jpeg)
        for storage in [Storage.dataURI, .relativeFile] {
            let url = try writeModel(directory, image: jpeg, mime: "image/jpeg", storage: storage,
                                     s: 10497, t: 10497, min: 9987, mag: 9729, u: 0.5)
            let model = try GLBModel(url)
            if storage == .relativeFile { try FileManager.default.removeItem(at: directory.appendingPathComponent("my map")) }
            let maps = try model.textures(for: ModelMaterial())
            XCTAssertEqual(maps.images.first?.bytes, jpeg)
            try maps.upload(to: gpu)
            XCTAssertTrue(model_clear_scene(gpu))
        }
    }
}
