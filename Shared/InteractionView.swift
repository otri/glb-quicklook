import AppKit
import SwiftUI

/// マウス/スクロール/ピンチ入力を受ける透明な AppKit ビュー。
/// QL のリモートビュー転送 (ViewBridge) 下でも動く実測ベースの構成 (設計書
/// 「QL プレビューの入力制約」参照):
/// - 左ドラッグ: NSPanGestureRecognizer (生イベントはパネルで delta が 0 に潰され、
///   Finder 欄ではホストに食われる)。Shift または Command 押下でパン、通常は回転
/// - 右ドラッグ: 生イベント + locationInWindow の位置差分 (buttonMask 指定の
///   レコグナイザはパネルで一切発火しない)
/// - スクロール/ピンチ: override (どの面でも潰されず届く)
/// Finder 欄では右イベント自体が届かないため、欄でのパンは Shift+ドラッグを使う。
final class InteractionView: NSView {
    var onInteractionBegan: (() -> Void)?
    private lazy var doubleClick = NSClickGestureRecognizer(target: self, action: #selector(handleDoubleClick))
    var onDoubleClick: (() -> Void)? {
        didSet { doubleClick.isEnabled = onDoubleClick != nil }
    }
    var onOrbit: ((Float, Float) -> Void)?
    var onPan: ((Float, Float) -> Void)?
    var onZoom: ((CGFloat) -> Void)?

    /// Finder のプレビュー欄等、ホストウィンドウが key にならない文脈では
    /// 最初のクリックが click-through 防止で捨てられドラッグが成立しないため、
    /// 最初のクリックから受け付ける
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var acceptsFirstResponder: Bool { onDoubleClick != nil }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        allowedTouchTypes = [.indirect]
        doubleClick.isEnabled = false
        doubleClick.numberOfClicksRequired = 2
        addGestureRecognizer(doubleClick)
        addGestureRecognizer(NSPanGestureRecognizer(target: self, action: #selector(handlePan(_:))))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    @objc private func handleDoubleClick() { onDoubleClick?() }

    @objc private func handlePan(_ gesture: NSPanGestureRecognizer) {
        let translation = gesture.translation(in: self)
        gesture.setTranslation(.zero, in: self)
        // AppKit 座標は Y 上向きなので下向き正へ反転
        let (dx, dy) = (Float(translation.x), Float(-translation.y))
        if !NSEvent.modifierFlags.intersection([.shift, .command]).isEmpty {
            onPan?(dx, dy)
        } else {
            onOrbit?(dx, dy)
        }
    }

    // 右 (2本指クリック) ドラッグのパン。delta は 0 に潰されるため位置差分で計算する
    private var lastRightDragLocation: NSPoint?

    override func mouseDown(with event: NSEvent) {
        onInteractionBegan?()
        super.mouseDown(with: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        onInteractionBegan?()
        lastRightDragLocation = event.locationInWindow
    }

    override func rightMouseDragged(with event: NSEvent) {
        let location = event.locationInWindow
        if let last = lastRightDragLocation {
            onPan?(Float(location.x - last.x), Float(last.y - location.y))
        }
        lastRightDragLocation = location
    }

    override func rightMouseUp(with event: NSEvent) {
        lastRightDragLocation = nil
    }

    private var trackpadScroll = false
    private var momentumPans = false
    private var pinching = false
    private var touchCenter: CGPoint?

    override func scrollWheel(with event: NSEvent) {
        // Two fingers on a trackpad send mayBegin before scrolling. Magic Mouse
        // starts at began. Both devices can send precise deltas and momentum.
        if event.phase.contains(.mayBegin) { trackpadScroll = true }
        defer {
            if !event.phase.intersection([.ended, .cancelled]).isEmpty { trackpadScroll = false }
        }
        let dx = event.scrollingDeltaX
        let dy = event.scrollingDeltaY
        guard dx != 0 || dy != 0 else { return }
        if event.momentumPhase.isEmpty {
            guard !pinching else { return } // Touch movement supplies pan during a pinch.
            momentumPans = (trackpadScroll && !event.phase.isEmpty) || touchCenter != nil ||
                event.modifierFlags.contains(.command)
        }
        if momentumPans {
            onPan?(Float(dx), Float(dy))
        } else if dy != 0 {
            onZoom?(dy * 0.01)
        }
    }

    override func magnify(with event: NSEvent) {
        pinching = !event.phase.intersection([.began, .changed]).isEmpty
        onZoom?(event.magnification)
    }

    // During magnification AppKit can stop sending scroll deltas. Follow the
    // midpoint of the two contacts so translating a pinch also pans the model.
    private func updateTouchCenter(_ event: NSEvent, moved: Bool = false) {
        let touches = event.touches(matching: .touching, in: self)
        guard touches.count == 2 else {
            touchCenter = nil
            return
        }
        var center = CGPoint.zero
        for touch in touches {
            let position = touch.normalizedPosition
            let size = touch.deviceSize
            center.x += position.x * size.width * 0.5
            center.y += position.y * size.height * 0.5
        }
        if moved, pinching, let previous = touchCenter {
            onPan?(Float(center.x - previous.x), Float(previous.y - center.y))
        }
        touchCenter = center
    }

    override func touchesBegan(with event: NSEvent) {
        onInteractionBegan?()
        updateTouchCenter(event)
    }
    override func touchesMoved(with event: NSEvent) { updateTouchCenter(event, moved: true) }
    override func touchesEnded(with event: NSEvent) { updateTouchCenter(event) }
    override func touchesCancelled(with event: NSEvent) {
        touchCenter = nil
        pinching = false
    }
}

/// InteractionView を SwiftUI のオーバーレイとして載せるためのラッパー
struct InteractionLayer: NSViewRepresentable {
    let transform: ModelTransformController

    let onDoubleClick: (() -> Void)?

    func makeNSView(context: Context) -> InteractionView { InteractionView() }

    func updateNSView(_ view: InteractionView, context: Context) {
        view.onInteractionBegan = transform.cancelReset
        view.onDoubleClick = onDoubleClick
        view.onOrbit = transform.applyOrbit
        view.onPan = transform.applyPan
        view.onZoom = transform.applyMagnification
    }
}
