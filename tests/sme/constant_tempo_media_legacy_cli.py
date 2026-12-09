#!/usr/bin/env python3
"""Native ordinary/Cue regression for the shared policy-sized WAV validator."""
import argparse
import hashlib
import json
import shutil
import subprocess
from pathlib import Path

def sha(data):
    return hashlib.sha256(data).hexdigest()

def inventory(root):
    return {str(p.relative_to(root)): sha(p.read_bytes()) for p in sorted(root.rglob("*")) if p.is_file()}

def main():
    parser = argparse.ArgumentParser()
    for name in ("reader", "updater", "cue", "evidence"):
        parser.add_argument("--" + name, type=Path, required=True)
    parser.add_argument("--ordinary", type=Path)
    args = parser.parse_args()
    args.evidence.mkdir(parents=True, exist_ok=False)
    results = []
    def call(label, argv, success=True):
        argv = list(map(str, argv))
        result = subprocess.run(argv, capture_output=True, timeout=240)
        for suffix, data in (("stdout", result.stdout), ("stderr", result.stderr), ("exit", str(result.returncode).encode()), ("argv.json", json.dumps(argv).encode())):
            (args.evidence / (label + "." + suffix)).write_bytes(data)
        assert (result.returncode == 0) == success, (label, result.stderr)
        results.append({"label": label, "exit": result.returncode})
        return json.loads(result.stdout) if success else None
    for kind in ("ordinary", "cue"):
        if getattr(args, kind) is None:
            continue
        source = getattr(args, kind).resolve()
        source_before = inventory(source)
        root = (args.evidence / (kind + "-input")).resolve()
        shutil.copytree(source, root, copy_function=shutil.copyfile)
        before = inventory(root)
        view = call(kind + "-read", [args.reader, "--operation", "read", "--project", root])
        assert ("cue_timing" in view) == (kind == "cue")
        assert "constant_tempo_media_update" not in view
        target = json.loads((root / "source-provenance-v3.json").read_text())["sources"][0]
        wav = bytearray((root / target["path"]).read_bytes())
        assert len(wav) == 768044
        wav[44] ^= 1
        input_path = args.evidence / (kind + ".wav")
        input_path.write_bytes(wav)
        request = {"schema": "bugu.sme.media-update-request/v1", "sound": target["sound"], "expected_source_sha256": view["draft_sha256"], "expected_media_sha256": target["sha256"], "input_bytes": len(wav), "input_sha256": sha(wav), "original_filename": "replacement.wav", "license": "User declares ownership"}
        request_path = args.evidence / (kind + "-request.json")
        request_path.write_text(json.dumps(request))
        base = [args.updater, "--project", root, "--request", request_path, "--input", input_path]
        checked = call(kind + "-check", base + ["--check-only"])
        output = (args.evidence / (kind + "-output")).resolve()
        published = call(kind + "-publish", base + ["--output-dir", output])
        for key in checked:
            if key not in ("schema", "project_published", "history_reset"):
                assert checked[key] == published[key], key
        fresh = call(kind + "-reopen", [args.reader, "--operation", "read", "--project", output])
        assert fresh.get("cue_timing") == view.get("cue_timing")
        assert fresh["draft_sha256"] == published["after_project_sha256"]
        assert fresh["document_revision"] == 1 and fresh["generation"] == 0
        assert not fresh["can_undo"] and not fresh["can_redo"]
        for entry in json.loads((root / "source-provenance-v3.json").read_text())["sources"][1:]:
            assert (output / entry["path"]).read_bytes() == (root / entry["path"]).read_bytes()
        assert (output / target["path"]).read_bytes() == wav
        bad = bytearray(wav[:-2])
        input_path.write_bytes(bad)
        request.update(input_bytes=len(bad), input_sha256=sha(bad))
        request_path.write_text(json.dumps(request))
        call(kind + "-reject-frame-short", base + ["--check-only"], False)
        assert inventory(root) == before and inventory(source) == source_before
    (args.evidence / "summary.json").write_text(json.dumps({"passed": True, "cases": results}, indent=2))

if __name__ == "__main__":
    main()
