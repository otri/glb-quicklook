# GLB Quick Look

[English](README.md) | 日本語

.glb (glTF Binary) を Finder のスペースキーでプレビューする macOS Quick Look 拡張。
Apple silicon 対応。macOS 26 以降では、対応する KTX2 マテリアルを埋め込んだ静的モデルを GLTFKit2 で読み込み、Metal 4 で直接描画します。アニメーションなどの他のシーンや macOS 15 での表示には RealityKit を使用します。

- ドラッグで回転、右ドラッグ、Shift＋ドラッグ、または Command＋ドラッグでパン。
- トラックパッドでは2本指でスライドしてパン、ピンチでカメラを前後に移動。Magic Mouse ではスクロールでズーム、Command を押しながらスクロールするとパン。
- プレビュー右上の丸いアイコン、またはアプリの「表示」→「プレビューの背景」から、「システム設定に従う」「ライトモード」「ダークモード」を選べます。設定はアプリと Finder で共有され、開いているプレビューと次に開くモデルに反映されます。
- 壊れたファイルは Quick Look 標準のファイル情報表示にフォールバック
- アプリで .glb を開くと単体ビューアウィンドウで表示 (Finder の「このアプリケーションで開く」/ Cmd+O)
  - ダブルクリックの既定アプリにするには: Finder で .glb を選択 → 「情報を見る」→「このアプリケーションで開く」で GLBQuickLook を選び「すべてを変更…」

## インストール (Homebrew)

```bash
brew install trapple/tap/glb-quicklook
open /Applications/GLBQuickLook.app   # 初回のみ: Quick Look 拡張の登録
```

## ソースからビルド

ビルドには Apple silicon Mac、Metal ツールチェーンを含む Xcode 26 以降、CMake、XcodeGen（`brew install cmake xcodegen`）が必要です。アプリは macOS 15 以降で動作します。

```bash
make install   # vendor取得 → xcodegen → xcodebuild → /Applications に配置 → 拡張登録
```

プレビューが出ないときは `make reset` (qlmanage キャッシュリセット) と `killall Finder`。
それでも出ないときは `pluginkit -m | grep GLBQuickLook` で登録を確認する。

## 開発

```bash
make fixtures  # テスト用 .glb (Khronos サンプル) を fixtures/ に取得
make test      # ユニットテスト
make stress-test  # build/load-stress に 501 MB のモデルを生成し、Release で負荷試験
make ql        # qlmanage -p fixtures/Box.glb で直接プレビュー起動
```

## ライセンス

[MIT](LICENSE)
