#!/usr/bin/env python3
"""Check source assets and package bounds, not the compiler or Bugu runtime."""

import argparse
import array
import hashlib
import itertools
import json
import math
from pathlib import Path
import sys
import tempfile
import tomllib
import wave

import generate

EXAMPLE = Path(__file__).resolve().parent.parent
ROOT = EXAMPLE.parent.parent
PAYLOAD_FILES = (
    "LICENSE", "examples/sme/ASSET-FOUNDATION.md", "examples/sme/project.toml",
    "examples/sme/LICENSES/assets.toml", "examples/sme/LICENSES/NOTICE.md",
    "examples/sme/assets/score.json", "examples/sme/assets/generate.py",
    "examples/sme/assets/verify.py", "examples/sme/assets/test_assets.py",
    "examples/sme/markers/README.md",
)


def require(condition, message):
    if not condition:
        raise ValueError(message)


def digest(data):
    return hashlib.sha256(data).hexdigest()


def read_pcm(path, record):
    data = path.read_bytes()
    require(len(data) == record["bytes"], f"{record['logical_id']}: byte count mismatch")
    require(digest(data) == record["sha256"], f"{record['logical_id']}: SHA-256 mismatch")
    with wave.open(str(path), "rb") as audio:
        require((audio.getnchannels(), audio.getsampwidth(), audio.getframerate(),
                 audio.getnframes(), audio.getcomptype()) == (
                    1, 2, 48000, record["frames"], "NONE"),
                f"{record['logical_id']}: unexpected WAV format or duration")
        raw = audio.readframes(audio.getnframes())
    samples = array.array("h")
    samples.frombytes(raw)
    if sys.byteorder != "little":
        samples.byteswap()
    require(len(samples) == record["frames"], "truncated PCM")
    return samples


