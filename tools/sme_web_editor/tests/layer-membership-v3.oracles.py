#!/usr/bin/env python3
"""Pinned independent PCM checks and wrong membership/count negatives for route audition.
Usage: layer-membership-v3.oracles.py INTEGRATION_REPORT ORACLE_ELF ORACLE_SHA256 [FRESH_ORACLE_EVIDENCE_ROOT]
Expected routes come from test intentions saved before HTTP invocation, never
from bundle/runtime claims. No device, all-boundary or lossless Opus claim.
"""
import hashlib
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tomllib


def sha(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def persist(path, value):
    path.write_text(json.dumps(value, indent=2) + "\n")


def invoke(args, log_path):
    with log_path.open("x") as log:
        process = subprocess.Popen(args, stdout=log, stderr=subprocess.STDOUT, start_new_session=True)
        try:
            return process.wait(timeout=300)
        except subprocess.TimeoutExpired:
            os.killpg(process.pid, signal.SIGTERM)
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                os.killpg(process.pid, signal.SIGKILL)
                process.wait(timeout=5)
            raise


def arguments(executable, build, layer, route, output):
    args = [str(executable), "--bundle", build["bundle"], "--project", build["project"],
            "--output-dir", build["render"], "--report", str(output),
            "--expected-route", str(route), "--expected-layer", layer["id"],
            "--expected-gain-db", str(layer["gainDb"]), "--expected-segment", layer["segment"],
            "--expected-sound", layer["sound"], "--expected-state-track-counts",
            ",".join(map(str, build["expectedStateTrackCounts"]))]
    if build.get("expectedExitTicks"):
        # This argument is in bank STATE order, never route order.
        args += ["--expected-exit-ticks", ",".join(map(str, build["expectedExitTicks"]))]
    return args


def verify(e, b):
    assert e["result"] == "passed", e
    assert e["wav_sha256"] == b["wavSha256"]
    assert e["project_sha256"] == b["sourceSha256"]
    assert e["policy_sha256"] == b["policySha256"]
    assert e["script_sha256"] == b["routeAudition"]["scriptSha256"]
    assert e["expected_route_sha256"] == sha(b["expectedRoute"])
    assert e["expected_route_author_ids"] == b["intendedStateIds"]
    for key in ["explicit_expected_route_verified", "expected_layer_gain_verified",
                "expected_layer_membership_verified", "expected_state_track_counts_verified",
                "source_hashes_verified_against_manifest_and_project", "source_normalized_pcm_hashes_verified",
                "author_sound_paths_verified", "all_sixteen_original_sources_decoded",
                "all_sixteen_bank_sources_decoded", "complete_quality_reports_verified",
                "quality_records_verified", "independent_decoded_pcm_quality_hashes_verified",
                "complete_five_file_bundle_inventory_verified", "complete_seven_file_output_inventory_verified",
                "output_artifact_hashes_verified", "fixed_media_profiles_verified", "full_overlap_pcm_compared"]:
        assert e[key] is True, key
    assert e["quality_reports_verified"] == 32 and len(e["quality_sources"]) == 16
    assert e["pcm_abs_tolerance"] == 6e-5
    for key in ["full_boundary_pcm_compared", "lossless_original_pcm_equality_proven",
                "quality_measurements_independently_recomputed", "predicted_from_runtime_mixer",
                "waveform_fitted_alignment_or_gain"]:
        assert e[key] is False, key
    m = e["metrics"]
    assert m["mismatched_samples"] == 0 and m["max_abs_error"] <= 6e-5
    assert m["compared_samples"] > 0
    assert m["stable_regions_compared"] + m["empty_stable_regions"] == len(b["intendedStateIds"])
    assert m["overlap_frames_compared"] == (len(b["intendedStateIds"]) - 1) * 6000
    assert m["overlap_samples_compared"] == (len(b["intendedStateIds"]) - 1) * 12000
    assert m["excluded_stop_and_shutdown_frames"] > 0
    assert e["expected_exit_ticks_verified"] == bool(b.get("expectedExitTicks"))
    assert e["actual_stage_count"] == len(b["intendedStateIds"])
    assert e["actual_edge_count"] == len(b["intendedStateIds"]) - 1
    assert e["actual_action_count"] == len(b["intendedStateIds"]) + 1
    return m


def main():
    assert len(sys.argv) in (4, 5), __doc__
    report_path, executable = map(lambda p: Path(p).resolve(), sys.argv[1:3])
    expected_hash = sys.argv[3]
    binary = executable.read_bytes()
    assert binary[:4] == b"\x7fELF", "Oracle must be the genuine ELF executable."
    assert hashlib.sha256(binary).hexdigest() == expected_hash, "Oracle pin changed."
    report = json.loads(report_path.read_text())
    assert report["status"] == "passed" and report["recordedIndependentRouteIntentions"] is True
    intentions = json.loads((report_path.parent / "test-intentions.json").read_text())
    expected = {"baseline": (intentions["ring"], intentions["baseline"], [4,4,4,4]),
                "removed": (intentions["ring"], intentions["removed"], [3,4,4,4]),
                "restored": (intentions["ring"], intentions["added"], [4,4,4,4]),
                "gained-custom": (intentions["custom"], intentions["gain"], [4,4,4,4]),
                "cue-membership": (intentions["custom"], intentions["added"], [4,4,4,4])}
    assert {b["name"] for b in report["builds"]} == set(expected)
    root = Path(sys.argv[4]).resolve() if len(sys.argv) == 5 else report_path.parent / "independent-oracles"
    root.mkdir(mode=0o700)
    results, negatives = [], []
    try:
        for b in report["builds"]:
            assert b["status"] == "succeeded" and b["intendedStateIds"] == expected[b["name"]][0]
            assert json.loads(Path(b["expectedRoute"]).read_text()) == expected[b["name"]][0]
            assert sha(Path(b["project"]) / "project.toml") == b["sourceSha256"]
            assert sha(Path(b["render"]) / "output.wav") == b["wavSha256"]
            assert b["stopAndDrainageVerified"] is True and b["allSixteenSourcesResolved"] is True
            if b.get("expectedExitTicks"):
                assert b["expectedExitTicks"] == intentions["cueTicks"]
            assert b["expectedLayers"] == expected[b["name"]][1]
            assert b["expectedStateTrackCounts"] == expected[b["name"]][2]
            project = tomllib.loads((Path(b["project"]) / "project.toml").read_text())
            authored = [{"id": x["id"], "sound": x["sound"], "gainDb": x["gain_db"], "segment": x["segment"]} for x in project["layers"]]
            assert sorted(authored, key=lambda x:x["id"]) == sorted(b["expectedLayers"], key=lambda x:x["id"])
            assert len(project["sounds"]) == 16
            assert all(x["required"] and x["bus"] == "music" for x in project["layers"])
            # Validate every authored binding independently before choosing two native PCM checks.
            selected = [next((x for x in b["expectedLayers"] if x["id"] == "membership-harmony"), b["expectedLayers"][0]), next(x for x in b["expectedLayers"] if x["segment"] == "segment-1-tension")]
            for index, layer in enumerate(selected):
                name = f'{b["name"]}-track-{index}'
                output = root / f"{name}.json"
                args = arguments(executable, b, layer, b["expectedRoute"], output)
                persist(root / f"{name}-command.json", args)
                code = invoke(args, root / f"{name}.log")
                assert code == 0, (name, code, str(root / f"{name}.log"))
                e = json.loads(output.read_text())
                metrics = verify(e, b)
                results.append({"name": name, "report": str(output), "reportSha256": sha(output), "exitCode": code,
                                "wavSha256": e["wav_sha256"], "projectSha256": e["project_sha256"],
                                "qualityReportsVerified": 32, "allSixteenSourcesDecoded": True,
                                "pcmAbsTolerance": e["pcm_abs_tolerance"], "metrics": metrics})
                persist(root / "progress.json", {"positive": results, "negative": negatives})
                print(f"PASS: {name}: independent route/source/layer binding and stable/crossfade PCM.", flush=True)
            # Negative checks must reject coherent but incorrect authored expectations.
            for kind in ["sound", "count"] if b["name"] == "removed" else []:
                name = f'{b["name"]}-wrong-{kind}'
                output = root / f"{name}.json"
                wrong = dict(b)
                wrong_layer = dict(b["expectedLayers"][0])
                if kind == "sound": wrong_layer["sound"] = intentions["baseline"][0]["sound"]
                else: wrong["expectedStateTrackCounts"] = [4,4,4,4]
                args = arguments(executable, wrong, wrong_layer, b["expectedRoute"], output)
                persist(root / f"{name}-command.json", args)
                code = invoke(args, root / f"{name}.log")
                assert code != 0, f"Oracle accepted wrong {kind}"
                e = json.loads(output.read_text())
                assert e["result"] == "failed" and e["error_name"] == ("ExpectedTrackCountMismatch" if kind == "count" else "SceneGraphOracleMismatch"), e
                negatives.append({"name": name, "report": str(output), "exitCode": code, "error": e["error_name"]})
                persist(root / "progress.json", {"positive": results, "negative": negatives})
        assert len(negatives) == 2
        assert len(results) == 2 * len(report["builds"])
        summary = {"status": "passed", "independentPcmChecks": len(results), "wrongMembershipNegativeChecks": len(negatives),
                   "oracle": str(executable), "oracleSha256": expected_hash, "integrationReport": str(report_path),
                   "allBoundaryPcmClaimed": False, "deviceAudioOrListeningClaimed": False,
                   "sourceOriginalPcmLosslessEqualityClaimed": False, "qualityMeasurementsRescanned": False,
                   "results": results, "negatives": negatives}
        persist(root / "summary.json", summary)
        qualified = dict(report, independentPcmOracleRun=True, independentPcmChecks=len(results),
                         wrongMembershipNegativeChecks=len(negatives), independentOracleSummary=str(root / "summary.json"))
        qualified["builds"] = [dict(b, independentPcmOracleRun=True) for b in report["builds"]]
        persist(report_path.parent / "qualified-report.json", qualified)
        print(f'{len(results)} independent native PCM checks and {len(negatives)} wrong-membership negatives passed.')
    except BaseException as error:
        persist(root / "failure.json", {"error": repr(error), "results": results, "negatives": negatives})
        raise


if __name__ == "__main__":
    main()
