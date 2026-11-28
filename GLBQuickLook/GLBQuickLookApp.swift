import SwiftUI

@main
struct GLBQuickLookApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup {
            ModelWindowView(document: ModelWindowDocument(), openAdditional: appDelegate.openViewer)
        }
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Open…") { appDelegate.openDocument() }
                    .keyboardShortcut("o")
            }
        }
    }
}
