"""Generate a valid, geometry-heavy GLB for opt-in loader stress tests."""
import argparse
from array import array
import json
import math
from pathlib import Path
import struct
import sys


def generate(path, target_mb):
    # Each tile owns its vertex and index buffers and is used by a scene node.
    side = 256
    vertices = array("f")
    indices = array("I")
    for y in range(side):
        for x in range(side):
            vertices.extend((x / (side - 1), y / (side - 1), 0, 0, 0, 1))
            i = y * side + x
            if x + 1 < side and y + 1 < side:
                indices.extend((i, i + 1, i + side, i + 1, i + side + 1, i + side))
    if sys.byteorder != "little":
        vertices.byteswap()
        indices.byteswap()
    tile_size = len(vertices) * 4 + len(indices) * 4
    count = math.ceil(target_mb * 1_000_000 / tile_size)
    views, accessors, meshes, nodes = [], [], [], []
    for tile in range(count):
        offset = tile * tile_size
        views.extend([dict(buffer=0, byteOffset=offset, byteLength=len(vertices)*4, byteStride=24),
                      dict(buffer=0, byteOffset=offset+len(vertices)*4, byteLength=len(indices)*4)])
        vec = dict(bufferView=2*tile, componentType=5126, count=side*side, type="VEC3")
        accessors.extend([dict(vec, min=[0, 0, 0], max=[1, 1, 0]), dict(vec, byteOffset=12),
                          dict(bufferView=2*tile+1, componentType=5125, count=len(indices), type="SCALAR")])
        meshes.append(dict(primitives=[dict(attributes=dict(POSITION=3*tile, NORMAL=3*tile+1), indices=3*tile+2)]))
        width = math.ceil(math.sqrt(count))
        nodes.append(dict(mesh=tile, translation=[tile % width, tile // width, 0]))
    doc = dict(asset=dict(version="2.0"), scene=0, scenes=[dict(nodes=list(range(count)))],
               nodes=nodes, meshes=meshes, accessors=accessors, bufferViews=views,
               buffers=[dict(byteLength=tile_size*count)])
    header = json.dumps(doc, separators=(",", ":")).encode()
    header += b" " * (-len(header) % 4)
    total = 28 + len(header) + tile_size*count
    with path.open("xb") as out:
        out.write(struct.pack("<4sIIII", b"glTF", 2, total, len(header), 0x4E4F534A))
        out.write(header)
        out.write(struct.pack("<II", tile_size*count, 0x004E4942))
        for _ in nodes:
            vertices.tofile(out)
            indices.tofile(out)
    print(f"{total:,} bytes, {count:,} meshes, {count*len(indices)//3:,} triangles")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("path", type=Path)
    parser.add_argument("--mb", type=int, default=500, choices=range(1, 4001), metavar="1..4000")
    args = parser.parse_args()
    generate(args.path, args.mb)
