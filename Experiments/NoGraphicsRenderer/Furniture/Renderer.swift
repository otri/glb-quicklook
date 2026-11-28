import Foundation
import Metal
import simd
import zlib
import ImageIO
import UniformTypeIdentifiers

private struct Failure: LocalizedError {
    let errorDescription: String?
    init(_ reason: String) { errorDescription = reason }
}
private func require(_ condition: Bool, _ message: String) throws {
    if !condition { throw Failure(message) }
}
private struct MeshDraw: Decodable {
    let p, n, u, i, vertices, count, material: Int
    let wide, floatUV: Bool
    let scale, shift, lo, hi: SIMD3<Float>
}
private struct Material: Decodable {
    let base, factors: SIMD4<Float>
    let emissive: SIMD3<Float>
    let alpha: UInt32
    let cutoff: Float
    let maps: [Int]
}
private struct Image: Decodable {
    let w, h, block: Int
    let srgb, nearest: Bool
    let offsets: [Int]
    var format: MTLPixelFormat {
        if block == 8 { return srgb ? .etc2_rgb8_srgb : .etc2_rgb8 }
        return srgb ? .astc_4x4_srgb : .astc_4x4_ldr
    }
}
private struct Model: Decodable {
    let distance: Float
    let images: [Image]
    let materials: [Material]
    let draws: [MeshDraw]
}
private struct Params {
    var clip: simd_float4x4
    var scale, shift, eye, base, factors, emissiveCutoff: SIMD4<Float>
    var flags: SIMD4<UInt32>
}

private final class InputBuffer {
    let device: MTLDevice
    let buffered: Bool
    private var scratch: MTLBuffer?

    init(device: MTLDevice, buffered: Bool) {
        self.device = device
        self.buffered = buffered
    }

    func read(_ fd: Int32, size: Int) throws -> MTLBuffer {
        if buffered {
            if (scratch?.length ?? 0) < size {
                scratch = device.makeBuffer(length: size,options: .storageModeShared)
            }
            guard let scratch else { throw Failure("Could not allocate shared input buffer") }
            var offset = 0
            while offset < size {
                let count = pread(fd,scratch.contents()+offset,size-offset,off_t(offset))
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw Failure("Incomplete prepared file read") }
                offset += count
            }
            return scratch
        }
        guard let ptr = mmap(nil, size, PROT_READ | PROT_WRITE, MAP_PRIVATE, fd, 0), ptr != MAP_FAILED
        else { throw Failure("mmap failed") }
        guard let buffer = device.makeBuffer(bytesNoCopy: ptr, length: size, options: .storageModeShared,
                                             deallocator: { p, n in munmap(p,n) }) else {
            munmap(ptr, size)
            throw Failure("Metal could not wrap file mapping")
        }
        return buffer
    }
}

private struct PreparedModel {
    let buffer: MTLBuffer
    let model: Model
    let payloadEnd: Int

    init(_ path: String, input: InputBuffer) throws {
        let fd = open(path, O_RDONLY)
        guard fd >= 0 else { throw Failure("Could not open prepared file") }
        defer { close(fd) }
        var stat = Darwin.stat()
        guard fstat(fd, &stat) == 0, stat.st_size >= 16, stat.st_size <= input.device.maxBufferLength,
              stat.st_size.isMultiple(of: Int64(getpagesize())) else { throw Failure("Invalid mapped length") }
        let size = Int(stat.st_size)
        buffer = try input.read(fd, size: size)
        let ptr = buffer.contents()
        let header = UnsafeRawBufferPointer(start: ptr, count: 16)
        payloadEnd = Int(header.loadUnaligned(fromByteOffset: 8, as: UInt32.self))
        let length = Int(header.loadUnaligned(fromByteOffset: 12, as: UInt32.self))
        guard header.prefix(8).elementsEqual("ABOMTL01".utf8), payloadEnd >= 16, length <= 16*1024*1024,
              payloadEnd <= size, length <= size-payloadEnd else { throw Failure("Invalid prepared file header") }
        model = try JSONDecoder().decode(Model.self, from: Data(bytesNoCopy: ptr+payloadEnd, count: length, deallocator: .none))
    }

