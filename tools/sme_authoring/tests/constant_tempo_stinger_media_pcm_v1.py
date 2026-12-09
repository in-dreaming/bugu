"""Twelve serial native witnesses for existing-Stinger WAV replacement.

Imported by the bounded process qualification. This module never launches a
process itself: the caller owns exact pins, the shared invocation budget, raw
logs, timeouts and stop-on-first-failure. No build, retry or fixture rewriting.
"""
import hashlib
import json
from pathlib import Path
import tomllib
import wave


BARS = {128: 90000, 150: 76800}
NEW_FRAMES = {128: 12288, 150: 16384}
TRIGGER = 4096
NATIVE_CALLS = 12
SCENE_FILES = ("bank.smebank", "scene-policy.json", "scene-script.json")
OUTPUT_FILES = {
    "output.wav", "bundle-manifest.json", "scene-policy.json", "script.json",
    "preview-provenance.json", "report.json", "artifacts.json", "envelope.json",
    "project.toml", "overlay.json", "overlay.wav",
}


def sha(data):
    return hashlib.sha256(data).hexdigest()


def persist(path, value):
    path.write_text(json.dumps(value, indent=2) + "\n")


def inventory(root):
    result = {}
    for path in sorted(root.rglob("*")):
        assert not path.is_symlink(), path
        assert path.is_dir() or path.is_file(), path
        if path.is_file():
            result[str(path.relative_to(root))] = sha(path.read_bytes())
        else:
            result[str(path.relative_to(root)) + "/"] = None
    return result


def overlay(project):
    source = tomllib.loads((project / "project.toml").read_text())
    records = [entry for entry in source["author_metadata"]
               if entry["id"] == "bugu.stinger-overlay.v1"]
    assert len(records) == 1
    definition = json.loads(records[0]["value"])
    assert definition["schema"] == "bugu.sme.stinger-overlay-author/v1"
    assert definition["sync"] == "next_bar", "Do not synthesize a fade fixture"
    assert sha((project / definition["source_path"]).read_bytes()) == definition["audio_sha256"]
    return definition


def output_pcm(path):
    with wave.open(str(path), "rb") as reader:
        assert reader.getnchannels() == 2
        assert reader.getsampwidth() == 2
        assert reader.getframerate() == 48000
        assert reader.getcomptype() == "NONE"
        frames = reader.getnframes()
        data = reader.readframes(frames)
        assert len(data) == frames * 4
        assert reader.readframes(1) == b""
    return frames, data


