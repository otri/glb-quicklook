#!/usr/bin/env python3
"""Generate small, deterministic GLB regression inputs using only the stdlib."""

import argparse
import copy
import hashlib
import json
from pathlib import Path
import struct


ROOT = Path(__file__).resolve().parents[1]
DEFAULT_OUTPUT = ROOT / "Tests" / "Fixtures" / "Fuzz"
JSON_CHUNK = 0x4E4F534A
BIN_CHUNK = 0x004E4942


def chunk(kind, payload):
    padding = b" " if kind == JSON_CHUNK else b"\0"
    payload += padding * (-len(payload) % 4)
    return struct.pack("<II", len(payload), kind) + payload


def container(chunks):
    body = b"".join(chunks)
    return struct.pack("<4sII", b"glTF", 2, 12 + len(body)) + body


def glb(document, binary=None):
    payload = json.dumps(document, sort_keys=True, separators=(",", ":"),
                         allow_nan=False).encode("utf-8")
    chunks = [chunk(JSON_CHUNK, payload)]
    if binary is not None:
        chunks.append(chunk(BIN_CHUNK, binary))
    return container(chunks)


def triangle(extent=1.0):
    # Round bounds through float32, matching the actual accessor data.
    extent = struct.unpack("<f", struct.pack("<f", extent))[0]
    binary = struct.pack("<9f3H", 0, 0, 0, extent, 0, 0, 0, extent, 0, 0, 1, 2)
    document = {
        "asset": {"version": "2.0", "generator": "GLBQuickLook fuzz corpus v1"},
        "scene": 0,
        "scenes": [{"nodes": [0]}],
        "nodes": [{"mesh": 0}],
        "meshes": [{"primitives": [{"attributes": {"POSITION": 0}, "indices": 1}]}],
        "buffers": [{"byteLength": len(binary)}],
        "bufferViews": [
            {"buffer": 0, "byteOffset": 0, "byteLength": 36, "target": 34962},
            {"buffer": 0, "byteOffset": 36, "byteLength": 6, "target": 34963},
        ],
        "accessors": [
            {"bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3",
             "min": [0, 0, 0], "max": [extent, extent, 0]},
            {"bufferView": 1, "componentType": 5123, "count": 3, "type": "SCALAR",
             "min": [0], "max": [2]},
        ],
    }
    return document, binary


