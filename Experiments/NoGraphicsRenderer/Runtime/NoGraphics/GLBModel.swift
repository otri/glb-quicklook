import CModelGPU
import Foundation
import GLTFKit2
import simd

struct GLBModelError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

private func modelNode(_ asset: GLTFAsset) throws -> (GLTFPrimitive, simd_float4x4) {
    guard let scene = asset.defaultScene else { throw GLBModelError("Missing default scene") }
    var nodes = scene.nodes.map { ($0, matrix_identity_float4x4) }
    var result: (GLTFPrimitive, simd_float4x4)?
    while let (node, parent) = nodes.popLast() {
        try Task.checkCancellation()
        let world = parent * node.matrix
        nodes += node.childNodes.map { ($0, world) }
        guard let mesh = node.mesh else { continue }
        guard result == nil, node.skin == nil, mesh.primitives.count == 1, let primitive = mesh.primitives.first,
              primitive.primitiveType == .triangles else { throw GLBModelError("Expected one static indexed triangle primitive") }
        result = (primitive, world)
    }
    guard let result else { throw GLBModelError("Scene contains no mesh") }
    return result
}

private func prepareGeometry(_ primitive: GLTFPrimitive, world: simd_float4x4, gpu: OpaquePointer,
                             report: ((UInt32, UInt32, SIMD3<Float>, SIMD3<Float>) -> Void)?) throws {
    guard let pa = primitive.attribute(forName: "POSITION")?.accessor, let positions = packedFloat3Array(for: pa),
          let na = primitive.attribute(forName: "NORMAL")?.accessor, let normals = packedFloat3Array(for: na),
          let ua = primitive.attribute(forName: "TEXCOORD_0")?.accessor, let uv = packedFloat2Array(for: ua),
          let ia = primitive.indices, let indices = packedUInt32Array(for: ia), indices.count.isMultiple(of: 3),
          positions.count == normals.count, positions.count == uv.count, !positions.isEmpty,
          let vertexCount = UInt32(exactly: positions.count), let indexCount = UInt32(exactly: indices.count),
          indices.allSatisfy({ $0 < vertexCount }) else { throw GLBModelError("Invalid indexed position, normal or UV data") }
    let normalMatrix = world.inverse.transpose
    var vertices = [ModelVertex]()
    vertices.reserveCapacity(positions.count)
    var lo = SIMD3<Float>(repeating: .infinity), hi = -lo
    for i in positions.indices {
        if i.isMultiple(of: 4096) { try Task.checkCancellation() }
        let p = world * SIMD4(positions[i], 1)
        let n = simd_normalize((normalMatrix * SIMD4(normals[i], 0)).xyz)
        guard [p.x,p.y,p.z,n.x,n.y,n.z,uv[i].x,uv[i].y].allSatisfy(\.isFinite)
        else { throw GLBModelError("Nonfinite transformed vertex") }
        lo = simd_min(lo, p.xyz)
        hi = simd_max(hi, p.xyz)
        vertices.append(ModelVertex(position: p, normal: .init(n, 0), uv: uv[i]))
    }
    let frame = framingTransform(center: (hi + lo) * 0.5, extents: hi - lo)
    for i in vertices.indices {
        vertices[i].position = .init(vertices[i].position.xyz * frame.scale + frame.translation, 1)
    }
    report?(vertexCount, indexCount / 3, lo, hi)
    guard model_geometry(gpu, vertices, vertexCount, indices, indexCount) else { throw GLBModelError("Geometry allocation failed") }
}

private extension SIMD4 where Scalar == Float {
    var xyz: SIMD3<Float> { .init(x, y, z) }
}

private struct ImageKey: Hashable {
    let id: ObjectIdentifier
    let srgb: Bool
}

/// A validated original GLB with one static triangle primitive and an opaque three-map material.
public final class GLBModel {
    private let budget: ModelLoadBudget
    private let primitive: GLTFPrimitive
    private let world: simd_float4x4
    private let pbr: GLTFPBRMetallicRoughnessParams
    private let maps: [GLTFTextureParams]

