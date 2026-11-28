import SwiftUI
import RealityKit

struct ModelPreviewView: View {
    let modelEntity: Entity
    let transform: ModelTransformController
    var backgroundDefaults: UserDefaults? = nil

    var body: some View {
        PreviewAppearance(scene: scene, defaults: backgroundDefaults)
    }

    private var scene: some View {
        RealityView { content in
            transform.root.addChild(modelEntity)
            content.add(transform.root)
            // カメラ操作は自前 (InteractionView + ModelTransformController) なので
            // カメラ自体は固定配置 (モデルは原点中心・最大辺 1.0 にフレーミング済み)
            let camera = PerspectiveCamera()
            camera.position = [0, 0, 2]
            content.add(camera)
        }
        .overlay {
            // QL 内では生マウスイベントが当てにならないため、AppKit ビューを
            // かぶせてドラッグ/スクロール/ピンチを受ける (InteractionView 参照)
            InteractionLayer(transform: transform)
        }
    }
}

// Finder presents the preview in a remote view. Keep the backdrop and its
// control on the same AppKit surface so one event updates both directly.
private struct PreviewAppearance<Scene: View>: NSViewRepresentable {
    let scene: Scene
    let defaults: UserDefaults?

    func makeNSView(context: Context) -> Surface { Surface(scene: scene, defaults: defaults) }

    func updateNSView(_ surface: Surface, context: Context) {
        surface.host.rootView = scene
    }

    final class Surface: NSView {
        let host: NSHostingView<Scene>
        private let button = PressButton()
        private static var lightBackgroundKey: String { "prefersLightPreviewBackground" }
        private let defaults: UserDefaults?
        private var dark: Bool

        init(scene: Scene, defaults: UserDefaults?) {
            self.defaults = defaults
            dark = !(defaults?.bool(forKey: Self.lightBackgroundKey) ?? false)
            host = NSHostingView(rootView: scene)
            super.init(frame: .zero)
            wantsLayer = true
            host.translatesAutoresizingMaskIntoConstraints = false
            addSubview(host)
            button.isBordered = false
            button.title = ""
            button.imagePosition = .imageOnly
            button.image = NSImage(systemSymbolName: "circle.lefthalf.filled", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 14, weight: .regular))
            let label = String(localized: "Toggle background color")
            button.toolTip = label
            button.setAccessibilityLabel(label)
            button.onPress = { [weak self] in self?.toggleAppearance() }
            button.target = button
            button.action = #selector(PressButton.activate)
            button.translatesAutoresizingMaskIntoConstraints = false
            addSubview(button)
            NSLayoutConstraint.activate([
                host.leadingAnchor.constraint(equalTo: leadingAnchor),
                host.trailingAnchor.constraint(equalTo: trailingAnchor),
                host.topAnchor.constraint(equalTo: topAnchor),
                host.bottomAnchor.constraint(equalTo: bottomAnchor),
                button.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
                button.topAnchor.constraint(equalTo: topAnchor, constant: 2),
                button.widthAnchor.constraint(equalToConstant: 30),
                button.heightAnchor.constraint(equalToConstant: 30)
            ])
            applyAppearance()
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

        private func toggleAppearance() {
            dark.toggle()
            applyAppearance()
            defaults?.set(!dark, forKey: Self.lightBackgroundKey)
        }

        private func applyAppearance() {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let gray = dark ? 38.0 / 255 : 217.0 / 255
            layer?.backgroundColor = NSColor(srgbRed: gray, green: gray, blue: gray, alpha: 1).cgColor
            button.contentTintColor = dark ? .white : .black
            CATransaction.commit()
        }
    }
}

private final class PressButton: NSButton {
    var onPress: (() -> Void)?
    @objc func activate() { onPress?() }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        _ = sendAction(action, to: target)
    }
}
