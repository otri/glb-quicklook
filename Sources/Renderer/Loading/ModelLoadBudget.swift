import Foundation
import ImageIO
import Metal

/// Peak working-set estimates. Metal reports a recommended working set rather
/// than free VRAM. Reserve headroom for the renderer and other applications.
struct ModelLoadCapacity {
    let ram: Double
    let gpu: Double
    let unified: Bool

    static func current() -> Self {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: stats) / MemoryLayout<integer_t>.size)
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        let result = withUnsafeMutablePointer(to: &stats) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        let available = result == KERN_SUCCESS
            ? (Double(stats.free_count) + Double(stats.inactive_count)) * Double(vm_kernel_page_size)
            : Double(ProcessInfo.processInfo.physicalMemory) / 8
        let device = MTLCreateSystemDefaultDevice()
        let graphics = Double(device?.recommendedMaxWorkingSetSize ?? 0) - Double(device?.currentAllocatedSize ?? 0)
        return Self(ram: available * 0.75, gpu: max(0, graphics) * 0.75, unified: device?.hasUnifiedMemory == true)
    }
}

/// Reservations span validation, native parsing and conversion, including
/// concurrent drops in different windows of this process.
final class ModelLoadBudget {
    private static let lock = NSLock()
    private static var reservedRAM = 0.0, reservedGPU = 0.0
    private var ram = 0.0, gpu = 0.0
    private let capacity: () -> ModelLoadCapacity

    init(capacity: @escaping () -> ModelLoadCapacity = ModelLoadCapacity.current) {
        self.capacity = capacity
    }

    func reserve(ram cpuBytes: Double, gpu gpuBytes: Double = 0) throws {
        let limit = capacity()
        let bytes = cpuBytes + (limit.unified ? gpuBytes : 0)
        try Self.lock.withLock {
            guard Self.reservedRAM + bytes <= limit.ram else { throw ViewerModelError.insufficientMemory }
            guard Self.reservedGPU + gpuBytes <= limit.gpu else { throw ViewerModelError.insufficientGraphicsMemory }
            Self.reservedRAM += bytes
            Self.reservedGPU += gpuBytes
            ram += bytes
            gpu += gpuBytes
        }
    }

    deinit {
        Self.lock.withLock {
            Self.reservedRAM -= ram
            Self.reservedGPU -= gpu
        }
    }

    // Keep URI bytes inspected during preflight through upload, including files
    // opened while the caller holds security-scoped access to the model.
    private var imageResources = [String: Data]()

    private var imageIndices = [Int: String]()
    private var unavailableImages = [Int: Error]()

    func registerImage(_ uri: String, at index: Int, relativeTo model: URL) throws -> Double {
        do {
            return try loadImage(uri, at: index, relativeTo: model)
        } catch let error as ViewerModelError {
            switch error {
            case .insufficientMemory, .insufficientGraphicsMemory: throw error
            case .invalidModel: unavailableImages[index] = error
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            unavailableImages[index] = error
        }
        // Optional sources and images outside the selected scene can be
        // unavailable. Report their error only when a material requests them.
        return 0
    }

    private func loadImage(_ uri: String, at index: Int, relativeTo model: URL) throws -> Double {
        try Task.checkCancellation()
        let key: String
        let file: URL?
        if uri.prefix(5).lowercased() == "data:" {
            key = uri
            file = nil
        } else {
            guard !uri.isEmpty, let reference = URL(string: uri), reference.scheme == nil, reference.host == nil,
                  !uri.hasPrefix("/"), let resource = URL(string: uri, relativeTo: model)?.absoluteURL,
                  resource.isFileURL else { throw ViewerModelError.invalidModel("Expected a relative image file URI.") }
            let resolved = resource.standardizedFileURL
            key = resolved.absoluteString
            file = resolved
        }
        imageIndices[index] = key
        if let existing = imageResources[key] { return Self.texturePixels(existing) }
        let data: Data
        if let file {
            let properties = try file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard properties.isRegularFile == true, let size = properties.fileSize, size > 0 else {
                throw ViewerModelError.invalidModel("Invalid external image file.")
            }
            try reserve(ram: Double(size))
            data = try Data(contentsOf: file, options: .mappedIfSafe)
        } else {
            guard let comma = uri.firstIndex(of: ",") else { throw ViewerModelError.invalidModel("Invalid image URI.") }
            let payload = uri[uri.index(after: comma)...]
            let base64 = uri[..<comma].lowercased().hasSuffix(";base64")
            let length = Double(payload.utf8.count)
            if base64 && !payload.utf8.contains(37) {
                try reserve(ram: length * 1.75) // String copy plus decoded bytes
                guard let decoded = Data(base64Encoded: String(payload)) else {
                    throw ViewerModelError.invalidModel("Invalid base64 image data.")
                }
                data = decoded
            } else {
                try reserve(ram: base64 ? length * 1.75 : length)
                let bytes = try Self.uriBytes(payload)
                if base64 {
                    guard let decoded = Data(base64Encoded: bytes) else {
                        throw ViewerModelError.invalidModel("Invalid base64 image data.")
                    }
                    data = decoded
                } else { data = bytes }
            }
        }
        try Task.checkCancellation()
        guard !data.isEmpty else { throw ViewerModelError.invalidModel("Empty image resource.") }
        imageResources[key] = data
        return Self.texturePixels(data)
    }

    // Decode escapes directly to octets. Image data can contain arbitrary
    // non-UTF-8 bytes, and a literal plus is a plus in an RFC 2397 payload.
    private static func uriBytes(_ payload: Substring) throws -> Data {
        func digit(_ byte: UInt8) -> UInt8? {
            switch byte {
            case 48...57: return byte - 48
            case 65...70: return byte - 65 + 10
            case 97...102: return byte - 97 + 10
            default: return nil
            }
        }
        var output = Data(capacity: payload.utf8.count)
        var input = payload.utf8.makeIterator()
        while let byte = input.next() {
            if output.count.isMultiple(of: 65536) { try Task.checkCancellation() }
            if byte == 37 {
                guard let first = input.next(), let second = input.next(),
                      let high = digit(first), let low = digit(second) else {
                    throw ViewerModelError.invalidModel("Invalid image URI.")
                }
                output.append(high << 4 | low)
            } else { output.append(byte) }
        }
        return output
    }

    func imageResource(at index: Int) throws -> Data? {
        if let error = unavailableImages[index] { throw error }
        return imageIndices[index].flatMap { imageResources[$0] }
    }

    static func texturePixels(_ data: Data) -> Double {
        let magic: [UInt8] = [0xAB, 0x4B, 0x54, 0x58, 0x20, 0x32, 0x30, 0xBB, 0x0D, 0x0A, 0x1A, 0x0A]
        if data.count >= 48, data.starts(with: magic) {
            return data.withUnsafeBytes { raw in
                func dimension(_ offset: Int) -> Double {
                    Double(max(1, UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self))))
                }
                return dimension(20) * dimension(24) * dimension(28) * dimension(32) * dimension(36)
            }
        }
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? NSNumber,
              let height = props[kCGImagePropertyPixelHeight] as? NSNumber else { return 0 }
        return width.doubleValue * height.doubleValue
    }
}
