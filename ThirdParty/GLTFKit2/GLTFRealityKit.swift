// Vendored from GLTFKit2 e69e354c4f31ea07b7816b8cbe2ddb28e897d073. See README.md and LICENSE.
import GLTFKit2
#if !os(tvOS)

import RealityKit
import Accelerate
import ModelIO

#if os(macOS)
typealias PlatformColor = NSColor
#else
typealias PlatformColor = UIColor
#endif

// Omit support for RealityKit entirely on platforms (such as macOS 11 Big Sur)
// that don't have the required API or language features from the RealityKit 2
// era.
// We would, of course, prefer to use a check that actually corresponds to the
// minimum supported SDKs (macOS 12 Monterey, iOS 15, etc.), but we lack the
// tools necessary to do so, so we fall back on compiler version.
// https://forums.swift.org/t/do-we-need-something-like-if-available/40349/34
#if compiler(>=5.6)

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

func packedUShort4Array(for accessor: GLTFAccessor) -> [SIMD4<UInt16>]? {
    if (accessor.componentType != .unsignedByte && accessor.componentType != .unsignedShort) || (accessor.dimension != .vector4) {
        return nil
    }
    guard let bufferView = accessor.bufferView else { return nil }
    guard let bufferData = bufferView.buffer.data, accessorIsInBounds(accessor) else { return nil }

    let vectorCount = accessor.count
    let offset = bufferView.offset + accessor.offset
    let vectors = [SIMD4<UInt16>](unsafeUninitializedCapacity: vectorCount) { destPtr, initializedCount in
        bufferData.withUnsafeBytes({ sourcePtr in
            initializedCount = 0
            guard let accessorBase = sourcePtr.baseAddress?.advanced(by: offset) else { return }
            switch accessor.componentType {
            case .unsignedByte:
                let sourceStride = (bufferView.stride == 0) ? MemoryLayout<SIMD4<UInt8>>.stride : bufferView.stride
                for i in 0..<vectorCount {
                    let components = accessorBase.advanced(by: sourceStride * i).bindMemory(to: UInt8.self, capacity: 4)
                    destPtr[i] = SIMD4<UInt16>(UInt16(components[0]), UInt16(components[1]), UInt16(components[2]), UInt16(components[3]))
                }
                initializedCount = vectorCount
            case .unsignedShort:
                let sourceStride = (bufferView.stride == 0) ? MemoryLayout<SIMD4<UInt16>>.stride : bufferView.stride
                if sourceStride == MemoryLayout<SIMD4<UInt16>>.stride {
                    // Source buffer view is packed; copy everything in one shot
                    memcpy(UnsafeMutableRawPointer(destPtr.baseAddress!), accessorBase, sourceStride * vectorCount)
                    initializedCount = vectorCount
                } else {
                    // We're not packed, so copy each vector individually
                    for i in 0..<vectorCount {
                        let components = accessorBase.advanced(by: sourceStride * i).bindMemory(to: UInt16.self, capacity: 4)
                        destPtr[i] = SIMD4<UInt16>(components[0], components[1], components[2], components[3])
                    }
                    initializedCount = vectorCount
                }
            default:
                break
            }
        })
    }
    return vectors
}

func packedFloat4x4(for accessor: GLTFAccessor) -> [simd_float4x4]? {
    if (accessor.componentType != .float) || (accessor.dimension != .matrix4) {
        return nil
    }
    guard let bufferView = accessor.bufferView else { return nil }
    guard let bufferData = bufferView.buffer.data, accessorIsInBounds(accessor) else { return nil }

    let sourceStride = bufferView.stride == 0 ? MemoryLayout<simd_float4x4>.stride : bufferView.stride
    let offset = bufferView.offset + accessor.offset
    let matrices = [simd_float4x4].init(unsafeUninitializedCapacity: accessor.count) { destPtr, initializedCount in
        bufferData.withUnsafeBytes { sourceBase in
            guard let accessorBase = sourceBase.baseAddress?.advanced(by: offset) else { initializedCount = 0; return }
            if sourceStride == MemoryLayout<simd_float4x4>.stride {
                memcpy(&destPtr[0], accessorBase, sourceStride * accessor.count)
            } else {
                for i in 0..<accessor.count {
                    let srcMatrix = accessorBase.advanced(by: sourceStride * i)
                    memcpy(&destPtr[i], srcMatrix, MemoryLayout<simd_float4x4>.size)
                }
            }
            initializedCount = accessor.count;
        }
    }
    return matrices
}

func convertMinMipFilters(from filter: GLTFMinMipFilter) -> (MTLSamplerMinMagFilter, MTLSamplerMipFilter) {
    switch filter {
    case .linear:
        return (.linear, .notMipmapped)
    case .nearest:
        return (.nearest, .notMipmapped)
    case .nearestNearest:
        return (.nearest, .nearest)
    case .linearNearest:
        return (.linear, .nearest)
    case .nearestLinear:
        return (.nearest, .linear)
    default:
        return (.linear, .linear)
    }
}

func convertMagFilter(from filter: GLTFMagFilter) -> MTLSamplerMinMagFilter {
    switch (filter) {
    case .nearest:
        return .nearest
    default:
        return .linear
    }
}

func convertAddressMode(from addressMode: GLTFAddressMode) -> MTLSamplerAddressMode {
    switch addressMode {
    case .repeat:
        return .repeat
    case .mirroredRepeat:
        return .mirrorRepeat
    default:
        return .clampToEdge
    }
}

