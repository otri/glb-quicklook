import AppKit
import SwiftUI
import XCTest

final class DirectModelPreviewTests: XCTestCase {
    private let assets = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("TestAssets")

    @MainActor
    func testFinderPresentsKTX2AndRedrawsAfterResize() async throws {
        guard #available(macOS 26, *) else { throw XCTSkip("Requires Metal 4") }
        let controller = PreviewViewController()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 240, height: 180),
                              styleMask: .borderless, backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        window.contentViewController = controller
        window.setContentSize(.init(width: 240, height: 180))
        window.orderFront(nil)
        try await controller.preparePreviewOfFile(at: assets.appendingPathComponent("StaticKTX2.glb"))
        let host = try XCTUnwrap(controller.view.subviews.first as? NSHostingView<ModelLoadContent>)
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if case .direct(let preview) = host.rootView.session.phase, preview.hasPresentedFrame { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        guard case .direct(let preview) = host.rootView.session.phase else {
            return XCTFail("Expected the embedded Metal renderer")
        }
        XCTAssertTrue(preview.hasPresentedFrame, "Preview bounds \(host.bounds), drawable \(preview.layer.drawableSize), layer \(String(describing: preview.layer.superlayer))")
        let previous = preview.layer.drawableSize
        window.setContentSize(.init(width: 400, height: 220))
        controller.view.layoutSubtreeIfNeeded()
        let transform = ModelTransformController()
        transform.applyOrbit(deltaX: 18, deltaY: -4)
        transform.applyPan(deltaX: 2, deltaY: 7)
        transform.applyMagnification(delta: 0.2)
        XCTAssertTrue(preview.draw(camera: transform, light: true))
        XCTAssertNotEqual(previous, preview.layer.drawableSize)
        try await controller.preparePreviewOfFile(at: assets.appendingPathComponent("Fuzz/valid_triangle.glb"))
        XCTAssertTrue(controller.view.subviews.first is NSHostingView<ModelPreviewView>)
    }
}
