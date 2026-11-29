"""Count ETC1S symbols or check index planes for full-detail paired furniture GLBs."""
import argparse
import ctypes
import hashlib
import json
import mmap
import os
from pathlib import Path
import shutil
import struct
import subprocess
import sys


def build(source, output, mode):
    here = Path(__file__).resolve().parent
    runtime = here.parents[1] / "Runtime/NoGraphics/ETC1S"
    output.mkdir(parents=True, exist_ok=True)
    measured = mode in ("counts", "lengths")
    variant = "counted" if mode == "counts" else mode
    if measured:
        pinned = {
            "basisu_transcoder.cpp": "270f63b8e0ed9781effa5894ab9dbf4933654b7c43cb54e1b5955792eaa342fc",
            "basisu_transcoder_internal.h": "4a6ea305d12f671abf775a9439312355a008b1e13b4c647d20529c3aa47228c4",
        }
        for name, digest in pinned.items():
            if hashlib.sha256((source / name).read_bytes()).hexdigest() != digest:
                raise ValueError(f"The counting patch requires KTX-Software v4.2.1 {name}")
        private = output / f"{variant}-source"
        shutil.copytree(source, private, dirs_exist_ok=True)
        subprocess.run(["patch", "-sf", "-p1", "-i", here / f"{mode}.patch"], cwd=private, check=True)
        source = private
    library = output / (f"{variant}.dylib" if measured else "original.dylib")
    subprocess.run(["xcrun", "clang++", "-dynamiclib", "-O3", "-DNDEBUG", "-g", "-std=c++20",
                    "-DBASISD_SUPPORT_KTX2=0", "-DBASISD_SUPPORT_KTX2_ZSTD=0",
                    "-I", source, "-I", runtime, runtime / "IndexDecoder.cpp", runtime / "Split.cpp",
                    here / "Probe.cpp", "-o", library], check=True)
    return library


def visit(product, root, probe, mode):
    with (root / product["path"]).open("rb") as fd, mmap.mmap(fd.fileno(), 0, access=mmap.ACCESS_COPY) as glb:
        json_len = struct.unpack_from("<I", glb, 12)[0]
        scene = json.loads(glb[20:20 + json_len])
        bin_offset = 28 + json_len
        material = scene["materials"][0]["pbrMetallicRoughness"]
        for role in ["baseColorTexture", "metallicRoughnessTexture"]:
            texture = scene["textures"][material[role]["index"]]
            image = scene["images"][texture["extensions"]["KHR_texture_basisu"]["source"]]
            view = scene["bufferViews"][image["bufferView"]]
            offset = bin_offset + view.get("byteOffset", 0)
            length = view["byteLength"]
            if length < 80 or offset + length > len(glb):
                raise ValueError("Invalid image bounds")
            width, height = struct.unpack_from("<II", glb, offset + 20)
            levels, scheme = struct.unpack_from("<II", glb, offset + 40)
            if scheme != 1:
                raise ValueError(f"Expected BasisLZ for {role}")
            if mode in ("counts", "lengths"):
                print(f"map,{product['id']},{role}", file=sys.stderr, flush=True)
            address = ctypes.addressof(ctypes.c_char.from_buffer(glb, offset))
            if not probe(address, length, width, height, levels, mode == "verify"):
                raise ValueError(f"Decode or index comparison failed for {product['id']} {role}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=["counts", "lengths", "verify", "sample"])
    for name in ["source", "work", "manifest", "root"]:
        parser.add_argument(name, type=Path)
    parser.add_argument("--rounds", type=int, default=1)
    args = parser.parse_args()
    library = build(args.source.resolve(), args.work.resolve(), args.mode)
    probe = ctypes.CDLL(str(library)).probeIndices
    probe.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_uint32, ctypes.c_uint32,
                      ctypes.c_uint32, ctypes.c_bool]
    probe.restype = ctypes.c_int
    products = [p for p in json.loads(args.manifest.read_text())
                if p["cohort"] == "sample" and p["paired"] and p["lod"] == 0]
    if not products or args.rounds < 1:
        parser.error("Expected products and at least one round")
    print(f"{args.mode} pid {os.getpid()}, {len(products)} models", flush=True)
    for _ in range(args.rounds):
        for product in products:
            visit(product, args.root, probe, args.mode)
