#!/usr/bin/env python3
"""New V1 render-only process consumer. Prepared source, never executed as evidence.

The product builds its own bank and renders through the real public runtime.
This recipe does not parse a bank or invent PCM, readiness or replay records.
"""
import hashlib
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import wave

binary = Path(sys.argv[1]).resolve(strict=True)
repo = Path(__file__).resolve().parents[3]
source = (repo / "tests/fixtures/sme/authoring-pipeline/project.toml").read_bytes()
wav = (repo / "tests/fixtures/sme/media-pipeline/src44100.wav").read_bytes()
checks = []


def sha(data):
    return hashlib.sha256(data).hexdigest()


with tempfile.TemporaryDirectory(prefix="sme-preview-v1-") as name:
    root = Path(name)
    undeclared = source.replace(b"resident_limit_bytes=9600", b"resident_limit_bytes=1")
    streaming = undeclared.replace(b'"multichannel"]', b'"multichannel","streaming"]')
    assert undeclared != source and streaming != undeclared
    for score, text in (("resident", source), ("streaming", streaming), ("undeclared-streaming", undeclared)):
        (root / score / "audio").mkdir(parents=True)
        (root / score / "markers").mkdir()
        (root / score / "project.toml").write_bytes(text)
        (root / score / "audio/private-recording.wav").write_bytes(wav)

    def run(label, argv, expected=0, stdout=None, stderr=None):
        result = subprocess.run([str(binary), *argv], cwd=root,
                                stdout=subprocess.PIPE if stdout is None else stdout,
                                stderr=subprocess.PIPE if stderr is None else stderr,
                                timeout=120)
        assert result.returncode == expected, (label, result.returncode, result.stderr)
        checks.append(label)
        return result

    def args(destination, project="resident", *extra):
        return ["preview", project, "--runtime", "v1", "--render-only", "--into", destination, "--frames", "2048", *extra]

    def absent(path):
        assert not os.path.lexists(root / path), path

    run("V1 replay rejected before project lookup", ["--diagnostics-json", "unavailable.json", "preview", "missing", "--runtime", "v1", "--into", "unavailable", "--frames", "2048"], 5)
    unavailable = json.loads((root / "unavailable.json").read_bytes())
    assert unavailable["diagnostics"][0]["code"] == "preview.V1ReplayUnavailable"
    absent("unavailable")
    run("undeclared forced streaming preserves the shared capability gate", ["--diagnostics-json", "undeclared.json", *args("undeclared-preview", "undeclared-streaming")], 3)
    undeclared_result = json.loads((root / "undeclared.json").read_bytes())
    assert undeclared_result["diagnostics"][0]["code"] == "pipeline.InvalidCapabilityDeclaration"
    absent("undeclared-preview")
    outputs = []
    for score in ("resident", "streaming"):
        destination = f"{score}-preview"
        result = run(f"real {score} V1 preview", ["--diagnostics-json", f"{score}.json", *args(destination, score)])
        manifest = json.loads(result.stdout)
        assert manifest == json.loads((root / destination / "manifest.json").read_bytes())
        assert manifest["runtime_mode"] == "v1_integrated_stereo_render_only"
        assert manifest["complete_recording"] is False and manifest["fresh_owner_replay_verified"] is False
        assert {p.name for p in (root / destination).iterdir()} == {"bank.smebank", "preview.wav", "observations.json", "manifest.json"}
        for filename, field in (("bank.smebank", "compiled_artifact_sha256"), ("preview.wav", "wav_sha256"), ("observations.json", "observations_sha256")):
            assert sha((root / destination / filename).read_bytes()) == manifest[field]
        with wave.open(io.BytesIO((root / destination / "preview.wav").read_bytes())) as captured:
            assert (captured.getnchannels(), captured.getframerate(), captured.getsampwidth(), captured.getnframes()) == (2, 48000, 2, 2048)
            assert any(captured.readframes(2048))
        observations = json.loads((root / destination / "observations.json").read_bytes())
        assert observations["complete_recording"] is False
        assert any(r.get("terminal") == "executed" for r in observations["capture_receipts"])
        assert observations["submitted_tickets"][0]["input_request_id"] == 1
        shutdown = manifest["shutdown"]
        assert shutdown["sample_leases"] == shutdown["live_instances"] == shutdown["provider"]["live"] == 0
        assert shutdown["provider"]["opened"] == shutdown["provider"]["closed"]
        if score == "streaming":
            assert shutdown["provider"]["opened"] > 0 and shutdown["provider"]["read_attempts"] > 0
        for text in (result.stdout, (root / destination / "observations.json").read_bytes(), (root / f"{score}.json").read_bytes()):
            assert str(root).encode() not in text and b"private-recording" not in text and b"retained_session" not in text
        outputs.append((destination, manifest))
        checks.append(f"{score} actual files/hash/WAV/receipts/drain/privacy verified")
        inspection = json.loads(run(f"normal inspect of {score} V1 bank", ["inspect", f"{destination}/bank.smebank"]).stdout)
        assert inspection["artifact_sha256"] == manifest["compiled_artifact_sha256"]

    first_bytes = (root / outputs[0][0] / "preview.wav").read_bytes()
    run("no clobber of committed V1 preview", args(outputs[0][0]), 4)
    assert (root / outputs[0][0] / "preview.wav").read_bytes() == first_bytes
    run("render-only compatibility conflict", ["preview", "resident", "--render-only", "--into", "conflict", "--frames", "2048"], 2)
    absent("conflict")
    run("runtime value owns report-shaped token", ["--diagnostics-json", "owned.json", "preview", "resident", "--runtime", "--diagnostics-json", "--into", "owned", "--frames", "2048"], 2)
    assert (root / "owned.json").is_file()
    absent("owned")
    run("genuine duplicate report rejected without mutation", ["--diagnostics-json", "duplicate.json", *args("duplicate"), "--diagnostics-json", "second.json"], 2)
    for path in ("duplicate.json", "second.json", "duplicate"):
        absent(path)
    compatibility = json.loads(run("default compatibility contract still verifies fresh-owner replay", ["preview", "resident", "--into", "compatibility", "--frames", "2048"]).stdout)
    assert compatibility["complete_recording"] and compatibility["fresh_owner_replay_verified"]
    assert (root / "compatibility/inputs.smerpl").is_file()
    if Path("/dev/full").exists():
        with open("/dev/full", "wb") as sink:
            run("early stdout failure prevents V1 publication", args("stdout-failure"), 4, stdout=sink)
        absent("stdout-failure")
        with open("/dev/full", "wb") as sink:
            run("actual late status failure retains already-published V1 group", args("late-status"), 4, stderr=sink)
        assert (root / "late-status/preview.wav").is_file()
        assert json.loads((root / "late-status/manifest.json").read_bytes())["fresh_owner_replay_verified"] is False

print(json.dumps({"checks": len(checks), "passed": checks}, indent=2))
