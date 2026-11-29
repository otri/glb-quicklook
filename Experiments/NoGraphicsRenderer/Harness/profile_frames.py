"""Measure first-frame latency in fresh processes with a rotating backend order."""

import argparse
import json
import math
from pathlib import Path
import re
import statistics
import subprocess

MODES = ("astc", "hybrid", "etc-astc", "etc-hybrid", "rgba8", "realitykit")


def measure(executable, model, directory, mode, options=()):
    image = directory / f"{mode}.png"
    process = subprocess.run([executable, mode, model, image, *options], check=True,
                             capture_output=True, text=True, timeout=60)
    metrics = {"mode": mode, "images": []}
    for line in process.stdout.splitlines():
        fields = {}
        for key, value in re.findall(r"(\w+)=([\w.]+)", line):
            try:
                fields[key] = float(value)
            except ValueError:
                fields[key] = value
        if line.startswith("image "):
            metrics["images"].append(fields)
        elif "world_min" not in fields:
            metrics.update(fields)
    if "first_frame_ms" not in metrics:
        raise ValueError(f"Missing frame timing for {mode}")
    return metrics


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("executable", type=Path)
    parser.add_argument("model", type=Path)
    parser.add_argument("directory", type=Path)
    parser.add_argument("--rounds", type=int, default=20)
    args = parser.parse_args()
    if args.rounds < 1:
        parser.error("Specify at least one measured round.")
    args.directory.mkdir(parents=True, exist_ok=True)
    records = []
    for i in range(args.rounds + 1):
        # Round zero records the first observation separately from repeat runs.
        start = max(0, i - 1) % len(MODES)
        for mode in MODES[start:] + MODES[:start]:
            result = measure(args.executable.resolve(), args.model, args.directory, mode)
            records.append(dict(round=i, **result))
    (args.directory / "timings.json").write_text(json.dumps(records, indent=2) + "\n")
    for mode in MODES:
        times = sorted(r["first_frame_ms"] for r in records if r["round"] and r["mode"] == mode)
        print(f"{mode:10} n={len(times)} median={statistics.median(times):.2f} ms  "
              f"p95={times[math.ceil(len(times) * 0.95) - 1]:.2f} ms")


if __name__ == "__main__":
    main()