def corpus():
    seed_document, seed_binary = triangle()
    seed = glb(seed_document, seed_binary)
    cases = []

    def add(name, stage, expected, mutation, data):
        cases.append(({
            "file": name + ".glb", "target_stage": stage,
            "expected_outcome": expected, "mutation": mutation,
            "bytes": len(data), "sha256": hashlib.sha256(data).hexdigest(),
            "runtime_status": "not_run",
        }, data))

    def mutate(name, stage, expected, description, edit):
        document, binary = copy.deepcopy(seed_document), seed_binary
        binary = edit(document, binary)
        add(name, stage, expected, description, glb(document, binary))

    add("valid_triangle", "control", "render", "Unmodified indexed triangle.", seed)
    add("empty_scene", "framing", "empty_or_reject",
        "Valid scene without renderable entities.",
        glb({"asset": {"version": "2.0"}, "scene": 0, "scenes": [{}]}))
    for name, extent in [("zero_extent", 0), ("tiny_extent", 1e-39)]:
        document, binary = triangle(extent)
        add(name, "framing", "finite_or_reject",
            "Triangle extent is " + str(extent) + "; guard zero bounds and scale overflow.",
            glb(document, binary))

    document = copy.deepcopy(seed_document)
    document["cameras"] = [{"type": "perspective",
                            "perspective": {"yfov": 0.785398, "znear": 0.01}}]
    document["nodes"][0]["children"] = [1]
    document["nodes"].append({"camera": 0})
    add("nested_camera", "sanitization", "render_without_imported_camera",
        "Add a camera below the mesh node.", glb(document, seed_binary))

    document = copy.deepcopy(seed_document)
    document["nodes"] = [{"children": [index + 1]} for index in range(64)]
    document["nodes"].append({"mesh": 0})
    add("deep_hierarchy", "traversal", "render",
        "Place the triangle below 64 parent nodes; bounded recursion control.",
        glb(document, seed_binary))

    document = copy.deepcopy(seed_document)
    del document["scene"]
    add("no_default_scene", "scene_selection", "render",
        "Omit the optional default scene; GLTFKit2 selects the first scene.",
        glb(document, seed_binary))
    del document["scenes"]
    add("no_scenes", "scene_selection", "reject",
        "Omit all scenes; valid glTF storage asset without a scene for this viewer.",
        glb(document, seed_binary))

    add("empty_file", "container", "reject", "Zero-byte input.", b"")
    add("short_header", "container", "reject", "Truncate the 12-byte header.", seed[:8])
    add("bad_magic", "container", "reject", "Replace only the container magic.", b"BAD!" + seed[4:])
    add("unsupported_glb_version", "container", "reject", "Set GLB container version to 99.",
        seed[:4] + struct.pack("<I", 99) + seed[8:])
    add("wrong_total_length", "container", "reject", "Declare four bytes beyond end of file.",
        seed[:8] + struct.pack("<I", len(seed) + 4) + seed[12:])
    add("oversized_json_chunk", "container", "reject",
        "Declare a near-4-GiB JSON chunk in a small file; reject before allocating.",
        seed[:12] + struct.pack("<I", 0xFFFFFFFC) + seed[16:])
    add("invalid_json", "json", "reject", "Valid container around incomplete JSON.",
        container([chunk(JSON_CHUNK, b'{"asset":')]))
    add("bin_before_json", "container", "reject", "Reverse the two well-formed chunks.",
        container([chunk(BIN_CHUNK, seed_binary),
                   chunk(JSON_CHUNK, json.dumps(seed_document).encode("utf-8"))]))

    def short_buffer(document, binary):
        return binary[:36]

    mutate("short_binary_buffer", "buffer", "reject",
           "Remove index bytes while preserving the declared buffer size.", short_buffer)

    def outside_view(document, binary):
        document["bufferViews"][0]["byteOffset"] = 44
        return binary

    mutate("buffer_view_outside_buffer", "buffer", "reject",
           "Position buffer view starts beyond the declared buffer.", outside_view)

    def accessor_overrun(document, binary):
        document["accessors"][0]["count"] = 4
        return binary

    mutate("accessor_overrun", "accessor", "reject",
           "Request four vertices from a three-vertex buffer view.", accessor_overrun)

    def excessive_count(document, binary):
        document["accessors"][0]["count"] = 0x7FFFFFFF
        return binary

    mutate("excessive_accessor_count", "accessor", "reject",
           "Huge declared count with tiny data; reject before allocation or iteration.", excessive_count)

    def missing_node(document, binary):
        document["scenes"][0]["nodes"] = [999]
        return binary

    mutate("invalid_node_reference", "references", "reject",
           "Scene references a nonexistent node.", missing_node)

    def cycle(document, binary):
        document["nodes"][0]["children"] = [0]
        return binary

    mutate("node_cycle", "traversal", "reject",
           "A node references itself; exercise cycle detection before recursion.", cycle)

    def invalid_index(document, binary):
        document["accessors"][1]["max"] = [3]
        return binary[:36] + struct.pack("<3H", 0, 1, 3)

    mutate("out_of_range_mesh_index", "mesh_conversion", "reject",
           "Index 3 addresses a fourth vertex when only three exist; conversion crash candidate.",
           invalid_index)

    def incomplete_triangle(document, binary):
        document["buffers"][0]["byteLength"] = 40
        document["bufferViews"][1]["byteLength"] = 4
        document["accessors"][1].update(count=2, max=[1])
        return binary[:40]

    mutate("incomplete_triangle", "mesh_conversion", "reject",
           "Two indices in TRIANGLES mode; buffer ranges remain consistent.", incomplete_triangle)

    def nan_position(document, binary):
        return struct.pack("<I", 0x7FC00000) + binary[4:]

    mutate("nan_vertex_position", "geometry", "reject",
           "Replace one binary position component with NaN; JSON remains finite.", nan_position)

    def corrupt_texture(document, binary):
        binary += b"\0" * (-len(binary) % 4) + b"BAD!"
        document["buffers"][0]["byteLength"] = len(binary)
        document["bufferViews"].append({"buffer": 0, "byteOffset": 44, "byteLength": 4})
        document["images"] = [{"bufferView": 2, "mimeType": "image/png"}]
        document["textures"] = [{"source": 0}]
        # Supply valid UVs so invalid image bytes are the intended defect.
        uv_offset = len(binary)
        binary += struct.pack("<6f", 0, 0, 1, 0, 0, 1)
        document["buffers"][0]["byteLength"] = len(binary)
        document["bufferViews"].append({"buffer": 0, "byteOffset": uv_offset,
                                         "byteLength": 24, "target": 34962})
        document["accessors"].append({"bufferView": 3, "componentType": 5126,
                                       "count": 3, "type": "VEC2"})
        document["materials"] = [{"pbrMetallicRoughness": {"baseColorTexture": {"index": 0}}}]
        document["meshes"][0]["primitives"][0]["material"] = 0
        document["meshes"][0]["primitives"][0]["attributes"]["TEXCOORD_0"] = 2
        return binary

    mutate("corrupt_embedded_texture", "image_decode", "reject_or_omit_texture",
           "Valid texture references and UVs around four invalid PNG bytes.", corrupt_texture)
    return cases


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, default=DEFAULT_OUTPUT)
    parser.add_argument("--check", action="store_true",
                        help="Check checked-in bytes and manifest without writing.")
    args = parser.parse_args()
    cases = corpus()
    files = {metadata["file"]: data for metadata, data in cases}
    manifest = {"schema_version": 1, "generator": "scripts/generate_fuzz_fixtures.py",
                "cases": [metadata for metadata, _ in cases]}
    files["manifest.json"] = (json.dumps(manifest, indent=2) + "\n").encode("utf-8")
    if args.check:
        mismatches = [name for name, data in files.items()
                      if not (args.output / name).is_file()
                      or (args.output / name).read_bytes() != data]
        unexpected = sorted(path.name for path in args.output.glob("*.glb")
                            if path.name not in files)
        if mismatches or unexpected:
            parser.exit(1, "Corpus mismatch: " + ", ".join(mismatches + unexpected) + "\n")
    else:
        args.output.mkdir(parents=True, exist_ok=True)
        for name, data in files.items():
            (args.output / name).write_bytes(data)
    print(f"{'Checked' if args.check else 'Generated'} {len(cases)} GLB fixtures in {args.output}")


if __name__ == "__main__":
    main()
