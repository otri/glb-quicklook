import Foundation
import simd

private enum Route: String {
    case serial, workers, splitCPU, splitMetal, opaqueWorkers, opaqueMetal, stillIndicesMetal, entropyPerTexture, entropyWithinModel
    var mode: ModelBatchMode {
        switch self {
        case .entropyPerTexture: ModelEntropyPerTexture
        case .entropyWithinModel: ModelEntropyWithinModel
        case .stillIndicesMetal: ModelBatchStillIndicesMetal
        case .splitCPU: ModelBatchSplitCPU
        case .splitMetal, .opaqueMetal: ModelBatchSplitMetal
        default: ModelBatchLibKTX
        }
    }
    var ignoreAlpha: Bool { self == .opaqueWorkers || self == .opaqueMetal || self == .stillIndicesMetal || self == .entropyPerTexture || self == .entropyWithinModel }
}

private struct MapSource {
    let bytes: Data
    let offset, length: Int
    let srgb: Bool
}

private struct SliceTime: Encodable {
    let format: String
    let tablesMS, indicesMS, largestMipMS, stageMS, transcodeMS, copyMS: Double
    init(_ t: ModelTextureTiming) {
        format = t.upload.format == ModelETC2RGB ? "ETC2 RGB" : "ASTC 4x4"
        tablesMS = t.tablesMS
        indicesMS = t.indicesMS
        largestMipMS = t.largestMipMS
        transcodeMS = t.upload.transcodeMS
        copyMS = t.upload.copyMS
        stageMS = t.upload.stageMS
    }
}

private struct Observation: Encodable {
    let frame: FrameTime
    let maps: [SliceTime]
    var gpuPackMS: Double? = nil
}
private struct ProductRun: Encodable {
    let id: String
    let round: Int
    let routes: [String: Observation]
    let maxSameFormatMAE, opaqueForegroundMAE, minSilhouetteIoU: Double
    let opaqueMaxChannelError: Int
    let diagnosticPackMS: Double
}

private func batchFrame(_ url: URL, _ gpu: OpaquePointer, _ studio: Studio, _ route: Route,
                        verify: Bool, timePack: Bool = false) throws -> Observation {
    func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
    let start = now(), budget = ModelLoadBudget()
    defer { withExtendedLifetime(budget) {} }
    try GLBPreflight.validate(url: url, budget: budget)
    let scene = try DirectScene(url)
    try uploadGeometry(scene.primitive, world: scene.world, gpu: gpu)
    let geometry = now()
    var maps = [MapSource]()
    var mat = try scene.bindings(diagnostic: 0, studio: studio) { slot, bytes, offset, length, srgb in
        guard Int(slot) == maps.count else { throw FrameError("Unexpected texture slot") }
        maps.append(MapSource(bytes: bytes, offset: offset, length: length, srgb: srgb))
    }
    var sources = [ModelTextureSource]()
    var times = [ModelTextureTiming](repeating: .init(), count: maps.count)
    // Keep the original GLB bytes borrowed through the synchronous worker join.
    func prepare(_ i: Int) -> Bool {
        if i == maps.count { return model_image_batch(gpu, sources, UInt32(i), route.mode, &times) }
        return maps[i].bytes.withUnsafeBytes { raw in
            let p = raw.bindMemory(to: UInt8.self).baseAddress! + maps[i].offset
            sources.append(.init(bytes: p, length: maps[i].length, srgb: maps[i].srgb,
                                 discardAlpha: route.ignoreAlpha && i == 0))
            return prepare(i + 1)
        }
    }
    guard prepare(0) else { throw FrameError("Failed preparing \(url.lastPathComponent) via \(route.rawValue)") }
    let loaded = now()
    var packMS = 0.0
    let drawn = timePack ? model_draw_measuring_etc_pack(gpu, &mat, studio.background, &packMS)
                         : model_draw(gpu, &mat, studio.background)
    guard drawn else { throw FrameError("Batch draw failed") }
    let frame = FrameTime(start: start, geometry: geometry, loaded: loaded, complete: now())
    if verify {
        for (i, map) in maps.enumerated() {
            let ok = map.bytes.withUnsafeBytes { raw in
                verify_mips(gpu, UInt32(i), raw.bindMemory(to: UInt8.self).baseAddress! + map.offset,
                            map.length, times[i].upload)
            }
            guard ok else { throw FrameError("Mip mismatch: \(url.lastPathComponent), \(route.rawValue), slot \(i)") }
        }
    }
    return Observation(frame: frame, maps: times.map(SliceTime.init), gpuPackMS: timePack ? packMS : nil)
}

