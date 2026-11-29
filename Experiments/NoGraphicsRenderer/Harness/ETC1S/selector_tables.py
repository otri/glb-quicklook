"""Measure selector-only Huffman lookup widths against concurrent official libktx."""
import argparse
import json
from pathlib import Path
import shutil
import subprocess
import sys


WIDTHS = (10, 12, 14, 16)


def replace_once(path, old, new):
    source = path.read_text()
    if source.count(old) != 1:
        raise ValueError(f"Expected KTX-Software v4.2.1 in {path}")
    path.write_text(source.replace(old, new))


def build(width, args):
    project = Path(__file__).resolve().parents[2]
    directory = args.work / str(width)
    source = args.source
    if width != 10:
        source = directory / "transcoder"
        shutil.copytree(args.source, source, dirs_exist_ok=True)
        header = source / "basisu_transcoder_internal.h"
        implementation = source / "basisu_transcoder.cpp"
        replace_once(header, "read_huffman_table(huffman_decoding_table &ct)",
                     "read_huffman_table(huffman_decoding_table &ct, "
                     "uint32_t lookup_bits = basisu::cHuffmanFastLookupBits)")
        replace_once(header, "ct.init(total_used_syms, &code_sizes[0])",
                     "ct.init(total_used_syms, &code_sizes[0], lookup_bits)")
        # Both ends use the same constant. Other Huffman models retain their default width.
        for operation in ("read_huffman_table", "decode_huffman"):
            replace_once(implementation, f"{operation}(m_selector_model)",
                         f"{operation}(m_selector_model, {width})")
    build_dir = directory / "release"
    config = ["cmake", "-S", project, "-B", build_dir, "-DCMAKE_BUILD_TYPE=Release",
              "-DCMAKE_OSX_ARCHITECTURES=arm64", "-DCMAKE_CXX_FLAGS_RELEASE=-O3 -DNDEBUG",
              "-DBUILD_TESTING=ON", "-DBUILD_ASSET_TOOLS=OFF", f"-DETC1S_BASIS_SOURCE={source}"]
    if args.nographics_source:
        config.append(f"-DFETCHCONTENT_SOURCE_DIR_NOGRAPHICSAPI={args.nographics_source.resolve()}")
    subprocess.run(config, stdout=sys.stderr, check=True)
    subprocess.run(["cmake", "--build", build_dir, "--target", "glb-model-frame", "--parallel", "4"],
                   stdout=sys.stderr, check=True)
    return build_dir / "bin/glb-model-frame"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("source", "work", "manifest", "dataset"):
        parser.add_argument(name, type=lambda p: Path(p).resolve())
    parser.add_argument("--nographics-source", type=Path)
    args = parser.parse_args()
    binaries = {width: build(width, args) for width in WIDTHS}
    # Balanced Latin square. Every width occupies every position, and each ordered
    # pair of distinct widths is adjacent once over the four passes.
    for sweep in range(len(WIDTHS)):
        for position, step in enumerate((0, 1, 3, 2)):
            width = WIDTHS[(step + sweep) % len(WIDTHS)]
            print(f"pass {sweep + 1}, position {position + 1}, width {width}", file=sys.stderr, flush=True)
            result = subprocess.run([binaries[width], "compare-selector-table", args.manifest,
                                     args.dataset], check=True, stdout=subprocess.PIPE,
                                    text=True)
            for line in result.stdout.splitlines():
                row = json.loads(line)
                row.update(selectorBits=width, sweep=sweep + 1, position=position + 1)
                print(json.dumps(row, separators=(",", ":")))
            sys.stdout.flush()


if __name__ == "__main__":
    main()