extension MTLSamplerDescriptor {
    convenience init(from sampler: GLTFTextureSampler) {
        self.init()
        self.normalizedCoordinates = true
        let (minFilter, mipFilter) = convertMinMipFilters(from: sampler.minMipFilter)
        self.minFilter = minFilter
        self.mipFilter = mipFilter
        self.magFilter = convertMagFilter(from: sampler.magFilter)
        self.sAddressMode = convertAddressMode(from: sampler.wrapS)
        self.tAddressMode = convertAddressMode(from: sampler.wrapT)
    }
}

fileprivate class UniqueNameGenerator {
    private var countsForPrefixes = [String : Int]()

    func nextUniqueName(prefix: String) -> String {
        if let existingCount = countsForPrefixes[prefix] {
            countsForPrefixes[prefix] = existingCount + 1
            return "\(prefix)\(existingCount + 1)"
        } else {
            countsForPrefixes[prefix] = 1
            return "\(prefix)1"
        }
    }
}

@available(macOS 12.0, iOS 15.0, *)
class GLTFRealityKitResourceContext {
    enum ColorMask : Int {
        case red
        case green
        case blue
        case all

        var textureSwizzle: MTLTextureSwizzleChannels {
            switch self {
            case .red:
                return MTLTextureSwizzleChannels(red: .red, green: .red, blue: .red, alpha: .alpha)
            case .green:
                return MTLTextureSwizzleChannels(red: .green, green: .green, blue: .green, alpha: .alpha)
            case .blue:
                return MTLTextureSwizzleChannels(red: .blue, green: .blue, blue: .blue, alpha: .alpha)
            case .all:
                return MTLTextureSwizzleChannels(red: .red, green: .green, blue: .blue, alpha: .alpha)
            }
        }
    }

    let device: MTLDevice
    let commandQueue: MTLCommandQueue
    private var cgImagesForImageIdentifiers = [UUID : CGImage]()
    private var textureResourcesForImageIdentifiers = [UUID : [(RealityKit.TextureResource, ColorMask)]]()

    var defaultMaterial: any Material {
        return RealityKit.SimpleMaterial(color: .init(white: 0.5, alpha: 1.0), isMetallic: false)
    }

    init() throws {
        guard let metalDevice = MTLCreateSystemDefaultDevice(),
              let queue = metalDevice.makeCommandQueue() else {
            throw ViewerModelError.invalidModel("Metal resources are unavailable")
        }
        self.device = metalDevice
        self.commandQueue = queue
    }

    @MainActor func texture(for gltfTextureParams: GLTFTextureParams, channels: ColorMask,
                            semantic: RealityKit.TextureResource.Semantic) async throws -> RealityKit.PhysicallyBasedMaterial.Texture?
    {
        let gltfTexture = gltfTextureParams.texture
        guard let image = (gltfTexture.basisUSource ?? gltfTexture.webpSource ?? gltfTexture.source) else { return nil }
        try Task.checkCancellation()
        if let resource = try await textureResource(for:image, channels: channels, semantic: semantic) {
            let descriptor = MTLSamplerDescriptor(from: gltfTexture.sampler ?? GLTFTextureSampler())
            let sampler = MaterialParameters.Texture.Sampler(descriptor)
            return RealityKit.PhysicallyBasedMaterial.Texture(resource, sampler: sampler)
        }
        return nil
    }

    @MainActor func textureResource(for gltfImage: GLTFImage, channels: ColorMask,
                                    semantic: RealityKit.TextureResource.Semantic) async throws -> RealityKit.TextureResource?
    {
        let existingResources = textureResourcesForImageIdentifiers[gltfImage.identifier]
        if let existingMatch = existingResources?.first(where: { $0.1 == channels })?.0 {
            return existingMatch
        }

        #if compiler(>=6.0)
        if #available(macOS 15.0, iOS 18.0, visionOS 2.0, *) {
            if gltfImage.inferMediaType() == GLTFMediaTypeKTX2 {
                let mtlTexture = await decodeTexture(gltfImage)
                try Task.checkCancellation()
                guard let sourceTexture = mtlTexture else { return nil }
                let lowLevelDesc = LowLevelTexture.Descriptor(textureType: sourceTexture.textureType,
                                                              pixelFormat: sourceTexture.pixelFormat,
                                                              width: sourceTexture.width,
                                                              height: sourceTexture.height,
                                                              depth: sourceTexture.depth,
                                                              mipmapLevelCount: sourceTexture.mipmapLevelCount,
                                                              arrayLength: sourceTexture.arrayLength,
                                                              textureUsage: [.shaderRead],
                                                              swizzle: channels.textureSwizzle)
                let lowLevelTexture = try LowLevelTexture(descriptor: lowLevelDesc)
                guard let commandBuffer = commandQueue.makeCommandBuffer() else {
                    throw ViewerModelError.invalidModel("Metal resources are unavailable")
                }
                let targetTexture = lowLevelTexture.replace(using: commandBuffer)
                guard let encoder = commandBuffer.makeBlitCommandEncoder() else {
                    throw ViewerModelError.invalidModel("Metal resources are unavailable")
                }
                encoder.copy(from: sourceTexture, to: targetTexture)
                encoder.endEncoding()
                await withCheckedContinuation { continuation in
                    commandBuffer.addCompletedHandler { _ in continuation.resume() }
                    commandBuffer.commit()
                }
                if let error = commandBuffer.error { throw error }
                let resource = try await TextureResource(from: lowLevelTexture)
                textureResourcesForImageIdentifiers[gltfImage.identifier, default: []].append((resource, channels))
                return resource
            }
        }
        #endif

