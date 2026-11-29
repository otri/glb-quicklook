import Foundation
import RealityKit
import GLTFKit2

// Historical viewer used by the RealityKit comparison harness.
@MainActor
func loadViewerEntity(from url: URL) async throws -> Entity {
    try await loadViewerEntity(from: url, progress: nil)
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

@MainActor
private func removeCameras(from entity: Entity) {
    entity.components.remove(PerspectiveCameraComponent.self)
    entity.components.remove(OrthographicCameraComponent.self)
    for child in entity.children {
        removeCameras(from: child)
    }
}
