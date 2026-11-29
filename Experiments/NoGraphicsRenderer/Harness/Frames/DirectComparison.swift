import Foundation
import GLBModelRuntime
import MappedGeometry
import RealityKit

struct Product: Decodable {
    let id, path, cohort: String
    let lod: Int
    let paired: Bool
    let camera_distance: Float
}

struct FrameTime: Encodable {
    let loadMS, submitAndWaitMS, totalMS: Double

    let geometryReadyMS, materialAndTexturesMS: Double?

    init(start: UInt64, geometry: UInt64? = nil, loaded: UInt64, complete: UInt64) {
        geometryReadyMS = geometry.map { Double($0 - start) / 1e6 }
        materialAndTexturesMS = geometry.map { Double(loaded - $0) / 1e6 }
        loadMS = Double(loaded - start) / 1e6
        submitAndWaitMS = Double(complete - loaded) / 1e6
        totalMS = Double(complete - start) / 1e6
    }
}

private struct Pair: Encodable {
    let id: String
    let round: Int
    let noGraphics, realityKit: FrameTime
    let silhouetteIoU: Double
}

private func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

func directFrame(_ url: URL, studio: Studio, gpu: OpaquePointer, diagnostic: UInt32 = 0) throws -> FrameTime {
    let start = now()
    let scene = try GLBModel(url)
    defer { withExtendedLifetime(scene) {} }
    var geometry = start
    var material = try scene.prepare(on: gpu, material: studio.material(diagnostic: diagnostic)) { geometry = now() }
    let loaded = now()
    guard model_draw(gpu, &material, studio.background) else { throw FrameError("Draw failed") }
    return FrameTime(start: start, geometry: geometry, loaded: loaded, complete: now())
}

func serialTextureFrame(_ url: URL, studio: Studio, gpu: OpaquePointer, profile: TextureProfile? = nil) throws -> FrameTime {
    let start = now()
    let scene = try GLBModel(url)
    defer { withExtendedLifetime(scene) {} }
    try scene.uploadGeometry(to: gpu)
    let geometry = now()
    let textures = try scene.textures(for: studio.material(diagnostic: 0))
    try textures.bindDrawRanges(to: gpu)
    var bindings = textures.bindings
    for (index, image) in textures.images.enumerated() {
        let slot = UInt32(index)
        let ok = image.withBytes { source in
            if let profile {
                return profile.upload(gpu: gpu, slot: slot, source: source, length: image.length, srgb: image.srgb)
            }
            return model_image(gpu, slot, source, image.length, image.srgb, true, true, true)
        }
        guard ok else { throw FrameError("Failed to upload texture for slot \(slot)") }
    }
    let loaded = now()
    let ok = profile == nil ? model_draw(gpu, &bindings, studio.background)
                            : model_draw_with_timestamps(gpu, &bindings, studio.background)
    let complete = now()
    guard ok else { throw FrameError("Draw failed") }
    if let profile { try profile.collectGPU(gpu) }
    return FrameTime(start: start, geometry: geometry, loaded: loaded, complete: complete)
}

@MainActor
private func viewerFrame(_ url: URL, scene: RealityStudio) async throws -> FrameTime {
    let start = now()
    let model = try await loadViewerEntity(from: url)
    let loaded = now()
    try await scene.draw(model)
    return FrameTime(start: start, loaded: loaded, complete: now())
}

// Compare geometry after both clocks have stopped. Each renderer color-manages its clear color.
func silhouetteIoU(_ a: [UInt8], _ b: [UInt8]) throws -> Double {
    func foreground(_ image: [UInt8], _ i: Int) -> Bool {
        (0..<3).contains { abs(Int(image[i + $0]) - Int(image[$0])) > 4 }
    }
    guard a.count == b.count, a.count >= 4, [a,b].allSatisfy({ $0[0] > 200 && $0[1] < 90 && $0[2] > 200 })
    else { throw FrameError("Invalid validation frame") }
    var intersection = 0, union = 0
    for i in stride(from: 0, to: a.count, by: 4) {
        let first = foreground(a,i), second = foreground(b,i)
        if first || second { union += 1 }
        if first && second { intersection += 1 }
    }
    guard union > 0 else { throw FrameError("Empty validation frame") }
    return Double(intersection) / Double(union)
}

