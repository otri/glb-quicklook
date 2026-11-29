"""Run the meshopt stage comparison on the paired full-detail furniture sample."""
import argparse
import csv
import json
from pathlib import Path
import struct
import subprocess


def descriptors(path):
    with path.open("rb") as source:
        magic, version, size, length, kind = struct.unpack("<5I", source.read(20))
        if (magic, version, size, kind) != (0x46546C67, 2, path.stat().st_size, 0x4E4F534A):
            raise ValueError(f"Invalid GLB header in {path}")
        doc = json.loads(source.read(length))
        bin_size, kind = struct.unpack("<2I", source.read(8))
        start = source.tell()
        if kind != 0x004E4942 or start + bin_size != size:
            raise ValueError(f"Invalid BIN chunk in {path}")
    modes = {("ATTRIBUTES", "NONE"): 0, ("ATTRIBUTES", "OCTAHEDRAL"): 1, ("TRIANGLES", "NONE"): 2}
    for view in doc["bufferViews"]:
        ext = view.get("extensions", {}).get("EXT_meshopt_compression")
        if ext is None:
            continue
        offset = ext.get("byteOffset", 0)
        length = ext["byteLength"]
        if ext["buffer"] != 0 or not 0 <= offset < offset + length <= bin_size:
            raise ValueError(f"Invalid compressed view in {path}")
        kind = modes[ext["mode"], ext.get("filter", "NONE")]
        yield f"{start + offset},{length},{ext['count']},{ext['byteStride']},{kind}"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("manifest", type=Path)
    parser.add_argument("root", type=Path)
    parser.add_argument("--bin", type=Path, default=Path("build/nographics-renderer/bin"))
    args = parser.parse_args()
    fields = "round serialMS indicesMS attributesMS parallelMS hybridMS directoryMS gpuMS maxNormalError".split()
    for p in json.loads(args.manifest.read_text()):
        if not (p["cohort"] == "sample" and p["paired"] and p["lod"] == 0):
            continue
        path = args.root / p["path"]
        run = subprocess.run([args.bin / "meshopt-compare", args.bin / "meshopt.metallib", path,
                              *descriptors(path)], check=True, text=True, stdout=subprocess.PIPE)
        for values in csv.reader(run.stdout.splitlines()):
            times = {k: float(v) for k, v in zip(fields, values, strict=True)}
            print(json.dumps({"id": p["id"], "triangles": p["triangles"], **times}), flush=True)


if __name__ == "__main__":
    main()