    func checkRange(_ offset: Int, _ count: Int, _ stride: Int) throws {
        try require(offset >= 16 && offset <= payloadEnd && offset.isMultiple(of: 4) && count > 0 &&
                    count <= (payloadEnd-offset)/stride, "Invalid GPU buffer range")
    }
}

private let width = 768, height = 512
private let cameraAxis = simd_normalize(SIMD3<Float>(0.70, 0.48, 1.22))
private func projection(_ distance: Float) -> simd_float4x4 {
    let z = cameraAxis, x = simd_normalize(simd_cross(SIMD3<Float>(0,1,0),z)), y = simd_cross(z,x)
    let camera = simd_float4x4(columns: (.init(x,0),.init(y,0),.init(z,0),.init(z*distance,1)))
    let f = 1/tan(Float(17)*Float.pi/180), depth: Float = 10/(0.01-10)
    return simd_float4x4(columns: ([f*Float(height)/Float(width),0,0,0],[0,f,0,0],[0,0,depth,-1],[0,0,0.01*depth,0])) * camera.inverse
}
private func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
private func milliseconds(_ begin: UInt64, _ end: UInt64) -> Double { Double(end-begin)/1e6 }

private struct TextureKey: Hashable {
    let width, height, levels: Int
    let format: UInt
}

private final class Renderer {
    let device: MTLDevice
    let clear: MTLClearColor
    let queue: MTLCommandQueue
    let color, depth: MTLTexture
    let pipelines: [MTLRenderPipelineState]
    let depths: [MTLDepthStencilState]
    let samplers: [MTLSamplerState]
    private var spare: [TextureKey: [MTLTexture]] = [:]
    private var spareBytes = 0