def metrics(samples, loop):
    count = len(samples)
    require(count >= 256, "asset too short")
    peak = max(abs(x) for x in samples)
    energy = sum(x * x for x in samples)
    rms = math.sqrt(energy / count) / 32768
    dc = sum(samples) / count / 32768
    require(peak < 32767, "clipping or full-scale sample")
    require(rms >= 0.0005, "silent or effectively silent source")
    require(abs(dc) < 0.002, "excessive DC offset")
    seam = abs(samples[0] - samples[-1])
    slope = abs((samples[1] - samples[0]) - (samples[-1] - samples[-2]))
    if loop:
        require(seam <= 1 and slope <= 2, "loop boundary value/slope discontinuity")
        # Detect an accidental mostly-empty or missing final bar as well as silence.
        for i in range(4):
            block = samples[i * count // 4:(i + 1) * count // 4]
            require(sum(x * x for x in block) > len(block) * 16, "silent bar")
    return {
        "frames": count, "sample_peak": round(peak / 32768, 9),
        "rms": round(rms, 9), "dc": round(dc, 9),
        "clipped_samples": sum(abs(x) >= 32767 for x in samples),
        "loop_checked": loop, "join_delta_lsb": seam,
        "join_slope_change_lsb": slope,
    }


def check_project(manifest):
    """Cross-reference the limited example; tomllib is not the source/v1 parser."""
    markers = EXAMPLE / "markers"
    require(markers.is_dir() and not markers.is_symlink(),
            "project requires a real markers directory")
    project = tomllib.loads((EXAMPLE / "project.toml").read_text())
    require(project["schema"] == "bugu.music.source/v1", "wrong source schema")
    require(tuple(s["id"] for s in project["states"]) == generate.STATES, "wrong states")
    require(len(project["sounds"]) == 16, "expected sixteen separate source sounds")
    require(len(project["segments"]) == 4 and len(project["layers"]) == 16, "wrong layer inventory")
    assets = {r["logical_id"]: r for r in manifest["assets"]}
    for sound in project["sounds"]:
        asset = assets[sound["id"]]
        require(asset["include_in_foundation_project"], "reserved asset in project")
        require(sound["source"] == f"audio/{sound['id']}.wav", "source path mismatch")
        imported = sound["source_import"]
        require(imported["source_hash"] == asset["sha256"], "source expectation mismatch")
        require(imported["loop"] == {"start": 0, "end": asset["frames"]}, "loop mismatch")
    for i, segment in enumerate(project["segments"]):
        require(segment["layers"] == {"first": i * 4, "count": 4}, "noncanonical layer range")
        require(segment["cues"] == {"first": i * 2, "count": 2}, "noncanonical cue range")
        for layer in project["layers"][i * 4:i * 4 + 4]:
            require(layer["segment"] == segment["id"] and layer["sound"] in assets,
                    "layer reference mismatch")
        entry, exit_cue = project["cues"][i * 2:i * 2 + 2]
        require(entry["tick"] == 0 and exit_cue["tick"] == 15360, "musical extent mismatch")
    require(len(project["transitions"]) == 4 and len(project["transition_paths"]) == 4,
            "direct cycle inventory mismatch")
    routes = {route["id"]: route for route in project["fills"]}
    require(len(routes) == 4, "direct route inventory mismatch")
    for edge, path in zip(project["transitions"], project["transition_paths"]):
        route = routes[edge["fill"]]
        require(route["steps"] == {"first": 0, "count": 0}
                and path["fill"] == edge["fill"]
                and route["source_exit"] == edge["source_exit"]
                and route["target_entry"] == edge["target_entry"],
                "direct zero-step route mismatch")
    return {"toml_and_asset_references": "passed", "source_v1_parser": "not-run-by-this-tool",
            "compiler_bank_build": "not-run-by-this-tool", "runtime_render": "not-run-by-this-tool"}


def package_manifest(audio_bytes):
    entries = []
    for name in PAYLOAD_FILES:
        data = (ROOT / name).read_bytes()
        entries.append({"path": name, "bytes": len(data), "sha256": digest(data),
                        "include_in_source_package": True})
    source_bytes = sum(e["bytes"] for e in entries)
    return {
        "format": "bugu.sme.foundation-package/v1",
        "scope": "reproducible-source-foundation-only",
        "base_commit": "0d1afa49b2a4a054c63c5d1f32da708f6543401d",
        "files": entries,
        "generated_audio_inventory": "examples/sme/LICENSES/assets.toml",
        "generated_audio_total_bytes": audio_bytes,
        "source_files_total_bytes": source_bytes,
        "payload_total_bytes": source_bytes + audio_bytes,
        "single_audio_file_budget_bytes": generate.SINGLE_BUDGET,
        "generated_audio_budget_bytes": generate.SOURCE_BUDGET,
        "package_budget_bytes": generate.PACKAGE_BUDGET,
        "package_manifest_self_included": True,
        "package_manifest_self_hash_excluded": True,
        "runtime_package": "not-included; no complete runtime package or qualification claimed",
        "excluded": ["early_runtime_slice.zig", "compiled bank", "runtime outputs",
                     "validation logs", "unlisted files", "cache", "third-party sources"],
    }


def verify(audio_dir, regenerate=False, write_package=False):
    manifest = tomllib.loads((EXAMPLE / "LICENSES" / "assets.toml").read_text())
    records = manifest["assets"]
    require(len(records) == manifest["asset_count"] == 19, "unexpected asset count")
    require(len({r["logical_id"] for r in records}) == 19, "duplicate logical ID")
    require(len({r["sha256"] for r in records}) == 19, "duplicate PCM assets")
    require(manifest["generator_sha256"] == digest((EXAMPLE / "assets/generate.py").read_bytes()),
            "generator changed; metadata is stale")
    require(manifest["score_sha256"] == digest((EXAMPLE / "assets/score.json").read_bytes()),
            "score changed; metadata is stale")
    expected_names = {r["logical_id"] + ".wav" for r in records}
    require({p.name for p in audio_dir.iterdir()} == expected_names, "missing or unlisted audio file")
    audio_bytes = sum(r["bytes"] for r in records)
    require(audio_bytes == manifest["source_audio_total_bytes"], "source total mismatch")
    require(audio_bytes <= generate.SOURCE_BUDGET == manifest["source_audio_budget_bytes"],
            "source audio budget exceeded or altered")
    require(max(r["bytes"] for r in records) <= generate.SINGLE_BUDGET == manifest["single_asset_budget_bytes"],
            "single-asset budget exceeded or altered")
    require(manifest["foundation_package_budget_bytes"] == generate.PACKAGE_BUDGET,
            "foundation package budget changed")
    asset_reports, decoded = [], {}
    for record in records:
        samples = read_pcm(audio_dir / (record["logical_id"] + ".wav"), record)
        decoded[record["logical_id"]] = samples
        asset_reports.append(dict(logical_id=record["logical_id"],
                                  **metrics(samples, record["loop"])))
    mixes, mix_reports, correlations = {}, [], []
    for state in generate.STATES:
        stems = [decoded[f"{state}-{role}"] for role in generate.ROLES]
        require({len(s) for s in stems} == {384000}, "stem frame skew")
        mix = [sum(values) for values in zip(*stems)]
        mixes[state] = mix
        mix_reports.append(dict(state=state, **metrics(mix, True)))
        for (role_a, a), (role_b, b) in itertools.combinations(zip(generate.ROLES, stems), 2):
            # Uncentered cosine similarity; explicitly not a listening assessment.
            value = sum(x * y for x, y in zip(a, b)) / math.sqrt(
                sum(x * x for x in a) * sum(y * y for y in b))
            require(abs(value) < 0.98, "near-identical stems")
            correlations.append({"state": state, "roles": [role_a, role_b],
                                 "absolute_cosine_similarity": round(abs(value), 9)})
    differences = []
    for a, b in itertools.combinations(generate.STATES, 2):
        difference = math.sqrt(sum((x - y) ** 2 for x, y in zip(mixes[a], mixes[b])) / 384000) / 32768
        require(difference > 0.01, "state mixes are insufficiently different")
        differences.append({"states": [a, b], "difference_rms": round(difference, 9)})
    if regenerate:
        with tempfile.TemporaryDirectory(prefix="sme-original-regeneration-") as directory:
            actual = generate.generate(Path(directory))
            require(generate.manifest_text(actual) == (EXAMPLE / "LICENSES/assets.toml").read_text(),
                    "regenerated manifest differs")
            require(generate.project_text(actual) == (EXAMPLE / "project.toml").read_text(),
                    "regenerated project differs")
            for record in records:
                name = record["logical_id"] + ".wav"
                require((Path(directory) / name).read_bytes() == (audio_dir / name).read_bytes(),
                        f"{record['logical_id']}: fresh regeneration differs")
    package = package_manifest(audio_bytes)
    package_text = json.dumps(package, indent=2) + "\n"
    package_bytes = package["payload_total_bytes"] + len(package_text.encode())
    require(package_bytes <= generate.PACKAGE_BUDGET, "foundation package budget exceeded")
    package_path = EXAMPLE / "package-manifest.json"
    if write_package:
        package_path.write_text(package_text)
    else:
        require(package_path.read_text() == package_text, "package manifest is stale")
    return {
        "format": "bugu.sme.asset-verification/v1", "status": "passed",
        "scope": "Python source asset checks only", "source_audio_total_bytes": audio_bytes,
        "foundation_package_total_bytes": package_bytes,
        "reproducibility": "byte-identical fresh regeneration" if regenerate else "not-run",
        "asset_count": len(records), "assets": asset_reports, "state_mixes": mix_reports,
        "stem_similarity": correlations, "state_differences": differences,
        "project": check_project(manifest),
        "human_listening": "not-performed", "opus_streaming": "not-produced-or-tested",
        "limits": "No Bugu scanner, CLI, bank, runtime, device, UI, platform or complete-demo gate was run.",
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--audio-dir", type=Path, default=EXAMPLE / "audio")
    parser.add_argument("--regenerate", action="store_true")
    parser.add_argument("--write-package", action="store_true")
    parser.add_argument("--report", type=Path)
    args = parser.parse_args()
    try:
        report = verify(args.audio_dir, args.regenerate, args.write_package)
    except (ValueError, OSError, KeyError, wave.Error) as error:
        print(f"source asset verification failed: {error}", file=sys.stderr)
        return 1
    text = json.dumps(report, indent=2) + "\n"
    if args.report:
        args.report.write_text(text)
    print(text, end="")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
