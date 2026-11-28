import SwiftUI

@main
struct GLBQuickLookApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Window("GLB Quick Look", id: AppDelegate.mainWindowID) {
            ModelWindowView(document: appDelegate.mainDocument, openAdditional: appDelegate.openViewer)
        }
        .defaultLaunchBehavior(.presented)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Open…") { appDelegate.openDocument() }
                    .keyboardShortcut("o")
            }
        }
    }
}
