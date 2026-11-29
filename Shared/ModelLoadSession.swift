import RealityKit
import SwiftUI

typealias ModelLoadReporter = @Sendable (ModelLoadStage) -> Void
typealias PreviewEntityLoader = @MainActor (URL, ModelLoadReporter?) async throws -> Entity

@MainActor @Observable
final class ModelLoadSession {
    enum Phase {
        case waiting, loading, cancelled
        case loaded(Entity), direct(DirectModelPreview), failed(Error)
    }

    private let url: URL
    private(set) var phase = Phase.waiting
    private(set) var stage = ModelLoadStage.preflight
    let presentable: AsyncStream<Void>
    private let ready: AsyncStream<Void>.Continuation
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var delay: Task<Void, Never>?

    init(url: URL, loader: PreviewEntityLoader? = nil) {
        self.url = url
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
                if let loader {
                    result = .loaded(try await loader(url, report))
                } else {
                    result = try await loadPreview(url, progress: report)
                }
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

    func recoverPresentation(_ preview: DirectModelPreview) {
        guard case .direct(let current) = phase, current === preview else { return }
        phase = .loading
        let url = self.url
        worker = Task { [weak self] in
            do {
                let entity = try await loadViewerEntity(from: url)
                try Task.checkCancellation()
                self?.phase = .loaded(entity)
            } catch {
                if !Task.isCancelled { self?.phase = .failed(error) }
            }
        }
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
    @State private var transform = ModelTransformController()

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
            DirectPreviewContent(preview: preview, transform: transform) { session.recoverPresentation(preview) }
        case .loaded(let entity):
            ModelPreviewView(modelEntity: entity, transform: transform)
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