func compareSplit(manifest: URL, root: URL) throws {
    let products = try JSONDecoder().decode([Product].self, from: Data(contentsOf: manifest))
        .filter { $0.cohort == "sample" && $0.lod == 0 && $0.paired }
    guard model_batch_available(ModelBatchSplitMetal) else { throw FrameError("Configure ETC1S_BASIS_SOURCE to enable the split transcoder") }
    guard !products.isEmpty, let gpu = model_create(UInt32(Studio.width), UInt32(Studio.height))
    else { throw FrameError("Missing products or GPU") }
    defer { model_destroy(gpu) }
    let encoder = JSONEncoder()
    var studio = Studio()
    studio.background = [1,0,1,1]
    let direction = simd_normalize(studio.eye)
    let routes: [Route] = [.serial, .workers, .splitCPU, .splitMetal, .opaqueWorkers, .opaqueMetal]
    for round in 0...routes.count {
        let order = round == 0 ? [0] : products.indices.map { ($0 + 7 * round) % products.count }
        for index in order {
            let product = products[index], url = root.appendingPathComponent(product.path)
            studio.eye = direction * product.camera_distance
            var results = [String: Observation](), pixels = [Route: [UInt8]]()
            for j in routes.indices {
                let route = routes[(j + index + round) % routes.count]
                guard model_clear_scene(gpu) else { throw FrameError("Scene reset failed") }
                if route == .serial {
                    results[route.rawValue] = Observation(frame: try directFrame(url, studio: studio, gpu: gpu), maps: [])
                } else {
                    results[route.rawValue] = try batchFrame(url, gpu, studio, route, verify: round == 1)
                }
                var frame = [UInt8](repeating: 0, count: Studio.width * Studio.height * 4)
                guard model_readback(gpu, &frame) else { throw FrameError("Frame readback failed") }
                pixels[route] = frame
            }
            let reference = pixels[.serial]!
            var minIoU = 1.0, sameError = 0.0, opaqueError = 0.0, opaqueMax = 0
            for route in routes where route != .serial {
                let actual = pixels[route]!
                minIoU = min(minIoU, try silhouetteIoU(reference, actual))
                var sum = 0, foreground = 0, samples = 0
                for i in stride(from: 0, to: reference.count, by: 4) {
                    let fg = (0..<3).contains { abs(Int(reference[i+$0]) - Int(reference[$0])) > 4 }
                    for c in 0..<3 {
                        let delta = abs(Int(reference[i+c]) - Int(actual[i+c]))
                        sum += delta
                        if fg {
                            samples += 1
                            foreground += delta
                            if route.ignoreAlpha { opaqueMax = max(opaqueMax, delta) }
                        }
                    }
                }
                if route.ignoreAlpha { opaqueError = max(opaqueError, Double(foreground) / Double(max(samples,1))) }
                else { sameError = max(sameError, Double(sum) / Double(Studio.width * Studio.height * 3)) }
            }
            guard minIoU > 0.995, sameError < 0.02 else { throw FrameError("Frame mismatch for \(product.id): \(minIoU), \(sameError)") }
            if round > 0 {
                guard model_clear_scene(gpu) else { throw FrameError("Diagnostic reset failed") }
                let diagnostic = try batchFrame(url, gpu, studio, .splitMetal, verify: false, timePack: true)
                guard let gpuMS = diagnostic.gpuPackMS else { throw FrameError("Missing GPU pack interval") }
                let row = ProductRun(id: product.id, round: round, routes: results, maxSameFormatMAE: sameError,
                                     opaqueForegroundMAE: opaqueError, minSilhouetteIoU: minIoU, opaqueMaxChannelError: opaqueMax, diagnosticPackMS: gpuMS)
                print(String(decoding: try encoder.encode(row), as: UTF8.self))
                fflush(stdout)
            }
        }
    }
}

private struct IndexPair: Encodable {
    let id: String
    let round: Int
    let first: String
    let maxFrameChannelError: Int
    let reference, specialized: Observation
}

func compareIndices(manifest: URL, root: URL) throws {
    try compareIndexRoutes(manifest: manifest, root: root, reference: .opaqueMetal, rounds: 8)
}

func compareSelectorTable(manifest: URL, root: URL) throws {
    try compareIndexRoutes(manifest: manifest, root: root, reference: .opaqueWorkers, rounds: 2)
}

