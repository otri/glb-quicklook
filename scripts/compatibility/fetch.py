#!/usr/bin/env python3
"""Fetch and verify the pinned upstream binary compatibility samples."""
import hashlib
import json
from pathlib import Path
import tempfile
import urllib.request

ROOT = Path(__file__).resolve().parents[2]
MANIFEST = Path(__file__).with_name("manifest.json")
DESTINATION = ROOT / "build" / "compatibility-assets"


def main():
    manifest = json.loads(MANIFEST.read_text())
    base = ("https://raw.githubusercontent.com/KhronosGroup/glTF-Sample-Assets/"
            + manifest["revision"] + "/")
    DESTINATION.mkdir(parents=True, exist_ok=True)
    for asset in manifest["assets"]:
        destination = DESTINATION / (asset["name"] + ".glb")
        if destination.exists():
            data = destination.read_bytes()
            if len(data) == asset["size"] and hashlib.sha256(data).hexdigest() == asset["sha256"]:
                print(f"Verified {destination}")
                continue
        with urllib.request.urlopen(base + asset["path"], timeout=60) as response:
            data = response.read()
        if len(data) != asset["size"] or hashlib.sha256(data).hexdigest() != asset["sha256"]:
            raise ValueError(f"Size or SHA-256 mismatch for {asset['name']}")
        # Replace only after the entire download has been verified.
        with tempfile.NamedTemporaryFile(dir=DESTINATION, delete=False) as temp:
            temporary = Path(temp.name)
            try:
                temp.write(data)
            except BaseException:
                temporary.unlink(missing_ok=True)
                raise
        try:
            temporary.replace(destination)
        finally:
            temporary.unlink(missing_ok=True)
        print(f"Downloaded and verified {destination}")


if __name__ == "__main__":
    main()
