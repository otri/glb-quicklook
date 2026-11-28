import Cocoa
import OSLog
import QuickLookUI
import RealityKit
import SwiftUI

@MainActor
class PreviewViewController: NSViewController, QLPreviewingController {

    private static let logger = Logger(subsystem: "jp.trapple.GLBQuickLook", category: "preview")

    // Internal seam for deterministic request ordering in lifecycle tests.
    var entityLoader: @MainActor (URL) async throws -> Entity = loadViewerEntity
    private var pendingLoad: Task<Entity, Error>?
    private var requestID: UUID?
    private var hostingView: NSHostingView<ModelPreviewView>?

    private func clearPreview() {
        if let hostingView {
            hostingView.rootView.transform.groundShadow.cancel()
            hostingView.rootView.transform.root.children.removeAll()
            hostingView.removeFromSuperview()
        }
        hostingView = nil
    }

    override func viewDidDisappear() {
        super.viewDidDisappear()
        // Invalidate pending work. Keep an installed preview for temporary
        // disappearance; ARC releases it when the controller is retired.
        requestID = nil
        pendingLoad?.cancel()
        pendingLoad = nil
    }

    override func loadView() {
        view = NSView()
    }

    func preparePreviewOfFile(at url: URL) async throws {
        try Task.checkCancellation()
        pendingLoad?.cancel()
        let request = UUID()
        requestID = request
        clearPreview()
        // 失敗時はそのまま throw し、Quick Look 標準フォールバックに任せる (Fail Fast)
        let load = Task { [entityLoader] in
            try Task.checkCancellation()
            return try await entityLoader(url)
        }
        pendingLoad = load
        defer {
            if requestID == request { pendingLoad = nil }
        }
        let entity: Entity
        do {
            entity = try await withTaskCancellationHandler {
                try await load.value
            } onCancel: {
                load.cancel()
            }
            try Task.checkCancellation()
            guard requestID == request else { throw CancellationError() }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            guard requestID == request, !Task.isCancelled else { throw CancellationError() }
            Self.logger.error("GLB load failed for \(url.lastPathComponent, privacy: .public): \(error, privacy: .public)")
            throw error
        }
        let hostingView = NSHostingView(
            rootView: ModelPreviewView(modelEntity: entity, transform: ModelTransformController(),
                                       backgroundDefaults: .standard))
        hostingView.frame = view.bounds
        hostingView.autoresizingMask = [.width, .height]
        view.addSubview(hostingView)
        self.hostingView = hostingView
    }
}
