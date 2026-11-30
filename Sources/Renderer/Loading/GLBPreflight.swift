import CoreFoundation
import Foundation

func sparseIndex(_ bytes: UnsafeRawBufferPointer, at offset: Int, width: Int) -> Int {
    switch width {
    case 1: return Int(bytes[offset])
    case 2: return Int(UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt16.self)))
    default: return Int(UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
    }
}

/// Validate container boundaries and the data consumed by the native converter
/// before GLTFKit2 constructs or traverses its object graph. This is a focused
/// safety check, not a complete implementation of the glTF specification.
enum GLBPreflight {
    @discardableResult
    static func validate(url: URL, budget: ModelLoadBudget = ModelLoadBudget()) throws -> [String: Any] {
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        try budget.reserve(ram: Double(size) * 2)
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        return try validatedContents(data: data, baseURL: url, budget: budget).document
    }

    static func validate(data: Data, baseURL: URL, budget: ModelLoadBudget = ModelLoadBudget()) throws {
        _ = try validatedContents(data: data, baseURL: baseURL, budget: budget)
    }

    static func validatedContents(data: Data, baseURL: URL, budget: ModelLoadBudget) throws
        -> (document: [String: Any], binary: Range<Int>?) {
        func fail(_ reason: LocalizedStringResource) -> ViewerModelError { .invalidModel(reason) }
        func word(_ offset: Int) -> Int {
            Int(data.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) })
        }
        guard data.count >= 20, word(0) == 0x46546C67, word(4) == 2,
              word(8) == data.count else { throw fail("Invalid GLB header") }
        var offset = 12
        var json: Data?
        var binary: Data?
        var binaryRange: Range<Int>?
        while offset < data.count {
            guard data.count - offset >= 8 else { throw fail("Truncated chunk header") }
            let length = word(offset), kind = word(offset + 4)
            guard length % 4 == 0, length <= data.count - offset - 8 else {
                throw fail("Invalid GLB chunk length")
            }
            guard offset != 12 || kind == 0x4E4F534A else { throw fail("Missing first JSON chunk") }
            let payload = (offset + 8)..<(offset + 8 + length)
            switch kind {
            case 0x4E4F534A:
                guard json == nil else { throw fail("Duplicate JSON chunk") }
                try budget.reserve(ram: Double(length) * 8)
                json = data[payload]
            case 0x004E4942:
                guard binary == nil, json != nil else { throw fail("Invalid binary chunk order") }
                binaryRange = payload
                binary = data[payload]
            default: break // glTF permits readers to ignore unknown chunk types.
            }
            offset += 8 + length
        }
        guard let json, let document = try JSONSerialization.jsonObject(with: json) as? [String: Any],
              let asset = document["asset"] as? [String: Any], asset["version"] as? String == "2.0" else {
            throw fail("Invalid glTF JSON")
        }

        func integer(_ value: Any?, _ context: String, default fallback: Int? = nil) throws -> Int {
            if value == nil, let fallback { return fallback }
            guard let number = value as? NSNumber,
                  CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue.isFinite, number.doubleValue >= 0,
                  number.doubleValue < Double(Int.max),
                  number.doubleValue.rounded(.towardZero) == number.doubleValue else {
                throw fail("Invalid integer in \(context)")
            }
            return number.intValue
        }
        func objects(_ key: String) throws -> [[String: Any]] {
            guard let value = document[key] else { return [] }
            guard let objects = value as? [[String: Any]] else { throw fail("Invalid \(key)") }
            return objects
        }
        func reference(_ value: Any?, count: Int, _ context: String) throws {
            guard let value else { return }
            guard try integer(value, context) < count else { throw fail("Invalid reference in \(context)") }
        }
        func references(_ value: Any?, count: Int, _ context: String) throws -> [Int] {
            guard let value else { return [] }
            guard let values = value as? [Any] else { throw fail("Invalid references in \(context)") }
            return try values.map {
                let index = try integer($0, context)
                guard index < count else { throw fail("Invalid reference in \(context)") }
                return index
            }
        }

        let buffers = try objects("buffers"), views = try objects("bufferViews")
        let accessors = try objects("accessors"), nodes = try objects("nodes")
        let scenes = try objects("scenes"), meshes = try objects("meshes")
        let cameras = try objects("cameras"), skins = try objects("skins")
        let images = try objects("images"), textures = try objects("textures")
        let samplers = try objects("samplers"), materials = try objects("materials")
        try reference(document["scene"], count: scenes.count, "scene")

        for key in ["extensionsUsed", "extensionsRequired"] where document[key] != nil {
            guard document[key] is [String] else { throw fail("Invalid \(key)") }
        }

        let meshopt = "EXT_meshopt_compression"
        let requiresMeshopt = (document["extensionsRequired"] as? [String])?.contains(meshopt) == true
        var bufferBytes: [Data?] = []
        // GLTFKit2 allocates the declared destinations when expanding compressed views.
        var remainingDecodeBytes = 512 * 1024 * 1024
        for (index, buffer) in buffers.enumerated() {
            let declared = try integer(buffer["byteLength"], "buffers.byteLength")
            if index > 0, buffer["uri"] == nil, requiresMeshopt {
                let ext = (buffer["extensions"] as? [String: Any])?[meshopt] as? [String: Any]
                if let flag = ext?["fallback"] {
                    guard let value = flag as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else {
                        throw fail("Invalid meshopt buffer")
                    }
                    if value.boolValue {
                        guard declared <= remainingDecodeBytes else { throw fail("Invalid meshopt buffer") }
                        remainingDecodeBytes -= declared
                    }
                }
                guard declared > 0 else { throw fail("Invalid meshopt buffer") }
                bufferBytes.append(nil)
                continue
            }
            let bytes: Data
            if let uri = buffer["uri"] as? String {
                try budget.reserve(ram: Double(declared) * 2)
                if uri.hasPrefix("data:"), let comma = uri.firstIndex(of: ","),
                   uri[..<comma].hasSuffix(";base64"),
                   let decoded = Data(base64Encoded: String(uri[uri.index(after: comma)...])) {
                    bytes = decoded
                } else if let resource = URL(string: uri, relativeTo: baseURL)?.absoluteURL,
                          resource.isFileURL {
                    let actual = try resource.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? declared
                    if actual > declared { try budget.reserve(ram: Double(actual - declared)) }
                    bytes = try Data(contentsOf: resource, options: .mappedIfSafe)
                } else { throw fail("Unsupported buffer URI") }
            } else {
                guard index == 0, let binary, binary.count - declared <= 3 else {
                    throw fail("Missing or mismatched binary buffer")
                }
                bytes = binary
            }
            guard declared > 0, declared <= bytes.count else { throw fail("Truncated binary buffer") }
            bufferBytes.append(bytes)
        }
        for view in views {
            let buffer = try integer(view["buffer"], "bufferViews.buffer")
            guard buffer < buffers.count else { throw fail("Invalid buffer reference") }
            let start = try integer(view["byteOffset"], "bufferViews.byteOffset", default: 0)
            let length = try integer(view["byteLength"], "bufferViews.byteLength")
            let available = try integer(buffers[buffer]["byteLength"], "buffers.byteLength")
            let stride = try integer(view["byteStride"], "bufferViews.byteStride", default: 0)
            guard length > 0, start <= available, length <= available - start,
                  stride == 0 || (stride >= 4 && stride <= 252 && stride % 4 == 0) else {
                throw fail("Buffer view exceeds its buffer or has an invalid stride")
            }
            if let compression = (view["extensions"] as? [String: Any])?[meshopt] {
                guard let ext = compression as? [String: Any] else { throw fail("Invalid meshopt buffer") }
                let source = try integer(ext["buffer"], "meshopt.buffer")
                let offset = try integer(ext["byteOffset"], "meshopt.byteOffset", default: 0)
                let compressedLength = try integer(ext["byteLength"], "meshopt.byteLength")
                let step = try integer(ext["byteStride"], "meshopt.byteStride")
                let count = try integer(ext["count"], "meshopt.count")
                guard source < buffers.count, bufferBytes[source] != nil else { throw fail("Invalid meshopt buffer") }
                let sourceLength = try integer(buffers[source]["byteLength"], "buffers.byteLength")
                guard offset <= sourceLength, compressedLength > 0, compressedLength <= sourceLength - offset,
                      step > 0, count == length / step, length % step == 0, stride == 0 || stride == step else {
                    throw fail("Invalid meshopt buffer")
                }
                let bufferExtension = (buffers[buffer]["extensions"] as? [String: Any])?[meshopt] as? [String: Any]
                // The native reader shares marked virtual destinations. All other
                // compressed views receive their own decoded allocation.
                if bufferBytes[buffer] != nil || bufferExtension?["fallback"] as? Bool != true {
                    guard length <= remainingDecodeBytes else { throw fail("Invalid meshopt buffer") }
                    remainingDecodeBytes -= length
                }
                guard ext["filter"] == nil || ext["filter"] is String else { throw fail("Invalid meshopt buffer") }
                let filter = ext["filter"] as? String ?? "NONE"
                switch ext["mode"] as? String {
                case "ATTRIBUTES":
                    guard step <= 256, step % 4 == 0 else { throw fail("Invalid meshopt buffer") }
                    switch filter {
                    case "NONE", "EXPONENTIAL": break
                    case "OCTAHEDRAL" where step == 4 || step == 8: break
                    case "QUATERNION" where step == 8: break
                    default: throw fail("Invalid meshopt buffer")
                    }
                case "TRIANGLES" where count % 3 == 0, "INDICES":
                    guard filter == "NONE", step == 2 || step == 4 else { throw fail("Invalid meshopt buffer") }
                default: throw fail("Invalid meshopt buffer")
                }
            } else if bufferBytes[buffer] == nil {
                throw fail("Invalid meshopt buffer")
            }
        }
        let componentSizes = [5120: 1, 5121: 1, 5122: 2, 5123: 2, 5125: 4, 5126: 4]
        let dimensions = ["SCALAR": 1, "VEC2": 2, "VEC3": 3, "VEC4": 4,
                          "MAT2": 4, "MAT3": 9, "MAT4": 16]
        for accessor in accessors {
            try Task.checkCancellation()
            let component = try integer(accessor["componentType"], "accessors.componentType")
            guard let componentSize = componentSizes[component], let type = accessor["type"] as? String,
                  let components = dimensions[type] else { throw fail("Invalid accessor type") }
            let count = try integer(accessor["count"], "accessors.count")
            guard count > 0 else { throw fail("Empty accessor") }
            var elementSize = components * componentSize
            if type == "MAT2" || type == "MAT3" {
                let columns = type == "MAT2" ? 2 : 3
                elementSize = ((columns * componentSize + 3) / 4 * 4) * columns
            }
            func validateStorage(_ storage: [String: Any], count: Int, size: Int,
                                 alignment: Int, sparse: Bool, checkFloats: Bool) throws -> (Data, Int)? {
                let index = try integer(storage["bufferView"], "accessors.bufferView")
                guard index < views.count else { throw fail("Invalid accessor buffer view") }
                let view = views[index]
                let length = try integer(view["byteLength"], "bufferViews.byteLength")
                let start = try integer(storage["byteOffset"], "accessors.byteOffset", default: 0)
                let stride = try integer(view["byteStride"], "bufferViews.byteStride", default: size)
                let offset = try integer(view["byteOffset"], "bufferViews.byteOffset", default: 0)
                guard start <= length, size <= length - start, stride >= size,
                      count - 1 <= (length - start - size) / stride,
                      start % alignment == 0, offset % alignment == 0,
                      !sparse || (view["byteStride"] == nil && view["target"] == nil) else {
                    throw fail("Accessor exceeds its buffer view or has invalid alignment")
                }
                if (view["extensions"] as? [String: Any])?[meshopt] != nil { return nil }
                let buffer = try integer(view["buffer"], "bufferViews.buffer")
                guard let data = bufferBytes[buffer] else { throw fail("Invalid meshopt buffer") }
                if checkFloats {
                    try data.withUnsafeBytes { raw in
                        for element in 0..<count {
                            if element.isMultiple(of: 4096) { try Task.checkCancellation() }
                            for channel in 0..<components {
                                let bits = raw.loadUnaligned(fromByteOffset: offset + start + element * stride + channel * 4, as: UInt32.self)
                                guard Float(bitPattern: UInt32(littleEndian: bits)).isFinite else {
                                    throw fail("Nonfinite accessor data")
                                }
                            }
                        }
                    }
                }
                return (data, offset + start)
            }
            if accessor["bufferView"] != nil {
                _ = try validateStorage(accessor, count: count, size: elementSize,
                                        alignment: componentSize, sparse: false, checkFloats: component == 5126)
            }
            if let value = accessor["sparse"] {
                guard let sparse = value as? [String: Any], let indices = sparse["indices"] as? [String: Any],
                      let values = sparse["values"] as? [String: Any],
                      accessor["bufferView"] != nil || accessor["byteOffset"] == nil else {
                    throw fail("Invalid sparse accessor")
                }
                let overrides = try integer(sparse["count"], "sparse.count")
                let indexType = try integer(indices["componentType"], "sparse.indices.componentType")
                guard overrides > 0, overrides <= count, count <= Int(Int32.max),
                      [5121, 5123, 5125].contains(indexType), let width = componentSizes[indexType] else {
                    throw fail("Invalid sparse accessor")
                }
                try budget.reserve(ram: Double(count) * Double(elementSize + components * 4))
                if let (data, offset) = try validateStorage(indices, count: overrides, size: width,
                                                            alignment: width, sparse: true, checkFloats: false) {
                    try data.withUnsafeBytes { raw in
                        var previous = -1
                        for i in 0..<overrides {
                            if i.isMultiple(of: 4096) { try Task.checkCancellation() }
                            let index = sparseIndex(raw, at: offset + i * width, width: width)
                            guard index > previous, index < count else { throw fail("Invalid sparse accessor") }
                            previous = index
                        }
                    }
                }
                _ = try validateStorage(values, count: overrides, size: elementSize,
                                        alignment: componentSize, sparse: true, checkFloats: component == 5126)
            }
        }

        var children: [[Int]] = []
        var parentCount = Array(repeating: 0, count: nodes.count)
        for node in nodes {
            let indices = try references(node["children"], count: nodes.count, "nodes.children")
            children.append(indices)
            for child in indices {
                parentCount[child] += 1
                guard parentCount[child] <= 1 else { throw fail("Node has multiple parents") }
            }
            try reference(node["mesh"], count: meshes.count, "nodes.mesh")
            try reference(node["camera"], count: cameras.count, "nodes.camera")
            try reference(node["skin"], count: skins.count, "nodes.skin")
            for (key, size) in [("matrix", 16), ("translation", 3), ("rotation", 4), ("scale", 3)] {
                if let value = node[key] {
                    guard let numbers = value as? [NSNumber], numbers.count == size,
                          numbers.allSatisfy({ CFGetTypeID($0) != CFBooleanGetTypeID() && Float($0.doubleValue).isFinite }) else {
                        throw fail("Invalid node transform")
                    }
                }
            }
        }
        // Iterative traversal rejects cycles before recursive native conversion.
        var visited = 0
        var stack = nodes.indices.filter { parentCount[$0] == 0 }.map { ($0, 0) }
        while let (node, depth) = stack.popLast() {
            guard depth <= 128 else { throw fail("Node hierarchy exceeds 128 levels") }
            visited += 1
            for child in children[node] { stack.append((child, depth + 1)) }
        }
        guard visited == nodes.count else { throw fail("Cyclic node hierarchy") }
        for scene in scenes {
            let roots = try references(scene["nodes"], count: nodes.count, "scenes.nodes")
            guard roots.allSatisfy({ parentCount[$0] == 0 }) else { throw fail("Scene contains a non-root node") }
        }
        for mesh in meshes {
            guard let primitives = mesh["primitives"] as? [[String: Any]] else { throw fail("Invalid mesh primitives") }
            for primitive in primitives {
                guard let attributes = primitive["attributes"] as? [String: Any] else { throw fail("Invalid mesh attributes") }
                for value in attributes.values { try reference(value, count: accessors.count, "primitives.attributes") }
                if let targets = primitive["targets"] {
                    guard let targets = targets as? [[String: Any]] else { throw fail("Invalid morph targets") }
                    for target in targets {
                        for value in target.values { try reference(value, count: accessors.count, "primitives.targets") }
                    }
                }
                try reference(primitive["indices"], count: accessors.count, "primitives.indices")
                try reference(primitive["material"], count: materials.count, "primitives.material")
                if let indices = primitive["indices"] {
                    let accessor = accessors[try integer(indices, "indices")]
                    guard accessor["type"] as? String == "SCALAR",
                          [5121, 5123, 5125].contains(try integer(accessor["componentType"], "accessors.componentType")) else {
                        throw fail("Invalid index accessor type")
                    }
                }
            }
        }
        // Each mesh instance expands its own vertex and index ranges. Count
        // instances and expanded vertices/indices even for compressed buffers.
        var meshBytes = [Double]()
        for mesh in meshes {
            var bytes = 0.0
            for primitive in mesh["primitives"] as? [[String: Any]] ?? [] {
                let attributes = primitive["attributes"] as? [String: Any]
                if let position = attributes?["POSITION"] as? Int {
                    let vertices = try integer(accessors[position]["count"], "accessors.count")
                    // Covers the packed vertex and the optional per-texture UV buffer.
                    bytes += Double(vertices) * 96
                    let indices = primitive["indices"] as? Int
                    let count = try indices.map { try integer(accessors[$0]["count"], "accessors.count") } ?? vertices
                    bytes += Double(count) * 4
                }
            }
            meshBytes.append(bytes)
        }
        let geometry = nodes.reduce(0.0) { $0 + (($1["mesh"] as? Int).map { meshBytes[$0] } ?? 0) }
        var pixels = 0.0
        for image in images {
            try Task.checkCancellation()
            try reference(image["bufferView"], count: views.count, "images.bufferView")
            if let index = image["bufferView"] as? Int {
                let view = views[index]
                let buffer = try integer(view["buffer"], "bufferViews.buffer")
                if let bytes = bufferBytes[buffer] {
                    let start = bytes.startIndex + (try integer(view["byteOffset"], "bufferViews.byteOffset", default: 0))
                    let length = try integer(view["byteLength"], "bufferViews.byteLength")
                    pixels += ModelLoadBudget.texturePixels(bytes[start..<start + length])
                }
            } else if let uri = image["uri"] as? String {
                if uri.hasPrefix("data:"), let comma = uri.firstIndex(of: ","),
                   let bytes = Data(base64Encoded: String(uri[uri.index(after: comma)...])) {
                    pixels += ModelLoadBudget.texturePixels(bytes)
                } else if let resource = URL(string: uri, relativeTo: baseURL)?.absoluteURL,
                          resource.isFileURL {
                    if let size = try? resource.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                        try budget.reserve(ram: Double(size))
                        if let bytes = try? Data(contentsOf: resource, options: .mappedIfSafe) {
                            pixels += ModelLoadBudget.texturePixels(bytes)
                        }
                    }
                }
            }
        }
        let decoded = 512 * 1024 * 1024 - remainingDecodeBytes
        // Allow for CPU staging, channel extraction and mipmapped GPU textures.
        try budget.reserve(ram: geometry * 2 + pixels * 16 + Double(decoded), gpu: geometry + pixels * 16)
        for texture in textures {
            try reference(texture["source"], count: images.count, "textures.source")
            if let avif = (texture["extensions"] as? [String: Any])?["EXT_texture_avif"] {
                guard let info = avif as? [String: Any], let source = info["source"] else {
                    throw fail("Missing AVIF image source")
                }
                try reference(source, count: images.count, "EXT_texture_avif.source")
            }
            try reference(texture["sampler"], count: samplers.count, "textures.sampler")
        }
        for material in materials {
            if let emission = material["emissiveFactor"] {
                guard let channels = emission as? [NSNumber], channels.count == 3,
                      channels.allSatisfy({ CFGetTypeID($0) != CFBooleanGetTypeID() && (0...1).contains($0.doubleValue) }) else {
                    throw fail("Invalid material emissive factor")
                }
            }
            var textureInfos = [material["normalTexture"], material["occlusionTexture"], material["emissiveTexture"]]
            if let pbr = material["pbrMetallicRoughness"] as? [String: Any] {
                textureInfos += [pbr["baseColorTexture"], pbr["metallicRoughnessTexture"]]
            }
            for value in textureInfos.compactMap({ $0 }) {
                guard let info = value as? [String: Any], info["index"] != nil else {
                    throw fail("Invalid material texture reference")
                }
                try reference(info["index"], count: textures.count, "textureInfo.index")
            }
        }
        for skin in skins {
            _ = try references(skin["joints"], count: nodes.count, "skins.joints")
            try reference(skin["skeleton"], count: nodes.count, "skins.skeleton")
            try reference(skin["inverseBindMatrices"], count: accessors.count, "skins.inverseBindMatrices")
        }
        for animation in try objects("animations") {
            guard let animationSamplers = animation["samplers"] as? [[String: Any]],
                  let channels = animation["channels"] as? [[String: Any]] else { throw fail("Invalid animation") }
            for sampler in animationSamplers {
                guard sampler["input"] != nil, sampler["output"] != nil else { throw fail("Missing animation accessor") }
                try reference(sampler["input"], count: accessors.count, "animations.samplers.input")
                try reference(sampler["output"], count: accessors.count, "animations.samplers.output")
            }
            for channel in channels {
                guard channel["sampler"] != nil, channel["target"] is [String: Any] else { throw fail("Invalid animation channel") }
                try reference(channel["sampler"], count: animationSamplers.count, "animations.channels.sampler")
                if let target = channel["target"] as? [String: Any] {
                    try reference(target["node"], count: nodes.count, "animations.channels.target.node")
                }
            }
        }
        return (document, binaryRange)
    }
}
