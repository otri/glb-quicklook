import AppKit
import SwiftUI
import IOSurface
import XCTest

final class DirectModelPreviewTests: XCTestCase {
    private let assets = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("TestAssets")

    @MainActor
    func testEmbeddedCameraDoesNotChangeModelFramingOrRenderedPixels() async throws {
        func frame(_ name: String) async throws -> Data {
            let preview = try await loadPreview(assets.appendingPathComponent("Fuzz/" + name + ".glb")) { _ in }
            let size = CGSize(width: 128, height: 128)
            let camera = ModelTransformController()
            camera.fit(extents: preview.extents, in: size)
            XCTAssertTrue(preview.draw(size: size, camera: camera, light: true))
            let surface = try XCTUnwrap(preview.frame)
            surface.lock(options: .readOnly, seed: nil)
            defer { surface.unlock(options: .readOnly, seed: nil) }
            var pixels = Data()
            for y in 0..<surface.height {
                pixels.append(Data(bytes: surface.baseAddress + y * surface.bytesPerRow, count: surface.width * 4))
            }
            return pixels
        }
        let control = try await frame("valid_triangle")
        let withCamera = try await frame("nested_camera")
        XCTAssertEqual(control, withCamera)
    }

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
        XCTAssertTrue(preview.hasPresentedFrame)
        let previous = try XCTUnwrap(preview.frame).width
        window.setContentSize(.init(width: 400, height: 220))
        controller.view.layoutSubtreeIfNeeded()
        let transform = ModelTransformController()
        transform.applyOrbit(deltaX: 18, deltaY: -4)
        transform.applyPan(deltaX: 2, deltaY: 7)
        transform.applyMagnification(delta: 0.2)
        let resized = ContinuousClock.now + .seconds(3)
        while preview.frame?.width == previous && ContinuousClock.now < resized { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotEqual(previous, preview.frame?.width)
        try await controller.preparePreviewOfFile(at: assets.appendingPathComponent("Fuzz/valid_triangle.glb"))
        let next = try XCTUnwrap(controller.view.subviews.first as? NSHostingView<ModelLoadContent>)
        guard case .direct = next.rootView.session.phase else { return XCTFail("Expected a solid Metal mesh") }
    }
}
