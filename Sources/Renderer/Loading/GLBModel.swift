import CModelGPU
import Foundation
import GLTFKit2
import simd

struct GLBModelError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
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

private struct TextureCoordinates: Hashable {
    let set: Int
    let offset, scale: SIMD2<Float>
    let rotation: Float

    init(_ info: GLTFTextureParams) {
        let t = info.transform
        set = t.flatMap { $0.hasTexCoord ? Int($0.texCoord) : nil } ?? info.texCoord
        offset = t?.offset ?? .zero
        scale = t?.scale ?? .one
        rotation = t?.rotation ?? 0
    }

    func apply(to coordinates: [SIMD2<Float>]) -> [SIMD2<Float>] {
        guard offset != .zero || scale != .one || rotation != 0 else { return coordinates }
        let c = cos(rotation), s = sin(rotation)
        // glTF UVs start at the upper left. Positive rotation is counterclockwise in that space.
        let x = SIMD2(c, -s) * scale.x, y = SIMD2(s, c) * scale.y
        return coordinates.map { offset + x * $0.x + y * $0.y }
    }
}

private extension ModelExtraUV {
    init(repeating uv: SIMD2<Float>) { self.init(metallicRoughness: uv, normal: uv, occlusion: uv, emissive: uv) }
}

/// An original GLB, validated before its native buffers are opened.
public final class GLBModel {
    private let budget: ModelLoadBudget
    private let parts: [MeshPart]
    private static func maps(_ material: GLTFMaterial?) -> [GLTFTextureParams?] {
        let pbr = material?.metallicRoughness
        if material?.isUnlit == true { return [pbr?.baseColorTexture] }
        let emission = material?.emissive
        let emissiveMap = emission?.emissiveFactor == .zero ? nil : emission?.emissiveTexture
        return [pbr?.baseColorTexture, pbr?.metallicRoughnessTexture, material?.normalTexture,
                material?.occlusionTexture, emissiveMap]
    }

