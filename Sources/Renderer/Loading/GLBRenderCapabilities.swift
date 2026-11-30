import Foundation

/// Renderer policy for an already preflighted document. The native reader opens the whole
/// document, but geometry conversion draws only the selected scene at its authored pose.
enum GLBRenderCapabilities {
    private typealias Object = [String: Any]
    private static let supportedExtensions: Set<String> = [
        "EXT_meshopt_compression", "EXT_texture_avif", "EXT_texture_webp",
        "KHR_mesh_quantization", "KHR_texture_basisu", "KHR_texture_transform"
    ]

    static func check(_ document: [String: Any]) throws {
        let required = Set(document["extensionsRequired"] as? [String] ?? [])
        if let missing = required.subtracting(supportedExtensions).sorted().first {
            throw GLBModelError("Unsupported required glTF extension: \(missing).")
        }

        let scenes = document["scenes"] as? [Object] ?? []
        let selected = document["scene"] as? Int ?? 0
        guard scenes.indices.contains(selected) else { throw GLBModelError("Missing model scene.") }
        let nodes = document["nodes"] as? [Object] ?? []
        let meshes = document["meshes"] as? [Object] ?? []
        let materials = document["materials"] as? [Object] ?? []
        let accessors = document["accessors"] as? [Object] ?? []
        var pending = scenes[selected]["nodes"] as? [Int] ?? []
        var checkedMeshes = Set<Int>()
        var checkedMaterials = Set<Int>()
        while let index = pending.popLast() {
            try Task.checkCancellation()
            let node = nodes[index]
            pending += node["children"] as? [Int] ?? []
            guard let mesh = node["mesh"] as? Int else { continue }
            guard node["skin"] == nil else { throw GLBModelError("Skinned meshes are not supported.") }
            guard checkedMeshes.insert(mesh).inserted else { continue }
            for primitive in meshes[mesh]["primitives"] as? [Object] ?? [] {
                guard (primitive["targets"] as? [Object] ?? []).isEmpty else {
                    throw GLBModelError("Morph targets are not supported.")
                }
                // Optional Draco may be ignored only when the ordinary accessors contain geometry.
                if (primitive["extensions"] as? Object)?["KHR_draco_mesh_compression"] != nil {
                    let attributes = primitive["attributes"] as? [String: Int] ?? [:]
                    var fallback = Array(attributes.values)
                    if let indices = primitive["indices"] as? Int { fallback.append(indices) }
                    guard attributes["POSITION"] != nil,
                          fallback.allSatisfy({ accessors[$0]["bufferView"] != nil }) else {
                        throw GLBModelError("Draco geometry has no core accessor fallback.")
                    }
                }
                guard let material = primitive["material"] as? Int,
                      checkedMaterials.insert(material).inserted else { continue }
                let emission = materials[material]["emissiveFactor"] as? [Double] ?? []
                guard emission.allSatisfy({ $0 == 0 }) else {
                    throw GLBModelError("Emissive materials are not supported.")
                }
            }
        }
    }
}