    init(library: URL, mask: Bool) throws {
        guard let d = MTLCreateSystemDefaultDevice(), let q = d.makeCommandQueue() else { throw Failure("Metal unavailable") }
        device = d
        clear = mask ? .init(red: 1,green: 0,blue: 1,alpha: 1) : .init(red: 0.18,green: 0.18,blue: 0.18,alpha: 1)
        queue = q
        let lib = try d.makeLibrary(URL: library)
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = lib.makeFunction(name: "furnitureVertex")
        desc.fragmentFunction = lib.makeFunction(name: "furnitureFragment")
        let attachment = desc.colorAttachments[0]!
        attachment.pixelFormat = .rgba8Unorm_srgb
        desc.depthAttachmentPixelFormat = .depth32Float
        let opaque = try d.makeRenderPipelineState(descriptor: desc)
        attachment.isBlendingEnabled = true
        attachment.sourceRGBBlendFactor = .sourceAlpha
        attachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
        attachment.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        pipelines = [opaque, try d.makeRenderPipelineState(descriptor: desc)]
        depths = try [true,false].map { write in
            let ds = MTLDepthStencilDescriptor()
            ds.depthCompareFunction = .lessEqual
            ds.isDepthWriteEnabled = write
            guard let state = d.makeDepthStencilState(descriptor: ds) else { throw Failure("Depth state unavailable") }
            return state
        }
        samplers = try [MTLSamplerMipFilter.linear, .nearest].map { mip in
            let s = MTLSamplerDescriptor()
            s.sAddressMode = .repeat
            s.tAddressMode = .repeat
            s.minFilter = .linear
            s.magFilter = .linear
            s.mipFilter = mip
            guard let state = d.makeSamplerState(descriptor: s) else { throw Failure("Sampler unavailable") }
            return state
        }
        let target = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm_srgb, width: width, height: height, mipmapped: false)
        target.storageMode = .shared
        target.usage = .renderTarget
        guard let c = d.makeTexture(descriptor: target) else { throw Failure("Color target unavailable") }
        color = c
        target.pixelFormat = .depth32Float
        target.storageMode = .private
        guard let z = d.makeTexture(descriptor: target) else { throw Failure("Depth target unavailable") }
        depth = z
    }

    private func acquire(_ image: Image) throws -> (TextureKey, MTLTexture) {
        let key = TextureKey(width: image.w, height: image.h, levels: image.offsets.count, format: image.format.rawValue)
        if let existing = spare[key]?.popLast() {
            spareBytes -= existing.allocatedSize
            return (key, existing)
        }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: image.format, width: image.w, height: image.h, mipmapped: false)
        desc.mipmapLevelCount = image.offsets.count
        desc.storageMode = .private
        desc.usage = .shaderRead
        guard let texture = device.makeTexture(descriptor: desc) else { throw Failure("Compressed texture allocation failed") }
        return (key, texture)
    }

    func frame(_ file: PreparedModel, since start: UInt64) throws -> (time: Double, gpu: Double, draws: Int, triangles: Int) {
        let model = file.model
        try require(!model.draws.isEmpty && model.distance.isFinite && model.distance > 0.01 && model.distance < 10, "Invalid scene")
        guard let cmd = queue.makeCommandBuffer(), let blit = cmd.makeBlitCommandEncoder() else { throw Failure("No blit encoder") }
        var textures: [(TextureKey, MTLTexture)] = []
        for image in model.images {
            try require((1...16384).contains(image.w) && (1...16384).contains(image.h) &&
                        [8,16].contains(image.block) && (1...(Int.bitWidth-max(image.w,image.h).leadingZeroBitCount)).contains(image.offsets.count),
                        "Invalid compressed mip chain")
            let item = try acquire(image)
            textures.append(item)
            for (level,offset) in image.offsets.enumerated() {
                let w = max(1,image.w>>level), h = max(1,image.h>>level), pitch = ((w+3)/4)*image.block
                try file.checkRange(offset, (h+3)/4, pitch)
                blit.copy(from: file.buffer, sourceOffset: offset, sourceBytesPerRow: pitch, sourceBytesPerImage: 0,
                          sourceSize: .init(width: w,height: h,depth: 1), to: item.1, destinationSlice: 0,
                          destinationLevel: level, destinationOrigin: .init(x: 0,y: 0,z: 0))
            }
        }
        blit.endEncoding()
        let pass = MTLRenderPassDescriptor()
        let target = pass.colorAttachments[0]!
        target.texture = color
        target.loadAction = .clear
        target.storeAction = .store
        target.clearColor = clear
        pass.depthAttachment.texture = depth
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.clearDepth = 1
        pass.depthAttachment.storeAction = .dontCare
        guard let encoder = cmd.makeRenderCommandEncoder(descriptor: pass) else { throw Failure("No render encoder") }
        var lo = SIMD3<Float>(repeating: .infinity), hi = -lo
        for d in model.draws {
            try require(model.materials.indices.contains(d.material), "Invalid material index")
            lo = simd_min(lo,d.lo)
            hi = simd_max(hi,d.hi)
        }
        let size = simd_reduce_max(hi-lo), center = (hi+lo)*0.5
        try require(size.isFinite && size > 0, "Empty or nonfinite bounds")
        let clip = projection(model.distance)
        // Draw opaque and masked primitives first, then transparent primitives farthest first.
        let ordered = model.draws.sorted { a,b in
            let alpha = model.materials[a.material].alpha == 2, beta = model.materials[b.material].alpha == 2
            if alpha != beta { return !alpha }
            return alpha && simd_dot(a.lo+a.hi,cameraAxis) < simd_dot(b.lo+b.hi,cameraAxis)
        }
        var triangles = 0
        for draw in ordered {
            let m = model.materials[draw.material]
            try require(m.maps.count == 5 && m.alpha <= 2 && draw.count.isMultiple(of: 3), "Invalid material or triangle count")
            try file.checkRange(draw.p, draw.vertices, 8)
            try file.checkRange(draw.n, draw.vertices, 4)
            try file.checkRange(draw.u, draw.vertices, draw.floatUV ? 8 : 4)
            try file.checkRange(draw.i, draw.count, draw.wide ? 4 : 2)
            var mask: UInt32 = 0
            for (slot, tex) in m.maps.enumerated() {
                if tex == -1 { continue }
                try require(textures.indices.contains(tex), "Invalid material texture")
                encoder.setFragmentTexture(textures[tex].1, index: slot)
                encoder.setFragmentSamplerState(samplers[model.images[tex].nearest ? 1 : 0], index: slot)
                mask |= 1 << slot
            }
            var params = Params(clip: clip, scale: .init(draw.scale/size,0), shift: .init((draw.shift-center)/size,0),
                eye: .init(cameraAxis*model.distance,1), base: m.base, factors: m.factors, emissiveCutoff: .init(m.emissive,m.cutoff),
                flags: [mask,m.alpha,draw.floatUV ? 1 : 0,0])
            let blend = m.alpha == 2 ? 1 : 0
            encoder.setRenderPipelineState(pipelines[blend])
            encoder.setDepthStencilState(depths[blend])
            encoder.setCullMode(.back)
            encoder.setFrontFacing(draw.scale.x*draw.scale.y*draw.scale.z < 0 ? .clockwise : .counterClockwise)
            encoder.setVertexBytes(&params,length: MemoryLayout<Params>.stride,index: 0)
            encoder.setFragmentBytes(&params,length: MemoryLayout<Params>.stride,index: 0)
            for (k,offset) in [draw.p, draw.n, draw.u].enumerated() { encoder.setVertexBuffer(file.buffer,offset: offset,index: k+1) }
            encoder.drawIndexedPrimitives(type: .triangle,indexCount: draw.count,indexType: draw.wide ? .uint32 : .uint16,
                                          indexBuffer: file.buffer,indexBufferOffset: draw.i)
            triangles += draw.count/3
        }
        encoder.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()
        let end = now()
        guard cmd.status == .completed else { throw cmd.error ?? Failure("GPU submission failed") }
        // Recycle only after the draw completes. Every mip is overwritten on the next use.
        for (key, texture) in textures where spareBytes+texture.allocatedSize <= 96*1024*1024 {
            spare[key, default: []].append(texture)
            spareBytes += texture.allocatedSize
        }
        return (milliseconds(start,end), (cmd.gpuEndTime-cmd.gpuStartTime)*1000, ordered.count, triangles)
    }
}

