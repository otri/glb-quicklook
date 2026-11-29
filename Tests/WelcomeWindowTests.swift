import GLTFKit2
import XCTest

@MainActor
final class WelcomeWindowTests: XCTestCase {
    private var welcomeFile: URL {
        get throws { try XCTUnwrap(Bundle(for: Self.self).url(forResource: "WelcomeCube", withExtension: "glb")) }
    }

    func testWelcomeModelContainsIndependentCubeAndHoop() async throws {
        let asset = try GLTFAsset(url: welcomeFile)
        XCTAssertEqual(Set(asset.nodes.compactMap(\.name)), ["Cube", "Hoop"])
        let preview = try await preparePreview(welcomeFile, budget: ModelLoadBudget(), rotatingNode: "Cube") { _ in }
        XCTAssertGreaterThan(preview.extents.y, 0)
    }

    func testDropUsesCurrentWindowFirstAndPreservesFileOrder() throws {
        let first = try welcomeFile
        let second = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("TestAssets/QuantizedTriangle.glb")
        let invalid = [URL(fileURLWithPath: #filePath), URL(string: "https://example.com/model.glb")!,
                       first.deletingLastPathComponent()]
        var current: [URL] = [], others: [URL] = []
        XCTAssertFalse(ModelWindowView.openDroppedFiles(invalid, inWindow: { current.append($0) },
                                                        additional: { others.append($0) }))
        XCTAssertTrue(ModelWindowView.openDroppedFiles(invalid + [first, second], inWindow: { current.append($0) },
                                                       additional: { others.append($0) }))
        XCTAssertEqual(current, [first])
        XCTAssertEqual(others, [second])
    }
}