@MainActor
func compareDirect(manifest: URL, root: URL) async throws {
    let products = try JSONDecoder().decode([Product].self, from: Data(contentsOf: manifest))
        .filter { $0.cohort == "sample" && $0.lod == 0 && $0.paired }
    guard !products.isEmpty else { throw FrameError("No matched full-detail products") }
    var studio = Studio()
    studio.background = [1,0,1,1]
    let direction = simd_normalize(studio.eye)
    let viewer = try RealityStudio(studio: studio)
    guard let gpu = model_create(UInt32(Studio.width), UInt32(Studio.height)) else { throw FrameError("Metal unavailable") }
    defer { model_destroy(gpu) }
    let encoder = JSONEncoder()
    for round in 0...6 {
        // One unmeasured pair primes both renderers. Rotate products and balance backend order.
        let order = round == 0 ? [0] : products.indices.map { ($0 + round * 7) % products.count }
        for index in order {
            let product = products[index]
            let url = root.appendingPathComponent(product.path)
            studio.eye = direction * product.camera_distance
            viewer.reset(eye: studio.eye)
            guard model_clear_scene(gpu) else { throw FrameError("Could not reset scene") }
            let ng: FrameTime, rk: FrameTime
            if (index + round).isMultiple(of: 2) {
                ng = try directFrame(url, studio: studio, gpu: gpu)
                rk = try await viewerFrame(url, scene: viewer)
            } else {
                rk = try await viewerFrame(url, scene: viewer)
                ng = try directFrame(url, studio: studio, gpu: gpu)
            }
            var pixels = [UInt8](repeating: 0, count: Studio.width * Studio.height * 4)
            guard model_readback(gpu, &pixels) else { throw FrameError("Frame readback failed") }
            let iou = try silhouetteIoU(pixels, viewer.pixels())
            guard iou >= 0.95 else { throw FrameError("Silhouettes differ for \(product.id): \(iou)") }
            if round > 0 {
                let row = Pair(id: product.id, round: round, noGraphics: ng, realityKit: rk, silhouetteIoU: iou)
                print(String(decoding: try encoder.encode(row), as: UTF8.self))
                fflush(stdout)
            }
        }
    }
}

private struct MappedPair: Encodable {
    let id: String
    let round: Int
    let imported, mapped: FrameTime
    let silhouetteIoU, meanAbsoluteRGBError: Double
}

func compareMapped(manifest: URL, root: URL) throws {
    let products = try JSONDecoder().decode([Product].self, from: Data(contentsOf: manifest))
        .filter { $0.cohort == "sample" && $0.lod == 0 && $0.paired }
    guard !products.isEmpty, let gpu = model_create(UInt32(Studio.width), UInt32(Studio.height))
    else { throw FrameError("Missing products or GPU") }
    defer { model_destroy(gpu) }
    var studio = Studio()
    studio.background = [1,0,1,1]
    let direction = simd_normalize(studio.eye)
    func run(_ url: URL, mapped: Bool) throws -> (FrameTime, [UInt8]) {
        guard model_clear_scene(gpu) else { throw FrameError("Scene reset failed") }
        let t: FrameTime
        if mapped {
            let start = now()
            var mat = studio.material(diagnostic: 0)
            var geometry = start
            let scene = try MappedGLB(url, gpu: gpu, material: &mat) { geometry = now() }
            defer { withExtendedLifetime(scene) {} }
            let loaded = now()
            guard model_draw(gpu, &mat, studio.background) else { throw FrameError("Mapped draw failed") }
            t = FrameTime(start: start, geometry: geometry, loaded: loaded, complete: now())
        } else {
            t = try serialTextureFrame(url, studio: studio, gpu: gpu)
        }
        var pixels = [UInt8](repeating: 0, count: Studio.width * Studio.height * 4)
        guard model_readback(gpu, &pixels) else { throw FrameError("Readback failed") }
        return (t, pixels)
    }
    for round in 0...6 {
        let order = round == 0 ? [0] : products.indices.map { ($0 + round * 7) % products.count }
        for index in order {
            let product = products[index]
            let url = root.appendingPathComponent("engine/\(product.id)/\(product.id).glb")
            studio.eye = direction * product.camera_distance
            let mappedFirst = (round + index).isMultiple(of: 2)
            let first = try run(url, mapped: mappedFirst), second = try run(url, mapped: !mappedFirst)
            let iou = try silhouetteIoU(first.1, second.1)
            var difference = 0
            for i in first.1.indices where i % 4 != 3 { difference += abs(Int(first.1[i]) - Int(second.1[i])) }
            let mae = Double(difference) / Double(Studio.width * Studio.height * 3)
            guard iou >= 0.995, mae < 0.5 else { throw FrameError("Mapped frame mismatch for \(product.id): \(iou), \(mae)") }
            if round > 0 {
                let pair = MappedPair(id: product.id, round: round, imported: mappedFirst ? second.0 : first.0,
                                      mapped: mappedFirst ? first.0 : second.0, silhouetteIoU: iou, meanAbsoluteRGBError: mae)
                print(String(decoding: try JSONEncoder().encode(pair), as: UTF8.self))
                fflush(stdout)
            }
        }
    }
}
