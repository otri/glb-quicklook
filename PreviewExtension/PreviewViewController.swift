import Cocoa
import OSLog
import QuickLookUI
import RealityKit
import SwiftUI

@MainActor
class PreviewViewController: NSViewController, QLPreviewingController {

    private static let logger = Logger(subsystem: "jp.trapple.GLBQuickLook", category: "preview")

    // Internal seam for deterministic request ordering in lifecycle tests.
    var entityLoader: PreviewEntityLoader = loadViewerEntity
    private var pendingLoad: ModelLoadSession?
    private var loadingView: NSView?
    private var requestID: UUID?
    private var hostingView: NSHostingView<ModelPreviewView>?

    private func clearPreview() {
        if let hostingView {
            hostingView.rootView.transform.groundShadow.cancel()
            hostingView.rootView.transform.root.children.removeAll()
            hostingView.removeFromSuperview()
        }
        hostingView = nil
        loadingView?.removeFromSuperview()
        loadingView = nil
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
        let load = ModelLoadSession(url: url, loader: entityLoader)
        pendingLoad = load
        // Finder can display the remote view only once preparePreview returns.
        // Fast failures still use Finder’s normal fallback. Slow loads finish
        // inside the presented view so their progress and Cancel are interactive.
        await withTaskCancellationHandler {
            for await _ in load.presentable {}
        } onCancel: {
            Task { @MainActor in load.cancel() }
        }
        try Task.checkCancellation()
        guard requestID == request else { throw CancellationError() }
        let entity: Entity
        switch load.phase {
        case .loaded(let result):
            entity = result
            pendingLoad = nil
        case .failed(ViewerModelError.insufficientMemory), .failed(ViewerModelError.insufficientGraphicsMemory), .loading:
            let host = NSHostingView(rootView: ModelLoadContent(session: load))
            host.frame = view.bounds
            host.autoresizingMask = [.width, .height]
            view.addSubview(host)
            loadingView = host
            return
        case .failed(let error):
            pendingLoad = nil
            Self.logger.error("GLB load failed for \(url.lastPathComponent, privacy: .public): \(error, privacy: .public)")
            throw error
        case .cancelled, .waiting: throw CancellationError()
        }
        let hostingView = NSHostingView(
            rootView: ModelPreviewView(modelEntity: entity, transform: ModelTransformController()))
        hostingView.frame = view.bounds
        hostingView.autoresizingMask = [.width, .height]
        view.addSubview(hostingView)
        self.hostingView = hostingView
    }
}
