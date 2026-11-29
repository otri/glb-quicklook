import CModelGPU
import Foundation
import GLBModelRuntime
import simd

// Interleave the modes on the same mesh, camera and warmed pipelines.
// drawMS brackets the graphics passes on the GPU and excludes load/upload.
@MainActor func profileEffects(_ url: URL, width: Int, height: Int) throws {
    guard (1...8192).contains(width), (1...8192).contains(height),
          let gpu = model_create(UInt32(width), UInt32(height)) else { throw FrameError("Invalid render target") }
    defer { model_destroy(gpu) }
    let model = try GLBModel(url)
    var extents = SIMD3<Float>.zero
    try model.uploadGeometry(to: gpu) { _, _, low, high in
        extents = (high - low) / simd_reduce_max(high - low)
    }
    let textures = try model.textures(for: Studio().material(diagnostic: 0))
    try textures.upload(to: gpu)
    var mat = textures.bindings
    let camera = ModelTransformController()
    let viewport = CGSize(width: width, height: height)
    camera.fit(extents: extents, in: viewport)
    mat.eye = .init(camera.position, 1)
    mat.factors.w = -extents.y / 2 - 0.001
    mat.clipFromWorld = camera.clipFromWorld(in: viewport)
    let modes: [UInt32] = [0, UInt32(ModelSSAO), UInt32(ModelSoftShadows), UInt32(ModelSSAO | ModelSoftShadows),
                           UInt32(ModelSSAO | ModelSoftShadows | ModelFXAA)]
    var samples = [[Double]](repeating: [], count: modes.count)
    var frames = [[UInt8]](repeating: [], count: modes.count)
    for round in 0..<55 {
        for offset in modes.indices {
            let i = (round + offset) % modes.count
            mat.effects = modes[i]
            var t = ModelDrawTimes()
            guard model_draw_with_timestamps(gpu, &mat, [0.694, 0.694, 0.694, 1]),
                  model_draw_times(gpu, &t) else { throw FrameError("Missing GPU frame timing") }
            if round >= 5 { samples[i].append(t.drawMS) }
            if round == 54 {
                frames[i] = .init(repeating: 0, count: width * height * 4)
                guard model_readback(gpu, &frames[i]) else { throw FrameError("Frame readback failed") }
            }
        }
    }
    for (i, mode) in modes.enumerated() {
        let times = samples[i].sorted()
        let baseline = i == 4 ? 3 : 0
        let changed = stride(from: 0, to: frames[i].count, by: 4).reduce(0) { count, p in
            count + (frames[i][p..<p+3].elementsEqual(frames[baseline][p..<p+3]) ? 0 : 1)
        }
        print(String(format: "effects=%u pixels=%dx%d n=%d gpu_p50_ms=%.3f gpu_p95_ms=%.3f changed_pixels=%d",
                     mode, width, height, times.count, times[times.count / 2], times[47], changed))
    }
}

// Read one original GLB path per line. Reuse the device while releasing every scene.
@MainActor func verifyModels(snapshot: URL?) throws {
    guard let gpu = model_create(UInt32(Studio.width), UInt32(Studio.height)) else {
        throw FrameError("Metal unavailable")
    }
    defer { model_destroy(gpu) }
    var failures = 0
    while let path = readLine() {
        let row: [String: Any] = autoreleasepool {
            do {
                guard model_clear_scene(gpu) else { throw FrameError("Could not reset renderer") }
                let start = DispatchTime.now().uptimeNanoseconds
                let scene = try GLBModel(URL(fileURLWithPath: path))
                var extent = SIMD3<Float>.zero
                try scene.uploadGeometry(to: gpu) { _, _, low, high in
                    extent = (high-low) / max(1e-12, simd_reduce_max(high-low))
                }
                var studio = Studio()
                let viewport = CGSize(width: Studio.width, height: Studio.height)
                let camera = ModelTransformController()
                camera.fit(extents: extent, in: viewport)
                studio.eye = camera.position
                // Shadows only attenuate this magenta clear. They cannot count as model pixels.
                studio.background = [1,0,1,1]
                let textures = try scene.textures(for: studio.material(diagnostic: 0))
                try textures.upload(to: gpu)
                var m = textures.bindings
                m.clipFromWorld = camera.clipFromWorld(in: viewport)
                m.effects = UInt32(ModelSSAO | ModelSoftShadows | ModelFXAA)
                m.factors.w = -extent.y / 2 - 0.001
                guard model_draw(gpu, &m, studio.background) else { throw FrameError("Metal draw failed") }
                let ms = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
                var pixels = [UInt8](repeating: 0, count: Studio.width * Studio.height * 4)
                guard model_readback(gpu, &pixels) else { throw FrameError("Frame readback failed") }

                let foreground = stride(from: 0, to: pixels.count, by: 4).reduce(into: 0) { count, p in
                    if pixels[p+1] > 8 || pixels[p] < 180 || pixels[p+2] < 180 { count += 1 }
                }
                guard foreground > 0 else { throw FrameError("No visible model pixels") }
                if let snapshot {
                    guard model_draw(gpu, &m, [0.694,0.694,0.694,1]), model_readback(gpu, &pixels) else {
                        throw FrameError("Snapshot failed")
                    }
                    try save(pixels, to: snapshot)
                }
                return ["path": path, "modelPixels": foreground, "firstFrameMS": ms]
            } catch { return ["path": path, "error": error.localizedDescription] }
        }
        if row["error"] != nil { failures += 1 }
        print(String(decoding: try JSONSerialization.data(withJSONObject: row), as: UTF8.self))
        fflush(stdout)
    }
    if failures > 0 { throw FrameError("Failed to render \(failures) GLB files.") }
}
