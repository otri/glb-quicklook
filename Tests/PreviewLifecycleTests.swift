import AppKit
import RealityKit
import SwiftUI
import XCTest

final class PreviewLifecycleTests: XCTestCase {
    @MainActor
    func testReplacementRetiresOldViewAndResetsTransform() async throws {
        let controller = PreviewViewController()
        controller.entityLoader = { _, _ in Entity() }
        try await controller.preparePreviewOfFile(at: URL(fileURLWithPath: "/a.glb"))
        let oldView = try XCTUnwrap(controller.view.subviews.first as? NSHostingView<ModelPreviewView>)
        let oldTransform = oldView.rootView.transform
        oldTransform.root.addChild(oldView.rootView.modelEntity)
        oldTransform.applyMagnification(delta: 2)

        try await controller.preparePreviewOfFile(at: URL(fileURLWithPath: "/b.glb"))
        let current = try XCTUnwrap(controller.view.subviews.first as? NSHostingView<ModelPreviewView>)
        XCTAssertEqual(controller.view.subviews.count, 1)
        XCTAssertNil(oldView.superview)
        XCTAssertTrue(oldTransform.root.children.isEmpty)
        XCTAssertFalse(current.rootView.transform === oldTransform)
        XCTAssertEqual(current.rootView.transform.zoom, 1)
    }

    @MainActor
    func testReplacingRealModelsReleasesPreviousPreview() async throws {
        let controller = PreviewViewController()
        let assets = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("TestAssets/Fuzz")
        weak var previousView: NSHostingView<ModelPreviewView>?
        weak var previousEntity: Entity?
        for name in ["valid_triangle", "nested_camera", "valid_triangle", "nested_camera"] {
            try await controller.preparePreviewOfFile(at: assets.appendingPathComponent(name + ".glb"))
            XCTAssertNil(previousView)
            XCTAssertNil(previousEntity)
            let current = try XCTUnwrap(controller.view.subviews.first as? NSHostingView<ModelPreviewView>)
            previousView = current
            previousEntity = current.rootView.modelEntity
        }
    }

    @MainActor
    func testFailedReplacementClearsPreviousPreview() async throws {
        let controller = PreviewViewController()
        controller.entityLoader = { _, _ in Entity() }
        try await controller.preparePreviewOfFile(at: URL(fileURLWithPath: "/a.glb"))
        controller.entityLoader = { _, _ in throw CocoaError(.fileReadCorruptFile) }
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
        controller.entityLoader = loader.load
        let first = Task { try await controller.preparePreviewOfFile(at: URL(fileURLWithPath: "/a.glb")) }
        await loader.waitUntilStarted("a.glb")
        let second = Task { try await controller.preparePreviewOfFile(at: URL(fileURLWithPath: "/b.glb")) }
        await loader.waitUntilStarted("b.glb")
        let retired = expectation(description: "superseded loader exited")
        loader.onReturn = { if $0 == "a.glb" { retired.fulfill() } }
        let latestEntity = Entity()
        loader.complete("b.glb", with: latestEntity)
        try await second.value
        loader.complete("a.glb", with: Entity())
        do {
            try await first.value
            XCTFail("Expected obsolete request cancellation")
        } catch is CancellationError {}
        await fulfillment(of: [retired], timeout: 2)
        XCTAssertTrue(loader.cancelledOnReturn.contains("a.glb"))
        XCTAssertFalse(loader.cancelledOnReturn.contains("b.glb"))
        let installed = try XCTUnwrap(controller.view.subviews.first as? NSHostingView<ModelPreviewView>)
        XCTAssertEqual(controller.view.subviews.count, 1)
        XCTAssertTrue(installed.rootView.modelEntity === latestEntity)
    }

    @MainActor
    func testCancelledLoadCannotInstallPreview() async throws {
        let loader = DeferredLoader()
        let controller = PreviewViewController()
        controller.entityLoader = loader.load
        let task = Task { try await controller.preparePreviewOfFile(at: URL(fileURLWithPath: "/a.glb")) }
        await loader.waitUntilStarted("a.glb")
        task.cancel()
        loader.complete("a.glb", with: Entity())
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
        controller.entityLoader = loader.load
        let task = Task { try await controller.preparePreviewOfFile(at: URL(fileURLWithPath: "/a.glb")) }
        await loader.waitUntilStarted("a.glb")
        controller.viewDidDisappear()
        loader.complete("a.glb", with: Entity())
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
    private var requests: [String: CheckedContinuation<Entity, Error>] = [:]
    private var waiters: [String: CheckedContinuation<Void, Never>] = [:]

    func load(_ url: URL, progress: ModelLoadReporter?) async throws -> Entity {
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

    func complete(_ name: String, with entity: Entity) {
        requests.removeValue(forKey: name)!.resume(returning: entity)
    }
}
