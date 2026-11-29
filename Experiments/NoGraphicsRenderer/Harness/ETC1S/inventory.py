"""Count distinct images bound by primitives in each full-detail furniture GLB."""
import argparse
from collections import Counter
import json
from pathlib import Path
import struct


def textures(node):
    if not isinstance(node, dict):
        return
    for name, value in node.items():
        if name.endswith("Texture") and isinstance(value, dict) and "index" in value:
            yield value["index"]
        elif name != "extras":
            yield from textures(value)


def inspect(path):
    with path.open("rb") as f:
        header = f.read(20)
        size, = struct.unpack_from("<I", header, 12)
        gltf = json.loads(f.read(size))
        base = 28 + size
        materials = {p["material"] for mesh in gltf.get("meshes", []) for p in mesh["primitives"] if "material" in p}
        images = set()
        for i in materials:
            for index in textures(gltf["materials"][i]):
                t = gltf["textures"][index]
                image = t.get("extensions", {}).get("KHR_texture_basisu", t)["source"]
                images.add(image)
        etc = 0
        for i in images:
            im = gltf["images"][i]
            if im.get("mimeType") == "image/ktx2":
                view = gltf["bufferViews"][im["bufferView"]]
                f.seek(base + view.get("byteOffset", 0) + 44)
                scheme, = struct.unpack("<I", f.read(4))
                etc += scheme == 1
        return len(images), etc


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("dataset", type=Path)
    args = parser.parse_args()
    all_images, basislz = Counter(), Counter()
    for path in sorted((args.dataset / "objects_ktx2").glob("*/*.glb")):
        n, e = inspect(path)
        all_images[n] += 1
        basislz[e] += 1
    if not all_images:
        parser.error("No full-detail GLBs found in objects_ktx2")
    print(json.dumps({"models": all_images.total(), "images": dict(sorted(all_images.items())),
                      "basisLZImages": dict(sorted(basislz.items()))}, indent=2))
