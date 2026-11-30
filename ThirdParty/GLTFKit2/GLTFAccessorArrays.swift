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

// Validate the actual decoded ranges before GLTFKit2 applies sparse overrides.
private func viewContains(_ view: GLTFBufferView, offset: Int, size: Int, count: Int, alignment: Int) -> Bool {
    guard let data = view.buffer.data, count > 0, size > 0, offset >= 0, view.offset >= 0,
          view.length >= 0, view.offset <= data.count, view.length <= data.count - view.offset,
          offset <= view.length, size <= view.length - offset else { return false }
    let stride = view.stride == 0 ? size : view.stride
    return stride >= size && stride % alignment == 0 && offset % alignment == 0 &&
        view.offset % alignment == 0 && count - 1 <= (view.length - offset - size) / stride
}

func accessorIsInBounds(_ accessor: GLTFAccessor) -> Bool {
    let size = packedStride(for: accessor)
    let alignment: Int
    switch accessor.componentType {
    case .float, .unsignedInt: alignment = 4
    case .short, .unsignedShort: alignment = 2
    default: alignment = 1
    }
    guard size > 0, accessor.count > 0, accessor.count <= Int.max / size else { return false }
    if let base = accessor.bufferView {
        guard viewContains(base, offset: accessor.offset, size: size, count: accessor.count, alignment: alignment) else { return false }
    } else if accessor.sparse == nil || accessor.offset != 0 { return false }
    guard let sparse = accessor.sparse else { return true }
    let width: Int
    switch sparse.indexComponentType {
    case .unsignedByte: width = 1
    case .unsignedShort: width = 2
    case .unsignedInt: width = 4
    default: return false
    }
    guard sparse.count <= accessor.count, accessor.count <= Int(Int32.max),
          sparse.indices.stride == 0, sparse.values.stride == 0,
          viewContains(sparse.indices, offset: sparse.indexOffset, size: width, count: sparse.count, alignment: width),
          viewContains(sparse.values, offset: sparse.valueOffset, size: size, count: sparse.count, alignment: alignment),
          let data = sparse.indices.buffer.data else { return false }
    let offset = sparse.indices.offset + sparse.indexOffset
    return data.withUnsafeBytes { raw in
        var previous = -1
        for i in 0..<sparse.count {
            let index = sparseIndex(raw, at: offset + i * width, width: width)
            guard index > previous, index < accessor.count else { return false }
            previous = index
        }
        return true
    }
}

// Dense reads keep their original strided storage. Sparse reads use the native
// packer for both zero-initialized and interleaved bases.
func accessorStorage(_ accessor: GLTFAccessor) -> (Data, Int, Int)? {
    guard accessorIsInBounds(accessor) else { return nil }
    let size = packedStride(for: accessor)
    if accessor.sparse == nil, let view = accessor.bufferView, let data = view.buffer.data {
        return (data, view.offset + accessor.offset, view.stride == 0 ? size : view.stride)
    }
    let packed = GLTFPackedDataForAccessor(accessor)
    guard packed.count == accessor.count * size else { return nil }
    return (packed, 0, size)
}

// GPU instancing can also read accessors through GLTFKit2 directly.
func validateDecodedSparseAccessors(_ asset: GLTFAsset) throws {
    for accessor in asset.accessors where accessor.sparse != nil {
        try Task.checkCancellation()
        guard accessorIsInBounds(accessor) else { throw ViewerModelError.invalidModel("Invalid sparse accessor") }
        if accessor.componentType == .float,
           accessor.sparse?.values.meshoptCompression != nil || accessor.bufferView?.meshoptCompression != nil {
            guard let (data, _, _) = accessorStorage(accessor) else { throw ViewerModelError.invalidModel("Invalid sparse accessor") }
            try data.withUnsafeBytes { raw in
                for (index, value) in raw.bindMemory(to: Float.self).enumerated() {
                    if index.isMultiple(of: 4096) { try Task.checkCancellation() }
                    guard value.isFinite else { throw ViewerModelError.invalidModel("Nonfinite accessor data") }
                }
            }
        }
    }
}

func packedFloatArray(for accessor: GLTFAccessor) -> [Float]? {
    if accessor.dimension != .scalar { return nil }
    if accessor.componentType != .float {
        print("[GLTFKit2] Unsupported scalar component type for conversion to packed float array: \(accessor.componentType). Please file an issue if you see this message.")
        return nil
    }
    guard let (bufferData, offset, inputStride) = accessorStorage(accessor) else { return nil }
    let valueCount = accessor.count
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
    if accessor.componentType == .float { return accessorStorage(accessor) }
    guard [.byte, .unsignedByte, .short, .unsignedShort].contains(accessor.componentType),
          accessorIsInBounds(accessor) else { return nil }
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
    guard let (bufferData, offset, elementStride) = accessorStorage(accessor) else { return nil }
    let vertexCount = accessor.count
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
          (accessor.bufferView?.stride ?? 0) == 0 else { return nil }
    guard let (bufferData, offset, _) = accessorStorage(accessor) else { return nil }

    let indexCount = accessor.count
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
