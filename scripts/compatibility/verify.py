#!/usr/bin/env python3
"""Exercise the pinned GLBs through the shared renderer and check each expected outcome."""
import argparse
import json
from pathlib import Path
import subprocess
import sys

from fetch import DESTINATION, MANIFEST


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("renderer", type=Path, help="path to the glb-model-frame executable")
    args = parser.parse_args()
    failures = []
    for asset in json.loads(MANIFEST.read_text())["assets"]:
        name = asset["name"]
        path = DESTINATION / (name + ".glb")
        run = subprocess.run([args.renderer, "verify-models"], input=str(path) + "\n",
                             capture_output=True, text=True, timeout=90)
        rows = [json.loads(line) for line in run.stdout.splitlines() if line.startswith("{")]
        result = rows[0] if len(rows) == 1 else {}
        expected = asset.get("expectedError")
        if expected:
            passed = run.returncode == 1 and result.get("error") == expected
        else:
            passed = run.returncode == 0 and result.get("modelPixels", 0) > 0
        passed = passed and result.get("path") == str(path)
        print(f"{name}: {result or run.stderr.strip()}", flush=True)
        if not passed:
            failures.append(name)
    if failures:
        sys.exit("Unexpected compatibility results for " + ", ".join(failures))


if __name__ == "__main__":
    main()
