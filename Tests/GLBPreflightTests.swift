import Foundation
import GLTFKit2
import RealityKit
import XCTest

final class GLBPreflightTests: XCTestCase {
    private var corpus: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("TestAssets/Fuzz")
    }

    func testControlsAndConversionCandidatesReachTheNativeLoader() throws {
        for name in ["valid_triangle", "empty_scene", "zero_extent", "tiny_extent", "nested_camera",
                     "deep_hierarchy", "no_default_scene", "no_scenes", "out_of_range_mesh_index",
                     "incomplete_triangle", "corrupt_embedded_texture"] {
            XCTAssertNoThrow(try GLBPreflight.validate(url: corpus.appendingPathComponent(name + ".glb")), name)
        }
    }

    @MainActor
    func testCompressedInterleavedQuantizedTriangle() async throws {
        let url = corpus.deletingLastPathComponent().appendingPathComponent("QuantizedTriangle.glb")
        try GLBPreflight.validate(url: url)
        let asset = try GLTFAsset(url: url)
        let positions = try XCTUnwrap(packedFloat3Array(for: asset.accessors[0]))
        XCTAssertEqual(positions, [SIMD3(-1, 0, 0), SIMD3(1, 0, 0), SIMD3(0, 1, 0)])
        XCTAssertEqual(packedFloat3Array(for: asset.accessors[1]), Array(repeating: SIMD3(0, 0, 1), count: 3))
        let uvs = try XCTUnwrap(packedFloat2Array(for: asset.accessors[2]))
        XCTAssertEqual(uvs, [SIMD2(0, 0), SIMD2(1, 0), SIMD2(Float(32768) / 65535, 1)])
        let entity = try await loadViewerEntity(from: url)
        XCTAssertGreaterThan(entity.visualBounds(relativeTo: nil).extents.y, 0)
    }

    func testUnsafeInputsAreRejectedBeforeNativeLoading() throws {
        for name in ["empty_file", "short_header", "bad_magic", "unsupported_glb_version",
                     "wrong_total_length", "oversized_json_chunk", "invalid_json", "bin_before_json",
                     "short_binary_buffer", "buffer_view_outside_buffer", "accessor_overrun",
                     "excessive_accessor_count", "invalid_node_reference", "node_cycle", "nan_vertex_position"] {
            XCTAssertThrowsError(try GLBPreflight.validate(url: corpus.appendingPathComponent(name + ".glb")), name)
        }
    }
}
