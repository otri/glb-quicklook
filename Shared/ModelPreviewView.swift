import SwiftUI
import RealityKit

enum PreviewBackgroundPreference: String, CaseIterable {
    case system, light, dark

    var title: String {
        switch self {
        case .system: String(localized: "Follow System")
        case .light: String(localized: "Light Mode")
        case .dark: String(localized: "Dark Mode")
        }
    }

    fileprivate var icon: NSImage {
        NSImage(size: NSSize(width: 16, height: 16), flipped: false) { bounds in
            let circle = NSBezierPath(ovalIn: bounds.insetBy(dx: 1, dy: 1))
            if self != .system {
                NSGraphicsContext.saveGraphicsState()
                circle.addClip()
                NSColor.white.setFill()
                bounds.fill()
                NSColor.black.setFill()
                let half = bounds.divided(atDistance: bounds.width / 2,
                                          from: self == .light ? .minXEdge : .maxXEdge)
                half.slice.fill()
                NSGraphicsContext.restoreGraphicsState()
            }
            NSColor(calibratedWhite: 0.48, alpha: 1).setStroke()
            circle.lineWidth = self == .system ? 1.5 : 1
            circle.stroke()
            return true
        }
    }

    static let key = "previewBackgroundMode"
    private static let oldKey = "prefersLightPreviewBackground"
    static let shared = migratedDefaults(
        UserDefaults(suiteName: "jp.trapple.GLBQuickLook.Appearance")!, legacy: .standard)

    static func migratedDefaults(_ shared: UserDefaults, legacy: UserDefaults) -> UserDefaults {
        if shared.object(forKey: key) == nil,
           let previous = (shared.object(forKey: oldKey) ?? legacy.object(forKey: oldKey)) as? Bool {
            shared.set((previous ? Self.light : Self.dark).rawValue, forKey: key)
        }
        return shared
    }
}

struct ModelPreviewView: View {
    let modelEntity: Entity
    let transform: ModelTransformController
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage private var backgroundMode: PreviewBackgroundPreference

    init(modelEntity: Entity, transform: ModelTransformController,
         backgroundDefaults: UserDefaults = PreviewBackgroundPreference.shared) {
        self.modelEntity = modelEntity
        self.transform = transform
        _backgroundMode = AppStorage(wrappedValue: .dark, PreviewBackgroundPreference.key, store: backgroundDefaults)
    }

    var body: some View {
        GeometryReader { viewport in
            PreviewAppearance(scene: scene, mode: $backgroundMode, systemIsLight: colorScheme == .light,
                              floorShadow: transform.groundShadow)
                .onChange(of: viewport.size, initial: true) {
                    transform.fit(modelEntity, in: viewport.size)
                }
        }
    }

    private var scene: some View {
        RealityView { content in
            content.add(transform.root)
            content.add(transform.camera)
            content.add(transform.groundShadow.entity)
            let root = transform.root
            let model = modelEntity
            transform.groundShadow.prepare(for: model) { [weak root] in root?.addChild(model) }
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
    @Binding var mode: PreviewBackgroundPreference
    let systemIsLight: Bool

    let floorShadow: PreviewGroundShadow

    func makeNSView(context: Context) -> Surface {
        Surface(scene: scene, preference: $mode, systemIsLight: systemIsLight, floorShadow: floorShadow)
    }

    static func dismantleNSView(_ surface: Surface, coordinator: ()) {
        surface.floorShadow.cancel()
    }

    func updateNSView(_ surface: Surface, context: Context) {
        surface.preference = $mode
        surface.systemIsLight = systemIsLight
        surface.apply(mode)
        surface.host.rootView = scene
    }

    final class Surface: NSView {
        let host: NSHostingView<Scene>
        private let picker = BackgroundPicker(frame: .zero, pullsDown: false)
        var preference: Binding<PreviewBackgroundPreference>
        var systemIsLight: Bool
        private var light: Bool?

        let floorShadow: PreviewGroundShadow

        init(scene: Scene, preference: Binding<PreviewBackgroundPreference>,
             systemIsLight: Bool, floorShadow: PreviewGroundShadow) {
            self.floorShadow = floorShadow
            self.preference = preference
            self.systemIsLight = systemIsLight
            host = NSHostingView(rootView: scene)
            super.init(frame: .zero)
            wantsLayer = true
            host.translatesAutoresizingMaskIntoConstraints = false
            addSubview(host)
            picker.isBordered = false
            picker.imagePosition = .imageOnly
            (picker.cell as? NSPopUpButtonCell)?.arrowPosition = .noArrow
            for choice in PreviewBackgroundPreference.allCases {
                picker.addItem(withTitle: choice.title)
                picker.lastItem?.representedObject = choice.rawValue
                picker.lastItem?.image = choice.icon
            }
            let label = String(localized: "Preview Background")
            picker.toolTip = label
            picker.setAccessibilityLabel(label)
            picker.target = self
            picker.action = #selector(selectMode)
            picker.translatesAutoresizingMaskIntoConstraints = false
            addSubview(picker)
            NSLayoutConstraint.activate([
                host.leadingAnchor.constraint(equalTo: leadingAnchor),
                host.trailingAnchor.constraint(equalTo: trailingAnchor),
                host.topAnchor.constraint(equalTo: topAnchor),
                host.bottomAnchor.constraint(equalTo: bottomAnchor),
                picker.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
                picker.topAnchor.constraint(equalTo: topAnchor, constant: 2),
                picker.widthAnchor.constraint(equalToConstant: 30),
                picker.heightAnchor.constraint(equalToConstant: 30)
            ])
            apply(preference.wrappedValue)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

        @objc private func selectMode() {
            guard let value = picker.selectedItem?.representedObject as? String,
                  let mode = PreviewBackgroundPreference(rawValue: value) else { return }
            apply(mode)
            preference.wrappedValue = mode
        }

        func apply(_ mode: PreviewBackgroundPreference) {
            if picker.selectedItem?.representedObject as? String != mode.rawValue {
                picker.selectItem(at: picker.indexOfItem(withRepresentedObject: mode.rawValue))
            }
            picker.setAccessibilityValue(picker.titleOfSelectedItem)
            let light = mode == .system ? systemIsLight : mode == .light
            guard self.light != light else { return }
            self.light = light
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let gray = light ? 217.0 / 255 : 38.0 / 255
            layer?.backgroundColor = NSColor(srgbRed: gray, green: gray, blue: gray, alpha: 1).cgColor
            CATransaction.commit()
            floorShadow.setVisible(light)
        }
    }
}

private final class BackgroundPicker: NSPopUpButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
