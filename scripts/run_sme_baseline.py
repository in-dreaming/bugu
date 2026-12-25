#!/usr/bin/env python3
"""Run bounded clean-clone SME regression lanes; never a release qualification.

Run from a checked-out repository with pinned Zig 0.16.0 / Node 24.24.0.
Receipts are written into a new directory (not replaced) even on failure.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import shutil
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[1]
SUBMODULES = [
    "third_party/freetype", "third_party/miniaudio", "third_party/ogg",
    "third_party/opus", "third_party/unicodetools",
]
ZIG_VERSION = "0.16.0"
NODE_VERSION = "v24.24.0"
LANES = {
    "bank": ["sme-bank-check"],
    "voice": ["sme-virtual-voice-check", "sme-virtual-voice-occupancy-check",
              "sme-voice-budget-trace-check", "sme-runtime-optional-layer-lowlevel-check",
              "sme-runtime-optional-layer-owner-check"],
    "stream": ["sme-stream-test"],
    "author": ["sme-author-preview-config-test", "sme-author-preview-v1-test",
               "sme-scene-author-cli-build", "sme-web-draft-check", "sme-web-draft-preview-build",
               "sme-web-draft-process-fixture-build", "sme-author-graph-project-v3-build"],
    "media": ["sme-native-file-compat-test", "sme-media-pipeline-test"],
}


def capture(args):
    return subprocess.check_output(args, cwd=ROOT, text=True).strip()


def native_preflight(zig):
    version = capture([zig, "version"])
    if version != ZIG_VERSION:
        raise RuntimeError(f"Zig {ZIG_VERSION} required, found {version}")
    for name in SUBMODULES:
        expected = capture(["git", "rev-parse", f"HEAD:{name}"])
        actual = subprocess.check_output(["git", "-C", str(ROOT / name), "rev-parse",
                                          "HEAD"], cwd=ROOT, text=True).strip()
        # A missing submodule may resolve the parent checkout HEAD; exact pin rejects it.
        if actual != expected:
            raise RuntimeError(f"submodule pin mismatch {name}: {actual} != {expected}")
    return version


def verify_media():
    root = ROOT / "tests/fixtures/sme"
    groups = [
        (root / "media-pipeline", "file", json.loads((root / "media-pipeline/manifest.json").read_text())),
        (root / "audio-import", "name", json.loads((root / "audio-import/manifest.json").read_text())["fixtures"]),
    ]
    for directory, key, rows in groups:
        for row in rows:
            path = directory / row[key]
            if path.parent != directory or not path.is_file() or path.is_symlink() or hashlib.sha256(path.read_bytes()).hexdigest() != row["sha256"]:
                raise RuntimeError(f"media fixture identity mismatch: {path.name}")
            print(f"verified {path.relative_to(ROOT)} {row['sha256']}", flush=True)


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--lane", choices=[*LANES, "native", "web", "windows-graph-save", "graph-build-host"], required=True)
    p.add_argument("--optimize", choices=["Debug", "ReleaseSafe"], default="Debug")
    p.add_argument("--zig", default="zig")
    p.add_argument("--node", default="node")
    p.add_argument("--jobs", type=int, choices=range(1, 5), default=2)
    p.add_argument("--receipt-dir", type=Path, required=True)
    args = p.parse_args()
    out = args.receipt_dir.resolve()
    out.mkdir(parents=True, exist_ok=False)
    receipt = {"schema": "bugu.sme.baseline-run/v1", "releaseQualified": False,
               "lane": args.lane, "optimize": args.optimize,
               "platform": platform.platform(), "machine": platform.machine(),
               "pythonVersion": platform.python_version(),
               "commit": capture(["git", "rev-parse", "HEAD"]),
               "tree": capture(["git", "rev-parse", "HEAD^{tree}"]),
               "steps": [], "status": "running"}
    env = os.environ.copy()
    env["PYTHONUTF8"] = "1"

    def record():
        # Retain the raw append-only step logs independently of the summary.
        (out / "result.json").write_text(json.dumps(receipt, indent=2) + "\n", encoding="utf-8")

    def run(name, command, cwd=ROOT):
        log = out / (name + ".log")
        start = time.monotonic()
        item = {"name": name, "command": [str(x) for x in command],
                "log": log.name, "exitCode": None}
        receipt["steps"].append(item)
        record()
        print(f"=== {name} ===", flush=True)
        with log.open("xb") as f:
            result = subprocess.Popen(command, cwd=cwd, env=env,
                                      stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
            assert result.stdout is not None
            for line in result.stdout:
                f.write(line)
                f.flush()
                sys.stdout.buffer.write(line)
                sys.stdout.buffer.flush()
            item["exitCode"] = result.wait()
        item["seconds"] = round(time.monotonic() - start, 3)
        record()
        return item["exitCode"] == 0

    try:
        record()
        # No truthiness over historical ledger: execute checks on this checkout.
        status = subprocess.check_output(["git", "status", "--porcelain", "--untracked-files=no"],
                                         cwd=ROOT, text=True)
        if status:
            raise RuntimeError("tracked worktree differs from receipt commit/tree")
        ok = run("ledger", [sys.executable, str(ROOT / "scripts/check_sme_capabilities.py")])
        if args.lane == "web":
            node = shutil.which(args.node)
            if node is None:
                raise RuntimeError("Node not found")
            receipt["nodeVersion"] = capture([node, "--version"])
            if receipt["nodeVersion"] != NODE_VERSION:
                raise RuntimeError(f"Node {NODE_VERSION} required")
            editor = ROOT / "tools/sme_web_editor"
            ok = run("web-build", [node, "build-web.mjs"], editor) and ok
            # Explicit argv list avoids Windows shell globbing differences.
            tests = sorted(str(x.relative_to(editor)) for x in (editor / "tests").glob("*.test.mjs"))
            if not tests:
                raise RuntimeError("no Web tests discovered")
            ok = run("web-test", [node, "--test", "--test-concurrency=3", *tests], editor) and ok
        else:
            zig = shutil.which(args.zig)
            if zig is None:
                raise RuntimeError("Zig not found")
            receipt["zigVersion"] = native_preflight(zig)
            receipt["submodules"] = {n: capture(["git", "rev-parse", f"HEAD:{n}"]) for n in SUBMODULES}
            fixture_ok = run("fixtures", [sys.executable, str(ROOT / "scripts/restore_sme_test_fixtures.py"), "--verify-only"])
            verify_media()
            if not fixture_ok:
                raise RuntimeError("original fixture verification failed; native steps not run")
            env["ZIG_LOCAL_CACHE_DIR"] = str(out / "zig-local")
            env["ZIG_GLOBAL_CACHE_DIR"] = str(out / "zig-global")
            if args.lane == "windows-graph-save":
                if os.name != "nt":
                    raise RuntimeError("Windows Graph publication lane requires native Windows")
                lanes = {"windows-graph-save": ["sme-author-graph-project-v3-build",
                                                "sme-author-graph-windows-save-fault-probe-build",
                                                "sme-scene-graph-project-v3-build",
                                                "sme-scene-graph-windows-host-fault-probe-build"]}
            elif args.lane == "graph-build-host":
                if os.name != "posix":
                    raise RuntimeError("independent Graph host currently requires Linux")
                lanes = {"graph-build-host": ["sme-author-graph-project-v3-build",
                                               "sme-scene-graph-project-v3-build",
                                               "sme-scene-graph-oracle-v3-build"]}
            else:
                lanes = LANES if args.lane == "native" else {args.lane: LANES[args.lane]}
            for name, entries in lanes.items():
                command = [zig, "build", *entries, f"-Doptimize={args.optimize}",
                           f"-j{args.jobs}", "--summary", "all",
                           "--cache-dir", env["ZIG_LOCAL_CACHE_DIR"],
                           "--global-cache-dir", env["ZIG_GLOBAL_CACHE_DIR"]]
                if name == "windows-graph-save":
                    prefix = out / "graph-native"
                    command += ["--prefix", str(prefix)]
                    built = run("windows-graph-save-build", command)
                    ok = built and ok
                    if built:
                        ok = run("windows-graph-save", [sys.executable,
                                 str(ROOT / "scripts/check_sme_graph_windows_save.py"),
                                 "--bin-dir", str(prefix / "bin"),
                                 "--work-dir", str(out / "windows-graph-save-inputs")]) and ok
                        if (out / "windows-graph-save-inputs" / "result.json").exists():
                            ok = run("windows-graph-host", [sys.executable,
                                     str(ROOT / "scripts/check_sme_graph_windows_host.py"),
                                     "--bin-dir", str(prefix / "bin"),
                                     "--build-dir", str(out / "windows-graph-save-inputs"),
                                     "--work-dir", str(out / "windows-graph-host-inputs")]) and ok
                        else:
                            ok = False
                        if (out / "windows-graph-host-inputs" / "result.json").exists():
                            node = shutil.which(args.node)
                            if node is None or capture([node, "--version"]) != NODE_VERSION:
                                raise RuntimeError("pinned Node required for actual Windows private runner")
                            ok = run("windows-private-runner", [sys.executable,
                                     str(ROOT / "scripts/check_sme_windows_runner.py"),
                                     "--zig", zig, "--node", node, "--optimize", args.optimize,
                                     "--bin-dir", str(prefix / "bin"),
                                     "--build-dir", str(out / "windows-graph-save-inputs"),
                                     "--host-dir", str(out / "windows-graph-host-inputs"),
                                     "--work-dir", str(out / "windows-private-runner-inputs")]) and ok
                        else:
                            ok = False
                elif name == "graph-build-host":
                    prefix = out / "graph-host-native"
                    command += ["--prefix", str(prefix)]
                    built = run("graph-build-host-build", command)
                    ok = built and ok
                    if built:
                        ok = run("graph-build-host", [sys.executable,
                                 str(ROOT / "scripts/check_sme_graph_build_host.py"),
                                 "--bin-dir", str(prefix / "bin"),
                                 "--work-dir", str(out / "graph-build-host-inputs")]) and ok
                elif name == "author":
                    prefix = out / "author-native"
                    # Install this exact build into an absent receipt directory.
                    # Never execute a stale zig-out binary from an earlier run.
                    command += ["--prefix", str(prefix)]
                    built = run(name, command)
                    ok = built and ok
                    if built:
                        ok = run("author-process", [sys.executable,
                                 str(ROOT / "scripts/check_sme_web_draft_process.py"),
                                 "--bin-dir", str(prefix / "bin"),
                                 "--work-dir", str(out / "author-process-inputs")]) and ok
                        ok = run("graph-read-process", [sys.executable,
                                 str(ROOT / "scripts/check_sme_graph_read_process.py"),
                                 "--bin-dir", str(prefix / "bin"),
                                 "--work-dir", str(out / "graph-read-process-inputs")]) and ok
                        if os.name == "nt":
                            ok = run("windows-private-writer", [sys.executable,
                                     str(ROOT / "scripts/check_sme_windows_private_writer.py"),
                                     "--zig", zig, "--optimize", args.optimize,
                                     "--bin-dir", str(prefix / "bin"),
                                     "--work-dir", str(out / "windows-private-writer-inputs")]) and ok
                            node = shutil.which(args.node)
                            if node is None or capture([node, "--version"]) != NODE_VERSION:
                                raise RuntimeError("pinned Node required for Windows supervisor gate")
                            ok = run("windows-supervisor", [sys.executable,
                                     str(ROOT / "scripts/check_sme_windows_supervisor.py"),
                                     "--zig", zig, "--node", node, "--optimize", args.optimize,
                                     "--bin-dir", str(prefix / "bin"),
                                     "--fixture-dir", str(out / "graph-read-process-inputs"),
                                     "--work-dir", str(out / "windows-supervisor-inputs")]) and ok
                else:
                    ok = run(name, command) and ok
        receipt["status"] = "passed" if ok else "failed"
    except (OSError, RuntimeError, subprocess.CalledProcessError) as e:
        receipt["status"] = "failed"
        receipt["error"] = str(e)
        print(f"Baseline preflight/runner failure: {e}", file=sys.stderr)
    finally:
        record()
    return 0 if receipt["status"] == "passed" else 1


if __name__ == "__main__":
    raise SystemExit(main())
