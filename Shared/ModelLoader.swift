import Foundation
import RealityKit
import GLTFKit2

/// .glb を読み込み、ビューア表示用に整えた Entity を返す (appex とアプリで共用)。
/// 失敗時はそのまま throw する (Fail Fast)。
@MainActor
func loadViewerEntity(from url: URL) async throws -> Entity {
    try await loadViewerEntity(from: url, progress: nil)
}

enum ModelLoadStage: Sendable {
    case preflight, parsing, conversion, sanitization, framing, finished
    case convertedNodes(Int, total: Int)

    var label: String {
        switch self {
        case .preflight: String(localized: "Checking model…")
        case .parsing: String(localized: "Reading model…")
        case .conversion: String(localized: "Building scene…")
        case .convertedNodes(let count, let total): String(localized: "Building scene… (\(count) of \(total) nodes)")
        case .sanitization, .framing, .finished: String(localized: "Preparing preview…")
        }
    }
}

@MainActor
func loadViewerEntity(from url: URL, progress: (@Sendable (ModelLoadStage) -> Void)?) async throws -> Entity {
    let entity = try await ViewerGLTFRealityKitLoader.load(from: url, progress: progress)
    return try finishViewerEntity(entity, progress: progress)
}

@MainActor
func finishViewerEntity(_ entity: Entity, progress: (@Sendable (ModelLoadStage) -> Void)?) throws -> Entity {
    try Task.checkCancellation()
    // glTF 内蔵カメラはズームを打ち消すため除去 (カメラはビュー側で制御する)
    progress?(.sanitization)
    removeCameras(from: entity)
    progress?(.framing)
    let bounds = entity.visualBounds(relativeTo: nil)
    let framing = framingTransform(center: bounds.center, extents: bounds.extents)
    entity.scale = SIMD3<Float>(repeating: framing.scale)
    entity.position = framing.translation
    progress?(.finished)
    return entity
}
