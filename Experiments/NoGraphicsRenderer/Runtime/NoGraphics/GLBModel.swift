import CModelGPU
import Foundation
import GLTFKit2
import simd

struct GLBModelError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

// Check features before native parsing in both the viewer and the corpus verifier.
func checkMaterialSupport(_ doc: [String: Any]) throws {
    typealias Object = [String: Any]
    let supported = Set(["KHR_texture_basisu", "KHR_mesh_quantization", "EXT_meshopt_compression", "EXT_texture_webp", "EXT_texture_avif"])
    let used = (doc["extensionsUsed"] as? [String] ?? []) + (doc["extensionsRequired"] as? [String] ?? [])
    guard Set(used).isSubset(of: supported), doc["animations"] == nil, doc["skins"] == nil else {
        throw GLBModelError("This Metal viewer supports static meshes with core or BasisU materials.")
    }
    for mesh in doc["meshes"] as? [Object] ?? [] {
        for primitive in mesh["primitives"] as? [Object] ?? [] {
            let attrs = primitive["attributes"] as? Object ?? [:]
            guard primitive["targets"] == nil, primitive["extensions"] == nil,
                  Set(attrs.keys).isSubset(of: ["POSITION", "NORMAL", "TEXCOORD_0"]) else {
                throw GLBModelError("Unsupported vertex attributes or morph targets.")
            }
        }
    }
    for m in doc["materials"] as? [Object] ?? [] {
        guard m["extensions"] == nil,
              (m["emissiveFactor"] as? [Double] ?? []).allSatisfy({ $0 == 0 }) else {
            throw GLBModelError("This Metal viewer supports non-emissive materials.")
        }
    }
}

private struct MeshPart {
    let primitive: GLTFPrimitive
    let world: simd_float4x4
    let nodeName: String?
}

private func sceneParts(_ asset: GLTFAsset) throws -> [MeshPart] {
    guard let scene = asset.defaultScene ?? asset.scenes.first else { throw GLBModelError("Missing model scene.") }
    var nodes = scene.nodes.map { ($0, matrix_identity_float4x4) }
    var parts: [MeshPart] = []
    while let (node, parent) = nodes.popLast() {
        try Task.checkCancellation()
        let world = parent * node.matrix
        nodes += node.childNodes.map { ($0, world) }
        guard let mesh = node.mesh else { continue }
        guard node.skin == nil else { throw GLBModelError("Skinned meshes are not supported.") }
        for primitive in mesh.primitives {
            guard primitive.primitiveType == .triangles else { throw GLBModelError("Expected triangle geometry.") }
            parts.append(MeshPart(primitive: primitive, world: world, nodeName: node.name))
        }
    }
    guard !parts.isEmpty else { throw GLBModelError("Scene contains no mesh.") }
    return parts
}

private extension SIMD4 where Scalar == Float {
    var xyz: SIMD3<Float> { .init(x, y, z) }
}

private struct ImageKey: Hashable {
    let id: ObjectIdentifier
    let srgb: Bool
}

/// An original GLB, validated before its native buffers are opened.
public final class GLBModel {
    private let budget: ModelLoadBudget
    private let parts: [MeshPart]
    private static func maps(_ material: GLTFMaterial?) -> [GLTFTextureParams?] {
        let pbr = material?.metallicRoughness
        return [pbr?.baseColorTexture, pbr?.metallicRoughnessTexture, material?.normalTexture, material?.occlusionTexture]
    }

    public convenience init(_ url: URL, preflightComplete: () -> Void = {}) throws {
        let budget = ModelLoadBudget()
        try checkMaterialSupport(GLBPreflight.validate(url: url, budget: budget))
        preflightComplete()
        try self.init(validatedURL: url, budget: budget)
    }

    init(validatedURL url: URL, budget: ModelLoadBudget) throws {
        self.budget = budget
        try Task.checkCancellation()
        parts = try sceneParts(GLTFAsset(url: url))
    }

