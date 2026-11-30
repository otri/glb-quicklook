import CModelGPU
import Foundation
import simd

/// Direct draw path for single-primitive GLBs with interleaved vertex buffers.
public final class MappedGLB {
    private let budget = ModelLoadBudget()

    private typealias Object = [String: Any]
    private struct Unsupported: LocalizedError {
        let detail: String
        var errorDescription: String? { "Mapped GLB: \(detail)" }
        init(_ detail: String) { self.detail = detail }
    }

    /// The caller owns the GPU scene and clears it before the next load, including after a failure.
    public init(_ url: URL, gpu: OpaquePointer, material: inout ModelMaterial,
                geometryReady: () -> Void = {}) throws {
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        try budget.reserve(ram: Double(size))
        guard let bytes = url.withUnsafeFileSystemRepresentation({ path in model_map_file(gpu, path, size) })
        else { throw Unsupported("Could not map file into Metal") }
        let data = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: bytes), count: size, deallocator: .none)
        let (doc, binary) = try GLBPreflight.validatedContents(data: data, baseURL: url, budget: budget)
        guard let binary, let buffers = doc["buffers"] as? [Object], buffers.count == 1, buffers[0]["uri"] == nil,
              Set(doc["extensionsRequired"] as? [String] ?? []).isSubset(of: ["KHR_texture_basisu"]),
              doc["animations"] == nil else { throw Unsupported("Expected embedded GPU-native geometry") }
        func object(_ table: String, _ index: Any?) throws -> Object {
            guard let objects = doc[table] as? [Object], let index = index as? Int, objects.indices.contains(index)
            else { throw Unsupported("Invalid reference to \(table)") }
            return objects[index]
        }
        func vec3(_ value: Any?, fallback: SIMD3<Float>? = nil) throws -> SIMD3<Float> {
            if value == nil, let fallback { return fallback }
            guard let numbers = value as? [NSNumber], numbers.count == 3, numbers.allSatisfy({ $0.floatValue.isFinite })
            else { throw Unsupported("Expected finite three-component vector") }
            return .init(numbers[0].floatValue, numbers[1].floatValue, numbers[2].floatValue)
        }
        let scene = try object("scenes", doc["scene"] ?? 0)
        guard let roots = scene["nodes"] as? [Int], roots.count == 1 else { throw Unsupported("Expected one root node") }
        let node = try object("nodes", roots[0])
        let mesh = try object("meshes", node["mesh"])
        guard node["skin"] == nil, node["matrix"] == nil, node["rotation"] == nil, node["children"] == nil,
              let primitives = mesh["primitives"] as? [Object], primitives.count == 1, let primitive = primitives.first,
              (primitive["mode"] as? Int ?? 4) == 4, primitive["targets"] == nil, primitive["extensions"] == nil,
              let attributes = primitive["attributes"] as? [String: Int],
              Set(attributes.keys) == ["POSITION", "NORMAL", "TEXCOORD_0"]
        else { throw Unsupported("Expected static indexed triangles") }
        func view(_ ref: Any?) throws -> (range: Range<Int>, stride: Int?) {
            let v = try object("bufferViews", ref)
            guard (v["buffer"] as? Int) == 0, v["extensions"] == nil,
                  let length = v["byteLength"] as? Int else { throw Unsupported("Expected plain embedded buffer view") }
            let offset = v["byteOffset"] as? Int ?? 0
            guard offset >= 0, offset <= binary.count, length > 0, length <= binary.count - offset
            else { throw Unsupported("Buffer view outside file") }
            let start = binary.lowerBound + offset
            return (start..<(start + length), v["byteStride"] as? Int)
        }
        func stream(_ ref: Any?, type: String, components: [Int]) throws -> (offset: Int, stride: Int, count: UInt32, meta: Object) {
            let a = try object("accessors", ref)
            guard a["sparse"] == nil, a["type"] as? String == type, let component = a["componentType"] as? Int, components.contains(component),
                  (a["normalized"] as? Bool ?? false) == false, let count = a["count"] as? Int,
                  count > 0, let count32 = UInt32(exactly: count) else { throw Unsupported("Incompatible accessor layout") }
            let v = try view(a["bufferView"])
            let width = type == "SCALAR" ? (component == 5123 ? 2 : 4) : (type == "VEC2" ? 8 : 12)
            let offset = a["byteOffset"] as? Int ?? 0, stride = v.stride ?? width
            guard stride >= width, type != "SCALAR" || stride == width, offset >= 0, offset <= v.range.count - width,
                  count - 1 <= (v.range.count - width - offset) / stride else { throw Unsupported("Invalid accessor range") }
            return (v.range.lowerBound + offset, stride, count32, a)
        }
        let p = try stream(attributes["POSITION"], type: "VEC3", components: [5126])
        let n = try stream(attributes["NORMAL"], type: "VEC3", components: [5126])
        let uv = try stream(attributes["TEXCOORD_0"], type: "VEC2", components: [5126])
        let i = try stream(primitive["indices"], type: "SCALAR", components: [5123, 5125])
        guard p.stride == n.stride, p.stride == uv.stride, p.count == n.count, p.count == uv.count
        else { throw Unsupported("Inconsistent vertex streams") }
        let scale = try vec3(node["scale"], fallback: .one), shift = try vec3(node["translation"], fallback: .zero)
        guard scale.x != 0, scale.y != 0, scale.z != 0 else { throw Unsupported("Singular node scale") }
        guard scale.x * scale.y * scale.z > 0 else { throw Unsupported("Mirrored node requires winding adjustment") }
        let a = try vec3(p.meta["min"]) * scale + shift, b = try vec3(p.meta["max"]) * scale + shift
        let frame = framingTransform(center: (a + b) * 0.5, extents: abs(b - a))
        var geometry = ModelMappedGeometry(position: p.offset, normal: n.offset, uv: uv.offset, indices: i.offset,
            stride: UInt32(p.stride), vertexCount: p.count, indexBytes: UInt32(i.stride), indexCount: i.count,
            scale: .init(scale * frame.scale, 0), translation: .init(shift * frame.scale + frame.translation, 0))
        guard model_bind_mapped(gpu, &geometry) else { throw Unsupported("Invalid mapped geometry or index") }

        geometryReady()

        let mat = try object("materials", primitive["material"])
        guard (mat["alphaMode"] as? String ?? "OPAQUE") == "OPAQUE", let pbr = mat["pbrMetallicRoughness"] as? Object,
              let base = pbr["baseColorTexture"] as? Object, let mr = pbr["metallicRoughnessTexture"] as? Object,
              let normal = mat["normalTexture"] as? Object else { throw Unsupported("Expected three-map opaque material") }
        let color = (pbr["baseColorFactor"] as? [NSNumber])?.map(\.floatValue) ?? [1,1,1,1]
        guard color.count == 4 else { throw Unsupported("Invalid base color") }
        material.doubleSided = mat["doubleSided"] as? Bool == true ? 1 : 0
        material.baseColor = .init(color[0], color[1], color[2], color[3])
        material.factors = .init((pbr["roughnessFactor"] as? NSNumber)?.floatValue ?? 1, (pbr["metallicFactor"] as? NSNumber)?.floatValue ?? 1,
                                 (normal["scale"] as? NSNumber)?.floatValue ?? 1, 0)
        var linearSlots = [Int: UInt32]()
        for (slot, info) in [base, mr, normal].enumerated() {
            let texture = try object("textures", info["index"])
            guard (info["texCoord"] as? Int ?? 0) == 0, info["extensions"] == nil,
                  let ext = texture["extensions"] as? [String: Object], let source = ext["KHR_texture_basisu"]?["source"] as? Int
            else { throw Unsupported("Expected embedded Basis texture on UV0") }
            if let ref = texture["sampler"] {
                let s = try object("samplers", ref)
                guard (s["wrapS"] as? Int ?? 10497) == 10497, (s["wrapT"] as? Int ?? 10497) == 10497,
                      (s["magFilter"] as? Int ?? 9729) == 9729, (s["minFilter"] as? Int ?? 9987) == 9987
                else { throw Unsupported("Unsupported sampler") }
            }
            if slot > 0, let existing = linearSlots[source] { material.slots[slot] = existing; continue }
            let image = try object("images", source)
            guard image["mimeType"] as? String == "image/ktx2" else { throw Unsupported("Expected KTX2 image") }
            let range = try view(image["bufferView"]).range
            guard model_image(gpu, UInt32(slot), bytes + range.lowerBound, range.count, slot == 0, true, true, true)
            else { throw Unsupported("Texture upload failed") }
            material.slots[slot] = UInt32(slot)
            if slot > 0 { linearSlots[source] = UInt32(slot) }
        }
    }
}
