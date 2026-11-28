import AppKit
import XCTest

final class WindowLifecycleTests: XCTestCase {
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
