import AppKit
import XCTest

final class WindowLifecycleTests: XCTestCase {
    @MainActor
    func testFinderOpenUsesLaunchWindowThenOpensAdditionalFiles() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        let first = URL(fileURLWithPath: "/a.glb")
        let second = URL(fileURLWithPath: "/b.glb")
        delegate.application(app, open: [first, second])
        XCTAssertEqual(delegate.mainDocument.url, first)
        XCTAssertEqual(delegate.viewerWindows.map(\.title), [second.lastPathComponent])
        delegate.viewerWindows.forEach { $0.close() }
    }

    @MainActor
    func testFinderOpenAfterClosingMainWindowCreatesAViewer() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        delegate.applicationWillFinishLaunching(Notification(name: NSApplication.willFinishLaunchingNotification))
        delegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        let main = NSWindow()
        main.isReleasedWhenClosed = false
        main.identifier = NSUserInterfaceItemIdentifier(AppDelegate.mainWindowID)
        main.close()
        let file = URL(fileURLWithPath: "/c.glb")
        delegate.application(app, open: [file])
        XCTAssertNil(delegate.mainDocument.url)
        XCTAssertEqual(delegate.viewerWindows.map(\.title), [file.lastPathComponent])
        delegate.viewerWindows.forEach { $0.close() }
    }

    @MainActor
    func testClosingOneWindowPreservesTheOther() {
        _ = NSApplication.shared
        let delegate = AppDelegate()
        let first = delegate.makeViewerWindow(URL(fileURLWithPath: "/a.glb"))
        let second = delegate.makeViewerWindow(URL(fileURLWithPath: "/b.glb"))
        XCTAssertTrue(first.delegate === delegate)
        XCTAssertEqual(delegate.viewerWindows.count, 2)
        first.close()
        XCTAssertEqual(delegate.viewerWindows.count, 1)
        XCTAssertTrue(delegate.viewerWindows.first === second)
        second.close()
        XCTAssertTrue(delegate.viewerWindows.isEmpty)
    }

    @MainActor
    func testRepeatedWindowClosureReleasesApplicationOwnership() {
        _ = NSApplication.shared
        let delegate = AppDelegate()
        for _ in 0..<20 {
            autoreleasepool {
                let window = delegate.makeViewerWindow(URL(fileURLWithPath: "/a.glb"))
                window.close()
            }
            XCTAssertTrue(delegate.viewerWindows.isEmpty)
        }
    }
}
