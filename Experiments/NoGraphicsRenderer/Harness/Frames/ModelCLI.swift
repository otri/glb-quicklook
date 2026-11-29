import Foundation
import MappedGeometry
import GLBModelRuntime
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

func save(_ rgba: [UInt8], to url: URL) throws {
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

extension SIMD4 where Scalar == Float {
    var xyz: SIMD3<Float> { .init(x, y, z) }
}

private func renderModel(_ url: URL, mode: String, diagnostic: UInt32, studio: Studio) throws -> [UInt8] {
    var clock = FrameClock()
    let scene = try GLBModel(url) { clock.mark("preflight") }
    defer { withExtendedLifetime(scene) {} }
    clock.mark("parse")
    guard let gpu = model_create(UInt32(Studio.width), UInt32(Studio.height)) else { throw FrameError("Metal pipeline setup failed") }
    defer { model_destroy(gpu) }
    clock.mark("pipeline")
    try scene.uploadGeometry(to: gpu) { vertices, triangles, lo, hi in
        print("vertices=\(vertices) triangles=\(triangles) world_min=\(lo) world_max=\(hi)")
    }
    clock.mark("geometry")
    var mipChecks: [() -> Bool] = []
    let textures = try scene.textures(for: studio.material(diagnostic: diagnostic))
    try textures.bindDrawRanges(to: gpu)
    var bindings = textures.bindings
    for (index, image) in textures.images.enumerated() {
        let slot = UInt32(index)
        var upload = ModelUploadInfo()
        let ok = image.withBytes {
            model_image_with_info(gpu, slot, $0, image.length, image.srgb, mode != "rgba8", mode.hasSuffix("hybrid"), mode.hasPrefix("etc-"), &upload)
        }
        guard ok else { throw FrameError("Texture transcode or staging failed for slot \(slot)") }
        report_upload(slot, image.srgb, &upload)
        mipChecks.append { [upload] in image.withBytes { verify_mips(gpu, slot, $0, image.length, upload) } }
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
            var args = CommandLine.arguments
            if args.dropFirst().first == "verify-models" {
                try verifyModels(snapshot: args.count == 3 ? URL(fileURLWithPath: args[2]) : nil)
                return
            }
            if args.dropFirst().first == "profile-effects" {
                guard args.count == 5, let w = Int(args[3]), let h = Int(args[4]) else {
                    throw FrameError("Usage: glb-model-frame profile-effects model.glb width height")
                }
                try profileEffects(URL(fileURLWithPath: args[2]), width: w, height: h)
                return
            }
            if let path = args.dropFirst().first, URL(fileURLWithPath: path).pathExtension.lowercased() == "glb" {
                args.insert("direct", at: 1)
            }
            if let mode = args.dropFirst().first, ["compare-split", "compare-indices", "compare-selector-table", "compare-entropy", "compare-mip-scheduling"].contains(mode) {
                guard args.count == 4 else { throw FrameError("Usage: glb-model-frame \(mode) manifest.json dataset-directory") }
                let run: (URL, URL) throws -> Void = switch mode {
                case "compare-split": compareSplit
                case "compare-indices": compareIndices
                case "compare-entropy": compareEntropy
                case "compare-mip-scheduling": compareMipScheduling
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
            let usage = FrameError("Usage: glb-model-frame [direct|astc|hybrid|etc-astc|etc-hybrid|rgba8|mapped|realitykit] model.glb frame.png [lit|base|packed|normal] [--distance metres] [--mask-background]")
            guard args.count >= 4, ["direct", "astc", "hybrid", "etc-astc", "etc-hybrid", "rgba8", "mapped", "realitykit"].contains(args[1]) else { throw usage }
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
            case "direct":
                guard let gpu = model_create(UInt32(Studio.width), UInt32(Studio.height)) else { throw FrameError("Metal unavailable") }
                defer { model_destroy(gpu) }
                _ = try directFrame(url, studio: studio, gpu: gpu, diagnostic: UInt32(diagnostic ?? 0))
                var rgba = [UInt8](repeating: 0, count: Studio.width * Studio.height * 4)
                guard model_readback(gpu, &rgba) else { throw FrameError("Frame readback failed") }
                pixels = rgba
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