    public convenience init(_ url: URL, preflightComplete: () -> Void = {}) throws {
        let budget = ModelLoadBudget()
        try GLBPreflight.validate(url: url, budget: budget)
        preflightComplete()
        try self.init(validatedURL: url, budget: budget)
    }

    init(validatedURL url: URL, budget: ModelLoadBudget) throws {
        self.budget = budget
        try Task.checkCancellation()
        let asset = try GLTFAsset(url: url)
        let (primitive, world) = try modelNode(asset)
        guard let material = primitive.material, let pbr = material.metallicRoughness,
              let base = pbr.baseColorTexture, let mr = pbr.metallicRoughnessTexture, let normal = material.normalTexture,
              material.alphaMode == .opaque else { throw GLBModelError("Expected an opaque material with all three KTX2 maps") }
        self.primitive = primitive
        self.world = world
        self.pbr = pbr
        self.maps = [base, mr, normal]
    }

    public func uploadGeometry(to gpu: OpaquePointer,
                               report: ((UInt32, UInt32, SIMD3<Float>, SIMD3<Float>) -> Void)? = nil) throws {
        try prepareGeometry(primitive, world: world, gpu: gpu, report: report)
    }

    /// Preserve the caller's camera, lights and diagnostic channel.
    public func textures(for material: ModelMaterial) throws -> GLBMaterialBindings {
        var bindings = material
        var slots = material.slots
        var images = [GLBTextureSource]()
        var cache = [ImageKey: UInt32]()
        for (role, info) in maps.enumerated() {
            try Task.checkCancellation()
            guard info.texCoord == 0, info.transform == nil, let image = info.texture.basisUSource,
                  let view = image.bufferView, let bytes = view.buffer.data,
                  view.offset >= 0, view.offset <= bytes.count, view.length > 0, view.length <= bytes.count - view.offset
            else { throw GLBModelError("Expected an embedded BasisU image on TEXCOORD_0") }
            if let sampler = info.texture.sampler {
                guard sampler.wrapS == .repeat, sampler.wrapT == .repeat,
                      [0, 9729].contains(sampler.magFilter.rawValue), [0, 9987].contains(sampler.minMipFilter.rawValue)
                else { throw GLBModelError("This experiment supports repeat and linear mip sampling") }
            }
            let key = ImageKey(id: ObjectIdentifier(image), srgb: role == 0)
            if let existing = cache[key] { slots[role] = existing; continue }
            let slot = UInt32(cache.count)
            images.append(GLBTextureSource(bytes: bytes, offset: view.offset, length: view.length, srgb: key.srgb))
            slots[role] = slot
            cache[key] = slot
        }
        bindings.baseColor = pbr.baseColorFactor
        bindings.factors = .init(pbr.roughnessFactor, pbr.metallicFactor, maps[2].scale, 0)
        bindings.slots = slots
        return GLBMaterialBindings(bindings: bindings, images: images)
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

    public func withBytes<T>(_ body: (UnsafePointer<UInt8>) throws -> T) rethrows -> T {
        try bytes.withUnsafeBytes { raw in
            try body(raw.bindMemory(to: UInt8.self).baseAddress! + offset)
        }
    }
}

public struct GLBMaterialBindings {
    public let bindings: ModelMaterial
    public let images: [GLBTextureSource]

    public func upload(to gpu: OpaquePointer, mode: ModelBatchMode = ModelOfficialParallelMips,
                       discardOpaqueAlpha: Bool = true, timings: UnsafeMutableBufferPointer<ModelTextureTiming>? = nil) throws {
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
                                     discardAlpha: discardOpaqueAlpha && UInt32(index) == bindings.slots.x))
                return prepare(index + 1)
            }
        }
        guard prepare(0) else { throw GLBModelError("Could not prepare material textures") }
    }
}
