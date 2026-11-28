import SwiftUI
import RealityKit

/// アプリ単体ビューア: ロード中/エラー表示を挟んで ModelPreviewView を出す
struct ViewerHostView: View {
    let url: URL
    @State private var session: ModelLoadSession?

    var body: some View {
        ZStack {
            if let session { ModelLoadContent(session: session) }
        }
        // ideal/max の明示は初期ウィンドウサイズを 900x660 にするために必要 (実測)。
        // これが無いと AppDelegate 側の setContentSize が表示時に打ち消され、
        // 最小サイズ (480x360) のウィンドウになる
        .frame(
            minWidth: 480, idealWidth: 900, maxWidth: .infinity,
            minHeight: 360, idealHeight: 660, maxHeight: .infinity)
        .onChange(of: url, initial: true) {
            session?.cancel()
            session = ModelLoadSession(url: url)
        }
        .onDisappear { session?.cancel() }
    }
}
