import AppKit
import ScreenCaptureKit
import SwiftUI
import XCTest

final class PreviewLifecycleTests: XCTestCase {
    @MainActor
    func testMetalPreviewDrawsAfterAttachmentAndReplacement() async throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("TestAssets/Fuzz/valid_triangle.glb")
        let url = ProcessInfo.processInfo.environment["GLB_PREVIEW_MODEL"].map(URL.init(fileURLWithPath:)) ?? fixture
        let controller = PreviewViewController()
        let window = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        for index in 0..<4 {
            if index.isMultiple(of: 2) {
                window.contentViewController = nil
                controller.view.frame = .zero
            }
            try await controller.preparePreviewOfFile(at: url)
            let host = try XCTUnwrap(controller.view.subviews.first as? NSHostingView<ModelLoadContent>)
            guard case .direct = host.rootView.session.phase else { return XCTFail("Expected Metal preview") }
            window.contentViewController = controller
            window.setContentSize(index.isMultiple(of: 2) ? CGSize(width: 800, height: 600) : CGSize(width: 300, height: 400))
            window.orderFront(nil)
            let deadline = ContinuousClock.now + .seconds(3)
            var visible = false
            repeat {
                try await Task.sleep(for: .milliseconds(100))
                let content = try await SCShareableContent.currentProcess
                guard let surface = content.windows.first(where: { $0.windowID == window.windowNumber }) else { continue }
                let config = SCStreamConfiguration()
                config.width = 128
                config.height = 128
                config.showsCursor = false
                config.ignoreShadowsSingleWindow = true
                let image = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: surface), configuration: config)
                let pixels = NSBitmapImageRep(cgImage: image)
                func brightness(_ x: Int, _ y: Int) -> CGFloat {
                    pixels.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB)?.redComponent ?? 0
                }
                let background = brightness(5, 64)
                visible = (32..<96).contains { x in abs(brightness(x, 64) - background) > 0.08 }
            } while !visible && ContinuousClock.now < deadline
            XCTAssertTrue(visible, "Missing model pixels after presentation \(index)")
        }
    }

    private var control: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("TestAssets/Fuzz/valid_triangle.glb")
    }

    @MainActor
    func testReplacingRealModelsReleasesPreviousPreview() async throws {
        let controller = PreviewViewController()
        weak var previous: DirectModelPreview?
        for _ in 0..<4 {
            try await controller.preparePreviewOfFile(at: control)
            XCTAssertNil(previous)
            let host = try XCTUnwrap(controller.view.subviews.first as? NSHostingView<ModelLoadContent>)
            guard case .direct(let preview) = host.rootView.session.phase else { return XCTFail("Expected model") }
            previous = preview
        }
    }

    @MainActor
    func testFailedReplacementClearsPreviousPreview() async throws {
        let controller = PreviewViewController()
        try await controller.preparePreviewOfFile(at: control)
        controller.previewLoader = { _, _ in throw CocoaError(.fileReadCorruptFile) }
        do {
            try await controller.preparePreviewOfFile(at: URL(fileURLWithPath: "/bad.glb"))
            XCTFail("Expected load failure")
        } catch {
            XCTAssertTrue(controller.view.subviews.isEmpty)
        }
    }

    @MainActor
    func testOlderCompletionCannotReplaceLatestPreview() async throws {
        let loader = DeferredLoader()
        let controller = PreviewViewController()
        controller.previewLoader = loader.load
        let first = Task { try await controller.preparePreviewOfFile(at: URL(fileURLWithPath: "/a.glb")) }
        await loader.waitUntilStarted("a.glb")
        let second = Task { try await controller.preparePreviewOfFile(at: URL(fileURLWithPath: "/b.glb")) }
        await loader.waitUntilStarted("b.glb")
        let retired = expectation(description: "superseded loader exited")
        loader.onReturn = { if $0 == "a.glb" { retired.fulfill() } }
        let latestModel = try await loadPreview(control) { _ in }
        loader.complete("b.glb", with: latestModel)
        try await second.value
        loader.complete("a.glb", with: try await loadPreview(control) { _ in })
        do {
            try await first.value
            XCTFail("Expected obsolete request cancellation")
        } catch is CancellationError {}
        await fulfillment(of: [retired], timeout: 2)
        XCTAssertTrue(loader.cancelledOnReturn.contains("a.glb"))
        XCTAssertFalse(loader.cancelledOnReturn.contains("b.glb"))
        let installed = try XCTUnwrap(controller.view.subviews.first as? NSHostingView<ModelLoadContent>)
        XCTAssertEqual(controller.view.subviews.count, 1)
        guard case .direct(let model) = installed.rootView.session.phase else { return XCTFail("Expected model") }
        XCTAssertTrue(model === latestModel)
    }

    @MainActor
    func testCancelledLoadCannotInstallPreview() async throws {
        let loader = DeferredLoader()
        let controller = PreviewViewController()
        controller.previewLoader = loader.load
        let task = Task { try await controller.preparePreviewOfFile(at: URL(fileURLWithPath: "/a.glb")) }
        await loader.waitUntilStarted("a.glb")
        task.cancel()
        loader.complete("a.glb", with: try await loadPreview(control) { _ in })
        do {
            try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
        XCTAssertTrue(controller.view.subviews.isEmpty)
    }

    @MainActor
    func testDisappearanceInvalidatesPendingLoad() async throws {
        let loader = DeferredLoader()
        let controller = PreviewViewController()
        controller.previewLoader = loader.load
        let task = Task { try await controller.preparePreviewOfFile(at: URL(fileURLWithPath: "/a.glb")) }
        await loader.waitUntilStarted("a.glb")
        controller.viewDidDisappear()
        loader.complete("a.glb", with: try await loadPreview(control) { _ in })
        do {
            try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
        XCTAssertTrue(controller.view.subviews.isEmpty)
    }
}

@MainActor
private final class DeferredLoader {
    var onReturn: ((String) -> Void)?
    private(set) var cancelledOnReturn: Set<String> = []
    private var requests: [String: CheckedContinuation<DirectModelPreview, Error>] = [:]
    private var waiters: [String: CheckedContinuation<Void, Never>] = [:]

    func load(_ url: URL, progress: ModelLoadReporter) async throws -> DirectModelPreview {
        defer {
            if Task.isCancelled { cancelledOnReturn.insert(url.lastPathComponent) }
            onReturn?(url.lastPathComponent)
        }
        return try await withCheckedThrowingContinuation { continuation in
            requests[url.lastPathComponent] = continuation
            waiters.removeValue(forKey: url.lastPathComponent)?.resume()
        }
    }

    func waitUntilStarted(_ name: String) async {
        if requests[name] != nil { return }
        await withCheckedContinuation { waiters[name] = $0 }
    }

    func complete(_ name: String, with entity: DirectModelPreview) {
        requests.removeValue(forKey: name)!.resume(returning: entity)
    }
}