        var cgImage = cgImagesForImageIdentifiers[gltfImage.identifier]
        if cgImage == nil {
            cgImage = await decodeImage(gltfImage)
            try Task.checkCancellation()
            if cgImage != nil {
                #if os(visionOS)
                // Image decoding is not as robust on visionOS as on other platforms,
                // so we "pre-decode" here into a known-good image layout.
                cgImage = decodeCGImage(cgImage!)
                #endif
                cgImagesForImageIdentifiers[gltfImage.identifier] = cgImage
            }
        }
        guard let originalImage = cgImage else { return nil }

        guard let sourceImage = (channels == .all) ? originalImage :
                await singleChannelImage(from: originalImage, channels: channels) else { return nil }

        let options = TextureResource.CreateOptions(semantic: semantic)
        let resource = try await TextureResource(image: sourceImage, options: options)
        if textureResourcesForImageIdentifiers[gltfImage.identifier] != nil {
            textureResourcesForImageIdentifiers[gltfImage.identifier]!.append((resource, channels))
        } else {
            textureResourcesForImageIdentifiers[gltfImage.identifier] = [(resource, channels)]
        }

        return resource
    }

    private func decodeTexture(_ image: GLTFImage) async -> MTLTexture? {
        image.newTexture(with: device)
    }

    private func decodeImage(_ image: GLTFImage) async -> CGImage? {
        image.newCGImage()?.takeRetainedValue()
    }

    func singleChannelImage(from cgImage: CGImage, channels: ColorMask) async -> CGImage? {
        guard (cgImage.colorSpace?.model == .rgb) else {
            // Can't extract from a non-RGB[A] image with this method. Fall back to the input image hoping it's monochrome.
            return cgImage
        }
        guard let inputFormat = vImage_CGImageFormat(cgImage: cgImage) else { return nil }
        guard var inputBuffer = try? vImage_Buffer(cgImage: cgImage, format: inputFormat) else { return nil }
        defer { inputBuffer.free() }
        var outputBuffer = vImage_Buffer()
        guard vImageBuffer_Init(&outputBuffer, inputBuffer.height, inputBuffer.width, 8, vImage_Flags()) == kvImageNoError else { return nil }
        defer { outputBuffer.data.deallocate() }
        var channel = 0
        switch (channels) { case .red: channel = 0; case .green: channel = 1; case .blue: channel = 2; default: break }
        let outputColorSpace = CGColorSpace(name: CGColorSpace.linearGray)!
        let outputFormat = vImage_CGImageFormat(bitsPerComponent: 8, bitsPerPixel: 8, colorSpace: outputColorSpace,
                                                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                                                renderingIntent: .defaultIntent)!
        vImageExtractChannel_ARGB8888(&inputBuffer, &outputBuffer, channel, vImage_Flags())
        let outputImage = try? outputBuffer.createCGImage(format: outputFormat)
        return outputImage
    }

    func decodeCGImage(_ image: CGImage) -> CGImage? {
        let isSingleChannel = (image.colorSpace?.model == .monochrome)
        let wantsAlpha = ![CGImageAlphaInfo.none, CGImageAlphaInfo.noneSkipLast, CGImageAlphaInfo.noneSkipFirst].contains(image.alphaInfo)
        let bitsPerComponent = 8
        let width = image.width, height = image.height
        let bytesPerPixel = isSingleChannel ? 1 : 4
        let bytesPerRow = bytesPerPixel * width
        let colorSpace = CGColorSpace(name: isSingleChannel ? CGColorSpace.genericGrayGamma2_2 : CGColorSpace.sRGB)!
        var bitmapInfo: UInt32 = 0
        if (wantsAlpha) {
            if (image.alphaInfo == .alphaOnly) {
                bitmapInfo |= image.alphaInfo.rawValue
            } else {
                bitmapInfo |= CGImageAlphaInfo.premultipliedLast.rawValue
            }
        } else {
            if (isSingleChannel) {
                bitmapInfo |= CGImageAlphaInfo.none.rawValue
            } else {
                bitmapInfo |= CGImageAlphaInfo.noneSkipLast.rawValue
            }
        }
        guard let context = CGContext(data: nil,
                                      width: width,
                                      height: height,
                                      bitsPerComponent: bitsPerComponent,
                                      bytesPerRow: bytesPerRow,
                                      space: colorSpace,
                                      bitmapInfo: bitmapInfo) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height), byTiling: false)
        let image = context.makeImage()
        return image
    }
}

@available(macOS 12.0, iOS 15.0, *)
extension GLTFNode {
    var bindPath: BindTarget.EntityPath {
        if let parent = self.parent {
            return parent.bindPath.entity(self.name ?? "")
        }
        return BindTarget.entity(self.name ?? "")
    }
}

@available(iOS 13.0, *)
fileprivate extension GLTFTransformSampler {
    func transform(at time: Float) -> Transform {
        let translation = translation.value(at: time)
        let rotation = rotation.value(at: time)
        let scale = scale.value(at: time)
        return Transform(scale: scale, rotation: rotation, translation: translation)
    }
}

