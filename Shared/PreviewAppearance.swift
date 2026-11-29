import SwiftUI

enum PreviewPreferences {
    static let shared = UserDefaults(suiteName: "jp.trapple.GLBQuickLook.Appearance")!
}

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
        PreviewPreferences.shared, legacy: .standard)

    static func migratedDefaults(_ shared: UserDefaults, legacy: UserDefaults) -> UserDefaults {
        if shared.object(forKey: key) == nil,
           let previous = (shared.object(forKey: oldKey) ?? legacy.object(forKey: oldKey)) as? Bool {
            shared.set((previous ? Self.light : Self.dark).rawValue, forKey: key)
        }
        return shared
    }
}

// Finder presents the preview in a remote view. Keep the backdrop and its
// control on the same AppKit surface so one event updates both directly.
struct PreviewAppearance<Scene: View>: NSViewRepresentable {
    let scene: Scene
    @Binding var mode: PreviewBackgroundPreference
    let systemIsLight: Bool

    func makeNSView(context: Context) -> Surface {
        Surface(scene: scene, preference: $mode, systemIsLight: systemIsLight)
    }

    func updateNSView(_ surface: Surface, context: Context) {
        surface.preference = $mode
        surface.systemIsLight = systemIsLight
        surface.apply(mode)
        surface.scene = scene
    }

    final class Surface: NSView {
        private var host: NSHostingView<Scene>?
        var scene: Scene { didSet { host?.rootView = scene } }
        private let picker = BackgroundPicker(frame: .zero, pullsDown: false)
        var preference: Binding<PreviewBackgroundPreference>
        var systemIsLight: Bool
        private var light: Bool?


        init(scene: Scene, preference: Binding<PreviewBackgroundPreference>,
             systemIsLight: Bool) {
            self.preference = preference
            self.systemIsLight = systemIsLight
            self.scene = scene
            super.init(frame: .zero)
            wantsLayer = true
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
                picker.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
                picker.topAnchor.constraint(equalTo: topAnchor, constant: 2),
                picker.widthAnchor.constraint(equalToConstant: 30),
                picker.heightAnchor.constraint(equalToConstant: 30)
            ])
            apply(preference.wrappedValue)
        }

        // Finder can attach the pane and the panel before delivering their viewport.
        // Mount the renderer only once it has a window and a usable frame.
        override func layout() {
            super.layout()
            guard window != nil, bounds.width > 0, bounds.height > 0 else { return }
            if let host {
                host.frame = bounds
            } else {
                let host = NSHostingView(rootView: scene)
                host.sizingOptions = []
                host.frame = bounds
                self.host = host
                addSubview(host, positioned: .below, relativeTo: picker)
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            needsLayout = true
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
        }
    }
}

private final class BackgroundPicker: NSPopUpButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
