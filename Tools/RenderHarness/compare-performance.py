#!/usr/bin/env python3
"""Compare two release glb-model-frame binaries using original GLB inputs."""
import argparse
from contextlib import ExitStack
import json
import math
from pathlib import Path
import re
from statistics import median
import subprocess


def percentiles(values):
    ordered = sorted(values)
    return median(ordered), ordered[math.ceil(0.95 * len(ordered)) - 1]


def order(i):
    return ("baseline", "candidate") if i % 2 == 0 else ("candidate", "baseline")


def verify(process, path):
    process.stdin.write(f"{path}\n")
    process.stdin.flush()
    while line := process.stdout.readline():
        if line.startswith("{"):
            row = json.loads(line)
            if Path(row["path"]) != path:
                raise ValueError(f"Unexpected verify-models result for {row['path']}")
            return row
    raise RuntimeError(f"verify-models terminated before returning {path}")


def redraw(binary, path):
    result = subprocess.run([binary, "profile-effects", path, "768", "512"],
                            text=True, capture_output=True, check=True)
    matches = re.findall(r"effects=(\d+) .*? n=(\d+) gpu_p50_ms=([\d.]+) gpu_p95_ms=([\d.]+)",
                         result.stdout)
    rows = {int(mode): {"n": int(n), "medianMS": float(p50), "p95MS": float(p95)}
            for mode, n, p50, p95 in matches}
    if 0 not in rows or 7 not in rows:
        raise RuntimeError(f"Missing profile-effects measurements for {path}")
    return rows


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--baseline", type=Path, required=True)
    parser.add_argument("--candidate", type=Path, required=True)
    parser.add_argument("--rounds", type=int, default=12)
    parser.add_argument("--warmups", type=int, default=2)
    parser.add_argument("--redraw-pairs", type=int, default=8, help="Even number of paired GPU profiles")
    parser.add_argument("--redraw-only", action="store_true", help="Run just the GPU profiles for the positional models")
    parser.add_argument("--redraw", type=Path, action="append", default=[],
                        help="Also measure steady GPU redraws for this asset (repeatable)")
    parser.add_argument("--check-regressions", action="store_true",
                        help="Fail on median slowdowns exceeding both relative and absolute thresholds")
    parser.add_argument("--regression-percent", type=float, default=5.0)
    parser.add_argument("--first-frame-floor-ms", type=float, default=0.5)
    parser.add_argument("--redraw-floor-ms", type=float, default=0.03)
    parser.add_argument("--output", type=Path, required=True, help="Raw paired JSONL results")
    parser.add_argument("models", type=Path, nargs="+")
    args = parser.parse_args()
    if args.regression_percent < 0 or min(args.first_frame_floor_ms, args.redraw_floor_ms) < 0:
        parser.error("Regression thresholds must be nonnegative")
    if args.rounds < 2 or args.warmups < 1:
        parser.error("Use at least one warmup and two measured rounds")
    if args.redraw_pairs < 2 or args.redraw_pairs % 2:
        parser.error("Use an even number of at least two redraw pairs")
    paths = [] if args.redraw_only else [p.resolve(strict=True) for p in args.models]
    redraw_paths = args.models if args.redraw_only else args.redraw
    binaries = {key: getattr(args, key).resolve(strict=True) for key in order(0)}
    by_model = {p: [] for p in paths}
    errors = 0
    regressions = []

    def check(stage, path, base, candidate, floor):
        delta = candidate - base
        if delta > floor and delta > base * args.regression_percent / 100:
            regressions.append(f"{stage} {path.name}: +{delta:.3f} ms ({100 * delta / base:.1f}%)")

    with args.output.open("w") as raw:
        with ExitStack() as stack:
            processes = {key: stack.enter_context(subprocess.Popen(
                [binary, "verify-models"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                text=True, bufsize=1)) for key, binary in binaries.items() if paths}
            try:
                for lap in range(-args.warmups, args.rounds):
                    for offset in range(len(paths)):
                        path = paths[(lap + offset) % len(paths)]
                        pair = {"path": str(path), "round": lap, "stage": "first-frame"}
                        for key in order(lap + paths.index(path)):
                            result = verify(processes[key], path)
                            pair[key] = {k: v for k, v in result.items() if k != "path"}
                            errors += int("error" in result or result.get("modelPixels", 0) <= 0)
                        print(json.dumps(pair), file=raw, flush=True)
                        if lap >= 0:
                            by_model[path].append(pair)
            finally:
                for process in processes.values():
                    process.stdin.close()
        if paths:
            print("First frame (ms)                        baseline p50/p95   candidate p50/p95    pixels baseline/candidate")
        for path, pairs in by_model.items():
            stats, pixels, medians = [], [], []
            for key in order(0):
                ok = [p[key] for p in pairs if "firstFrameMS" in p[key]]
                stats.append("failed" if not ok else "%8.2f/%-8.2f" % percentiles([r["firstFrameMS"] for r in ok]))
                if ok:
                    medians.append(median(r["firstFrameMS"] for r in ok))
                counts = sorted({r["modelPixels"] for r in ok})
                pixels.append(",".join(map(str, counts)) or "none")
            print(f"{path.name:35s} {stats[0]:>18} {stats[1]:>18}    {'/'.join(pixels)}")
            if len(medians) == 2:
                check("First frame", path, *medians, args.first_frame_floor_ms)
        for path in redraw_paths:
            path = path.resolve(strict=True)
            draw_medians = {key: [] for key in order(0)}
            for lap in range(args.redraw_pairs):
                pair = {"path": str(path), "round": lap, "stage": "redraw"}
                for key in order(lap):
                    pair[key] = redraw(binaries[key], path)
                    draw_medians[key].append(pair[key][7]["medianMS"])
                print(json.dumps(pair), file=raw, flush=True)
                print(f"Steady redraw {path.name}, pair {lap + 1}, all effects: "
                      f"baseline {pair['baseline'][7]}, candidate {pair['candidate'][7]}")
            check("All-effects redraw", path, *(median(draw_medians[k]) for k in order(0)),
                  args.redraw_floor_ms)
    print(f"{len(regressions)} threshold exceedances across {len(paths)} load and {len(redraw_paths)} redraw cases")
    for finding in regressions:
        print(finding)
    if args.check_regressions and regressions:
        raise SystemExit(1)
    if errors:
        raise SystemExit(f"{errors} warmup or measured loads failed or had zero visible pixels")


if __name__ == "__main__":
    main()
