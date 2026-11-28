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
                Text("Select a .glb file in Finder and press the Space bar to preview it.\nTo open a model in its own window, press ⌘O in this app.")
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
            }
            .padding(40)
            .frame(minWidth: 420, minHeight: 240)
        }
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Open…") { appDelegate.openDocument() }
                    .keyboardShortcut("o")
            }
        }
    }
}
