import SwiftUI
import UniformTypeIdentifiers

@main
struct GLBQuickLookApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup {
            VStack(spacing: 12) {
                Image(systemName: "cube.transparent")
                    .font(.system(size: 48))
                    .foregroundStyle(.secondary)
                Text("GLB Quick Look")
                    .font(.title2)
                Text("Finder で .glb を選んでスペースキーを押すとプレビューされます。\n.glb をこのアプリで開く (または ⌘O) と単体ビューアで表示されます。")
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
            }
            .padding(40)
            .frame(minWidth: 420, minHeight: 240)
        }
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("開く…") { appDelegate.openDocument() }
                    .keyboardShortcut("o")
            }
        }
    }
}
