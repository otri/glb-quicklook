import SwiftUI
import UniformTypeIdentifiers

/// Finder の「このアプリケーションで開く」(odoc) は SwiftUI の Scene では受けられない
/// ため、AppKit デリゲートで受けて単体ビューアウィンドウを開く
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    /// 閉じるまでウィンドウを保持する (NSWindow は参照が切れると消える)
    private(set) var viewerWindows: [NSWindow] = []

    func application(_ application: NSApplication, open urls: [URL]) {
        urls.forEach { openViewer($0) }
    }

    func openDocument() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(importedAs: "org.khronos.glb")]
        if panel.runModal() == .OK, let url = panel.url {
            openViewer(url)
        }
    }

    func openViewer(_ url: URL) {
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
