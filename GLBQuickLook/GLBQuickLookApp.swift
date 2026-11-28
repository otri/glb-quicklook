import SwiftUI

@main
struct GLBQuickLookApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    @AppStorage(PreviewBackgroundPreference.key, store: PreviewBackgroundPreference.shared)
    private var backgroundMode = PreviewBackgroundPreference.dark

    var body: some Scene {
        Window("GLB Quick Look", id: AppDelegate.mainWindowID) {
            ModelWindowView(document: appDelegate.mainDocument, openAdditional: appDelegate.openViewer)
        }
        .defaultLaunchBehavior(.presented)
        .commands {
            CommandGroup(after: .toolbar) {
                Picker("Preview Background", selection: $backgroundMode) {
                    ForEach(PreviewBackgroundPreference.allCases, id: \.self) { mode in
                        Text(verbatim: mode.title).tag(mode)
                    }
                }
                .pickerStyle(.menu)
            }
            CommandGroup(replacing: .newItem) {
                Button("Open…") { appDelegate.openDocument() }
                    .keyboardShortcut("o")
            }
        }
    }
}
