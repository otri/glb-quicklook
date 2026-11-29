import AppKit
import XCTest

@MainActor
final class InteractionViewTests: XCTestCase {
    func testDoubleClickGestureFiresOnceAndSingleClickDoesNotReset() async throws {
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 120, height: 120),
                              styleMask: .borderless, backing: .buffered, defer: false)
        let view = InteractionView(frame: window.contentView!.bounds)
        window.contentView = view
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        var count = 0
        view.onDoubleClick = { count += 1 }
        for click in 1...2 {
            for type: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
                let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: .init(x: 50, y: 50),
                    modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 2 * click + (type == .leftMouseUp ? 1 : 0), clickCount: click, pressure: 1))
                window.sendEvent(event)
                try await Task.sleep(for: .milliseconds(12))
            }
            XCTAssertEqual(count, click == 1 ? 0 : 1)
        }
    }

    func testTrackpadPanAndMagicMouseCommandPanPreserveMomentumMode() throws {
        let view = InteractionView()
        var pans: [CGPoint] = []
        var zooms: [CGFloat] = []
        view.onPan = { pans.append(CGPoint(x: CGFloat($0), y: CGFloat($1))) }
        view.onZoom = { zooms.append($0) }

        func scroll(_ phase: CGScrollPhase?, _ dx: Int32, _ dy: Int32,
                    command: Bool = false, momentum: CGMomentumScrollPhase = .none) throws {
            let event = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel,
                                              wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0))
            event.flags = command ? .maskCommand : []
            event.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase?.rawValue ?? 0))
            event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: Int64(momentum.rawValue))
            view.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: event)))
        }

        try scroll(.mayBegin, 0, 0)
        try scroll(.began, 5, 0)
        try scroll(.changed, 0, 8)
        try scroll(.ended, 0, 0)
        try scroll(nil, 0, 2, momentum: .begin)
        try scroll(.began, 0, 10)
        try scroll(.changed, -4, 6, command: true)
        try scroll(.ended, 0, 0)
        try scroll(nil, -2, 3, momentum: .begin)
        XCTAssertEqual(pans, [CGPoint(x: 5, y: 0), CGPoint(x: 0, y: 8), CGPoint(x: 0, y: 2),
                              CGPoint(x: -4, y: 6), CGPoint(x: -2, y: 3)])
        XCTAssertEqual(zooms, [0.1])
    }

    func testMovingPinchPansAndDolliesWithFixedFieldOfView() {
        let controller = ModelTransformController()
        let view = InteractionView()
        view.onPan = controller.applyPan
        view.onZoom = controller.applyMagnification
        let fov = ModelTransformController.fieldOfViewDegrees

        let event = PinchEvent()
        let left = Contact()
        let right = Contact()
        left.point = CGPoint(x: 0.25, y: 0.5)
        right.point = CGPoint(x: 0.75, y: 0.5)
        event.contacts = [left, right]
        view.touchesBegan(with: event)
        view.magnify(with: event)
        left.point = CGPoint(x: 0.25, y: 0.625)
        right.point = CGPoint(x: 1, y: 0.625)
        view.touchesMoved(with: event)

        let local = controller.orientation.inverse.act(controller.position)
        XCTAssertEqual(local.x, -0.03, accuracy: 1e-5)
        XCTAssertEqual(local.y, -0.03, accuracy: 1e-5)
        XCTAssertEqual(local.z, 1.6, accuracy: 1e-5)
        XCTAssertEqual(ModelTransformController.fieldOfViewDegrees, fov)
    }
}

private final class PinchEvent: NSEvent, @unchecked Sendable {
    var contacts: Set<NSTouch> = []
    override var magnification: CGFloat { 0.25 }
    override var phase: NSEvent.Phase { .changed }
    override func touches(matching phase: NSTouch.Phase, in view: NSView?) -> Set<NSTouch> { contacts }
}

private final class Contact: NSTouch, @unchecked Sendable {
    var point = CGPoint.zero
    override var normalizedPosition: CGPoint { point }
    override var deviceSize: CGSize { CGSize(width: 100, height: 100) }
}