private struct Result: Encodable {
    var id: String
    var ms: Double?, gpuMS: Double?, draws: Int?, triangles: Int?, foreground: Int?, edge: Int?, rgbaCRC32: UInt32?, error: String?
}

private func readFrame(_ texture: MTLTexture, output: URL?, mask: Bool) throws -> (pixels: Int, edge: Int, checksum: UInt32) {
    var pixels = [UInt32](repeating: 0,count: width*height)
    pixels.withUnsafeMutableBytes { texture.getBytes($0.baseAddress!,bytesPerRow: width*4,from: MTLRegionMake2D(0,0,width,height),mipmapLevel: 0) }
    let bg = mask ? (255,0,255) : (118,118,118)
    var count = 0, edge = 0
    for (i,p) in pixels.enumerated() {
        let r = Int(p & 255), g = Int((p>>8)&255), b = Int((p>>16)&255)
        if max(abs(r-bg.0),abs(g-bg.1),abs(b-bg.2)) > 4 {
            count += 1
            if i < width || i >= width*(height-1) || i%width == 0 || i%width == width-1 { edge += 1 }
        }
    }
    if let output {
        let data = pixels.withUnsafeBytes { Data($0) }
        guard let provider = CGDataProvider(data: data as CFData), let space = CGColorSpace(name: CGColorSpace.sRGB),
              let image = CGImage(width: width,height: height,bitsPerComponent: 8,bitsPerPixel: 32,bytesPerRow: width*4,
                                  space: space,bitmapInfo: .init(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                  provider: provider,decode: nil,shouldInterpolate: false,intent: .defaultIntent),
              let dest = CGImageDestinationCreateWithURL(output as CFURL,(mask ? UTType.png : UTType.jpeg).identifier as CFString,1,nil)
        else { throw Failure("Could not create frame image") }
        CGImageDestinationAddImage(dest,image,[kCGImageDestinationLossyCompressionQuality: 0.90] as CFDictionary)
        try require(CGImageDestinationFinalize(dest), "Could not save frame")
    }
    let checksum = pixels.withUnsafeBytes { bytes in
        crc32(0,bytes.bindMemory(to: UInt8.self).baseAddress,UInt32(bytes.count))
    }
    return (count,edge,UInt32(checksum))
}

// A lane owns its shared buffer until the previous GPU submission has finished.
private final class ModelRequest {
    let path: String
    let start = now()
    private let ready = DispatchSemaphore(value: 0)
    private var result: Swift.Result<PreparedModel, Error>?

    init(_ path: String, input: InputBuffer, queue: DispatchQueue?) {
        self.path = path
        if let queue {
            queue.async { self.load(input) }
        } else {
            load(input)
        }
    }

    private func load(_ input: InputBuffer) {
        autoreleasepool { result = Swift.Result { try PreparedModel(path, input: input) } }
        ready.signal()
    }

    func get() throws -> PreparedModel {
        ready.wait()
        return try result!.get()
    }
}

@main private struct Main {
    static func main() throws {
        var args = CommandLine.arguments
        let mask = args.last == "--mask-background"
        if mask { args.removeLast() }
        try require((3...4).contains(args.count) && ["mapped","buffered","pipeline"].contains(args[2]), "Usage: furniture-render library.metallib mapped|buffered|pipeline [frame-directory] [--mask-background] < prepared-files.txt")
        let renderer = try Renderer(library: URL(fileURLWithPath: args[1]), mask: mask)
        let folder = args.count == 4 ? URL(fileURLWithPath: args[3],isDirectory: true) : nil
        if let folder { try FileManager.default.createDirectory(at: folder,withIntermediateDirectories: true) }
        let encoder = JSONEncoder()
        let pipelined = args[2] == "pipeline"
        let queue = pipelined ? DispatchQueue(label: "furniture.read", qos: .userInitiated) : nil
        let lanes = (0..<(pipelined ? 2 : 1)).map { _ in InputBuffer(device: renderer.device, buffered: args[2] != "mapped") }
        guard let first = readLine() else { return }
        // Execute one unmeasured complete draw so all modes start with a warm renderer.
        try autoreleasepool { _ = try renderer.frame(PreparedModel(first,input: lanes[0]), since: now()) }
        var lane = 0
        var request: ModelRequest? = ModelRequest(first,input: lanes[lane],queue: queue)
        var failed = false
        while let current = request {
            let next = pipelined ? readLine() : nil
            lane = (lane+1) % lanes.count
            request = pipelined ? next.map { ModelRequest($0,input: lanes[lane],queue: queue) } : nil
            try autoreleasepool {
                let id = URL(fileURLWithPath: current.path).deletingPathExtension().lastPathComponent
                var row = Result(id: id)
                do {
                    let result = try renderer.frame(current.get(), since: current.start)
                    row.ms = result.time
                    row.gpuMS = result.gpu
                    row.draws = result.draws
                    row.triangles = result.triangles
                    let coverage = try readFrame(renderer.color, output: folder?.appendingPathComponent(id+(mask ? ".png" : ".jpg")), mask: mask)
                    row.foreground = coverage.pixels
                    row.edge = coverage.edge
                    row.rgbaCRC32 = coverage.checksum
                    try require(coverage.pixels > 0, "Empty frame")
                } catch {
                    row.error = error.localizedDescription
                    failed = true
                }
                print(String(decoding: try encoder.encode(row),as: UTF8.self))
                fflush(stdout)
            }
            if !pipelined { request = readLine().map { ModelRequest($0,input: lanes[lane],queue: nil) } }
        }
        if failed { exit(1) }
    }
}