@available(macOS 12.0, iOS 15.0, *)
public class ViewerGLTFRealityKitLoader {

#if os(macOS)
    let colorSpace = NSColorSpace(cgColorSpace: CGColorSpace(name: CGColorSpace.linearSRGB)!)!
#endif
    private let nameGenerator = UniqueNameGenerator()

    private var pathsForSkeletonIDs: [/*MeshResource.Skeleton.ID*/String : BindTarget.EntityPath] = [:]
    private var skeletonIDsByJointName: [String: [/*MeshResource.Skeleton.ID*/String]] = [:]
    private var skeletonTransformsByJointName : [String: Transform] = [:]

    static func load(from url: URL, budget: ModelLoadBudget = ModelLoadBudget(),
                     progress: (@Sendable (ModelLoadStage) -> Void)? = nil) async throws -> RealityKit.Entity {
        try Task.checkCancellation()
        progress?(.preflight)
        defer { withExtendedLifetime(budget) {} }
        try GLBPreflight.validate(url: url, budget: budget)
        try Task.checkCancellation()
        progress?(.parsing)
        let asset = try GLTFAsset(url: url)
        for accessor in asset.accessors where accessor.componentType == .float && accessor.bufferView?.meshoptCompression != nil {
            guard accessorIsInBounds(accessor) else { throw ViewerModelError.invalidModel("Invalid meshopt buffer") }
            let packed = GLTFPackedDataForAccessor(accessor)
            guard packed.count == accessor.count * packedStride(for: accessor) else {
                throw ViewerModelError.invalidModel("Invalid meshopt buffer")
            }
            try packed.withUnsafeBytes { raw in
                for (index, value) in raw.bindMemory(to: Float.self).enumerated() {
                    if index.isMultiple(of: 4096) { try Task.checkCancellation() }
                    guard value.isFinite else { throw ViewerModelError.invalidModel("Nonfinite accessor data") }
                }
            }
        }
        try Task.checkCancellation()
        if let scene = asset.defaultScene {
            progress?(.conversion)
            let loader = ViewerGLTFRealityKitLoader(budget: budget)
            if progress != nil {
                var pending = scene.nodes
                while let node = pending.popLast() {
                    try Task.checkCancellation()
                    loader.totalNodes += 1
                    pending.append(contentsOf: node.childNodes)
                }
            }
            return try await loader.convert(scene: scene, asset: asset, progress: progress)
        } else {
            throw NSError(domain: GLTFErrorDomain,
                          code: 1020,
                          userInfo: [ NSLocalizedDescriptionKey : String(localized: "The model has no scene to preview.") ])
        }
    }

    private let budget: ModelLoadBudget

    private init(budget: ModelLoadBudget) { self.budget = budget }

    private var totalNodes = 0
    private var convertedNodes = 0
    private var lastProgress = ContinuousClock.now
    private var report: (@Sendable (ModelLoadStage) -> Void)?

    @MainActor private func convert(scene: GLTFScene, asset: GLTFAsset,
                                    progress: (@Sendable (ModelLoadStage) -> Void)?) async throws -> RealityKit.Entity {
        report = progress
        let context = try GLTFRealityKitResourceContext()

        let rootEntity = Entity()
        rootEntity.name = "glTF_\(scene.name ?? "Scene")_Root"

        for node in scene.nodes {
            rootEntity.addChild(try await convert(node: node, context: context))
        }

        // TODO: Morph targets

        if #available(macOS 14.0, iOS 17.0, visionOS 2.0, *) {
            for animation in asset.animations {
                try Task.checkCancellation()
                do {
                    let resource = try await convert(animation: animation)
                    resource.store(in: rootEntity)
                } catch ViewerModelError.insufficientMemory {
                    throw ViewerModelError.insufficientMemory
                } catch {
                    try Task.checkCancellation()
                    // Keep previewing models whose animations RealityKit cannot represent.
                }
            }
        }

