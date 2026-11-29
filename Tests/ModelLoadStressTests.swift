import SwiftUI
import XCTest

final class ModelLoadStressTests: XCTestCase {
    private var control: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("TestAssets/Fuzz/valid_triangle.glb")
    }

    @MainActor
    func testLowMemoryAndLowGraphicsBudgetRecoverWithNextLoad() async throws {
        for ramLimited in [true, false] {
            let capacity = ModelLoadCapacity(ram: ramLimited ? 1 : 1e9, gpu: ramLimited ? 1e9 : 1, unified: false)
            do {
                _ = try await preparePreview(control, budget: ModelLoadBudget { capacity }) { _ in }
                XCTFail("Expected resource refusal")
            } catch ViewerModelError.insufficientMemory {
                XCTAssertTrue(ramLimited)
            } catch ViewerModelError.insufficientGraphicsMemory {
                XCTAssertFalse(ramLimited)
            }
            let entity = try await loadPreview(control) { _ in }
            XCTAssertGreaterThan(entity.extents.x, 0)
        }
    }

    @MainActor
    func testFinderExplainsResourceRefusalAndAcceptsTheNextFile() async throws {
        let controller = PreviewViewController()
        controller.previewLoader = { _, _ in throw ViewerModelError.insufficientGraphicsMemory }
        try await controller.preparePreviewOfFile(at: control)
        let host = try XCTUnwrap(controller.view.subviews.first as? NSHostingView<ModelLoadContent>)
        guard case .failed(ViewerModelError.insufficientGraphicsMemory) = host.rootView.session.phase else {
            return XCTFail("Expected an inline graphics memory error")
        }
        controller.previewLoader = loadPreview
        try await controller.preparePreviewOfFile(at: control)
        let loaded = try XCTUnwrap(controller.view.subviews.first as? NSHostingView<ModelLoadContent>)
        guard case .direct = loaded.rootView.session.phase else { return XCTFail("Expected a Metal preview") }
    }

    @MainActor
    func testSlowFinderLoadPresentsProgressAndHonorsCancel() async throws {
        let controller = PreviewViewController()
        let stopped = expectation(description: "worker exited")
        controller.previewLoader = { _, report in
            defer { stopped.fulfill() }
            report(.parsing)
            try await Task.sleep(for: .seconds(30))
            return try await loadPreview(self.control) { _ in }
        }
        let start = ContinuousClock.now
        try await controller.preparePreviewOfFile(at: control)
        XCTAssertGreaterThanOrEqual(start.duration(to: .now), .seconds(1))
        let view = try XCTUnwrap(controller.view.subviews.first as? NSHostingView<ModelLoadContent>)
        let session = view.rootView.session
        guard case .loading = session.phase, case .parsing = session.stage else {
            return XCTFail("Expected visible progress while the loader is still running")
        }
        session.cancel()
        await fulfillment(of: [stopped], timeout: 2)
        guard case .cancelled = session.phase else { return XCTFail("Expected cancelled preview") }
        controller.previewLoader = loadPreview
        try await controller.preparePreviewOfFile(at: control)
        let loaded = try XCTUnwrap(controller.view.subviews.first as? NSHostingView<ModelLoadContent>)
        guard case .direct = loaded.rootView.session.phase else { return XCTFail("Expected a Metal preview") }
    }

    /// Opt-in via make stress-test. Both passes use the production loader.
    @MainActor
    func testLargeModelLoadAndCancel() async throws {
        guard let path = ProcessInfo.processInfo.environment["GLB_STRESS_MODEL"] else {
            throw XCTSkip("Run make stress-test to generate and load the large fixture")
        }
        let url = URL(fileURLWithPath: path)
        let start = ContinuousClock.now
        var lastTick = start
        var worstGap = Duration.zero
        let heartbeat = Task { @MainActor in
            while !Task.isCancelled {
                let now = ContinuousClock.now
                worstGap = max(worstGap, lastTick.duration(to: now))
                lastTick = now
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        defer { heartbeat.cancel() }
        let entity = try await loadPreview(url) { _ in }
        let finished = ContinuousClock.now
        XCTAssertGreaterThan(entity.extents.x, 0)
        worstGap = max(worstGap, lastTick.duration(to: finished))
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        print("Large GLB: load=\(start.duration(to: finished)), main-actor max tick gap=\(worstGap), peak process RSS=\(usage.ru_maxrss) bytes")
        XCTAssertLessThan(worstGap, .seconds(1))

        let stopped = expectation(description: "cancelled large loader exited")
        let (started, ready) = AsyncStream<Void>.makeStream()
        // On fast machines the whole file can finish before the one-second UI
        // delay. Cancel at conversion so this still exercises a real in-flight load.
        let session = ModelLoadSession(url: url) { url, report in
            defer { ready.finish(); stopped.fulfill() }
            return try await loadPreview(url) { stage in
                report(stage)
                if case .conversion = stage { ready.finish() }
            }
        }
        for await _ in started {}
        let cancelled = ContinuousClock.now
        session.cancel()
        await fulfillment(of: [stopped], timeout: 10)
        print("Large GLB: worker exit after cancel=\(cancelled.duration(to: .now))")
        guard case .cancelled = session.phase else { return XCTFail("Cancelled model was installed") }
        // Use the same large file with constrained capacities. This exercises
        // the refusal path without exhausting the test machine.
        for ramLimited in [true, false] {
            let capacity = ModelLoadCapacity(ram: ramLimited ? 512e6 : 8e9,
                                             gpu: ramLimited ? 8e9 : 512e6, unified: false)
            do {
                _ = try await preparePreview(url, budget: ModelLoadBudget { capacity }) { _ in }
                XCTFail("Expected the large model to exceed the budget")
            } catch ViewerModelError.insufficientMemory {
                XCTAssertTrue(ramLimited)
            } catch ViewerModelError.insufficientGraphicsMemory {
                XCTAssertFalse(ramLimited)
            }
        }
        let controller = PreviewViewController()
        try await controller.preparePreviewOfFile(at: control)
        let loaded = try XCTUnwrap(controller.view.subviews.first as? NSHostingView<ModelLoadContent>)
        guard case .direct = loaded.rootView.session.phase else { return XCTFail("Expected a Metal preview") }
    }
}