    public func uploadGeometry(to gpu: OpaquePointer, rotatingNode: String? = nil,
                               report: ((UInt32, UInt32, SIMD3<Float>, SIMD3<Float>) -> Void)? = nil) throws {
        var vertices: [ModelVertex] = []
        var indices: [UInt32] = []
        var low = SIMD3<Float>(repeating: .infinity), high = -low
        for part in parts {
            let prim = part.primitive
            let textured = Self.maps(prim.material).contains { $0 != nil }
            guard let pa = prim.attribute(forName: "POSITION")?.accessor, pa.sparse == nil,
                  let positions = packedFloat3Array(for: pa), !positions.isEmpty,
                  vertices.count + positions.count <= Int(UInt32.max) else { throw GLBModelError("Invalid vertex positions.") }
            let normal = prim.attribute(forName: "NORMAL")?.accessor
            let texCoord = prim.attribute(forName: "TEXCOORD_0")?.accessor
            let normals = normal.flatMap(packedFloat3Array)
            let coords = texCoord.flatMap { packedFloat2Array(for: $0) }
            guard normal == nil || (normals?.count == positions.count && normal?.sparse == nil),
                  texCoord == nil || (coords?.count == positions.count && texCoord?.sparse == nil),
                  !textured || coords != nil else { throw GLBModelError("Invalid normals or texture coordinates.") }
            let first = UInt32(vertices.count)
            if let accessor = prim.indices {
                guard accessor.sparse == nil, let source = packedUInt32Array(for: accessor), !source.isEmpty,
                      source.count.isMultiple(of: 3), indices.count + source.count <= Int(UInt32.max) else {
                    throw GLBModelError("Invalid triangle indices.")
                }
                for (i, index) in source.enumerated() {
                    if i.isMultiple(of: 4096) { try Task.checkCancellation() }
                    guard index < UInt32(positions.count) else { throw GLBModelError("Index outside the vertex buffer.") }
                    indices.append(first + index)
                }
            } else {
                guard positions.count.isMultiple(of: 3), indices.count + positions.count <= Int(UInt32.max) else {
                    throw GLBModelError("Incomplete non-indexed triangles.")
                }
                indices.append(contentsOf: first..<(first + UInt32(positions.count)))
            }
            let matrix = part.world.inverse.transpose
            let material = prim.material?.metallicRoughness
            let color = SIMD4<Float16>(material?.baseColorFactor ?? .one)
            let surface = SIMD2<Float>(material?.roughnessFactor ?? 1, material?.metallicFactor ?? 1)
            let rotates: Float = rotatingNode != nil && part.nodeName == rotatingNode ? 1 : 0
            for i in positions.indices {
                if i.isMultiple(of: 4096) { try Task.checkCancellation() }
                let p = part.world * SIMD4(positions[i], 1)
                let n = normals.map { (matrix * SIMD4($0[i], 0)).xyz } ?? .zero
                let uv = textured ? coords![i] : surface
                guard p.x.isFinite, p.y.isFinite, p.z.isFinite, n.x.isFinite, n.y.isFinite,
                      n.z.isFinite, uv.x.isFinite, uv.y.isFinite else { throw GLBModelError("Nonfinite vertex.") }
                low = simd_min(low, p.xyz)
                high = simd_max(high, p.xyz)
                vertices.append(ModelVertex(position: p, normal: .init(simd_length_squared(n) > 0 ? simd_normalize(n) : .zero, rotates),
                                            uv: uv, solidColor: color))
            }
        }
        let frame = framingTransform(center: (low + high) * 0.5, extents: high - low)
        for i in vertices.indices {
            if i.isMultiple(of: 4096) { try Task.checkCancellation() }
            vertices[i].position = .init(vertices[i].position.xyz * frame.scale + frame.translation, 1)
        }
        report?(UInt32(vertices.count), UInt32(indices.count / 3), low, high)
        guard model_geometry(gpu, vertices, UInt32(vertices.count), indices, UInt32(indices.count)) else {
            throw GLBModelError("Geometry allocation failed.")
        }
    }