private func compareIndexRoutes(manifest: URL, root: URL, reference: Route, rounds: Int) throws {
    let products = try JSONDecoder().decode([Product].self, from: Data(contentsOf: manifest))
        .filter { $0.cohort == "sample" && $0.lod == 0 && $0.paired }
    guard !products.isEmpty, model_batch_available(ModelBatchStillIndicesMetal),
          let gpu = model_create(UInt32(Studio.width), UInt32(Studio.height))
    else { throw FrameError("Missing products, split decoder or GPU") }
    defer { model_destroy(gpu) }
    var studio = Studio()
    let direction = simd_normalize(studio.eye)
    let encoder = JSONEncoder()
    var frameErrors = [Int](repeating: 0, count: products.count)
    for round in 0...rounds {
        for i in products.indices {
            let index = (i + 7 * round) % products.count
            let product = products[index], url = root.appendingPathComponent(product.path)
            studio.eye = direction * product.camera_distance
            let first: Route = (index + round).isMultiple(of: 2) ? reference : .stillIndicesMetal
            let second: Route = first == reference ? .stillIndicesMetal : reference
            func run(_ route: Route) throws -> Observation {
                guard model_clear_scene(gpu) else { throw FrameError("Scene reset failed") }
                return try batchFrame(url, gpu, studio, route, verify: round == 0)
            }
            let a = try run(first)
            if round == 0 {
                func readFrame() throws -> [UInt8] {
                    var pixels = [UInt8](repeating: 0, count: Studio.width * Studio.height * 4)
                    guard model_readback(gpu, &pixels) else { throw FrameError("Frame readback failed") }
                    return pixels
                }
                let reference = try readFrame()
                _ = try run(second)
                let actual = try readFrame()
                let maxError = zip(reference, actual).reduce(0) { max($0, abs(Int($1.0) - Int($1.1))) }
                guard maxError <= 1 else { throw FrameError("Frame mismatch for \(product.id), max channel error \(maxError)") }
                frameErrors[index] = maxError
                continue
            }
            let b = try run(second)
            let row = IndexPair(id: product.id, round: round, first: first.rawValue, maxFrameChannelError: frameErrors[index],
                                reference: first == reference ? a : b,
                                specialized: first == .stillIndicesMetal ? a : b)
            print(String(decoding: try encoder.encode(row), as: UTF8.self))
        }
        fflush(stdout)
    }
}

private struct EntropyRun: Encodable {
    let id: String
    let round: Int
    let order: [String]
    let routes: [String: Observation]
    let maxFrameChannelError: Int
}

func compareEntropy(manifest: URL, root: URL) throws {
    let products = try JSONDecoder().decode([Product].self, from: Data(contentsOf: manifest))
        .filter { $0.cohort == "sample" && $0.lod == 0 && $0.paired }
    guard !products.isEmpty, model_batch_available(ModelEntropyWithinModel),
          let gpu = model_create(UInt32(Studio.width), UInt32(Studio.height))
    else { throw FrameError("Missing products, split decoder or GPU") }
    defer { model_destroy(gpu) }
    let routes: [Route] = [.opaqueWorkers, .entropyPerTexture, .entropyWithinModel]
    var studio = Studio()
    let direction = simd_normalize(studio.eye)
    let encoder = JSONEncoder()
    var errors = [Int](repeating: 0, count: products.count)
    for round in 0...3 {
        for i in products.indices {
            let index = (i + 7 * round) % products.count
            let product = products[index]
            studio.eye = direction * product.camera_distance
            let order = round == 0 ? routes : routes.indices.map { routes[($0 + index + round) % routes.count] }
            var results = [String: Observation](), reference = [UInt8]()
            for route in order {
                guard model_clear_scene(gpu) else { throw FrameError("Scene reset failed") }
                results[route.rawValue] = try batchFrame(root.appendingPathComponent(product.path), gpu, studio, route,
                                                         verify: round == 0)
                if round == 0 {
                    var pixels = [UInt8](repeating: 0, count: Studio.width * Studio.height * 4)
                    guard model_readback(gpu, &pixels) else { throw FrameError("Frame readback failed") }
                    if route == .opaqueWorkers { reference = pixels }
                    else {
                        let delta = zip(reference, pixels).reduce(0) { max($0, abs(Int($1.0) - Int($1.1))) }
                        guard delta <= 1 else { throw FrameError("Frame mismatch for \(product.id): \(delta)") }
                        errors[index] = max(delta, errors[index])
                    }
                }
            }
            if round > 0 {
                let row = EntropyRun(id: product.id, round: round, order: order.map(\.rawValue),
                                     routes: results, maxFrameChannelError: errors[index])
                print(String(decoding: try encoder.encode(row), as: UTF8.self))
                fflush(stdout)
            }
        }
    }
}
