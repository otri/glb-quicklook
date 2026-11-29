import Foundation
import simd

final class TextureProfile: Encodable {
    struct Image: Encodable {
        let slot, width, height, levels, sourceColorModel, supercompression: UInt32
        let format: String
        let sourceBytes, payloadBytes: Int
        let inspectMS, imageDataMS, transcodeMS, layoutMS, allocateMS, copyMS, descriptorMS, destroyMS: Double
    }

    private(set) var images = [Image]()
    private(set) var gpuComputeMS = 0.0, gpuUploadMS = 0.0, gpuDrawMS = 0.0

    func upload(gpu: OpaquePointer, slot: UInt32, source: UnsafePointer<UInt8>, length: Int, srgb: Bool) -> Bool {
        var info = ModelUploadInfo()
        guard model_image_with_info(gpu, slot, source, length, srgb, true, true, true, &info) else { return false }
        images.append(Image(slot: slot, width: info.width, height: info.height, levels: info.levels,
                            sourceColorModel: info.sourceColorModel, supercompression: info.supercompression,
                            format: info.format == ModelETC2RGB ? "ETC2 RGB" : "ASTC 4x4",
                            sourceBytes: length, payloadBytes: info.payloadBytes,
                            inspectMS: info.inspectMS, imageDataMS: info.imageDataMS, transcodeMS: info.transcodeMS,
                            layoutMS: info.layoutMS, allocateMS: info.allocateMS, copyMS: info.copyMS,
                            descriptorMS: info.descriptorMS, destroyMS: info.destroyMS))
        return true
    }

    func collectGPU(_ gpu: OpaquePointer) throws {
        var times = ModelDrawTimes()
        guard model_draw_times(gpu, &times) else { throw FrameError("GPU timestamps unavailable") }
        gpuComputeMS = times.computeMS
        gpuUploadMS = times.uploadMS
        gpuDrawMS = times.drawMS
    }
}

private struct TexturePair: Encodable {
    let id: String
    let round: Int
    let control, instrumented: FrameTime
    let meanRGBError, silhouetteIoU: Double
    let maxRGBError: Int
    let profile: TextureProfile
}

func profileTextures(manifest: URL, root: URL) throws {
    let products = try JSONDecoder().decode([Product].self, from: Data(contentsOf: manifest))
        .filter { $0.cohort == "sample" && $0.lod == 0 && $0.paired }
    guard !products.isEmpty, let gpu = model_create(UInt32(Studio.width), UInt32(Studio.height))
    else { throw FrameError("Missing products or GPU") }
    defer { model_destroy(gpu) }
    var studio = Studio()
    studio.background = [1,0,1,1]
    let direction = simd_normalize(studio.eye)
    let encoder = JSONEncoder()
    let count = Studio.width * Studio.height * 4
    var first = [UInt8](repeating: 0, count: count), second = first
    func run(_ url: URL, _ profile: TextureProfile?, pixels: inout [UInt8]) throws -> FrameTime {
        guard model_clear_scene(gpu) else { throw FrameError("Scene reset failed") }
        let times = try directFrame(url, studio: studio, gpu: gpu, profile: profile)
        guard model_readback(gpu, &pixels) else { throw FrameError("Frame readback failed") }
        return times
    }
    for round in 0...6 {
        let order = round == 0 ? [0] : products.indices.map { ($0 + 7 * round) % products.count }
        for index in order {
            let product = products[index], url = root.appendingPathComponent(product.path)
            studio.eye = direction * product.camera_distance
            let profile = TextureProfile()
            let instrumentFirst = (round + index).isMultiple(of: 2)
            let a = try run(url, instrumentFirst ? profile : nil, pixels: &first)
            let b = try run(url, instrumentFirst ? nil : profile, pixels: &second)
            let iou = try silhouetteIoU(first, second)
            var maxError = 0, sum = 0
            if first != second {
                for i in first.indices where i % 4 != 3 {
                    let delta = abs(Int(first[i]) - Int(second[i]))
                    maxError = max(maxError, delta)
                    sum += delta
                }
            }
            let mae = Double(sum) / Double(Studio.width * Studio.height * 3)
            guard mae < 0.02, iou > 0.9999 else { throw FrameError("Frame mismatch for \(product.id): RGB \(mae), IoU \(iou)") }
            if round > 0 {
                let pair = TexturePair(id: product.id, round: round, control: instrumentFirst ? b : a,
                                       instrumented: instrumentFirst ? a : b, meanRGBError: mae,
                                       silhouetteIoU: iou, maxRGBError: maxError, profile: profile)
                print(String(decoding: try encoder.encode(pair), as: UTF8.self))
                fflush(stdout)
            }
        }
    }
}

private struct WorkerPair: Encodable {
    let id: String
    let round: Int
    let serialMS, parallelMS: Double
}

func profileTextureWorkers(manifest: URL, root: URL) throws {
    let products = try JSONDecoder().decode([Product].self, from: Data(contentsOf: manifest))
        .filter { $0.cohort == "sample" && $0.lod == 0 && $0.paired }
    guard !products.isEmpty else { throw FrameError("No matched products") }
    let encoder = JSONEncoder()
    for round in 0...6 {
        let order = round == 0 ? [0] : products.indices.map { ($0 + 7 * round) % products.count }
        for index in order {
            let p = products[index], url = root.appendingPathComponent(p.path)
            let budget = ModelLoadBudget()
            defer { withExtendedLifetime(budget) {} }
            try GLBPreflight.validate(url: url, budget: budget)
            let scene = try DirectScene(url)
            var buffers = [NSData](), sources = [ProfileTextureSource]()
            _ = try scene.bindings(diagnostic: 0, studio: Studio()) { slot, data, offset, length, _ in
                guard Int(slot) == sources.count else { throw FrameError("Unexpected slot order") }
                let buffer = data as NSData
                buffers.append(buffer)
                sources.append(.init(bytes: buffer.bytes.assumingMemoryBound(to: UInt8.self) + offset, length: length))
            }
            guard sources.count == 3 else { throw FrameError("Expected three distinct source textures") }
            var serial = 0.0, parallel = 0.0
            let ok = withExtendedLifetime(buffers) {
                compare_cpu_images(sources, (index + round).isMultiple(of: 2), &serial, &parallel)
            }
            guard ok else { throw FrameError("Texture worker output differs for \(p.id)") }
            if round > 0 {
                let pair = WorkerPair(id: p.id, round: round, serialMS: serial, parallelMS: parallel)
                print(String(decoding: try encoder.encode(pair), as: UTF8.self))
            }
        }
    }
}
