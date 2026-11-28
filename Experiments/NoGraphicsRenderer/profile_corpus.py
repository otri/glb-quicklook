"""Run the M2 Max furniture benchmark against a local CodePawl ABO GLB export."""

import argparse
from collections import Counter
import hashlib
import itertools
import json
import math
from pathlib import Path
import random
import struct
import subprocess

from profile_frames import MODES, measure


def select_products(root):
    with (root / "metadata.jsonl").open() as stream:
        products = sorted(map(json.loads, stream), key=lambda p: (p["ktx2_bytes"], p["id"]))
    cases = []
    for band in range(6):
        group = products[len(products) * band // 6:len(products) * (band + 1) // 6]
        ranked = sorted(group, key=lambda p: hashlib.sha256(("20261129:" + p["id"]).encode()).digest())
        cases.extend((p, band + 1, "sample") for p in ranked[:8])
    added = {p["id"] for p, _, _ in cases}
    for field in ("ktx2_bytes", "triangles"):
        product = max(products, key=lambda p: p[field])
        if product["id"] not in added:
            cases.append((product, 0, "stress"))
            added.add(product["id"])
    return cases


def metadata(path):
    with path.open("rb") as stream:
        header = stream.read(20)
        doc = json.loads(stream.read(struct.unpack_from("<I", header, 12)[0]))
    flags = set()
    for m in doc.get("materials", []):
        if m.get("alphaMode", "OPAQUE") != "OPAQUE":
            flags.add("alpha")
        pbr = m.get("pbrMetallicRoughness", {})
        if not all((m.get("normalTexture"), pbr.get("baseColorTexture"), pbr.get("metallicRoughnessTexture"))):
            flags.add("missing required map")
        if m.get("emissiveTexture") or any(m.get("emissiveFactor", [])):
            flags.add("emissive")
        if m.get("occlusionTexture") or m.get("extensions"):
            flags.add("additional material features")
    if sum(len(mesh["primitives"]) for mesh in doc.get("meshes", [])) != 1:
        flags.add("multiple primitives")
    return sorted(flags)


def camera_distance(extents):
    # Geometry has been centered and scaled to a unit longest side in both renderers.
    # Fit all eight corners within 90% of the width and height of the 34° view.
    def unit(v):
        return tuple(x / math.hypot(*v) for x in v)

    def dot(a, b):
        return sum(x * y for x, y in zip(a, b))

    z = unit((0.70, 0.48, 1.22))
    x = unit((z[2], 0, -z[0]))
    y = (z[1] * x[2], z[2] * x[0] - z[0] * x[2], -z[1] * x[0])
    half_scale = 0.5 / max(extents)
    slope = 0.90 * math.tan(math.radians(17))
    corners = itertools.product(*[(-v * half_scale, v * half_scale) for v in extents])
    return max(dot(p, z) + max(abs(dot(p, x)) / 1.5, abs(dot(p, y))) / slope for p in corners)


def make_case(root, product, band, cohort, level=0):
    variant = product["lods"][level - 1] if level else None
    path = variant["file"] if level else product["ktx2_file"]
    return dict(id=product["id"], category=product["product_type"], band=band, cohort=cohort,
                lod=level, path=path, camera_distance=camera_distance(product["size_metres"]),
                file_bytes=(root / path).stat().st_size,
                triangles=(variant or product)["triangles"], flags=metadata(root / path))


def read_pixels(path):
    return subprocess.check_output(["magick", str(path), "-alpha", "off", "-depth", "8", "rgb:-"])


def visual_checks(directory, modes):
    # Compare decoded pixels if PNG encoders produced different file bytes.
    def identical(a, b):
        x, y = (directory / f"{mode}.png" for mode in (a, b))
        return x.read_bytes() == y.read_bytes() or read_pixels(x) == read_pixels(y)

    masks = []
    foreground = []
    touches_edge = False
    for mode in ("etc-hybrid", "realitykit"):
        rgb = read_pixels(directory / f"{mode}.png")
        if len(rgb) != 768 * 512 * 3:
            raise ValueError("Unexpected frame dimensions")
        # RealityKit color-manages its clear color. Use the actual corner color.
        bg = rgb[:3]
        if min(bg[0], bg[2]) < 200 or bg[1] > 90:
            raise ValueError(f"Missing validation background in {mode}: {tuple(bg)}")
        mask = bytearray(max(abs(r - bg[0]), abs(g - bg[1]), abs(b - bg[2])) > 4
                         for r, g, b in zip(rgb[::3], rgb[1::3], rgb[2::3]))
        touches_edge |= any(mask[:768]) or any(mask[-768:]) or any(mask[::768]) or any(mask[767::768])
        masks.append(mask)
        foreground.append(sum(mask))
    intersection = sum(x & y for x, y in zip(*masks))
    union = sum(foreground) - intersection
    return dict(etc_equal=identical("etc-astc", "etc-hybrid"), astc_equal=identical("astc", "hybrid")
                if "astc" in modes else None, foreground_pixels=foreground,
                silhouette_iou=intersection / union if union else 0, touches_edge=touches_edge)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for arg in ("executable", "dataset", "output"):
        parser.add_argument(arg, type=Path)
    args = parser.parse_args()
    root, dest = args.dataset, args.output
    exe = args.executable.resolve()
    dest.mkdir(parents=True, exist_ok=True)
    products = select_products(root)
    cases = [make_case(root, *p) for p in products]
    lod_modes = ("etc-astc", "etc-hybrid", "realitykit")
    rng = random.Random(20261129)

    def run(case, mode, iteration, log):
        folder = dest / case["id"] / str(case["lod"])
        if not iteration:
            folder = folder / "mask"
        folder.mkdir(parents=True, exist_ok=True)
        options = ["--distance", str(case["camera_distance"])]
        if not iteration:
            options.append("--mask-background")
        try:
            row = measure(exe, root / case["path"], folder, mode, options)
        except subprocess.CalledProcessError as e:
            lines = (e.stderr or "").strip().splitlines()
            row = dict(mode=mode, error=lines[-1] if lines else f"exit {e.returncode}", exit=e.returncode)
        except subprocess.TimeoutExpired:
            row = dict(mode=mode, error="timeout")
        log.write(json.dumps(dict(id=case["id"], lod=case["lod"], round=iteration, **row)) + "\n")
        log.flush()
        return row

    def screen(case, modes, log):
        # Screening precedes measured rounds. Failures stay in the manifest.
        failures = {}
        for mode in modes:
            row = run(case, mode, 0, log)
            if "error" in row:
                failures[mode] = row["error"]
        case["failures"] = failures
        if not failures:
            case["visual"] = visual_checks(dest / case["id"] / str(case["lod"]) / "mask", modes)
        v = case.get("visual", {})
        case["paired"] = (
            not failures and not case["flags"] and v["etc_equal"] and v["astc_equal"] is not False
            and min(v["foreground_pixels"]) > 0 and not v["touches_edge"] and v["silhouette_iou"] >= 0.95
        )

    with (dest / "observations.jsonl").open("w") as log:
        for case in cases:
            screen(case, MODES, log)
        for band in range(1, 7):
            source = next((c for c in cases if c["band"] == band and c["lod"] == 0 and c["paired"]), None)
            if not source:
                continue
            p = next(p for p, _, _ in products if p["id"] == source["id"])
            for level in (1, 2, 3):
                case = make_case(root, p, band, "lod", level)
                screen(case, lod_modes, log)
                cases.append(case)
        (dest / "manifest.json").write_text(json.dumps(cases, indent=2) + "\n")
        print("Screened", dict(Counter((c["cohort"], c["paired"]) for c in cases)), flush=True)
        eligible = [c for c in cases if c["paired"] and c["cohort"] != "stress"]
        for iteration in range(1, 7):
            rng.shuffle(eligible)
            for case in eligible:
                modes = lod_modes if case["lod"] else MODES
                offset = (iteration - 1 + int(hashlib.sha256(case["path"].encode()).hexdigest()[:8], 16)) % len(modes)
                for mode in modes[offset:] + modes[:offset]:
                    row = run(case, mode, iteration, log)
                    if "error" in row:
                        raise RuntimeError(f"Measured run failed: {case['path']} {mode}: {row['error']}")
            print(f"Finished round {iteration}/6", flush=True)


if __name__ == "__main__":
    main()
