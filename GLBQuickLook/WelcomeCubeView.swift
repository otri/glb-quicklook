import SwiftUI

struct WelcomeCubeView: View {
    let viewport: CGSize
    let logoBounds: CGRect
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.self) private var environment
    @State private var preview: DirectModelPreview?
    @State private var camera = ModelTransformController()
    @State private var start = Date()

    var body: some View {
        Group {
            if let preview {
                TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion)) { tick in
                    let angle = reduceMotion ? 0 : Float(tick.date.timeIntervalSince(start).truncatingRemainder(dividingBy: 12)) * .pi / 6
                    let color = Color(nsColor: .windowBackgroundColor).resolve(in: environment)
                    DirectSurface(preview: preview, transform: camera, light: false, spin: angle,
                                  background: [color.linearRed, color.linearGreen, color.linearBlue, 1]) { self.preview = nil }
                }
            } else {
                Image(nsImage: NSApp.applicationIconImage).resizable().scaledToFit()
            }
        }
        .frame(width: logoBounds.width, height: logoBounds.height)
        .position(x: logoBounds.midX, y: logoBounds.midY)
        .task {
            guard let url = Bundle.main.url(forResource: "WelcomeCube", withExtension: "glb") else { return }
            let result = try? await preparePreview(url, budget: ModelLoadBudget(), rotatingNode: "Cube") { _ in }
            guard !Task.isCancelled else { return }
            camera = ModelTransformController()
            start = Date()
            preview = result
        }
    }
}