    /// Preserve the caller's camera, lights and diagnostic channel.
    public func textures(for material: ModelMaterial) throws -> GLBMaterialBindings {
        var images = [GLBTextureSource]()
        var cache = [ImageKey: UInt32]()
        var alphaSlots = Set<UInt32>()
        var draws = [ModelPart]()
        var previous: GLTFMaterial?
        for part in parts {
            try Task.checkCancellation()
            let prim = part.primitive
            guard let accessor = prim.indices ?? prim.attribute(forName: "POSITION")?.accessor,
                  let count = UInt32(exactly: accessor.count), count > 0 else {
                throw GLBModelError("Invalid material draw count.")
            }
            let m = prim.material
            if !draws.isEmpty && m === previous {
                let (sum, overflow) = draws[draws.count - 1].count.addingReportingOverflow(count)
                guard !overflow else { throw GLBModelError("Too many indices in material draw.") }
                draws[draws.count - 1].count = sum
                continue
            }
            previous = m
            let pbr = m?.metallicRoughness
            var bindings = material
            bindings.slots = [.max, .max, .max, material.slots.w]
            bindings.baseColor = pbr?.baseColorFactor ?? .one
            bindings.factors = .init(pbr?.roughnessFactor ?? 1, pbr?.metallicFactor ?? 1, m?.normalTexture?.scale ?? 1, 0)
            bindings.occlusionStrength = m?.occlusionTexture?.scale ?? 0
            bindings.alphaMode = UInt32(m?.alphaMode.rawValue ?? 0)
            bindings.alphaCutoff = m?.alphaCutoff ?? 0.5
            bindings.separateOcclusionSlot = 0
            bindings.clampMask = 0
            bindings.nearestMipMask = 0
            bindings.solid = 1
            for (role, info) in Self.maps(m).enumerated() {
                guard let info else { continue }
                let basis = info.texture.basisUSource
                guard info.texCoord == 0, info.transform == nil,
                      let image = basis ?? info.texture.webpSource ?? info.texture.source,
                      let view = image.bufferView, let bytes = view.buffer.data,
                      view.offset >= 0, view.offset <= bytes.count, view.length > 0, view.length <= bytes.count - view.offset
                else { throw GLBModelError("Expected an embedded image on TEXCOORD_0.") }
                if let sampler = info.texture.sampler {
                    guard [.repeat, .clampToEdge].contains(sampler.wrapS), [.repeat, .clampToEdge].contains(sampler.wrapT),
                          [0, 9729].contains(sampler.magFilter.rawValue), [0, 9985, 9987].contains(sampler.minMipFilter.rawValue)
                    else { throw GLBModelError("Unsupported texture sampler.") }
                    if sampler.wrapS == .clampToEdge { bindings.clampMask |= 1 << role }
                    if sampler.wrapT == .clampToEdge { bindings.clampMask |= 1 << (role + 4) }
                    if sampler.minMipFilter.rawValue == 9985 { bindings.nearestMipMask |= 1 << role }
                }
                let key = ImageKey(id: ObjectIdentifier(image), srgb: role == 0)
                let slot: UInt32
                if let existing = cache[key] { slot = existing }
                else {
                    guard images.count < ModelMaxImages else { throw GLBModelError("Too many material images.") }
                    slot = UInt32(images.count)
                    cache[key] = slot
                    images.append(GLBTextureSource(bytes: bytes, offset: view.offset, length: view.length,
                                                   srgb: key.srgb, raster: basis == nil))
                }
                bindings.solid = 0
                if role < 3 {
                    bindings.slots[role] = slot
                } else if info.texture !== pbr?.metallicRoughnessTexture?.texture {
                    // Zero reuses the packed red channel. Separate maps may occupy slot zero.
                    bindings.separateOcclusionSlot = slot + 1
                }
                if role == 0 && bindings.alphaMode != 0 { alphaSlots.insert(slot) }
            }
            draws.append(ModelPart(material: bindings, count: count))
        }
        return GLBMaterialBindings(bindings: draws[0].material, images: images, draws: draws, alphaSlots: alphaSlots)
    }

    /// Call on an empty GPU scene. Clear the scene before reuse, including after failure.
    public func prepare(on gpu: OpaquePointer, material: ModelMaterial,
                        geometryReady: () -> Void = {}) throws -> ModelMaterial {
        try uploadGeometry(to: gpu)
        geometryReady()
        let textures = try textures(for: material)
        try textures.upload(to: gpu)
        return textures.bindings
    }
}

public struct GLBTextureSource {
    public let bytes: Data
    public let offset, length: Int
    public let srgb: Bool
    let raster: Bool

    public func withBytes<T>(_ body: (UnsafePointer<UInt8>) throws -> T) rethrows -> T {
        try bytes.withUnsafeBytes { raw in
            try body(raw.bindMemory(to: UInt8.self).baseAddress! + offset)
        }
    }
}

public struct GLBMaterialBindings {
    public let bindings: ModelMaterial
    public let images: [GLBTextureSource]
    fileprivate let draws: [ModelPart]
    fileprivate let alphaSlots: Set<UInt32>

    public func bindDrawRanges(to gpu: OpaquePointer) throws {
        if draws.count > 1 && !model_set_parts(gpu, draws, UInt32(draws.count)) {
            throw GLBModelError("Could not bind material draw ranges.")
        }
    }

    public func upload(to gpu: OpaquePointer, mode: ModelBatchMode = ModelOfficialParallelMips,
                       discardOpaqueAlpha: Bool = true, timings: UnsafeMutableBufferPointer<ModelTextureTiming>? = nil) throws {
        try bindDrawRanges(to: gpu)
        if images.isEmpty { return }
        if let timings, timings.count < images.count { throw GLBModelError("Missing texture timing slots") }
        var sources = [ModelTextureSource]()
        // The batch joins its workers before any of the borrowed buffers go out of scope.
        func prepare(_ index: Int) -> Bool {
            if index == images.count {
                return model_image_batch(gpu, sources, UInt32(index), mode, timings?.baseAddress)
            }
            let image = images[index]
            return image.withBytes { bytes in
                sources.append(.init(bytes: bytes, length: image.length, srgb: image.srgb,
                                     discardAlpha: discardOpaqueAlpha && image.srgb && !alphaSlots.contains(UInt32(index)), raster: image.raster))
                return prepare(index + 1)
            }
        }
        guard prepare(0) else { throw GLBModelError("Could not prepare material textures") }
    }
}
