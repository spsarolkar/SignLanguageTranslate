#!/usr/bin/env python3
"""Compile the unchanged Swift motion sources with a Mac-only diagnostic."""
import argparse
import datetime
import hashlib
import json
import pathlib
import platform
import subprocess
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parents[2]
TOOL = pathlib.Path(__file__).resolve().parent
MOTION = ROOT / "SignLanguageTranslate/Features/Training/Experiments/Motion"
GRAPH = ROOT / "SignLanguageTranslate/Features/Training/VisualSNN/malecns-visual-patch-v1.json"


def export_path(value):
    path = pathlib.Path(value)
    canonical = path.resolve()
    if not path.is_absolute() or not canonical.is_relative_to(pathlib.Path("/tmp").resolve()):
        raise argparse.ArgumentTypeError("Reports must be absolute paths under /tmp")
    if path.exists() or path.is_symlink():
        raise argparse.ArgumentTypeError("Refusing to overwrite an existing report")
    return canonical


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--self-test", action="store_true")
    mode.add_argument("--output", type=export_path)
    args = parser.parse_args()
    if sys.platform != "darwin":
        parser.error("This diagnostic uses the existing Mac Swift toolchain")
    sources = [MOTION / "MotionCircuit.swift", MOTION / "MotionDirectionTask.swift", MOTION / "MotionLearningActivity.swift", *sorted(TOOL.glob("*.swift"))]
    with tempfile.TemporaryDirectory(prefix="slt-motion-build-", dir="/tmp") as folder:
        binary = pathlib.Path(folder) / "calibration"
        subprocess.run(["xcrun", "swiftc", "-swift-version", "5", "-O", *map(str, sources), "-o", str(binary)],
                       check=True, timeout=120)
        if args.self_test:
            command = [str(binary), "--self-test", "--graph", str(GRAPH)]
        else:
            compiler = subprocess.check_output(["xcrun", "swiftc", "--version"], text=True, stderr=subprocess.STDOUT).strip()
            provenance = {
                "execution": "Mac CPU; single process; Swift 5 language mode; optimized -O",
                "os": platform.platform(), "architecture": platform.machine(), "compiler": compiler,
                "startedUTC": datetime.datetime.now(datetime.timezone.utc).isoformat(),
                "sourceCommit": subprocess.check_output(["git", "-C", str(ROOT), "rev-parse", "HEAD"], text=True).strip(),
                "scope": "training clips only; no labels, optimizer, held-out evaluation, device build/install or queue start",
            }
            for source in [*sources, pathlib.Path(__file__).resolve(), GRAPH]:
                provenance["sha256:" + str(source.relative_to(ROOT))] = hashlib.sha256(source.read_bytes()).hexdigest()
            source_state = subprocess.check_output(["git", "-C", str(ROOT), "status", "--porcelain", "--", *map(str, sources)], text=True)
            provenance["sourceWorkingTreeDirty"] = str(bool(source_state.strip())).lower()
            metadata = pathlib.Path(folder) / "provenance.json"
            metadata.write_text(json.dumps(provenance))
            command = [str(binary), "--output", str(args.output), "--graph", str(GRAPH), "--provenance", str(metadata)]
        return subprocess.run(command, timeout=330).returncode


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, subprocess.SubprocessError) as error:
        print(str(error), file=sys.stderr)
        sys.exit(1)
