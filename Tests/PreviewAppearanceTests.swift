import AppKit
import SwiftUI
import RealityKit
import XCTest

final class PreviewAppearanceTests: XCTestCase {
    @MainActor
    func testPickerOffersThreeDistinctIconsAndAppliesChoiceImmediately() throws {
        _ = NSApplication.shared
        let model = ModelEntity(mesh: .generateBox(size: 1))
        let suite = "PreviewAppearanceTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let host = NSHostingView(rootView: ModelPreviewView(modelEntity: model,
            transform: ModelTransformController(), backgroundDefaults: defaults))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 240, height: 160),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let control = try XCTUnwrap(picker(in: host))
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
        XCTAssertEqual(control.itemTitles, PreviewBackgroundPreference.allCases.map(\.title))
        XCTAssertEqual(control.selectedItem?.representedObject as? String, "dark")
        for mode in PreviewBackgroundPreference.allCases {
            try choose(mode, in: control)
            XCTAssertEqual(control.accessibilityValue() as? String, mode.title)
            let icon = try XCTUnwrap(control.selectedItem?.image?.tiffRepresentation)
            let bitmap = try XCTUnwrap(NSBitmapImageRep(data: icon))
            func pixel(_ x: Int) throws -> NSColor {
                try XCTUnwrap(bitmap.colorAt(x: x, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.sRGB))
            }
            let left = try pixel(bitmap.pixelsWide / 4)
            let right = try pixel(3 * bitmap.pixelsWide / 4)
            if mode == .system {
                XCTAssertEqual(left.alphaComponent, 0)
                XCTAssertEqual(right.alphaComponent, 0)
            } else {
                XCTAssertEqual(left.redComponent, mode == .light ? 0 : 1, accuracy: 0.01)
                XCTAssertEqual(right.redComponent, mode == .light ? 1 : 0, accuracy: 0.01)
            }
            XCTAssertEqual(defaults.string(forKey: PreviewBackgroundPreference.key), mode.rawValue)
        }
        try choose(.light, in: control)
        XCTAssertNotEqual(surface.layer?.backgroundColor, originalBackground)
    }

    @MainActor
    func testNewPreviewsRestoreLastBackgroundChoice() throws {
        let suite = "PreviewAppearanceTests." + UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 240, height: 160),
                              styleMask: .borderless, backing: .buffered, defer: false)

        func openPreview() throws -> NSPopUpButton {
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            let host = NSHostingView(rootView: ModelPreviewView(modelEntity: Entity(),
                transform: ModelTransformController(), backgroundDefaults: defaults))
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            return try XCTUnwrap(picker(in: host))
        }

        let first = try openPreview()
        XCTAssertEqual(first.selectedItem?.representedObject as? String, "dark")
        try choose(.light, in: first)
        let second = try openPreview()
        XCTAssertEqual(second.selectedItem?.representedObject as? String, "light")
        try choose(.system, in: second)
        XCTAssertEqual(try openPreview().selectedItem?.representedObject as? String, "system")
    }

    @MainActor
    func testSharedChoiceUpdatesAlreadyOpenPreviewsAndTheirShadows() async throws {
        let suite = "PreviewAppearanceTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let controllers = [ModelTransformController(), ModelTransformController()]
        let windows = controllers.map { transform in
            let host = NSHostingView(rootView: ModelPreviewView(modelEntity: Entity(),
                transform: transform, backgroundDefaults: defaults))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 240, height: 160),
                                  styleMask: .borderless, backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: .aqua)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            return window
        }
        let pickers = try windows.map { try XCTUnwrap(picker(in: XCTUnwrap($0.contentView))) }
        for (index, mode) in [PreviewBackgroundPreference.light, .system, .dark].enumerated() {
            let light = mode != .dark
            try choose(mode, in: pickers[index % pickers.count])
            let deadline = ContinuousClock.now + .seconds(2)
            while pickers.contains(where: { $0.selectedItem?.representedObject as? String != mode.rawValue }),
                  ContinuousClock.now < deadline {
                for window in windows { window.contentView?.layoutSubtreeIfNeeded() }
                try await Task.sleep(for: .milliseconds(10))
            }
            for picker in pickers { XCTAssertEqual(picker.selectedItem?.representedObject as? String, mode.rawValue) }
            for transform in controllers { XCTAssertEqual(transform.groundShadow.entity.isEnabled, light) }
        }
    }

    @MainActor
    func testFollowSystemTracksWindowAppearanceUntilPreviewButtonOverridesIt() async throws {
        let suite = "PreviewAppearanceTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = PreviewBackgroundPreference.key
        defaults.set("system", forKey: key)
        let transform = ModelTransformController()
        let host = NSHostingView(rootView: ModelPreviewView(modelEntity: Entity(),
            transform: transform, backgroundDefaults: defaults))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 240, height: 160),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let control = try XCTUnwrap(picker(in: host))
        XCTAssertEqual(control.selectedItem?.representedObject as? String, "system")
        XCTAssertTrue(transform.groundShadow.entity.isEnabled)

        window.appearance = NSAppearance(named: .darkAqua)
        let deadline = ContinuousClock.now + .seconds(2)
        while transform.groundShadow.entity.isEnabled, ContinuousClock.now < deadline {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(control.selectedItem?.representedObject as? String, "system")
        XCTAssertFalse(transform.groundShadow.entity.isEnabled)
        XCTAssertEqual(defaults.string(forKey: key), "system")
        try choose(.light, in: control)
        XCTAssertEqual(defaults.string(forKey: key), "light")
        XCTAssertTrue(transform.groundShadow.entity.isEnabled)
    }

    func testMigrationPreservesAnExistingSharedChoice() throws {
        let suite = "PreviewAppearanceTests." + UUID().uuidString
        let shared = try XCTUnwrap(UserDefaults(suiteName: suite))
        let legacy = try XCTUnwrap(UserDefaults(suiteName: suite + ".legacy"))
        defer {
            shared.removePersistentDomain(forName: suite)
            legacy.removePersistentDomain(forName: suite + ".legacy")
        }
        let key = PreviewBackgroundPreference.key
        _ = PreviewBackgroundPreference.migratedDefaults(shared, legacy: legacy)
        XCTAssertNil(shared.object(forKey: key))
        let oldKey = "prefersLightPreviewBackground"
        legacy.set(true, forKey: oldKey)
        _ = PreviewBackgroundPreference.migratedDefaults(shared, legacy: legacy)
        XCTAssertEqual(shared.string(forKey: key), "light")
        shared.removeObject(forKey: key)
        shared.set(false, forKey: oldKey)
        _ = PreviewBackgroundPreference.migratedDefaults(shared, legacy: legacy)
        XCTAssertEqual(shared.string(forKey: key), "dark")
        shared.set("system", forKey: key)
        _ = PreviewBackgroundPreference.migratedDefaults(shared, legacy: legacy)
        XCTAssertEqual(shared.string(forKey: key), "system")
    }

    @MainActor
    private func choose(_ mode: PreviewBackgroundPreference, in picker: NSPopUpButton) throws {
        let item = try XCTUnwrap(picker.itemArray.first { $0.representedObject as? String == mode.rawValue })
        picker.select(item)
        XCTAssertTrue(picker.sendAction(picker.action, to: picker.target))
    }

    @MainActor
    private func picker(in view: NSView) -> NSPopUpButton? {
        if let button = view as? NSPopUpButton { return button }
        for child in view.subviews {
            if let button = picker(in: child) { return button }
        }
        return nil
    }
}
