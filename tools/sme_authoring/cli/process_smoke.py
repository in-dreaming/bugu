#!/usr/bin/env python3
"""Bounded real-process smoke test for the built, headless TASK-017 CLI.

Pass the verified build-exe artifact path, not a shell command. This does not
build, fetch dependencies, run bank qualification, or reuse review roots.
"""
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

binary = Path(sys.argv[1]).resolve(strict=True)
checks = []

def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()

with tempfile.TemporaryDirectory(prefix="sme-cli-process-") as name:
    root = Path(name)

    def run(label, argv, expected, *, stdout=None):
        result = subprocess.run([str(binary), *argv], cwd=root,
                                stdout=subprocess.PIPE if stdout is None else stdout,
                                stderr=subprocess.PIPE, timeout=30)
        assert result.returncode == expected, (label, result.returncode, result.stderr.decode("utf-8", "replace"))
        checks.append(label)
        return result

    version = run("exact version", ["--version"], 0)
    assert version.stdout == b"sme-compiler cli=1 source=bugu.music.source/v1 diagnostics=1\n"
    help_result = run("standalone help", ["--help"], 0)
    assert b"--source-only" in help_result.stdout and b"unavailable" in help_result.stdout
    run("missing command", [], 2)
    run("argument token bound", ["x"] * 33, 2)
    run("argument byte bound", ["new", "x" * 4097], 2)
    run("control text", ["new", "private\nname"], 2)
    run("traversal rejection", ["new", "../escape"], 2)
    run("unknown command report", ["--diagnostics-json", "usage.json", "private-unknown"], 2)
    usage = json.loads((root / "usage.json").read_text())
    assert usage["command"] is None and usage["success"] is False
    assert "private-unknown" not in (root / "usage.json").read_text()

    run("real new and report", ["--diagnostics-json", "new.json", "new", "score", "--profiles-directory"], 0)
    score = root / "score"
    assert all((score / item).is_dir() for item in ["audio", "markers", "profiles"])
    report = json.loads((root / "new.json").read_text())
    assert report["project_id"] is None
    assert report["project_hash"] == {"algorithm": "sha256", "scope": "canonical_source", "value": digest(score / "project.toml")}
    assert report["outputs"] == [
        {"kind": "project_source", "file": "project.toml", "hash": digest(score / "project.toml")},
        {"kind": "project_ignore", "file": ".gitignore", "hash": digest(score / ".gitignore")},
    ]
    assert report["diagnostics"][0]["args"] == {"scope": "source", "media_validated": False, "bank_validated": False, "runtime_previewed": False}
    assert (root / "new.json").read_bytes().endswith(b"\n")
    run("new never overwrites", ["new", "score"], 4)
    run("real source validation", ["validate", "score", "--source-only"], 0)
    run("full validation gated", ["validate", "score"], 5)
    for command in ["import", "build", "preview"]:
        result = run(command + " unavailable without operand read", [command, "missing-private-input"], 5)
        assert b"cli.CapabilityUnavailable" in result.stderr
    assert not (root / "missing-private-input").exists()
    run("missing selected root", ["validate", "missing", "--source-only"], 4)

    original = (score / "project.toml").read_bytes()
    run("no invented migration", ["migrate", "score", "--to", "bugu.music.source/v1"], 5)
    assert (score / "project.toml").read_bytes() == original
    assert not (score / ".sme-recovery").exists()
    run("unsupported migration target", ["migrate", "score", "--to", "bugu.music.source/v0"], 2)
    (score / "project.toml").write_bytes(original.replace(b"bugu.music.source/v1", b"bugu.music.source/v0"))
    run("unsupported actual source schema", ["--diagnostics-json", "schema.json", "validate", "score", "--source-only"], 3)
    schema = json.loads((root / "schema.json").read_text())
    assert schema["project_hash"] is None and schema["diagnostics"][0]["code"] == "source.UnsupportedSchema"
    (score / "project.toml").write_bytes(original)
    run("core-valid dash-leading ID", ["new", "dash", "--initial-state", "-intro"], 0)
    for option, suffix in [("--initial-state", "state"), ("--profile", "profile")]:
        run("option-shaped " + suffix + " without report", ["new", "plain-" + suffix, option, "--diagnostics-json"], 0)
        report_name = suffix + "-id.json"
        run("option-shaped " + suffix + " with report", ["--diagnostics-json", report_name, "new", "reported-" + suffix, option, "--diagnostics-json"], 0)
        assert json.loads((root / report_name).read_text())["success"] is True
        assert "--diagnostics-json" not in (root / report_name).read_text()
    two_missing = original + b'\n[[sounds]]\nid = "first"\nsource = "audio/first.json"\n[[sounds]]\nid = "second"\nsource = "audio/second.json"\n'
    (score / "project.toml").write_bytes(two_missing)
    run("later missing referenced input protected", ["--diagnostics-json", "score/audio/second.json", "validate", "score", "--source-only"], 4)
    assert not (score / "audio/second.json").exists()
    assert (score / "project.toml").read_bytes() == two_missing
    malformed = b'schema = "private-unsupported"\ninvalid = ???\n'
    (score / "project.toml").write_bytes(malformed)
    run("malformed input namespace protected", ["--diagnostics-json", "score/audio/second.json", "validate", "score", "--source-only"], 4)
    assert not (score / "audio/second.json").exists()
    assert (score / "project.toml").read_bytes() == malformed
    (score / "project.toml").write_bytes(original)

    before = (root / "new.json").read_bytes()
    run("existing report blocks mutation", ["--diagnostics-json", "new.json", "new", "blocked"], 4)
    assert not (root / "blocked").exists() and (root / "new.json").read_bytes() == before
    run("missing report parent blocks mutation", ["--diagnostics-json", "missing/r.json", "new", "blocked"], 4)
    assert not (root / "blocked").exists()
    run("report input alias", ["--diagnostics-json", "alias.json", "inspect", "alias.json"], 4)
    assert not (root / "alias.json").exists()
    if os.name == "posix":
        (root / "linked").symlink_to("score", target_is_directory=True)
        run("symlink input root", ["validate", "linked", "--source-only"], 4)
        run("symlink report parent", ["--diagnostics-json", "linked/r.json", "new", "blocked"], 4)
        (root / "linked.json").symlink_to("missing")
        run("symlink report leaf", ["--diagnostics-json", "linked.json", "new", "blocked"], 4)
        assert not (root / "blocked").exists()
    if Path("/dev/full").exists():
        with open("/dev/full", "wb") as sink:
            run("actual stdout write failure captured", ["--diagnostics-json", "stdout-failed.json", "new", "committed"], 4, stdout=sink)
        failed = json.loads((root / "stdout-failed.json").read_text())
        assert failed["success"] is False and len(failed["outputs"]) == 2
        assert (root / "committed/project.toml").is_file()
        assert failed["diagnostics"][-1]["code"] == "io.OutputUnavailable"

readelf = shutil.which("readelf")
if readelf:
    linkage = subprocess.run([readelf, "-d", str(binary)], check=True, capture_output=True, text=True, timeout=30).stdout
    assert all(name not in linkage.lower() for name in ["vulkan", "cuda", "libgl.", "libegl", "libsdl", "slang", "libx11"])
    checks.append("headless dynamic dependency inspection")
else:
    raise RuntimeError("readelf required to verify headless linkage")
print(json.dumps({"schema_version": 1, "status": "passed", "checks": checks, "count": len(checks)}, indent=2))
