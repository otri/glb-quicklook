"""Prepare or render every full-detail product in the ABO catalog."""
import argparse
from collections import Counter
import concurrent.futures
import hashlib
import json
from pathlib import Path
import random
import struct
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
from Harness.camera import camera_distance
from AssetPreparation.prepare import HEADER, MAGIC, prepare


def cache_current(source, cache, distance):
    if not cache.exists():
        return False
    try:
        with cache.open("rb") as f:
            magic, offset, size = HEADER.unpack(f.read(HEADER.size))
            if magic != MAGIC or size > 16*1024**2:
                return False
            f.seek(offset)
            meta = json.loads(f.read(size))
        return meta["distance"] == distance and meta["sourceSHA256"] == hashlib.sha256(source.read_bytes()).hexdigest()
    except (ValueError, KeyError, OSError, EOFError, struct.error):
        return False


def stream(products, root, dest, binaries, workers):
    """Prepare new inputs concurrently and draw each as soon as it is available."""
    if workers < 1:
        raise ValueError("--workers must be positive")
    with tempfile.TemporaryDirectory(dir=dest) as scratch:
        def load(item):
            path = Path(scratch)/(item["id"]+".abo")
            distance = camera_distance(item["size_metres"])
            start = time.monotonic()
            prepare(root/item["ktx2_file"], path, binaries/"libmodel_blocks.dylib", distance)
            return path, start, time.monotonic()

        cmd = [binaries/"furniture-render", binaries/"prepared-model.metallib", "buffered"]
        with subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as renderer:
            def draw(path):
                print(path, file=renderer.stdin, flush=True)
                line = renderer.stdout.readline()
                if not line:
                    raise RuntimeError("Renderer exited before returning a frame")
                row = json.loads(line)
                if row["id"] != path.stem or not row.get("foreground") or "error" in row:
                    raise RuntimeError(f"Invalid frame for {path}: {row}")
                return row

            try:
                warm, _, _ = load(products[0])
                draw(warm)
                warm.unlink()
                start = time.monotonic()
                with concurrent.futures.ThreadPoolExecutor(workers) as pool, (dest/"source-frames.jsonl").open("w") as log:
                    items = iter(products)
                    futures = {pool.submit(load, item) for _,item in zip(range(workers),items)}
                    count = 0
                    while futures:
                        ready, _ = concurrent.futures.wait(futures, return_when=concurrent.futures.FIRST_COMPLETED)
                        for future in ready:
                            futures.remove(future)
                            path, opened, prepared = future.result()
                            next_item = next(items, None)
                            if next_item is not None:
                                futures.add(pool.submit(load, next_item))
                            row = draw(path)
                            row.update(sourceToVerifiedMS=(time.monotonic()-opened)*1000, prepareMS=(prepared-opened)*1000)
                            print(json.dumps(row), file=log)
                            path.unlink()
                            count += 1
                            if count%500 == 0:
                                log.flush()
                                print(f"Rendered {count}/{len(products)} source GLBs", flush=True)
                elapsed = time.monotonic()-start
                (dest/"source-run.json").write_text(json.dumps(dict(seconds=elapsed, workers=workers, frames=count))+"\n")
                print(f"Rendered {count} original GLBs in {elapsed:.3f}s ({count/elapsed:.1f} models/s)", flush=True)
            finally:
                renderer.stdin.close()
            if renderer.wait():
                raise RuntimeError("Renderer failed")


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("mode", choices=["prepare", "render", "stream"])
    p.add_argument("dataset", type=Path)
    p.add_argument("output", type=Path)
    p.add_argument("--bin", required=True, type=Path)
    p.add_argument("--workers", type=int, default=5)
    p.add_argument("--input", choices=["mapped","buffered","pipeline"], default="pipeline")
    p.add_argument("--save-frames", action="store_true", help="Save a JPEG per product outside the timed interval")
    p.add_argument("--rounds", type=int, default=1)
    args = p.parse_args()
    root, dest, binaries = args.dataset.resolve(), args.output.resolve(), args.bin.resolve()
    cache = dest / "models"
    cache.mkdir(parents=True, exist_ok=True)
    products = [json.loads(l) for l in (root/"metadata.jsonl").read_text().splitlines()]
    ids = {x["id"] for x in products}
    if len(ids) != len(products) or any(Path(i).name != i for i in ids):
        raise ValueError("Invalid or duplicate catalog IDs")
    paths = {x["ktx2_file"] for x in products}
    actual = {str(f.relative_to(root)) for f in (root/"objects_ktx2").glob("*/*.glb")}
    if len(paths) != len(products) or paths != actual:
        raise ValueError("Catalog and full-detail file inventory disagree")
    rng = random.Random(20261129)
    rng.shuffle(products)
    if args.mode == "stream":
        stream(products, root, dest, binaries, args.workers)
        return
    if args.mode == "render":
        inputs = [cache/(x["id"]+".abo") for x in products]
        if not all(x.is_file() for x in inputs):
            raise ValueError("Prepare every model before timing the full sweep")
        if args.rounds < 1:
            p.error("--rounds must be positive")
        manifest = dest/"render-list.txt"
        with manifest.open("w") as f:
            for _ in range(args.rounds):
                rng.shuffle(inputs)
                for path in inputs:
                    print(path, file=f)
        results = dest/f"frames-{args.input}.jsonl"
        start = time.monotonic()
        with manifest.open() as f, results.open("w") as log:
            cmd = [binaries/"furniture-render", binaries/"prepared-model.metallib", args.input]
            if args.save_frames:
                cmd.append(dest/"frames")
            subprocess.run(cmd, stdin=f, stdout=log, check=True)
        elapsed = time.monotonic()-start
        records = list(map(json.loads,results.read_text().splitlines()))
        print(f"Rendered {len(records)} frames in {elapsed:.3f}s ({len(records)/elapsed:.1f} models/s)",flush=True)
        if Counter(x["id"] for x in records) != Counter({i: args.rounds for i in ids}):
            raise RuntimeError(f"Incomplete corpus render; see {results}")
        triangles = {x["id"]: x["triangles"] for x in products}
        if any(not x.get("foreground") or x.get("error") or x["triangles"] != triangles[x["id"]] for x in records):
            raise RuntimeError(f"Geometry or frame verification failed; see {results}")
        (dest/f"run-{args.input}.json").write_text(json.dumps(dict(seconds=elapsed, frames=len(records),
            rounds=args.rounds, saveFrames=args.save_frames))+"\n")
        return

    def build(item):
        start = time.monotonic()
        product = item["id"]
        source, path = root/item["ktx2_file"], cache/(product+".abo")
        distance = camera_distance(item["size_metres"])
        try:
            current = cache_current(source, path, distance)
            if not current:
                prepare(source, path, binaries/"libmodel_blocks.dylib", distance)
            return dict(id=product, bytes=path.stat().st_size, reused=current, seconds=time.monotonic()-start)
        except Exception as e:
            return dict(id=product, error=str(e))
    failures = 0
    start = time.monotonic()
    with (dest/"prepare.jsonl").open("w") as log, concurrent.futures.ThreadPoolExecutor(args.workers) as pool:
        for i, row in enumerate(pool.map(build, products), 1):
            print(json.dumps(row), file=log)
            if "error" in row:
                failures += 1
                print(row, file=sys.stderr)
            if i%250 == 0:
                log.flush()
                print(f"Prepared {i}/{len(products)}, {failures} errors", flush=True)
    print(f"Preparation finished in {time.monotonic()-start:.3f}s", flush=True)
    if failures:
        raise SystemExit(f"{failures} models failed preparation")


if __name__ == "__main__":
    main()