def validate_report(case, definition, bpm):
    report = json.loads((case / "render" / "report.json").read_text())
    oracle = json.loads((case / "oracle.json").read_text())
    assert report["schema"] == "bugu.sme.scene-constant-tempo-stinger-report/v1"
    assert oracle["schema"] == "bugu.sme.scene-constant-tempo-stinger-oracle/v1"
    assert oracle["result"] == "passed"
    scene, detail = oracle["scene"], oracle["overlay"]
    assert scene["result"] == "passed" and scene["error_name"] is None
    assert scene["metrics"]["mismatched_samples"] == 0
    assert scene["constant_tempo"]["bpm"] == bpm
    for field in ("complete_quality_reports_verified", "quality_records_verified",
                  "independent_decoded_pcm_quality_hashes_verified",
                  "source_hashes_verified_against_manifest_and_project",
                  "all_sixteen_original_sources_decoded", "all_sixteen_bank_sources_decoded",
                  "explicit_expected_route_verified"):
        assert scene[field] is True, field
    frames = definition["frames"]
    assert detail["independently_decoded_frames"] == frames
    assert detail["compared_overlay_frames"] == frames
    assert detail["compared_overlay_samples"] == frames * 2
    for field in ("onset_preceding_sample_compared", "terminal_following_sample_compared",
                  "natural_terminal_verified", "generation_identity_verified",
                  "actual_drain_and_ack_verified", "source_metadata_and_audio_binding_verified",
                  "exact_outer_inventory_verified", "exact_mixed_artifact_inventory_verified"):
        assert detail[field] is True, field

    runtime, resident = report["scene"], report["overlay"]
    assert runtime["result"] == "passed" and runtime["error_name"] is None
    assert runtime["cleanup_error"] is None
    assert runtime["constant_tempo"]["bpm"] == bpm
    for field in ("worker_started", "worker_joined", "session_closed", "provider_destroyed",
                  "shutdown_resources_observed", "host_completion_observation_complete"):
        assert runtime[field] is True, field
    for field in ("provider_live", "shutdown_sample_leases", "shutdown_live_instances",
                  "host_completion_dropped"):
        assert runtime[field] == 0, field
    assert runtime["provider_opened"] == runtime["provider_closed"] == 16
    assert runtime["provider_binds"] == runtime["provider_unbound"] == 1
    assert runtime["cleanup_stage"] == "closed"
    assert runtime["host_completion_capacity_reached"] is False
    assert runtime["host_completion_loss_exhausted"] is False
    assert runtime["script_actions_completed"] == runtime["expected_action_count"]
    assert runtime["request_accepted"] == runtime["request_terminal"]

    origin = runtime["stages"][0]["entry_frame"]
    # Selected-BPM grid and acceptance allowance are independent of the
    # runtime's effective_frame and oracle's independently_derived_onset.
    onset = origin + ((TRIGGER + 128 - origin + BARS[bpm] - 1) // BARS[bpm]) * BARS[bpm]
    assert detail["independently_derived_onset"] == onset
    assert resident["effective_frame"] == onset
    assert resident["audio_sha256"] == definition["audio_sha256"]
    assert resident["event_id"] == definition["stinger_id"]
    assert resident["sync"] == definition["sync"]
    assert resident["requested_frame"] == resident["submitted_frame"] == TRIGGER
    assert resident["preparation_failure"] is None
    assert resident["terminal_reason"] == "natural"
    assert resident["boundary_frame"] == onset + frames
    assert resident["last_sample_frame"] == onset + frames - 1
    assert resident["drained_observed_frame"] >= onset + frames
    assert resident["acknowledged"] is True
    crossed = [item for item in runtime["transitions"]
               if onset <= item["onset_frame"] and onset + frames > item["settled_frame"]]
    assert crossed, "Frozen case must cover the entire first fade and its physical settlement"
    assert crossed[0]["overlap_frames"] == 6000
    return {"report": report, "oracle": oracle, "onset": onset,
            "frames": frames, "complete_fades_crossed": len(crossed)}


def compare_pair(before, after, left, right):
    """Exact scene invariance and full-output overlay-only PCM difference gate."""
    scene_hashes = {}
    for name in SCENE_FILES:
        a = (before / "bundle" / "scene" / name).read_bytes()
        b = (after / "bundle" / "scene" / name).read_bytes()
        assert a == b, f"Scene bytes changed: {name}; stop, do not relax the invariant"
        scene_hashes[name] = sha(a)
    a, b = left["report"]["scene"], right["report"]["scene"]
    for key in ("constant_tempo", "stages", "transitions", "requests", "resolved_sources",
                "route_state_ids", "route_edge_ids", "resolved_state_ids", "resolved_transition_ids",
                "resolved_segment_ids", "initial_state_id", "rendered_frames", "sample_rate",
                "channels", "bank_sha256", "script_sha256", "content_sha256"):
        assert a[key] == b[key], f"Scene timing/content changed: {key}"
    assert left["onset"] == right["onset"]
    before_frames, before_pcm = output_pcm(before / "render" / "output.wav")
    after_frames, after_pcm = output_pcm(after / "render" / "output.wav")
    assert before_frames == after_frames == a["rendered_frames"]
    onset = left["onset"]
    end = onset + max(left["frames"], right["frames"])
    assert 0 < onset < end < before_frames
    # This comparison covers ALL output outside the union, including startup,
    # stop and shutdown. The independent oracle has its own documented excluded
    # scene envelopes and is not misrepresented as proving those envelopes.
    assert before_pcm[:onset * 4] == after_pcm[:onset * 4], "PCM differs before the overlay union"
    assert before_pcm[end * 4:] == after_pcm[end * 4:], "PCM differs after the overlay union"
    old_union, new_union = before_pcm[onset * 4:end * 4], after_pcm[onset * 4:end * 4]
    changed_samples = sum(old_union[i:i + 2] != new_union[i:i + 2]
                          for i in range(0, len(old_union), 2))
    assert changed_samples > 0, "Changed WAV must make an observable mixed PCM difference"
    extension_start = onset + left["frames"]
    assert right["frames"] > left["frames"]
    assert before_pcm[extension_start * 4:end * 4] != after_pcm[extension_start * 4:end * 4], \
        "Longer replacement must produce an observable PCM extension"
    return {"scene_files_sha256": scene_hashes, "scene_bank_bytes_identical": True,
            "scene_timing_identical": True, "output_frames": before_frames,
            "overlay_union": [onset, end], "changed_samples_inside_union": changed_samples,
            "outside_union_frames_compared": before_frames - (end - onset),
            "outside_union_samples_compared": 2 * (before_frames - (end - onset)),
            "outside_union_mismatched_samples": 0,
            "outside_union_scope": "all output frames, including startup and shutdown",
            "longer_replacement_pcm_extension_observed": True}


def qualify_pcm(root, cases, run):
    """Run exactly twelve native calls through run(label, role, argv)."""
    root = Path(root)
    selected = {case["bpm"]: case for case in cases if case["bpm"] in BARS}
    assert set(selected) == set(BARS)
    evidence = []
    for bpm in BARS:
        pair = selected[bpm]
        projects = {side: Path(pair[side]).resolve(strict=True) for side in ("before", "after")}
        snapshots = {side: inventory(project) for side, project in projects.items()}
        definitions = {side: overlay(project) for side, project in projects.items()}
        old, new = definitions["before"], definitions["after"]
        assert new["frames"] == NEW_FRAMES[bpm] and old["frames"] == 8192
        assert new["audio_sha256"] != old["audio_sha256"]
        for key in ("schema", "source_path", "stinger_id", "sync"):
            assert new[key] == old[key], key
        route = json.loads((projects["before"] / "qualification-route.json").read_text())
        assert route == json.loads((projects["after"] / "qualification-route.json").read_text())
        assert route == ["explore", "tension", "combat", "dialogue", "explore"]
        records, directories = {}, {}
        for side, project in projects.items():
            label = f"pcm-{bpm}-{side}"
            case = root / label
            case.mkdir(exist_ok=False)
            directories[side] = case
            bundle, output = case / "bundle", case / "render"
            run(label + "-publish", "publisher", ["--project", project, "--policy", "author-spec.json",
                "--route", "qualification-route.json", "--output-dir", bundle,
                "--trigger-at-frame", TRIGGER])
            assert {p.name for p in bundle.iterdir()} == {"envelope.json", "project.toml", "overlay.json", "overlay.wav", "scene"}
            assert {p.name for p in (bundle / "scene").iterdir()} == {
                "bank.smebank", "scene-policy.json", "scene-script.json", "preview-provenance.json", "manifest.json"}
            bundle_snapshot = inventory(bundle)
            # A new consumer process receives only the published bundle. No
            # source path, author session, replacement input or request is passed.
            run(label + "-consume", "consumer", ["--bundle", bundle, "--output-dir", output])
            assert inventory(bundle) == bundle_snapshot
            assert {p.name for p in output.iterdir()} == OUTPUT_FILES
            run(label + "-oracle", "oracle", ["--bundle", bundle, "--project", project,
                "--output-dir", output, "--report", case / "oracle.json",
                "--expected-route", json.dumps(route, separators=(",", ":")), "--expected-bpm", bpm])
            assert inventory(bundle) == bundle_snapshot
            records[side] = validate_report(case, definitions[side], bpm)
            assert inventory(project) == snapshots[side]
            persist(case / "witness.json", {"bpm": bpm, "source": str(project),
                "source_inventory": snapshots[side], "bundle_inventory": bundle_snapshot,
                "overlay": definitions[side], "onset": records[side]["onset"],
                "complete_fades_crossed": records[side]["complete_fades_crossed"],
                "independent_oracle_sha256": sha((case / "oracle.json").read_bytes()),
                "consumer_source_operands": False, "original_inputs_unchanged": True})
        comparison = compare_pair(directories["before"], directories["after"], records["before"], records["after"])
        comparison["bpm"] = bpm
        evidence.append(comparison)
        persist(root / f"pcm-{bpm}-comparison.json", comparison)
        for side, project in projects.items():
            assert inventory(project) == snapshots[side]
    persist(root / "pcm-summary.json", {"result": "passed", "native_invocations": NATIVE_CALLS,
        "cases": evidence, "scope": "offline native replacement old/new complete-overlay PCM; no Web, device or release claim"})
    return evidence
