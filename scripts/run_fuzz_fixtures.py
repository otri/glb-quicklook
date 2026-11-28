#!/usr/bin/env python3
"""Run each GLB case in an isolated native probe and write a runtime report."""

import argparse
import datetime
import hashlib
import json
import os
from pathlib import Path
import platform
import resource
import signal
import subprocess
import time


ROOT = Path(__file__).resolve().parents[1]


def no_core_dumps():
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))


def run(probe, control, candidate, timeout, limit):
    start = time.monotonic()
    process = subprocess.Popen([str(probe), str(control), str(candidate)],
                               stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                               start_new_session=True, preexec_fn=no_core_dumps)
    peak = 0
    forced = None
    while True:
        try:
            output, _ = process.communicate(timeout=0.1)
            break
        except subprocess.TimeoutExpired:
            rss = subprocess.run(["/bin/ps", "-o", "rss=", "-p", str(process.pid)],
                                 capture_output=True, text=True, check=False).stdout.strip()
            if rss.isdigit():
                peak = max(peak, int(rss) * 1024)
            if peak > limit:
                forced = "memory_limit"
            elif time.monotonic() - start > timeout:
                forced = "timeout"
            if forced:
                try:
                    os.killpg(process.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                output, _ = process.communicate()
                break
    text = output.decode("utf-8", errors="replace")
    phase = None
    stages = {}
    result = None
    for line in text.splitlines():
        if line.startswith("FUZZ_PHASE "):
            phase = line.removeprefix("FUZZ_PHASE ")
        elif line.startswith("FUZZ_STAGE "):
            stages.setdefault(phase, []).append(line.removeprefix("FUZZ_STAGE "))
        elif line.startswith("FUZZ_RESULT "):
            result = json.loads(line.removeprefix("FUZZ_RESULT "))
    return {"process_outcome": forced or ("completed" if process.returncode == 0 else "process_failure"),
            "exit_code": process.returncode, "seconds": round(time.monotonic() - start, 3),
            "sampled_peak_rss_bytes": peak, "stages": stages, "result": result,
            "output": text[-16000:]}


def matches(expected, result):
    if not result or result.get("recovery_passed") is not True:
        return False
    case = result["case"]
    if expected == "reject":
        return case["loaded"] is False
    if expected in {"render", "render_without_imported_camera"}:
        # The probe checks finite transforms and camera removal on every load.
        return case["loaded"] is True and case.get("has_geometry") is True
    if expected in {"empty_or_reject", "finite_or_reject"}:
        return True
    if expected == "reject_or_omit_texture":
        return case["loaded"] is False or case.get("has_geometry") is True
    return False


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--probe", type=Path, default=ROOT / "build/Build/Products/Debug/FuzzProbe")
    parser.add_argument("--corpus", type=Path, default=ROOT / "TestAssets/Fuzz")
    parser.add_argument("--report", type=Path, default=ROOT / "build/fuzz-results.json")
    parser.add_argument("--timeout", type=float, default=20)
    parser.add_argument("--memory-limit-mb", type=int, default=None,
                        help="Default: greater of 512 MiB and 4x sampled control RSS.")
    args = parser.parse_args()
    if args.timeout <= 0 or (args.memory_limit_mb is not None and args.memory_limit_mb <= 0):
        parser.error("Budgets must be positive")
    probe = args.probe.resolve()
    if not probe.is_file():
        parser.error("Build the FuzzProbe target first (make fuzz-test)")
    corpus = args.corpus.resolve()
    manifest = json.loads((corpus / "manifest.json").read_text())
    for case in manifest["cases"]:
        if hashlib.sha256((corpus / case["file"]).read_bytes()).hexdigest() != case["sha256"]:
            parser.error("Fixture checksum mismatch: " + case["file"])
    control = corpus / "valid_triangle.glb"
    baseline = run(probe, control, control, args.timeout, 1024 * 1024 * 1024)
    if baseline["process_outcome"] != "completed" or not matches("render", baseline["result"]):
        parser.exit(1, "Control failed: " + baseline["output"] + "\n")
    limit = (args.memory_limit_mb * 1024 * 1024 if args.memory_limit_mb is not None
             else max(512 * 1024 * 1024, 4 * baseline["sampled_peak_rss_bytes"]))
    report = {"date": datetime.datetime.now(datetime.timezone.utc).isoformat(),
              "architecture": platform.machine(), "macos": platform.mac_ver()[0],
              "framework_revision": (ROOT / "vendor/otri/current").resolve().name,
              "converter_revision": "e69e354c4f31ea07b7816b8cbe2ddb28e897d073 with local overlay",
              "timeout_seconds": args.timeout, "rss_limit_bytes": limit,
              "baseline": baseline, "cases": []}
    for case in manifest["cases"]:
        observed = run(probe, control, corpus / case["file"], args.timeout, limit)
        passed = observed["process_outcome"] == "completed" and matches(case["expected_outcome"], observed["result"])
        report["cases"].append({**case, "runtime_status": "passed" if passed else "failed", **observed})
        print(("PASS " if passed else "FAIL ") + case["file"], flush=True)
    args.report.parent.mkdir(parents=True, exist_ok=True)
    args.report.write_text(json.dumps(report, indent=2) + "\n")
    failures = sum(case["runtime_status"] == "failed" for case in report["cases"])
    print(f"{len(report['cases']) - failures}/{len(report['cases'])} passed; report: {args.report}")
    raise SystemExit(1 if failures else 0)


if __name__ == "__main__":
    main()
