// Vendored from GLTFKit2 e69e354c4f31ea07b7816b8cbe2ddb28e897d073. See README.md and LICENSE.
import Foundation
import GLTFKit2
import simd

#if !os(tvOS) && compiler(>=5.6)
func packedStride(for accessor: GLTFAccessor) -> Int {
    var size = 0
    switch accessor.componentType {
    case .byte: fallthrough
    case .unsignedByte:
        size = 1
    case .short: fallthrough
    case .unsignedShort:
        size = 2
    case .unsignedInt: fallthrough
    case .float:
        size = 4
    default:
        break
    }
    switch accessor.dimension {
    case .scalar:
        break
    case .vector2:
        size *= 2
    case .vector3:
        size *= 3
    case .vector4, .matrix2:
        size *= 4
    case .matrix3:
        size *= 9
    case .matrix4:
        size *= 16
    default:
        break
    }
    return size
}

// Check the actual native buffer too, including buffers produced by decoders.
func accessorIsInBounds(_ accessor: GLTFAccessor) -> Bool {
    guard let view = accessor.bufferView, let data = view.buffer.data,
          accessor.count > 0, accessor.offset >= 0, view.offset >= 0,
          view.length >= 0, view.offset <= data.count,
          view.length <= data.count - view.offset else { return false }
    let size = packedStride(for: accessor)
    let stride = view.stride == 0 ? size : view.stride
    guard size > 0, stride >= size, accessor.offset <= view.length,
          size <= view.length - accessor.offset else { return false }
    let alignment: Int
    switch accessor.componentType {
    case .float, .unsignedInt: alignment = 4
    case .short, .unsignedShort: alignment = 2
    default: alignment = 1
    }
    return view.offset % alignment == 0 && accessor.offset % alignment == 0
        && stride % alignment == 0
        && (accessor.count - 1) <= (view.length - accessor.offset - size) / stride
}

func packedFloatArray(for accessor: GLTFAccessor) -> [Float]? {
    if accessor.dimension != .scalar { return nil }
    if accessor.componentType != .float {
        print("[GLTFKit2] Unsupported scalar component type for conversion to packed float array: \(accessor.componentType). Please file an issue if you see this message.")
        return nil
    }
    guard let bufferView = accessor.bufferView else { return nil }
    guard let bufferData = bufferView.buffer.data, accessorIsInBounds(accessor) else { return nil }
    let valueCount = accessor.count
    let offset = bufferView.offset + accessor.offset
    let inputStride = bufferView.stride == 0 ? MemoryLayout<Float>.stride : bufferView.stride
    let values = [Float](unsafeUninitializedCapacity: valueCount) { buffer, initializedCount in
        bufferData.withUnsafeBytes({ rawPtr in
            // TODO: Fast path when stride == 4
            for i in 0..<valueCount {
                guard let floatPtr = rawPtr.baseAddress?.advanced(by: offset + inputStride * i)
                    .assumingMemoryBound(to: Float.self) else { initializedCount = 0; return }
                buffer[i] = floatPtr.pointee
            }
            initializedCount = valueCount
        })
    }
    return values
}

// Preserve the strided float fast path. For quantized mesh attributes, use
// GLTFKit2's glTF normalization rules after unpacking interleaved components.
private func floatVectorStorage(_ accessor: GLTFAccessor) -> (Data, Int, Int)? {
    guard accessorIsInBounds(accessor), let view = accessor.bufferView, let data = view.buffer.data else { return nil }
    if accessor.componentType == .float {
        return (data, view.offset + accessor.offset, view.stride == 0 ? packedStride(for: accessor) : view.stride)
    }
    guard [.byte, .unsignedByte, .short, .unsignedShort].contains(accessor.componentType), accessor.sparse == nil else { return nil }
    let packed = GLTFPackedDataForAccessor(accessor)
    guard packed.count == accessor.count * packedStride(for: accessor) else { return nil }
    let floats = GLTFTransformPackedDataToFloat(packed, accessor)
    let stride = accessor.dimension.rawValue * MemoryLayout<Float>.size
    guard floats.count / stride == accessor.count, floats.count % stride == 0 else { return nil }
    return (floats, 0, stride)
}

func packedFloat2Array(for accessor: GLTFAccessor, flipVertically: Bool = false) -> [SIMD2<Float>]? {
    if accessor.dimension != .vector2 {
        return nil
    }
    guard let (bufferData, offset, elementStride) = floatVectorStorage(accessor) else { return nil }
    let vertexCount = accessor.count
    let vectors = [SIMD2<Float>](unsafeUninitializedCapacity: vertexCount) { buffer, initializedCount in
        bufferData.withUnsafeBytes { rawPtr in
            guard let basePtr = rawPtr.baseAddress?.advanced(by: offset) else { initializedCount = 0; return }
            for v in 0..<vertexCount {
                let elementPtr = basePtr.advanced(by: elementStride * v).bindMemory(to: Float.self, capacity: 2)
                buffer[v] = SIMD2(elementPtr[0], flipVertically ? 1 - elementPtr[1] : elementPtr[1])
            }
            initializedCount = vertexCount
        }
    }
    return vectors
}

