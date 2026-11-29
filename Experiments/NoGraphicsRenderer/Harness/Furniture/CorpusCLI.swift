import Foundation
import Metal
import PreparedMetal
import zlib
import ImageIO
import UniformTypeIdentifiers

private struct HarnessError: LocalizedError {
    let errorDescription: String?
    init(_ reason: String) { errorDescription = reason }
}
private func require(_ condition: Bool, _ message: String) throws {
    if !condition { throw HarnessError(message) }
}

private func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
private func milliseconds(_ begin: UInt64, _ end: UInt64) -> Double { Double(end-begin)/1e6 }

private struct Result: Encodable {
    var id: String
    var ms: Double?, gpuMS: Double?, draws: Int?, triangles: Int?, foreground: Int?, edge: Int?, rgbaCRC32: UInt32?, error: String?
}

private func readFrame(_ texture: MTLTexture, output: URL?, mask: Bool) throws -> (pixels: Int, edge: Int, checksum: UInt32) {
    let width = texture.width, height = texture.height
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
        else { throw HarnessError("Could not create frame image") }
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
        let clear = mask ? MTLClearColor(red: 1,green: 0,blue: 1,alpha: 1) : MTLClearColor(red: 0.18,green: 0.18,blue: 0.18,alpha: 1)
        let renderer = try PreparedModelRenderer(library: URL(fileURLWithPath: args[1]), width: 768, height: 512, clearColor: clear)
        let folder = args.count == 4 ? URL(fileURLWithPath: args[3],isDirectory: true) : nil
        if let folder { try FileManager.default.createDirectory(at: folder,withIntermediateDirectories: true) }
        let encoder = JSONEncoder()
        let pipelined = args[2] == "pipeline"
        let queue = pipelined ? DispatchQueue(label: "furniture.read", qos: .userInitiated) : nil
        let lanes = (0..<(pipelined ? 2 : 1)).map { _ in InputBuffer(device: renderer.device, buffered: args[2] != "mapped") }
        guard let first = readLine() else { return }
        // Execute one unmeasured complete draw so all modes start with a warm renderer.
        try autoreleasepool { _ = try renderer.draw(PreparedModel(first,input: lanes[0])) }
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
                    let result = try renderer.draw(current.get())
                    row.ms = milliseconds(current.start, now())
                    row.gpuMS = result.gpuSeconds * 1000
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