    public convenience init(_ url: URL, preflightComplete: () -> Void = {}) throws {
        let budget = ModelLoadBudget()
        try GLBRenderCapabilities.check(GLBPreflight.validate(url: url, budget: budget))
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
        var extraUV: [ModelExtraUV] = []
        var indices: [UInt32] = []
        var low = SIMD3<Float>(repeating: .infinity), high = -low
        for part in parts {
            let prim = part.primitive
            let mappings = Self.maps(prim.material).map { $0.map(TextureCoordinates.init) }
            let usedMappings = mappings.compactMap { $0 }
            let primary = usedMappings.first
            let textured = primary != nil
            guard let pa = prim.attribute(forName: "POSITION")?.accessor, pa.sparse == nil,
                  let positions = packedFloat3Array(for: pa), !positions.isEmpty,
                  vertices.count + positions.count <= Int(UInt32.max) else { throw GLBModelError("Invalid vertex positions.") }
            let normal = prim.attribute(forName: "NORMAL")?.accessor
            let normals = normal.flatMap(packedFloat3Array)
            guard normal == nil || (normals?.count == positions.count && normal?.sparse == nil) else {
                throw GLBModelError("Invalid normals.")
            }
            func readUVs(_ set: Int) throws -> [SIMD2<Float>] {
                guard let accessor = prim.attribute(forName: "TEXCOORD_\(set)")?.accessor,
                      accessor.sparse == nil, accessor.count == positions.count,
                      let coords = packedFloat2Array(for: accessor), coords.count == positions.count else {
                    throw GLBModelError("Missing or invalid TEXCOORD_\(set).")
                }
                return coords
            }

            let coords: [SIMD2<Float>]?
            if let primary, usedMappings.contains(where: { $0 != primary }) {
                var sets = [Int: [SIMD2<Float>]]()
                var resolved = [TextureCoordinates: [SIMD2<Float>]]()
                for mapping in usedMappings where resolved[mapping] == nil {
                    let input = try sets[mapping.set] ?? readUVs(mapping.set)
                    sets[mapping.set] = input
                    let uv = mapping.apply(to: input)
                    guard uv.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else {
                        throw GLBModelError("Nonfinite texture coordinate.")
                    }
                    resolved[mapping] = uv
                }
                guard let base = resolved[primary] else { throw GLBModelError("Invalid primary UV mapping.") }
                coords = base
                let mr = mappings[1].flatMap { resolved[$0] } ?? base
                let normal = mappings[2].flatMap { resolved[$0] } ?? base
                let ao = mappings[3].flatMap { resolved[$0] } ?? base
                let emissive = mappings[4].flatMap { resolved[$0] } ?? base
                if extraUV.isEmpty {
                    extraUV = vertices.map { ModelExtraUV(repeating: $0.uv) }
                }
                for i in positions.indices {
                    if i.isMultiple(of: 4096) { try Task.checkCancellation() }
                    extraUV.append(ModelExtraUV(metallicRoughness: mr[i], normal: normal[i], occlusion: ao[i],
                                                emissive: emissive[i]))
                }
            } else {
                // A shared mapping stays in the original vertex layout. Its coordinates
                // are checked below alongside positions and normals in the vertex pass.
                coords = try primary.map { try $0.apply(to: readUVs($0.set)) }
                if !extraUV.isEmpty {
                    if let coords {
                        extraUV.append(contentsOf: coords.lazy.map(ModelExtraUV.init(repeating:)))
                    } else {
                        extraUV.append(contentsOf: repeatElement(ModelExtraUV(repeating: .zero), count: positions.count))
                    }
                }
            }
            var colors: [SIMD4<Float>]?
            if let accessor = prim.attribute(forName: "COLOR_0")?.accessor {
                guard accessor.sparse == nil, accessor.count == positions.count else {
                    throw GLBModelError("Invalid vertex color accessor.")
                }
                if accessor.dimension == .vector3 {
                    colors = packedFloat3Array(for: accessor)?.map { SIMD4($0, 1) }
                } else {
                    colors = packedFloat4Array(for: accessor)
                }
                guard colors?.count == positions.count else { throw GLBModelError("Invalid vertex colors.") }
            }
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
            let factor = textured ? SIMD4<Float>.one : (material?.baseColorFactor ?? .one)
            let constantColor = SIMD4<Float16>(factor)
            guard constantColor.x.isFinite, constantColor.y.isFinite,
                  constantColor.z.isFinite, constantColor.w.isFinite else { throw GLBModelError("Invalid material color.") }
            let surface = SIMD2<Float>(material?.roughnessFactor ?? 1, material?.metallicFactor ?? 1)
            let rotates: Float = rotatingNode != nil && part.nodeName == rotatingNode ? 1 : 0
            for i in positions.indices {
                if i.isMultiple(of: 4096) { try Task.checkCancellation() }
                let p = part.world * SIMD4(positions[i], 1)
                let n = normals.map { (matrix * SIMD4($0[i], 0)).xyz } ?? .zero
                let uv = coords?[i] ?? surface
                var color = constantColor
                if let colors {
                    color = SIMD4<Float16>(colors[i] * factor)
                    guard color.x.isFinite, color.y.isFinite, color.z.isFinite, color.w.isFinite else {
                        throw GLBModelError("Invalid vertex color.")
                    }
                }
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
        let uploaded = extraUV.isEmpty
            ? model_geometry(gpu, vertices, UInt32(vertices.count), indices, UInt32(indices.count))
            : model_geometry_with_uvs(gpu, vertices, UInt32(vertices.count), indices, UInt32(indices.count), extraUV)
        guard uploaded else {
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
            bindings.unlit = m?.isUnlit == true ? 1 : 0
            bindings.emissiveFactor = bindings.unlit == 0 ? (m?.emissive?.emissiveFactor ?? .zero) : .zero
            bindings.emissiveSlot = 0
            bindings.separateOcclusionSlot = 0
            bindings.clampMask = 0
            bindings.nearestMipMask = 0
            bindings.solid = 1
            for (role, info) in Self.maps(m).enumerated() {
                guard let info else { continue }
                let basis = info.texture.basisUSource
                guard let image = basis ?? info.texture.webpSource ?? info.texture.source,
                      let view = image.bufferView, let bytes = view.buffer.data,
                      view.offset >= 0, view.offset <= bytes.count, view.length > 0, view.length <= bytes.count - view.offset
                else { throw GLBModelError("Expected an embedded texture image.") }
                if let sampler = info.texture.sampler {
                    guard [.repeat, .clampToEdge].contains(sampler.wrapS), [.repeat, .clampToEdge].contains(sampler.wrapT),
                          [0, 9729].contains(sampler.magFilter.rawValue), [0, 9985, 9987].contains(sampler.minMipFilter.rawValue)
                    else { throw GLBModelError("Unsupported texture sampler.") }
                    if sampler.wrapS == .clampToEdge { bindings.clampMask |= 1 << (role == 4 ? 8 : role) }
                    if sampler.wrapT == .clampToEdge { bindings.clampMask |= 1 << (role == 4 ? 9 : role + 4) }
                    if sampler.minMipFilter.rawValue == 9985 { bindings.nearestMipMask |= 1 << role }
                }
                let key = ImageKey(id: ObjectIdentifier(image), srgb: role == 0 || role == 4)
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
                } else if role == 4 {
                    bindings.emissiveSlot = slot + 1
                } else if info.texture !== pbr?.metallicRoughnessTexture?.texture ||
                            TextureCoordinates(info) != pbr?.metallicRoughnessTexture.map(TextureCoordinates.init) {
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