func packedFloat3Array(for accessor: GLTFAccessor) -> [SIMD3<Float>]? {
    if (accessor.dimension != .vector3 && accessor.dimension != .vector4) {
        return nil
    }
    guard let (bufferData, offset, elementStride) = floatVectorStorage(accessor) else { return nil }
    let vertexCount = accessor.count
    let vectors = [SIMD3<Float>](unsafeUninitializedCapacity: vertexCount) { buffer, initializedCount in
        bufferData.withUnsafeBytes { rawPtr in
            guard let basePtr = rawPtr.baseAddress?.advanced(by: offset) else { initializedCount = 0; return }
            for v in 0..<vertexCount {
                let elementPtr = basePtr.advanced(by: elementStride * v).bindMemory(to: Float.self, capacity: 3)
                buffer[v] = SIMD3(elementPtr[0], elementPtr[1], elementPtr[2])
            }
            initializedCount = vertexCount
        }
    }
    return vectors
}

func packedQuatfArray(for accessor: GLTFAccessor) -> [simd_quatf]? {
    if accessor.dimension != .vector4 {
        return nil
    }
    if accessor.componentType != .float {
        print("[GLTFKit2] Unsupported quaternion component type: \(accessor.componentType). Please file an issue if you see this message.")
        return nil
    }
    guard let bufferView = accessor.bufferView else { return nil }
    guard let bufferData = bufferView.buffer.data, accessorIsInBounds(accessor) else { return nil }
    let vertexCount = accessor.count
    let offset = bufferView.offset + accessor.offset
    let elementStride = (bufferView.stride != 0) ? bufferView.stride : packedStride(for: accessor)
    let vectors = [simd_quatf](unsafeUninitializedCapacity: vertexCount) { buffer, initializedCount in
        bufferData.withUnsafeBytes { rawPtr in
            guard let basePtr = rawPtr.baseAddress?.advanced(by: offset) else { initializedCount = 0; return }
            for v in 0..<vertexCount {
                let elementPtr = basePtr.advanced(by: elementStride * v).bindMemory(to: Float.self, capacity: 4)
                buffer[v] = simd_quaternion(elementPtr[0], elementPtr[1], elementPtr[2], elementPtr[3])
            }
            initializedCount = vertexCount
        }
    }
    return vectors
}

func packedFloat4Array(for accessor: GLTFAccessor) -> [SIMD4<Float>]? {
    if accessor.dimension != .vector4 {
        return nil
    }
    guard let (bufferData, offset, elementStride) = floatVectorStorage(accessor) else { return nil }
    let vertexCount = accessor.count
    let vectors = [SIMD4<Float>](unsafeUninitializedCapacity: vertexCount) { buffer, initializedCount in
        bufferData.withUnsafeBytes { rawPtr in
            guard let basePtr = rawPtr.baseAddress?.advanced(by: offset) else { initializedCount = 0; return }
            for v in 0..<vertexCount {
                let elementPtr = basePtr.advanced(by: elementStride * v).bindMemory(to: Float.self, capacity: 4)
                buffer[v] = SIMD4(elementPtr[0], elementPtr[1], elementPtr[2], elementPtr[3])
            }
            initializedCount = vertexCount
        }
    }
    return vectors
}

func packedUInt32Array(for accessor: GLTFAccessor) -> [UInt32]? {
    guard accessor.dimension == .scalar,
          [.unsignedByte, .unsignedShort, .unsignedInt].contains(accessor.componentType),
          accessor.bufferView?.stride == 0 else { return nil }
    guard let bufferView = accessor.bufferView else { return nil }
    guard let bufferData = bufferView.buffer.data, accessorIsInBounds(accessor) else { return nil }

    let indexCount = accessor.count
    let offset = bufferView.offset + accessor.offset
    let indices = [UInt32](unsafeUninitializedCapacity: indexCount) { buffer, initializedCount in
        bufferData.withUnsafeBytes({ rawPtr in
            switch accessor.componentType {
            case .unsignedByte:
                guard let ubytePtr = rawPtr.baseAddress?.advanced(by: offset)
                    .bindMemory(to: UInt8.self, capacity: indexCount) else { initializedCount = 0; return }
                for i in 0..<indexCount {
                    buffer[i] = UInt32(ubytePtr[i])
                }
                initializedCount = indexCount
                break
            case .unsignedShort:
                guard let ushortPtr = rawPtr.baseAddress?.advanced(by: offset)
                    .bindMemory(to: UInt16.self, capacity: indexCount) else { initializedCount = 0; return }
                for i in 0..<indexCount {
                    buffer[i] = UInt32(ushortPtr[i])
                }
                initializedCount = indexCount
                break
            case .unsignedInt:
                guard let uintPtr = rawPtr.baseAddress?.advanced(by: offset) else { initializedCount = 0; return }
                memcpy(UnsafeMutableRawPointer(buffer.baseAddress!), uintPtr, MemoryLayout<UInt32>.stride * indexCount)
                initializedCount = indexCount
                break
            default:
                break
            }
        })
    }
    return indices
}
#endif
