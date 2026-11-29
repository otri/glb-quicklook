import Foundation
import RealityKit

private struct Product: Decodable {
    let id, path, cohort: String
    let lod: Int
    let paired: Bool
    let camera_distance: Float
}

private struct FrameTime: Encodable {
    let loadMS, submitAndWaitMS, totalMS: Double

    init(start: UInt64, loaded: UInt64, complete: UInt64) {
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

private func directFrame(_ url: URL, studio: Studio, gpu: OpaquePointer) throws -> FrameTime {
    let start = now()
    let budget = ModelLoadBudget()
    defer { withExtendedLifetime(budget) {} }
    try GLBPreflight.validate(url: url, budget: budget)
    let scene = try DirectScene(url)
    try uploadGeometry(scene.primitive, world: scene.world, gpu: gpu)
    var bindings = try scene.bindings(diagnostic: 0, studio: studio) { slot, bytes, offset, length, srgb in
        let ok = bytes.withUnsafeBytes { raw in
            model_image(gpu, slot, raw.bindMemory(to: UInt8.self).baseAddress! + offset, length, srgb,
                        true, true, true) // ETC2 for eligible maps, Metal UASTC to ASTC for normals.
        }
        guard ok else { throw FrameError("Failed to upload texture for slot \(slot)") }
    }
    let loaded = now()
    guard model_draw(gpu, &bindings, studio.background) else { throw FrameError("Draw failed") }
    return FrameTime(start: start, loaded: loaded, complete: now())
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
private func silhouetteIoU(_ a: [UInt8], _ b: [UInt8]) throws -> Double {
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
