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
