import Foundation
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

    func testUnsafeInputsAreRejectedBeforeNativeLoading() throws {
        for name in ["empty_file", "short_header", "bad_magic", "unsupported_glb_version",
                     "wrong_total_length", "oversized_json_chunk", "invalid_json", "bin_before_json",
                     "short_binary_buffer", "buffer_view_outside_buffer", "accessor_overrun",
                     "excessive_accessor_count", "invalid_node_reference", "node_cycle", "nan_vertex_position"] {
            XCTAssertThrowsError(try GLBPreflight.validate(url: corpus.appendingPathComponent(name + ".glb")), name)
        }
    }
}
