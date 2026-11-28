import SwiftUI

@Observable
final class ModelWindowDocument {
    var url: URL?
    init(url: URL? = nil) { self.url = url }
}

struct ModelWindowView: View {
    let document: ModelWindowDocument
    @State private var loadID = UUID()
    @State private var targeted = false
    let openAdditional: (URL) -> Void
    let didSelectFile: (URL) -> Void

    init(document: ModelWindowDocument, openAdditional: @escaping (URL) -> Void,
         didSelectFile: @escaping (URL) -> Void = { _ in }) {
        self.document = document
        self.openAdditional = openAdditional
        self.didSelectFile = didSelectFile
    }

    var body: some View {
        Group {
            if let url = document.url {
                ViewerHostView(url: url)
                    .id(loadID)
            } else {
                VStack(spacing: 8) {
                    Color.clear
                        .frame(width: 180, height: 136)
                        .anchorPreference(key: LogoBoundsKey.self, value: .bounds) { $0 }
                        .padding(.bottom, 8)
                    Text("Drop a .glb model here.")
                        .font(.title2)
                    Text("In Finder, select a .glb file and press the Space bar to preview it.")
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(28)
                .frame(minWidth: 420, maxWidth: .infinity, minHeight: 280, maxHeight: .infinity)
                .backgroundPreferenceValue(LogoBoundsKey.self) { anchor in
                    GeometryReader { proxy in
                        if let anchor {
                            WelcomeCubeView(viewport: proxy.size, logoBounds: proxy[anchor])
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                    }
                }
            }
        }
        .contentShape(Rectangle())
        .dropDestination(for: URL.self) { urls, _ in
            Self.openDroppedFiles(urls, inWindow: { file in
                loadID = UUID()
                document.url = file
                didSelectFile(file)
            }, additional: openAdditional)
        } isTargeted: { targeted = $0 }
        .overlay {
            if targeted {
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(Color.accentColor, lineWidth: 2)
                    .padding(4)
                    .allowsHitTesting(false)
            }
        }
        .navigationTitle(document.url?.lastPathComponent ?? String(localized: "GLB Quick Look"))
    }

    static func openDroppedFiles(_ urls: [URL], inWindow: (URL) -> Void, additional: (URL) -> Void) -> Bool {
        let files = urls.filter {
            $0.isFileURL && !$0.hasDirectoryPath && $0.pathExtension.lowercased() == "glb"
                && (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }
        guard let first = files.first else { return false }
        inWindow(first)
        files.dropFirst().forEach(additional)
        return true
    }
}

private struct LogoBoundsKey: PreferenceKey {
    static let defaultValue: Anchor<CGRect>? = nil

    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}
