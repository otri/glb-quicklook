import XCTest

final class GLBRenderCapabilitiesTests: XCTestCase {
    private typealias Object = [String: Any]

    // The selected scene contains a parent and a rigid mesh. The first scene contains
    // a skinned mesh with morph targets and an emissive material.
    private var document: Object {
        [
            "scene": 1, "scenes": [["nodes": [0]], ["nodes": [1]]],
            "nodes": [["mesh": 0, "skin": 0], ["children": [2]], ["mesh": 1]],
            "skins": [["joints": [0]]], "animations": [["channels": [], "samplers": []]],
            "accessors": [["bufferView": 0]],
            "meshes": [
                ["primitives": [["attributes": ["POSITION": 0], "targets": [["POSITION": 0]], "material": 0]]],
                ["primitives": [["attributes": ["POSITION": 0, "COLOR_0": 0, "TEXCOORD_1": 0,
                                                  "TANGENT": 0, "_CUSTOM": 0], "material": 1]]]
            ],
            "materials": [["emissiveFactor": [1, 0, 0]],
                          ["extensions": ["KHR_materials_clearcoat": ["clearcoatFactor": 1]]]]
        ]
    }

    func testSelectedRigidSceneUsesCoreFallbackAndAuthoredPose() throws {
        var asset = document
        asset["extensionsUsed"] = ["KHR_materials_clearcoat", "EXAMPLE_unknown", "KHR_texture_transform"]
        asset["extensionsRequired"] = ["KHR_texture_transform"]
        try GLBRenderCapabilities.check(asset)
    }

    func testRequiredUnlitAndCoreEmissiveMaterialsAreSupported() throws {
        var asset = document
        asset["extensionsUsed"] = ["KHR_materials_unlit"]
        asset["extensionsRequired"] = ["KHR_materials_unlit"]
        asset["materials"] = [[:], ["extensions": ["KHR_materials_unlit": [:]]]]
        try GLBRenderCapabilities.check(asset)
        asset["materials"] = [[:], ["emissiveFactor": [0.3, 0.7, 1]]]
        try GLBRenderCapabilities.check(asset)
    }

    func testUnknownRequiredExtensionNamesTheMissingCapability() {
        var asset = document
        asset["extensionsRequired"] = ["EXAMPLE_unknown"]
        XCTAssertThrowsError(try GLBRenderCapabilities.check(asset)) {
            XCTAssertTrue($0.localizedDescription.contains("EXAMPLE_unknown"))
        }
    }

    func testFirstSceneFallbackRejectsSkinAndMorphs() {
        var asset = document
        asset.removeValue(forKey: "scene")
        XCTAssertThrowsError(try GLBRenderCapabilities.check(asset)) {
            XCTAssertTrue($0.localizedDescription.contains("Skinned"))
        }
        asset["nodes"] = [["mesh": 0]]
        XCTAssertThrowsError(try GLBRenderCapabilities.check(asset)) {
            XCTAssertTrue($0.localizedDescription.contains("Morph"))
        }
    }

    func testOptionalDracoNeedsBackedCoreAccessors() throws {
        var asset = document
        let primitive: Object = ["attributes": ["POSITION": 0], "extensions": ["KHR_draco_mesh_compression": [:]]]
        asset["meshes"] = [[:], ["primitives": [primitive]]]
        try GLBRenderCapabilities.check(asset)
        asset["accessors"] = [["count": 3, "sparse": ["count": 2]] as Object]
        try GLBRenderCapabilities.check(asset)
        asset["accessors"] = [["count": 3]]
        XCTAssertThrowsError(try GLBRenderCapabilities.check(asset)) {
            XCTAssertTrue($0.localizedDescription.contains("Draco"))
        }
    }
}
