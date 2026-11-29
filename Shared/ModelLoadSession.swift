import SwiftUI

typealias ModelLoadReporter = @Sendable (ModelLoadStage) -> Void
typealias PreviewLoader = (URL, ModelLoadReporter) async throws -> DirectModelPreview

@MainActor @Observable
final class ModelLoadSession {
    enum Phase {
        case waiting, loading, cancelled
        case direct(DirectModelPreview), failed(Error)
    }

    private(set) var phase = Phase.waiting
    private(set) var stage = ModelLoadStage.preflight
    let presentable: AsyncStream<Void>
    private let ready: AsyncStream<Void>.Continuation
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var delay: Task<Void, Never>?

    init(url: URL, loader: @escaping PreviewLoader = loadPreview) {
        (presentable, ready) = AsyncStream.makeStream()
        delay = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, let self else { return }
            phase = .loading
            ready.finish()
        }
        worker = Task { [weak self] in
            let result: Phase
            do {
                let report: ModelLoadReporter = { [weak self] stage in
                    Task { @MainActor in self?.stage = stage }
                }
                result = .direct(try await loader(url, report))
            } catch is CancellationError {
                result = .cancelled
            } catch {
                result = .failed(error)
            }
            guard let self, !Task.isCancelled else { return }
            phase = result
            delay?.cancel()
            ready.finish()
        }
    }

    func presentationFailed(_ preview: DirectModelPreview) {
        guard case .direct(let current) = phase, current === preview else { return }
        phase = .failed(GLBModelError("Metal could not present the model in this window."))
    }

    func cancel() {
        switch phase {
        case .waiting, .loading:
            worker?.cancel()
            delay?.cancel()
            phase = .cancelled
            ready.finish()
        default: break
        }
    }

    deinit {
        worker?.cancel()
        delay?.cancel()
        ready.finish()
    }
}

struct ModelLoadContent: View {
    let session: ModelLoadSession
    var handlesCameraReset = true
    @State private var transform = ModelTransformController(poseDefaults: PreviewPreferences.shared)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        switch session.phase {
        case .waiting: Color.clear
        case .loading:
            VStack(spacing: 12) {
                if case .convertedNodes(let count, let total) = session.stage, total > 0 {
                    ProgressView(value: Double(count), total: Double(total)) {
                        Text(session.stage.label)
                    }
                    .frame(maxWidth: 240)
                } else {
                    ProgressView(session.stage.label)
                }
                Button("Cancel") { session.cancel() }
            }
        case .direct(let preview):
            DirectPreviewContent(preview: preview, transform: transform,
                                 onDoubleClick: handlesCameraReset ? { transform.reset(animated: !reduceMotion) } : nil,
                                 unavailable: { session.presentationFailed(preview) })
        case .failed(let error):
            VStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 32))
                    .foregroundStyle(.secondary)
                Text("Couldn’t load the model")
                Text(error.localizedDescription).font(.caption).foregroundStyle(.secondary)
            }
            .padding(40)
        case .cancelled: Text("Loading cancelled.").foregroundStyle(.secondary)
        }
    }
}
