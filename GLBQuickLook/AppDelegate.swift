import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    /// 閉じるまでウィンドウを保持する (NSWindow は参照が切れると消える)
    private(set) var viewerWindows: [NSWindow] = []

    static let mainWindowID = "main"
    let mainDocument = ModelWindowDocument()
    private var isLaunching = true

    func applicationWillFinishLaunching(_ notification: Notification) {
        NotificationCenter.default.addObserver(self, selector: #selector(mainWindowWillClose(_:)),
                                               name: NSWindow.willCloseNotification, object: nil)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        isLaunching = false
    }

    @objc private func mainWindowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              window.identifier?.rawValue == Self.mainWindowID else { return }
        mainDocument.url = nil
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        urls.forEach(openViewer)
    }

    func openDocument() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(importedAs: "org.khronos.glb")]
        if panel.runModal() == .OK, let url = panel.url {
            openViewer(url)
        }
    }

    func openViewer(_ url: URL) {
        // Finder may deliver its URLs before SwiftUI creates the launch window.
        let mainWindow = NSApp.windows.first {
            $0.identifier?.rawValue == Self.mainWindowID && ($0.isVisible || $0.isMiniaturized)
        }
        if mainDocument.url == nil && (isLaunching || mainWindow != nil) {
            mainDocument.url = url
            if let window = mainWindow {
                if window.isMiniaturized { window.deminiaturize(nil) }
                window.makeKeyAndOrderFront(nil)
            }
            return
        }
        let window = makeViewerWindow(url)
        window.center()
        window.makeKeyAndOrderFront(nil)
    }

    func makeViewerWindow(_ url: URL) -> NSWindow {
        let window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: true)
        let viewer = ModelWindowView(document: ModelWindowDocument(url: url),
                                     openAdditional: { [weak self] in self?.openViewer($0) },
                                     didSelectFile: { [weak window] in window?.title = $0.lastPathComponent })
        let hosting = NSHostingController(rootView: viewer)
        // sizingOptions 既定値だと表示時にウィンドウが SwiftUI の最小サイズへ
        // 合わせ直され setContentSize が打ち消されるため、自動サイズ連動を切る
        hosting.sizingOptions = []
        window.contentViewController = hosting
        window.title = url.lastPathComponent
        window.setContentSize(NSSize(width: 900, height: 660))
        // ARC 管理下で AppKit 側の解放と二重にならないようにする
        window.isReleasedWhenClosed = false
        window.delegate = self
        viewerWindows.append(window)
        return window
    }

    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow else { return }
        viewerWindows.removeAll { $0 === closing }
    }
}
