import CModelGPU
import simd
import XCTest

final class PrimitiveTopologyTests: XCTestCase {
    // Keep a fixed viewport and geometry to compare native point/line lists and
    // expanded strips, loops and fans against independently authored lists.
    func testAllPrimitiveModes() throws {
        let side = 96
        let gpu = try XCTUnwrap(model_create(UInt32(side), UInt32(side)))
        defer { model_destroy(gpu) }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".glb")
        defer { try? FileManager.default.removeItem(at: file) }
        let corners: [[Float]] = [[-1,-1,0], [1,-1,0], [1,1,0], [-1,1,0]]

        func frame(_ mode: Int, _ order: [UInt8], indexed: Bool) throws -> [UInt8] {
            XCTAssertTrue(model_clear_scene(gpu))
            let vertices = indexed ? corners : order.map { corners[Int($0)] }
            var bin = vertices.flatMap { $0 }.withUnsafeBytes { Data($0) }
            var views = [["buffer": 0, "byteLength": bin.count]]
            var accessors: [[String: Any]] = [["bufferView": 0, "componentType": 5126, "type": "VEC3",
                "count": vertices.count, "min": [-1,-1,0], "max": [1,1,0]]]
            var primitive: [String: Any] = ["attributes": ["POSITION": 0], "material": 0, "mode": mode]
            if indexed {
                primitive["indices"] = 1
                views.append(["buffer": 0, "byteOffset": bin.count, "byteLength": order.count])
                accessors.append(["bufferView": 1, "componentType": 5121, "type": "SCALAR", "count": order.count])
                bin.append(contentsOf: order)
            }
            let material: [String: Any] = ["pbrMetallicRoughness": ["baseColorFactor": [1,0,0,1]],
                "emissiveFactor": [0,0.25,0], "alphaMode": "BLEND"]
            let doc: [String: Any] = ["asset": ["version": "2.0"], "scene": 0, "scenes": [["nodes": [0]]],
                "nodes": [["mesh": 0]], "meshes": [["primitives": [primitive]]], "materials": [material],
                "accessors": accessors, "bufferViews": views, "buffers": [["byteLength": bin.count]]]
            var json = try JSONSerialization.data(withJSONObject: doc)
            while !json.count.isMultiple(of: 4) { json.append(32) }
            while !bin.count.isMultiple(of: 4) { bin.append(0) }
            var glb = Data()
            func word(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { glb.append(contentsOf: $0) } }
            word(0x46546c67); word(2); word(UInt32(28 + json.count + bin.count))
            word(UInt32(json.count)); word(0x4e4f534a); glb.append(json)
            word(UInt32(bin.count)); word(0x004e4942); glb.append(bin)
            try glb.write(to: file)
            var m = try GLBModel(file).prepare(on: gpu, material: ModelMaterial())
            m.eye = [0,0,2,1]
            m.keyLight = [0,0,1,1]
            m.fillLight = [0,1,0,0]
            m.clipFromWorld = matrix_identity_float4x4
            m.clipFromWorld.columns.1.y = -1
            m.clipFromWorld.columns.3.z = 0.5
            XCTAssertTrue(model_draw(gpu, &m, [0,0,0,1]))
            var pixels = [UInt8](repeating: 0, count: side * side * 4)
            XCTAssertTrue(model_readback(gpu, &pixels))
            return pixels
        }

        for indexed in [false, true] {
            let points = try frame(0, [0,1,2,3], indexed: indexed)
            let colored = stride(from: 0, to: points.count, by: 4).filter { points[$0] != 0 }
            XCTAssertEqual(colored.count, 4, "Each point covers one pixel")
            if let i = colored.first {
                XCTAssertEqual(points[i], 255)
                XCTAssertEqual(Double(points[i+1]), 137, accuracy: 2, "Unlit point adds core emission")
            }
            let lines = try frame(1, [0,1,1,2,2,3], indexed: indexed)
            XCTAssertGreaterThan(stride(from: 0, to: lines.count, by: 4).filter { lines[$0] > 0 }.count, 90)
            XCTAssertTrue(try frame(3, [0,1,2,3], indexed: indexed) == lines)
            let loop = try frame(1, [0,1,1,2,2,3,3,0], indexed: indexed)
            XCTAssertTrue(lines != loop)
            XCTAssertTrue(try frame(2, [0,1,2,3], indexed: indexed) == loop)
            let triangles = try frame(4, [0,1,2,0,2,3], indexed: indexed)
            XCTAssertGreaterThan(stride(from: 0, to: triangles.count, by: 4).filter { triangles[$0+1] > 0 }.count, 2000)
            XCTAssertTrue(try frame(6, [0,1,2,3], indexed: indexed) == triangles)
            XCTAssertTrue(try frame(5, [1,2,0,3], indexed: indexed) == triangles)
        }
    }
}
