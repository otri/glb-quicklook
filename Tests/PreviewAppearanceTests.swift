import AppKit
import SwiftUI
import RealityKit
import XCTest

final class PreviewAppearanceTests: XCTestCase {
    @MainActor
    func testPressChangesAppearanceBeforeMouseUp() throws {
        _ = NSApplication.shared
        let model = ModelEntity(mesh: .generateBox(size: 1))
        let host = NSHostingView(rootView: ModelPreviewView(modelEntity: model, transform: ModelTransformController()))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 240, height: 160),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let control = try XCTUnwrap(button(in: host))
        XCTAssertEqual(control.contentTintColor, .white)
        let point = control.convert(NSPoint(x: control.bounds.midX, y: control.bounds.midY), to: nil)
        let down = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: point,
            modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        XCTAssertTrue(control.acceptsFirstMouse(for: down))
        let frameView = try XCTUnwrap(host.superview)
        let hit = try XCTUnwrap(host.hitTest(frameView.convert(point, from: nil)))
        XCTAssertTrue(hit === control)
        let surface = try XCTUnwrap(control.superview)
        let originalBackground = try XCTUnwrap(surface.layer?.backgroundColor)
        let start = ContinuousClock.now
        hit.mouseDown(with: down)
        XCTAssertEqual(control.contentTintColor, .black)
        XCTAssertNotEqual(surface.layer?.backgroundColor, originalBackground)
        print("Delivered press to updated backdrop and tint: \(start.duration(to: .now))")
    }

    @MainActor
    func testNewPreviewsRestoreLastBackgroundChoice() throws {
        let suite = "PreviewAppearanceTests." + UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 240, height: 160),
                              styleMask: .borderless, backing: .buffered, defer: false)

        func openPreview() throws -> NSButton {
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            let host = NSHostingView(rootView: ModelPreviewView(modelEntity: Entity(),
                transform: ModelTransformController(), backgroundDefaults: defaults))
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            return try XCTUnwrap(button(in: host))
        }

        let first = try openPreview()
        XCTAssertEqual(first.contentTintColor, .white)
        XCTAssertTrue(first.sendAction(first.action, to: first.target))
        let second = try openPreview()
        XCTAssertEqual(second.contentTintColor, .black)
        XCTAssertTrue(second.sendAction(second.action, to: second.target))
        XCTAssertEqual(try openPreview().contentTintColor, .white)
    }

    @MainActor
    private func button(in view: NSView) -> NSButton? {
        if let button = view as? NSButton { return button }
        for child in view.subviews {
            if let button = button(in: child) { return button }
        }
        return nil
    }
}