        return rootEntity
    }

    @MainActor func convert(node gltfNode: GLTFNode, context: GLTFRealityKitResourceContext) async throws -> RealityKit.Entity {
        try Task.checkCancellation()
        if lastProgress.duration(to: .now) >= .milliseconds(100) {
            report?(.convertedNodes(convertedNodes, total: totalNodes))
            lastProgress = .now
            await Task.yield()
        }
        let nodeEntity = ModelEntity()

        // TODO: This only ensures uniqueness for unnamed nodes; the asset could still contain duplicate names.
        nodeEntity.name = gltfNode.name ?? nameGenerator.nextUniqueName(prefix: "Node")

        nodeEntity.transform = Transform(matrix: gltfNode.matrix)

        var skeleton: Any?
        #if compiler(>=6.0)
        if #available(macOS 15.0, iOS 18.0, visionOS 2.0, *) {
            if let skin = gltfNode.skin {
                if let meshSkeleton = convert(skin: skin, context: context) {
                    skeleton = meshSkeleton
                    // Cache some associations between joints, entities, and skeletons so we can look them up later.
                    pathsForSkeletonIDs[meshSkeleton.id] = gltfNode.bindPath
                    for joint in meshSkeleton.joints {
                        if joint.parentIndex == nil, let referenceNode = skin.skeleton {
                            // TODO: Calculate the total transformation between the joint and the skeleton node?
                            skeletonTransformsByJointName[joint.name] = Transform(matrix: referenceNode.matrix)
                        }
                        if let existingJointCache = skeletonIDsByJointName[joint.name] {
                            skeletonIDsByJointName[joint.name] = existingJointCache + [meshSkeleton.id]
                        } else {
                            skeletonIDsByJointName[joint.name] = [meshSkeleton.id]
                        }
                    }
                }
            }
        }
        #endif

        if let gltfMesh = gltfNode.mesh,
           let meshComponent = try await convert(mesh: gltfMesh, skeleton: skeleton, context: context) {
            nodeEntity.components.set(meshComponent)
        }

        if #available(visionOS 2.0, *) {
            if let gltfLight = gltfNode.light {
                switch gltfLight.type {
                case .directional:
                    nodeEntity.components.set(convert(directionalLight: gltfLight))
                case .point:
                    nodeEntity.components.set(convert(pointLight: gltfLight))
                case .spot:
                    nodeEntity.components.set(convert(spotLight: gltfLight))
                default:
                    break
                }
            }
        }

        if let gltfCamera = gltfNode.camera, let cameraComponent = convert(camera: gltfCamera) {
            nodeEntity.components.set(cameraComponent)
        }

        for childNode in gltfNode.childNodes {
            nodeEntity.addChild(try await convert(node: childNode, context: context))
        }

        convertedNodes += 1
        return nodeEntity
    }

    #if compiler(>=6.0) || os(visionOS)
    @available(macOS 15.0, iOS 18.0, visionOS 2.0, *)
    func convert(skin gltfSkin: GLTFSkin, context: GLTFRealityKitResourceContext) -> MeshResource.Skeleton? {
        let skeletonName = gltfSkin.name ?? nameGenerator.nextUniqueName(prefix: "Skin")
        let jointNames = gltfSkin.joints.compactMap { return $0.name }

        let jointParents = gltfSkin.joints.map { skeletonNode in
            if let parent = skeletonNode.parent {
                return gltfSkin.joints.firstIndex(of: parent)
            } else {
                return nil
            }
        }

        let ibmMatrices = {
            if let ibmAccessor = gltfSkin.inverseBindMatrices, let matrices = packedFloat4x4(for: ibmAccessor) {
                return matrices
            } else {
                return [simd_float4x4](repeating: matrix_identity_float4x4, count: jointNames.count)
            }
        }()

        return MeshResource.Skeleton(id: skeletonName, jointNames: jointNames,
                                     inverseBindPoseMatrices: ibmMatrices, parentIndices: jointParents)
    }
    #endif

    @MainActor func convert(mesh gltfMesh: GLTFMesh, skeleton: Any? /*MeshResource.Skeleton?*/ = nil,
                            context: GLTFRealityKitResourceContext) async throws -> RealityKit.ModelComponent?
    {
        var skeletonID: String?
        #if compiler(>=6.0) || os(visionOS)
        if #available(macOS 15.0, iOS 18.0, *) {
            if let skeleton = skeleton as? MeshResource.Skeleton {
                skeletonID = skeleton.id
            }
        }
        #endif

        typealias PartMaterialPair = (MeshResource.Part, any RealityKit.Material)
        var partsAndMaterials: [PartMaterialPair] = []
        for primitive in gltfMesh.primitives {
            try Task.checkCancellation()
            if let part = try await convert(primitive: primitive, materialIndex: partsAndMaterials.count,
                                            skeletonID: skeletonID) {
                let material = try await convert(material: primitive.material, context: context)
                partsAndMaterials.append((part, material))
            }
        }

        if partsAndMaterials.count == 0 {
            // If we weren't able to successfully build any parts for our primitives, don't bother generating a mesh.
            return nil
        }

        let parts = partsAndMaterials.map { $0.0 }
        let materials = partsAndMaterials.map { $0.1 }
        
        // TODO: This only ensures uniqueness for unnamed meshes; the asset could still contain duplicate names.
        let modelName = gltfMesh.name ?? nameGenerator.nextUniqueName(prefix: "Mesh")
        let model = MeshResource.Model(id: modelName, parts: parts)

        var meshContents = MeshResource.Contents()
        meshContents.models = MeshModelCollection([model])
        #if compiler(>=6.0) || os(visionOS)
        if #available(macOS 15.0, iOS 18.0, *) {
            if let skeleton = skeleton as? MeshResource.Skeleton {
                meshContents.skeletons = MeshSkeletonCollection([skeleton])
            }
        }
        #endif

        // Serial async publication can cost a scheduling interval per tile.
        // Keep inline work bounded to a single small, already-normaled mesh.
        let primitive = gltfMesh.primitives.first
        let vertexCount = primitive?.attribute(forName: "POSITION")?.accessor.count ?? 0
        let indexCount = primitive?.indices?.count ?? vertexCount
        let meshResource: MeshResource
        if gltfMesh.primitives.count == 1, skeleton == nil,
           primitive?.attribute(forName: "NORMAL") != nil,
           vertexCount <= 65_536, indexCount <= 393_216 {
            meshResource = try MeshResource.generate(from: meshContents)
        } else {
            meshResource = try await MeshResource(from: meshContents)
        }
        try Task.checkCancellation()
        let modelComponent = ModelComponent(mesh: meshResource, materials: materials)

        return modelComponent
    }

    func convert(primitive gltfPrimitive: GLTFPrimitive, materialIndex: Int = 0, skeletonID: String? = nil) async throws -> RealityKit.MeshResource.Part?
    {
        if gltfPrimitive.primitiveType != .triangles {
            return nil
        }

        let partName = nameGenerator.nextUniqueName(prefix: "Primitive")
        var part = MeshResource.Part(id: partName, materialIndex: materialIndex)

        guard let positionAttribute = gltfPrimitive.attribute(forName: "POSITION"),
              let positions = packedFloat3Array(for: positionAttribute.accessor),
              let vertexCount = UInt32(exactly: positions.count), vertexCount > 0 else {
            throw ViewerModelError.invalidModel("Triangle mesh has no usable positions")
        }
        part[MeshBuffers.positions] = MeshBuffers.Positions(positions)

        if let normalAttribute = gltfPrimitive.attribute(forName: "NORMAL"),
           let normalArray = packedFloat3Array(for: normalAttribute.accessor)
        {
            part[MeshBuffers.normals] = MeshBuffers.Normals(normalArray)
        }

        if let tangentAttribute = gltfPrimitive.attribute(forName: "TANGENT"),
           let tangentArray = packedFloat3Array(for: tangentAttribute.accessor)
        {
            part[MeshBuffers.tangents] = MeshBuffers.Tangents(tangentArray)
        }

        if let texCoords0Attribute = gltfPrimitive.attribute(forName: "TEXCOORD_0"),
           let texCoordsArray = packedFloat2Array(for: texCoords0Attribute.accessor, flipVertically: true)
        {
            part[MeshBuffers.textureCoordinates] = MeshBuffers.TextureCoordinates(texCoordsArray)
        }

        #if compiler(>=6.0) || os(visionOS)
        if #available(macOS 15.0, iOS 18.0, *) {
            if let joints0Attribute = gltfPrimitive.attribute(forName: "JOINTS_0"),
               let weights0Attribute = gltfPrimitive.attribute(forName: "WEIGHTS_0"),
               let jointsArray = packedUShort4Array(for: joints0Attribute.accessor),
               let weightsArray = packedFloat4Array(for: weights0Attribute.accessor)
            {
                let weightsPerVertex = 4
                func jointInfluences(forJoints joints: [SIMD4<UInt16>], weights: [SIMD4<Float>]) -> [MeshJointInfluence] {
                    return zip(joints, weights).reduce(into: [MeshJointInfluence]()) { partialResult, jointsAndWeights in
                        let joints = jointsAndWeights.0; let weights = jointsAndWeights.1
                        partialResult.append(MeshJointInfluence(jointIndex: Int(joints[0]), weight: weights[0]))
                        partialResult.append(MeshJointInfluence(jointIndex: Int(joints[1]), weight: weights[1]))
                        partialResult.append(MeshJointInfluence(jointIndex: Int(joints[2]), weight: weights[2]))
                        partialResult.append(MeshJointInfluence(jointIndex: Int(joints[3]), weight: weights[3]))
                    }
                }

                let influences = jointInfluences(forJoints: jointsArray, weights: weightsArray)
                part.jointInfluences = MeshResource.JointInfluences(influences: MeshBuffers.JointInfluences(influences),
                                                                    influencesPerVertex: weightsPerVertex)
                part.skeletonID = skeletonID
            }
        }
        #endif

        // TODO: Support explicit bitangents and other user attributes?

        try Task.checkCancellation()
        let indices: [UInt32]
        if let indexAccessor = gltfPrimitive.indices {
            guard let decoded = packedUInt32Array(for: indexAccessor),
                  decoded.count % 3 == 0, decoded.allSatisfy({ $0 < vertexCount }) else {
                throw ViewerModelError.invalidModel("Invalid triangle indices")
            }
            indices = decoded
        } else {
            guard vertexCount % 3 == 0 else {
                throw ViewerModelError.invalidModel("Incomplete triangle")
            }
            indices = Array(0..<vertexCount)
        }
        part.triangleIndices = MeshBuffers.TriangleIndices(indices)
        return part
    }

    @MainActor func convert(material gltfMaterial: GLTFMaterial?,
                            context: GLTFRealityKitResourceContext) async throws -> any RealityKit.Material
    {
        guard let gltfMaterial = gltfMaterial else { return context.defaultMaterial }

        if gltfMaterial.isUnlit {
            var material = UnlitMaterial()
            if let metallicRoughness = gltfMaterial.metallicRoughness {
                material.color.tint = platformColor(for: metallicRoughness.baseColorFactor)
                if let baseColorTexture = metallicRoughness.baseColorTexture {
                    material.color.texture = try await context.texture(for: baseColorTexture, channels: .all, semantic: .color)
                }
            }
            if gltfMaterial.alphaMode == .mask {
                material.opacityThreshold = gltfMaterial.alphaCutoff
            } else if gltfMaterial.alphaMode == .blend {
                // TODO: Convert base color alpha channel into opacity map?
                material.blending = .transparent(opacity: 1.0)
            }
            return material
        } else {
            var material = PhysicallyBasedMaterial()
            if let metallicRoughness = gltfMaterial.metallicRoughness {
                material.baseColor.tint = platformColor(for: metallicRoughness.baseColorFactor)
                if let baseColorTexture = metallicRoughness.baseColorTexture {
                    material.baseColor.texture = try await context.texture(for: baseColorTexture,
                                                                 channels: .all,
                                                                 semantic: .color)
                }
                material.roughness.scale = metallicRoughness.roughnessFactor
                material.metallic.scale = metallicRoughness.metallicFactor
                if let metallicRoughnessTexture = metallicRoughness.metallicRoughnessTexture {
                    material.roughness.texture = try await context.texture(for: metallicRoughnessTexture,
                                                                 channels: .green,
                                                                 semantic: .scalar)
                    material.metallic.texture = try await context.texture(for: metallicRoughnessTexture,
                                                                channels: .blue,
                                                                semantic: .scalar)
                }
            }
            if let normal = gltfMaterial.normalTexture {
                material.normal.texture = try await context.texture(for: normal, channels: .all, semantic: .normal)
            }
            if let emissive = gltfMaterial.emissive {
                material.emissiveIntensity = emissive.emissiveStrength
                if let emissiveTexture = emissive.emissiveTexture {
                    material.emissiveColor.texture = try await context.texture(for: emissiveTexture,
                                                                     channels: .all,
                                                                     semantic: .color)
                }
            }
            if let occlusion = gltfMaterial.occlusionTexture {
                material.ambientOcclusion.texture = try await context.texture(for: occlusion, channels: .red, semantic: .scalar)
            }
            if let clearcoat = gltfMaterial.clearcoat {
                material.clearcoat.scale = clearcoat.clearcoatFactor
                if let clearcoatTexture = clearcoat.clearcoatTexture {
                    material.clearcoat.texture = try await context.texture(for: clearcoatTexture, channels: .red, semantic: .raw)
                }
                material.clearcoatRoughness.scale = clearcoat.clearcoatRoughnessFactor
                if let clearcoatRoughnessTexture = clearcoat.clearcoatRoughnessTexture {
                    material.clearcoatRoughness.texture = try await context.texture(for: clearcoatRoughnessTexture,
                                                                          channels: .green,
                                                                          semantic: .raw)
                }
            }
            if gltfMaterial.alphaMode == .mask {
                material.opacityThreshold = gltfMaterial.alphaCutoff
            } else if gltfMaterial.alphaMode == .blend {
                // TODO: Convert base color alpha channel into opacity map?
                material.blending = .transparent(opacity: 1.0)
            }
            material.faceCulling = gltfMaterial.isDoubleSided ? .none : .back

            // TODO: sheen
            return material
        }
    }

    @available(macOS 12.0, iOS 15.0, visionOS 2.0, *)
    func convert(spotLight gltfLight: GLTFLight) -> SpotLightComponent {
        let light = SpotLightComponent(color: platformColor(for: simd_make_float4(gltfLight.color, 1.0)),
                                       intensity: gltfLight.intensity,
                                       innerAngleInDegrees: GLTFDegFromRad(gltfLight.innerConeAngle),
                                       outerAngleInDegrees: GLTFDegFromRad(gltfLight.outerConeAngle),
                                       attenuationRadius: gltfLight.range)
        return light
    }

    @available(macOS 12.0, iOS 15.0, visionOS 2.0, *)
    func convert(pointLight gltfLight: GLTFLight) -> PointLightComponent {
        let light = PointLightComponent(color:platformColor(for: simd_make_float4(gltfLight.color, 1.0)),
                                        intensity: gltfLight.intensity,
                                        attenuationRadius:gltfLight.range)
        return light
    }

    @available(macOS 12.0, iOS 15.0, visionOS 2.0, *)
    func convert(directionalLight gltfLight: GLTFLight) -> DirectionalLightComponent {
        #if os(visionOS)
        let light = DirectionalLightComponent(color: platformColor(for: simd_make_float4(gltfLight.color, 1.0)),
                                              intensity: gltfLight.intensity)
        #else
        let light = DirectionalLightComponent(color: platformColor(for: simd_make_float4(gltfLight.color, 1.0)),
                                              intensity: gltfLight.intensity,
                                              isRealWorldProxy: false)
        #endif
        return light
    }

    func convert(camera: GLTFCamera) -> PerspectiveCameraComponent? {
        if let perspectiveParams = camera.perspective {
            let camera = PerspectiveCameraComponent(near: camera.zNear,
                                                    far: camera.zFar,
                                                    fieldOfViewInDegrees: GLTFDegFromRad(perspectiveParams.yFOV))
            return camera
        }
        return nil
    }

    func convert(animation: GLTFAnimation) async throws -> AnimationResource {
        // Resampling can produce many more transforms than the input keyframes.
        func reserveFrames(from start: Float, through end: Float, step: Float, tracks: Int) throws {
            let count = floor((Double(end) - Double(start)) / Double(step)) + 1
            guard step > 0, count.isFinite, count >= 0 else {
                throw ViewerModelError.invalidModel("Invalid animation")
            }
            try budget.reserve(ram: count * Double(tracks) * Double(MemoryLayout<Transform>.stride) * 2)
        }
        let groupedChannels = animation.channels.reduce(into: [UUID : [GLTFAnimationChannel]]()) { partialResult, channel in
            guard let targetIdentifier = channel.target.node?.identifier else { return }
            if let _ = partialResult[targetIdentifier] {
                partialResult[targetIdentifier]! += [channel]
            } else {
                partialResult[targetIdentifier] = [channel]
            }
        }
        let name = animation.name ?? nameGenerator.nextUniqueName(prefix: "Animation")

        struct AnimatedJointData {
            var jointNames = [String]()
            var jointTransformSamplers = [GLTFTransformSampler]()
            var minTime: Float = 0
            var maxTime: Float = 0
            var sampleInterval: Float = 1 / 30.0
        }
        var jointAnimation = AnimatedJointData()
        var animations = [AnimationDefinition]()
        for (_, channels) in groupedChannels {
            if let _ = channels.first(where: { $0.target.path == GLTFAnimationPath.weights.rawValue }), channels.count == 1 {
                continue // TODO: Implement morph target animation
            }
            guard let targetNode = channels.first?.target.node else {
                continue // Can't create an animation without at least one channel and a target
            }
            let translationChannel = channels.first { $0.target.path == GLTFAnimationPath.translation.rawValue }
            let rotationChannel = channels.first { $0.target.path == GLTFAnimationPath.rotation.rawValue }
            let scaleChannel = channels.first { $0.target.path == GLTFAnimationPath.scale.rawValue }
            let transformSampler = GLTFTransformSampler(target: targetNode,
                                                        translationChannel: translationChannel,
                                                        rotationChannel: rotationChannel,
                                                        scaleChannel: scaleChannel,
                                                        maximumSampleInterval: 1 / 30.0) // TODO: Make sample interval an option
            if targetNode.isJoint {
                guard let jointName = targetNode.name else {
                    throw ViewerModelError.invalidModel("Animated joints must have names")
                }
                jointAnimation.jointNames.append(jointName)
                jointAnimation.jointTransformSamplers.append(transformSampler)
                jointAnimation.minTime = min(jointAnimation.minTime, transformSampler.startTime)
                jointAnimation.maxTime = max(jointAnimation.maxTime, transformSampler.endTime)
                jointAnimation.sampleInterval = min(jointAnimation.sampleInterval, transformSampler.recommendedSampleInterval)
            } else {
                try reserveFrames(from: transformSampler.startTime, through: transformSampler.endTime,
                                  step: transformSampler.recommendedSampleInterval, tracks: 1)
                let frames = try stride(from: transformSampler.startTime,
                                    through: transformSampler.endTime,
                                    by: transformSampler.recommendedSampleInterval).map
                {
                    try Task.checkCancellation()
                    return transformSampler.transform(at: $0)
                }
                let sampledAnimation = SampledAnimation(frames: frames,
                                                        tweenMode: transformSampler.hasStepChannel ? .hold : .linear,
                                                        frameInterval: transformSampler.recommendedSampleInterval,
                                                        bindTarget: targetNode.bindPath.transform,
                                                        delay: TimeInterval(transformSampler.startTime))
                animations.append(sampledAnimation)
            }
        }
        if !jointAnimation.jointNames.isEmpty {
            try reserveFrames(from: jointAnimation.minTime, through: jointAnimation.maxTime,
                              step: jointAnimation.sampleInterval, tracks: jointAnimation.jointNames.count)
            var jointTransforms = [JointTransforms]()
            for t in stride(from: jointAnimation.minTime, through: jointAnimation.maxTime, by: jointAnimation.sampleInterval) {
                try Task.checkCancellation()
                let sampledTransforms = zip(jointAnimation.jointNames, jointAnimation.jointTransformSamplers).map { jointName, transformSampler -> Transform in
                    var jointTransform = transformSampler.transform(at: t)
                    if let ancestorTransform = skeletonTransformsByJointName[jointName] {
                        jointTransform = Transform(matrix: ancestorTransform.matrix * jointTransform.matrix)
                    }
                    return jointTransform
                }
                jointTransforms.append(JointTransforms(sampledTransforms))
            }
            let delay = TimeInterval(jointAnimation.minTime)

            var animatedSkeletonIDs = Set</*MeshResource.Skeleton.ID*/String>()
            for jointName in jointAnimation.jointNames {
                if let skeletonIDs = skeletonIDsByJointName[jointName] {
                    animatedSkeletonIDs.formUnion(skeletonIDs)
                }
            }
            let animatedBindPaths = animatedSkeletonIDs.compactMap { pathsForSkeletonIDs[$0] }
            for bindPath in animatedBindPaths {
                let skeletalAnimation = SampledAnimation(jointNames: jointAnimation.jointNames,
                                                         frames: jointTransforms,
                                                         tweenMode: .linear, // TODO: Support .hold?
                                                         frameInterval: jointAnimation.sampleInterval,
                                                         bindTarget: bindPath.jointTransforms,
                                                         delay: delay)
                animations.append(skeletalAnimation)
            }
        }

        let groupAnimation = AnimationGroup(group: animations, name: name)
        return try await MainActor.run { try AnimationResource.generate(with: groupAnimation) }
    }

    func platformColor(for vector: simd_float4) -> PlatformColor {
#if os(macOS)
        let components = [CGFloat(vector.x), CGFloat(vector.y), CGFloat(vector.z), CGFloat(vector.w)]
        let color = NSColor(colorSpace: colorSpace, components: components, count: components.count)
        return color
#else
        let components = [CGFloat(vector.x), CGFloat(vector.y), CGFloat(vector.z), CGFloat(vector.w)]
        // TODO: Use proper color space (linear sRGB)
        let color = UIColor(red: components[0], green: components[1], blue: components[2], alpha: components[3])
        return color
#endif
    }
}

#endif // compiler >=5.6

#endif // !tvOS
