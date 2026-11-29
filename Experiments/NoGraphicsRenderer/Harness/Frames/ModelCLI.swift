import Foundation
import MappedGeometry
import GLTFKit2
import ImageIO
import RealityKit
import UniformTypeIdentifiers

struct FrameError: LocalizedError {
    var errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

struct FrameClock {
    let start = DispatchTime.now().uptimeNanoseconds
    private var last: UInt64
    init() { last = start }
    mutating func mark(_ name: String) {
        let now = DispatchTime.now().uptimeNanoseconds
        print(String(format: "%@_ms=%.3f", name, Double(now - last) / 1e6))
        last = now
    }
    func finish() {
        let end = DispatchTime.now().uptimeNanoseconds
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        print(String(format: "first_frame_ms=%.3f peak_rss_mib=%.2f", Double(end - start) / 1e6, Double(usage.ru_maxrss) / 1048576))
    }
}

struct Studio {
    static let width = 768, height = 512
    var eye = SIMD3<Float>(0.70, 0.48, 1.22) * 1.12
    var background = SIMD4<Float>(0.18, 0.18, 0.18, 1)
    static let key = SIMD4<Float>(simd_normalize(SIMD3(-0.5, 0.85, 1)), 3)
    static let fill = SIMD4<Float>(simd_normalize(SIMD3(0.8, 0.5, -0.4)), 1.0)
    static let fov: Float = 34
    func material(diagnostic: UInt32) -> ModelMaterial {
        var result = ModelMaterial()
        result.clipFromWorld = clipFromWorld
        result.eye = .init(eye, 1)
        result.keyLight = Self.key
        result.fillLight = Self.fill
        result.slots.w = diagnostic
        return result
    }
    var clipFromWorld: simd_float4x4 {
        let z = simd_normalize(eye), x = simd_normalize(simd_cross([0,1,0], z)), y = simd_cross(z, x)
        let worldFromCamera = simd_float4x4(columns: (.init(x, 0), .init(y, 0), .init(z, 0), .init(eye, 1)))
        let focal = 1 / tan(Self.fov * .pi / 360), near: Float = 0.01, far: Float = 10
        let depth = far / (near - far)
        // The Metal backend uses a negative-height viewport to match Vulkan clip Y.
        return simd_float4x4(columns: ([focal * Float(Self.height) / Float(Self.width),0,0,0], [0,-focal,0,0],
                                      [0,0,depth,-1], [0,0,depth*near,0])) * worldFromCamera.inverse
    }
}

private func save(_ rgba: [UInt8], to url: URL) throws {
    guard let provider = CGDataProvider(data: Data(rgba) as CFData),
          let image = CGImage(width: Studio.width, height: Studio.height, bitsPerComponent: 8,
                              bitsPerPixel: 32, bytesPerRow: Studio.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                              bitmapInfo: .init(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: provider,
                              decode: nil, shouldInterpolate: false, intent: .defaultIntent),
          let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
    else { throw FrameError("Could not create PNG") }
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else { throw FrameError("Could not write PNG") }
}

private func modelNode(_ asset: GLTFAsset) throws -> (GLTFPrimitive, simd_float4x4) {
    guard let scene = asset.defaultScene else { throw FrameError("Missing default scene") }
    var nodes = scene.nodes.map { ($0, matrix_identity_float4x4) }
    var result: (GLTFPrimitive, simd_float4x4)?
    while let (node, parent) = nodes.popLast() {
        try Task.checkCancellation()
        let world = parent * node.matrix
        nodes += node.childNodes.map { ($0, world) }
        guard let mesh = node.mesh else { continue }
        guard result == nil, node.skin == nil, mesh.primitives.count == 1, let primitive = mesh.primitives.first,
              primitive.primitiveType == .triangles else { throw FrameError("Expected one static indexed triangle primitive") }
        result = (primitive, world)
    }
    guard let result else { throw FrameError("Scene contains no mesh") }
    return result
}

func uploadGeometry(_ primitive: GLTFPrimitive, world: simd_float4x4, gpu: OpaquePointer, report: Bool = false) throws {
    guard let pa = primitive.attribute(forName: "POSITION")?.accessor, let positions = packedFloat3Array(for: pa),
          let na = primitive.attribute(forName: "NORMAL")?.accessor, let normals = packedFloat3Array(for: na),
          let ua = primitive.attribute(forName: "TEXCOORD_0")?.accessor, let uv = packedFloat2Array(for: ua),
          let ia = primitive.indices, let indices = packedUInt32Array(for: ia), indices.count.isMultiple(of: 3),
          positions.count == normals.count, positions.count == uv.count, !positions.isEmpty,
          let vertexCount = UInt32(exactly: positions.count), let indexCount = UInt32(exactly: indices.count),
          indices.allSatisfy({ $0 < vertexCount }) else { throw FrameError("Invalid indexed position, normal or UV data") }
    let normalMatrix = world.inverse.transpose
    var vertices = [ModelVertex]()
    vertices.reserveCapacity(positions.count)
    var lo = SIMD3<Float>(repeating: .infinity), hi = -lo
    for i in positions.indices {
        if i.isMultiple(of: 4096) { try Task.checkCancellation() }
        let p = world * SIMD4(positions[i], 1)
        let n = simd_normalize((normalMatrix * SIMD4(normals[i], 0)).xyz)
        guard [p.x,p.y,p.z,n.x,n.y,n.z,uv[i].x,uv[i].y].allSatisfy(\.isFinite)
        else { throw FrameError("Nonfinite transformed vertex") }
        lo = simd_min(lo, p.xyz)
        hi = simd_max(hi, p.xyz)
        vertices.append(ModelVertex(position: p, normal: .init(n, 0), uv: uv[i]))
    }
    let frame = framingTransform(center: (hi + lo) * 0.5, extents: hi - lo)
    for i in vertices.indices {
        vertices[i].position = .init(vertices[i].position.xyz * frame.scale + frame.translation, 1)
    }
    if report {
        print("vertices=\(vertexCount) triangles=\(indexCount / 3) world_min=\(lo) world_max=\(hi)")
    }
    guard model_geometry(gpu, vertices, vertexCount, indices, indexCount) else { throw FrameError("Geometry allocation failed") }
}

extension SIMD4 where Scalar == Float {
    var xyz: SIMD3<Float> { .init(x, y, z) }
}

private struct ImageKey: Hashable {
    let id: ObjectIdentifier
    let srgb: Bool
}

struct DirectScene {
    let primitive: GLTFPrimitive
    let world: simd_float4x4
    let pbr: GLTFPBRMetallicRoughnessParams
    let maps: [GLTFTextureParams]

    init(_ url: URL) throws {
        let asset = try GLTFAsset(url: url)
        let (primitive, world) = try modelNode(asset)
        guard let material = primitive.material, let pbr = material.metallicRoughness,
              let base = pbr.baseColorTexture, let mr = pbr.metallicRoughnessTexture, let normal = material.normalTexture,
              material.alphaMode == .opaque else { throw FrameError("Expected an opaque material with all three KTX2 maps") }
        self.primitive = primitive
        self.world = world
        self.pbr = pbr
        self.maps = [base, mr, normal]
    }

    func bindings(diagnostic: UInt32, studio: Studio,
                  upload: (UInt32, Data, Int, Int, Bool) throws -> Void) throws -> ModelMaterial {
        var slots = SIMD4<UInt32>(0, 0, 0, diagnostic)
        var cache = [ImageKey: UInt32]()
        for (role, info) in maps.enumerated() {
            try Task.checkCancellation()
            guard info.texCoord == 0, info.transform == nil, let image = info.texture.basisUSource,
                  let view = image.bufferView, let bytes = view.buffer.data,
                  view.offset >= 0, view.offset <= bytes.count, view.length > 0, view.length <= bytes.count - view.offset
            else { throw FrameError("Expected an embedded BasisU image on TEXCOORD_0") }
            if let sampler = info.texture.sampler {
                guard sampler.wrapS == .repeat, sampler.wrapT == .repeat,
                      [0, 9729].contains(sampler.magFilter.rawValue), [0, 9987].contains(sampler.minMipFilter.rawValue)
                else { throw FrameError("This experiment supports repeat and linear mip sampling") }
            }
            let key = ImageKey(id: ObjectIdentifier(image), srgb: role == 0)
            if let existing = cache[key] { slots[role] = existing; continue }
            let slot = UInt32(cache.count)
            try upload(slot, bytes, view.offset, view.length, key.srgb)
            slots[role] = slot
            cache[key] = slot
        }
        return ModelMaterial(clipFromWorld: studio.clipFromWorld, eye: .init(studio.eye, 1),
                             keyLight: Studio.key, fillLight: Studio.fill, baseColor: pbr.baseColorFactor,
                             factors: .init(pbr.roughnessFactor, pbr.metallicFactor, maps[2].scale, 0), slots: slots)
    }
}

private func renderModel(_ url: URL, mode: String, diagnostic: UInt32, studio: Studio) throws -> [UInt8] {
    let budget = ModelLoadBudget()
    defer { withExtendedLifetime(budget) {} }
    var clock = FrameClock()
    try GLBPreflight.validate(url: url, budget: budget)
    clock.mark("preflight")
    try Task.checkCancellation()
    let scene = try DirectScene(url)
    clock.mark("parse")
    guard let gpu = model_create(UInt32(Studio.width), UInt32(Studio.height)) else { throw FrameError("Metal pipeline setup failed") }
    defer { model_destroy(gpu) }
    clock.mark("pipeline")
    try uploadGeometry(scene.primitive, world: scene.world, gpu: gpu, report: true)
    clock.mark("geometry")
    var mipChecks: [() -> Bool] = []
    var bindings = try scene.bindings(diagnostic: diagnostic, studio: studio) { slot, bytes, offset, length, srgb in
        var upload = ModelUploadInfo()
        let ok = bytes.withUnsafeBytes { raw in
            model_image_with_info(gpu, slot, raw.bindMemory(to: UInt8.self).baseAddress! + offset, length, srgb, mode != "rgba8", mode.hasSuffix("hybrid"), mode.hasPrefix("etc-"), &upload)
        }
        guard ok else { throw FrameError("Texture transcode or staging failed for slot \(slot)") }
        report_upload(slot, srgb, &upload)
        mipChecks.append { [upload] in
            bytes.withUnsafeBytes { raw in
                verify_mips(gpu, slot, raw.bindMemory(to: UInt8.self).baseAddress! + offset, length, upload)
            }
        }
    }
    clock.mark("textures")
    try Task.checkCancellation()
    guard model_draw_with_timestamps(gpu, &bindings, studio.background) else { throw FrameError("Draw failed") }
    clock.finish()
    clock.mark("upload_draw_wait")
    var times = ModelDrawTimes()
    if model_draw_times(gpu, &times) {
        print(String(format: "gpu_compute_ms=%.3f gpu_upload_ms=%.3f gpu_draw_ms=%.3f", times.computeMS, times.uploadMS, times.drawMS))
    }
    guard mipChecks.allSatisfy({ $0() }) else { throw FrameError("GPU mip verification failed") }
    var rgba = [UInt8](repeating: 0, count: Studio.width * Studio.height * 4)
    guard model_readback(gpu, &rgba) else { throw FrameError("GPU mip or frame readback failed") }
    return rgba
}

private func renderMapped(_ url: URL, studio: Studio, diagnostic: UInt32) throws -> [UInt8] {
    guard let gpu = model_create(UInt32(Studio.width), UInt32(Studio.height)) else { throw FrameError("Metal unavailable") }
    defer { model_destroy(gpu) }
    var material = studio.material(diagnostic: diagnostic)
    let scene = try MappedGLB(url, gpu: gpu, material: &material)
    defer { withExtendedLifetime(scene) {} }
    guard model_draw(gpu, &material, studio.background) else { throw FrameError("Mapped draw failed") }
    var pixels = [UInt8](repeating: 0, count: Studio.width * Studio.height * 4)
    guard model_readback(gpu, &pixels) else { throw FrameError("Mapped frame readback failed") }
    return pixels
}

@main
struct ModelCLI {
    @MainActor static func main() async {
        do {
            let args = CommandLine.arguments
            if let mode = args.dropFirst().first, ["compare-split", "compare-indices", "compare-selector-table", "compare-entropy"].contains(mode) {
                guard args.count == 4 else { throw FrameError("Usage: glb-model-frame \(mode) manifest.json dataset-directory") }
                let run: (URL, URL) throws -> Void = switch mode {
                case "compare-split": compareSplit
                case "compare-indices": compareIndices
                case "compare-entropy": compareEntropy
                default: compareSelectorTable
                }
                try run(URL(fileURLWithPath: args[2]), URL(fileURLWithPath: args[3]))
                return
            }
            if let mode = args.dropFirst().first, ["profile-textures", "profile-texture-workers"].contains(mode) {
                guard args.count == 4 else { throw FrameError("Usage: glb-model-frame \(mode) manifest.json dataset-directory") }
                let run = mode == "profile-textures" ? profileTextures : profileTextureWorkers
                try run(URL(fileURLWithPath: args[2]), URL(fileURLWithPath: args[3]))
                return
            }
            if args.dropFirst().first == "compare-mapped" {
                guard args.count == 4 else { throw FrameError("Usage: glb-model-frame compare-mapped manifest.json dataset-directory") }
                try compareMapped(manifest: URL(fileURLWithPath: args[2]), root: URL(fileURLWithPath: args[3]))
                return
            }
            if args.dropFirst().first == "compare-direct" {
                guard args.count == 4 else { throw FrameError("Usage: glb-model-frame compare-direct manifest.json dataset-directory") }
                try await compareDirect(manifest: URL(fileURLWithPath: args[2]), root: URL(fileURLWithPath: args[3]))
                return
            }
            let modes = ["lit", "base", "packed", "normal"]
            let usage = FrameError("Usage: glb-model-frame astc|hybrid|etc-astc|etc-hybrid|rgba8|mapped|realitykit model.glb frame.png [lit|base|packed|normal] [--distance metres] [--mask-background]")
            guard args.count >= 4, ["astc", "hybrid", "etc-astc", "etc-hybrid", "rgba8", "mapped", "realitykit"].contains(args[1]) else { throw usage }
            var options = args.dropFirst(4)
            let diagnostic = options.first.flatMap { modes.firstIndex(of: $0) }
            if diagnostic != nil { options.removeFirst() }
            guard args[1] != "realitykit" || (diagnostic ?? 0) == 0 else { throw usage }
            var studio = Studio()
            while let flag = options.popFirst() {
                switch flag {
                case "--distance":
                    guard let raw = options.popFirst(), let distance = Float(raw),
                          distance.isFinite, distance > 0.01, distance < 10 else { throw usage }
                    studio.eye = simd_normalize(studio.eye) * distance
                case "--mask-background":
                    studio.background = [1, 0, 1, 1]
                default: throw usage
                }
            }
            let url = URL(fileURLWithPath: args[2])
            let pixels: [UInt8]
            switch args[1] {
            case "realitykit": pixels = try await renderReality(url, studio: studio)
            case "mapped": pixels = try renderMapped(url, studio: studio, diagnostic: UInt32(diagnostic ?? 0))
            default: pixels = try renderModel(url, mode: args[1], diagnostic: UInt32(diagnostic ?? 0), studio: studio)
            }
            try save(pixels, to: URL(fileURLWithPath: args[3]))
        } catch {
            FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }
}
