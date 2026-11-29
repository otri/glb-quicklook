import Cocoa
import QuickLookUI
import SwiftUI

@MainActor
class PreviewViewController: NSViewController, QLPreviewingController {

    // Internal seam for deterministic request ordering in lifecycle tests.
    var previewLoader: PreviewLoader = loadPreview
    private var pendingLoad: ModelLoadSession?
    private var loadingView: NSView?
    private var requestID: UUID?
    private func clearPreview() {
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
        let load = ModelLoadSession(url: url, loader: previewLoader)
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
        switch load.phase {
        case .cancelled, .waiting: throw CancellationError()
        case .failed(is GLBModelError), .failed(ViewerModelError.insufficientMemory),
             .failed(ViewerModelError.insufficientGraphicsMemory), .loading, .direct: break
        case .failed(let error): throw error
        }
        // Finder owns double-click to open the document in its registered viewer.
        let host = NSHostingView(rootView: ModelLoadContent(session: load, handlesCameraReset: false))
        host.frame = view.bounds
        host.autoresizingMask = [.width, .height]
        view.addSubview(host)
        loadingView = host
    }
}
