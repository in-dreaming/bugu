#!/usr/bin/env python3
"""Independent standard-library ZIP inspection/extraction and pinned native PCM qualification.
Usage: portable-export-v3.oracles.py INTEGRATION_REPORT ORACLE_ELF ORACLE_SHA256 [FRESH_ORACLE_EVIDENCE_ROOT]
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
import zipfile
import stat
import re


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



def tree(root):
    """Independently reproduce native directory-aware custody digest."""
    h = hashlib.sha256()
    entries = {}
    def walk(directory):
        for f in sorted(directory.iterdir(), key=lambda x: x.name):
            assert not f.is_symlink()
            rel = f.relative_to(root).as_posix()
            kind = "directory" if f.is_dir() else "file"
            assert f.is_dir() or f.is_file()
            h.update((json.dumps([rel, kind], separators=(",", ":"), ensure_ascii=False) + "\n").encode())
            content = b"" if f.is_dir() else f.read_bytes()
            entries[rel] = {"kind": kind, "bytes": len(content), "sha256": hashlib.sha256(content).hexdigest()}
            if f.is_dir():
                walk(f)
            else:
                h.update(hashlib.sha256(content).hexdigest().encode())
    walk(root)
    return h.hexdigest(), entries


def inspect(input_path):
    i = json.loads(Path(input_path).read_text())
    root, source, archive = (Path(i[x]) for x in ("extract", "sourceProject", "zip"))
    assert not root.exists(), "Extraction must target a new directory."
    raw = archive.read_bytes()
    assert len(raw) == i["export"]["bytes"] and hashlib.sha256(raw).hexdigest() == i["export"]["sha256"]
    assert len(raw) <= 32 * 1024 * 1024
    with zipfile.ZipFile(archive) as z:
        assert z.testzip() is None
        names = z.namelist()
        assert len(names) <= 1024 and len(names) == len(set(names))
        assert len(names) == len(set(n.rstrip("/").casefold() for n in names))
        assert {n.split("/")[0] for n in names} == {"project", "audio", "manifest.json", "README.txt"}
        content = {}
        for info in z.infolist():
            name = info.filename.rstrip("/")
            assert not info.flag_bits & 1
            assert info.compress_type == zipfile.ZIP_STORED
            assert not name.startswith("/") and "\\" not in name and ":" not in name
            assert all(p not in ("", ".", "..") and not p.endswith((" ", ".")) for p in name.split("/"))
            assert not stat.S_ISLNK(info.external_attr >> 16)
            assert info.file_size <= 32 * 1024 * 1024
            data = z.read(info.filename)
            if info.is_dir():
                assert not data
            for forbidden in i["forbidden"]:
                assert forbidden.encode() not in data, (name, "host path leaked")
            content[name] = data
        m = json.loads(content["manifest.json"])
        assert m["schema"] == "bugu.sme.portable-project/v1"
        assert m["inventoryScope"] == "all entries except manifest.json"
        inventory = {e["path"]: e for e in m["inventory"]}
        assert len(inventory) == len(m["inventory"]) and set(inventory) == set(content) - {"manifest.json"}
        for name, e in inventory.items():
            assert set(e) == {"path", "kind", "bytes", "sha256"}
            assert e["kind"] == ("directory" if name + "/" in names else "file")
            assert e["bytes"] == len(content[name]) and e["sha256"] == hashlib.sha256(content[name]).hexdigest()
        original_digest, original = tree(source)
        project_inventory = {n[len("project/"):]: {k: v for k, v in e.items() if k != "path"}
                             for n, e in inventory.items() if n.startswith("project/")}
        assert project_inventory == original, "ZIP must preserve complete tree, including unused media and history."
        assert m["project"]["treeSha256"] == original_digest
        d, a = i["session"]["draft"], i["session"]["artifact"]
        assert m["project"] == {"root": "project/", "sourceSha256": d["draft_sha256"], "policySha256": d["policy_sha256"],
            "authoritySha256": d["authority_sha256"], "savedRevision": d["saved_revision"], "documentRevision": d["document_revision"],
            "generation": d["generation"], "treeSha256": original_digest}
        assert m["sessionRevision"] == i["session"]["revision"]
        assert m["artifact"] == {"id": a["id"], "sha256": a["sha256"], "bytes": a["bytes"], "path": "audio/preview.wav", "routeAudition": a["routeAudition"]}
        assert m["savedDefaultRoute"] == {"stateIds": d["route"]["state_ids"], "edgeIds": d["route"]["edge_ids"],
            "scriptSha256": d["script_sha256"], "provenanceSha256": d["provenance_sha256"], "routeBindingSha256": d["route_binding_sha256"]}
        assert m["artifact"]["routeAudition"]["stateIds"] != m["savedDefaultRoute"]["stateIds"]
        assert m["tools"] == {role: {"sha256": i["pins"][role]["sha256"]} for role in ("projectV3", "runtimeV3")}
        assert content["audio/preview.wav"] == Path(i["wav"]).read_bytes()
        for rel in original:
            if original[rel]["kind"] == "file":
                assert content["project/" + rel] == (source / rel).read_bytes()
        root.mkdir(mode=0o700)
        # Names, types, CRC, inventory, bounds and ancestor structure checked before extraction.
        for info in z.infolist():
            target = root / info.filename
            assert target.resolve().is_relative_to(root.resolve())
            if info.is_dir():
                target.mkdir(mode=0o700, parents=True, exist_ok=True)
            else:
                target.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
                with target.open("xb") as f:
                    f.write(z.read(info.filename))
    assert tree(root / "project") == (original_digest, original)
    project = tomllib.loads((root / "project/project.toml").read_text())
    assert len(project["sounds"]) == 16 and len(project["layers"]) == 15
    assert "sound-0-harmony" not in {x["sound"] for x in project["layers"]}
    assert "sound-0-harmony" in {x["id"] for x in project["sounds"]}
    assert (root / "project/.sme-v3-history/journal.json").is_file()
    persist(root / "inspection.json", {"status": "passed", "zip": str(archive), "zipSha256": sha(archive),
        "completeExactProjectTree": True, "treeSha256": original_digest, "zipEntries": len(names),
        "inventoryEntries": len(inventory), "byteExactWav": True, "retainedUnusedSound": True,
        "historyIncluded": True, "hostPathsAndCredentialsExcluded": True, "independentZipfileCrcCheck": True,
        "customRenderDistinctFromSavedDefaultRoute": True, "manifest": m})
    print("PASS: independent Python ZIP structure, CRC, inventory, tree and WAV byte comparison; fresh extraction.")


def main():
    if len(sys.argv) == 3 and sys.argv[1] == "inspect":
        return inspect(sys.argv[2])
    assert len(sys.argv) in (4, 5), "Usage: portable-export-v3.oracles.py REPORT ORACLE_ELF ORACLE_SHA256 [FRESH_ROOT]"
    report_path, executable = (Path(p).resolve() for p in sys.argv[1:3])
    expected_hash = sys.argv[3]
    assert executable.read_bytes()[:4] == b"\x7fELF" and sha(executable) == expected_hash
    report = json.loads(report_path.read_text())
    assert report["status"] == "passed" and report["recordedIndependentRouteIntentions"] is True
    intentions = json.loads((report_path.parent / "test-intentions.json").read_text())
    assert [b["name"] for b in report["builds"]] == intentions["buildNames"]
    root = Path(sys.argv[4]).resolve() if len(sys.argv) == 5 else report_path.parent / "independent-oracles"
    root.mkdir(mode=0o700)
    results, negatives = [], []
    try:
        for b in report["builds"]:
            assert b["status"] == "succeeded" and b["intendedStateIds"] == intentions["route"]
            assert json.loads(Path(b["expectedRoute"]).read_text()) == intentions["route"]
            assert b["expectedLayers"] == intentions["layers"] and b["expectedStateTrackCounts"] == intentions["counts"]
            assert b.get("expectedExitTicks") == (intentions["cueTicks"] if b["name"].startswith("cue-") else None)
            assert sha(Path(b["project"]) / "project.toml") == b["sourceSha256"] and sha(Path(b["render"]) / "output.wav") == b["wavSha256"]
            p = tomllib.loads((Path(b["project"]) / "project.toml").read_text())
            layers = [{"id": x["id"], "sound": x["sound"], "gainDb": x["gain_db"], "segment": x["segment"]} for x in p["layers"]]
            assert sorted(layers, key=lambda x:x["id"]) == sorted(intentions["layers"], key=lambda x:x["id"])
            assert len(p["sounds"]) == 16
            layer = next(x for x in intentions["layers"] if x["id"] == "layer-1-bass")
            name = b["name"]
            output = root / f"{name}.json"
            args = arguments(executable, b, layer, b["expectedRoute"], output)
            persist(root / f"{name}-command.json", args)
            code = invoke(args, root / f"{name}.log")
            assert code == 0, (name, code)
            e = json.loads(output.read_text())
            metrics = verify(e, b)
            results.append({"name": name, "report": str(output), "reportSha256": sha(output), "exitCode": code,
                "wavSha256": e["wav_sha256"], "pcmAbsTolerance": e["pcm_abs_tolerance"], "metrics": metrics})
            persist(root / "progress.json", {"positive": results, "negative": negatives})
            print(f"PASS: {name} independent authored binding and stable/crossfade PCM.", flush=True)
            if name == "ordinary-extracted":
                for kind in ("sound", "count"):
                    wrong = dict(b)
                    wrong_layer = dict(layer)
                    if kind == "sound": wrong_layer["sound"] = "sound-0-harmony"
                    else: wrong["expectedStateTrackCounts"] = [4, 4, 4, 4]
                    n = f"{name}-wrong-{kind}"
                    out = root / f"{n}.json"
                    args = arguments(executable, wrong, wrong_layer, b["expectedRoute"], out)
                    persist(root / f"{n}-command.json", args)
                    code = invoke(args, root / f"{n}.log")
                    assert code != 0
                    e = json.loads(out.read_text())
                    assert e["result"] == "failed" and e["error_name"] == ("ExpectedTrackCountMismatch" if kind == "count" else "SceneGraphOracleMismatch")
                    negatives.append({"name": n, "report": str(out), "exitCode": code, "error": e["error_name"]})
        assert len(results) == 4 and len(negatives) == 2
        for item in report["exports"]:
            assert json.loads(Path(item["inspection"]).read_text())["status"] == "passed"
        summary = {"status": "passed", "independentPcmChecks": len(results), "negativeChecks": len(negatives),
            "oracleSha256": expected_hash, "integrationReport": str(report_path), "results": results, "negatives": negatives,
            "allBoundaryPcmClaimed": False, "deviceAudioOrListeningClaimed": False, "sourceOriginalPcmLosslessEqualityClaimed": False}
        persist(root / "summary.json", summary)
        persist(report_path.parent / "qualified-report.json", dict(report, independentPcmOracleRun=True, independentPcmChecks=4,
            independentOracleSummary=str(root / "summary.json")))
    except BaseException as error:
        persist(root / "failure.json", {"error": repr(error), "results": results, "negatives": negatives})
        raise


if __name__ == "__main__":
    main()
