#!/usr/bin/env python3
"""Independent selected-source, ZIP, authored graph and native decoded-PCM checks.

Usage: stem-reuse-v3.oracles.py INTEGRATION_REPORT ORACLE_PIN_JSON
Uses only the Python standard library plus the independently pinned native oracle.
No import of Web production code or extraction/reuse of runtime PCM predictions.
"""
import hashlib
import math
import struct
import wave
import json
import os
from pathlib import Path
import signal
import stat
import subprocess
import sys
import tomllib
import zipfile


def digest(data):
    return hashlib.sha256(data).hexdigest()


def sha(file):
    return digest(Path(file).read_bytes())


def load(file):
    return json.loads(Path(file).read_text())


def persist(file, value):
    Path(file).write_text(json.dumps(value, indent=2) + "\n")


def tree(root):
    """Independent directory-aware digest of every retained project entry."""
    h, entries = hashlib.sha256(), {}

    def walk(directory):
        for file in sorted(directory.iterdir(), key=lambda p: p.name):
            assert not file.is_symlink()
            name = file.relative_to(root).as_posix()
            kind = "directory" if file.is_dir() else "file"
            assert file.is_dir() or file.is_file()
            h.update((json.dumps([name, kind], separators=(",", ":"), ensure_ascii=False) + "\n").encode())
            data = b"" if file.is_dir() else file.read_bytes()
            entries[name] = {"kind": kind, "bytes": len(data), "sha256": digest(data)}
            if file.is_dir():
                walk(file)
            else:
                h.update(digest(data).encode())

    walk(root)
    return h.hexdigest(), entries


def graph_and_sources(project, selection, initial=False):
    """Compare all authored layers to frozen intent, not a response-derived plan."""
    project = Path(project)
    p = tomllib.loads((project / "project.toml").read_text())
    assert p["initial_state"] == selection["states"][0]
    assert [s["id"] for s in p["states"]] == selection["states"]
    actual = [{"id": x["id"], "sound": x["sound"], "gainDb": x["gain_db"], "segment": x["segment"]} for x in p["layers"]]
    assert actual == selection["initialLayers" if initial else "editedLayers"]
    assert [s["layers"]["count"] for s in p["segments"]] == [4, 4, 4, 4]
    edges = [{k: x[k] for k in ("id", "from", "to")} for x in p["transitions"]]
    assert edges == selection["initialEdges" if initial else "editedEdges"]
    assert len(p["sounds"]) == 16 and len({x["id"] for x in p["sounds"]}) == 16
    assert len({x["source"] for x in p["sounds"]}) == 16
    assert len({x["sha256"] for x in selection["sources"]}) == selection["originalRecordingCount"]
    provenance = load(project / "source-provenance.json")
    assert provenance["license_scope"] == "user_declarations_not_independently_verified"
    assert len(provenance["sources"]) == 16
    author = load(project / "source-provenance-v3.json")
    assert author["project_sha256"] == sha(project / "project.toml")
    expected_sources = []
    for index, want in enumerate(selection["sources"]):
        original, copied = Path(want["originalFile"]).read_bytes(), (project / want["projectPath"]).read_bytes()
        assert original == copied and digest(copied) == want["sha256"] and len(copied) == want["bytes"]
        assert p["sounds"][index]["id"] == want["sound"]
        assert p["sounds"][index]["source"] == want["projectPath"]
        assert provenance["sources"][index] == {
            "scene": want["scene"], "stem": want["stem"], "sound": want["sound"],
            "original_path": want["capturedPath"], "path": want["projectPath"],
            "bytes": want["bytes"], "sha256": want["sha256"], "license": want["license"]}
        expected_sources.append({"sound": want["sound"], "path": want["projectPath"], "bytes": want["bytes"], "sha256": want["sha256"]})
    assert author["sources"] == expected_sources
    assert (project / ".sme-v3-history/journal.json").is_file()
    ticks = [c["tick"] for c in p["cues"] if c["kind"] == "exit"]
    assert ticks == ([3840] * 4 if initial or selection["label"] == "ordinary" else selection["expectedExitTicks"])
    return {"project": str(project), "sourceSha256": sha(project / "project.toml"),
            "provenanceSha256": sha(project / "source-provenance.json"), "all16SlotSourceAndLicenseBindings": True, "originalRecordingCount": selection["originalRecordingCount"], "nativeSoundCount": 16, "allNativePathsAndIdsDistinct": True}


def arguments(executable, build, layer, output):
    args = [str(executable), "--bundle", build["bundle"], "--project", build["project"],
            "--output-dir", build["render"], "--report", str(output),
            "--expected-route", build["expectedRoute"], "--expected-layer", layer["id"],
            "--expected-gain-db", str(layer["gainDb"]), "--expected-segment", layer["segment"],
            "--expected-sound", layer["sound"], "--expected-state-track-counts",
            ",".join(map(str, build["expectedStateTrackCounts"]))]
    if build.get("expectedExitTicks"):
        args += ["--expected-exit-ticks", ",".join(map(str, build["expectedExitTicks"]))]
    return args


def invoke(args, logfile):
    with logfile.open("x") as log:
        process = subprocess.Popen(args, stdout=log, stderr=subprocess.STDOUT, start_new_session=True)
        try:
            code = process.wait(timeout=300)
        except subprocess.TimeoutExpired:
            os.killpg(process.pid, signal.SIGTERM)
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                os.killpg(process.pid, signal.SIGKILL)
                process.wait(timeout=5)
            raise
    absent = []
    for pid in (process.pid, -process.pid):
        try:
            os.kill(pid, 0)
            absent.append(False)
        except ProcessLookupError:
            absent.append(True)
    assert all(absent), "Oracle process or process group survived"
    return {"exitCode": code, "pid": process.pid, "pidAndProcessGroupAbsent": True}


def verify_pcm(e, b):
    assert e["result"] == "passed"
    assert e["wav_sha256"] == b["wavSha256"] == sha(Path(b["render"]) / "output.wav")
    assert e["project_sha256"] == b["sourceSha256"] == sha(Path(b["project"]) / "project.toml")
    assert e["policy_sha256"] == b["policySha256"]
    assert e["script_sha256"] == b["routeAudition"]["scriptSha256"]
    assert e["expected_route_sha256"] == sha(b["expectedRoute"])
    assert e["expected_route_author_ids"] == b["intendedStateIds"]
    for key in ["explicit_expected_route_verified", "expected_layer_gain_verified", "expected_layer_membership_verified",
                "expected_state_track_counts_verified", "source_hashes_verified_against_manifest_and_project",
                "source_normalized_pcm_hashes_verified", "author_sound_paths_verified", "all_sixteen_original_sources_decoded",
                "all_sixteen_bank_sources_decoded", "complete_quality_reports_verified", "quality_records_verified",
                "independent_decoded_pcm_quality_hashes_verified", "complete_five_file_bundle_inventory_verified",
                "complete_seven_file_output_inventory_verified", "output_artifact_hashes_verified", "fixed_media_profiles_verified",
                "full_overlap_pcm_compared"]:
        assert e[key] is True, key
    assert e["quality_reports_verified"] == 32 and len(e["quality_sources"]) == 16
    assert e["pcm_abs_tolerance"] == 6e-5
    for key in ["full_boundary_pcm_compared", "lossless_original_pcm_equality_proven", "quality_measurements_independently_recomputed",
                "predicted_from_runtime_mixer", "waveform_fitted_alignment_or_gain"]:
        assert e[key] is False, key
    m = e["metrics"]
    assert m["mismatched_samples"] == 0 and m["max_abs_error"] <= 6e-5 and m["compared_samples"] > 0
    assert m["stable_regions_compared"] + m["empty_stable_regions"] == len(b["intendedStateIds"])
    assert m["overlap_frames_compared"] == (len(b["intendedStateIds"]) - 1) * 6000
    assert m["overlap_samples_compared"] == (len(b["intendedStateIds"]) - 1) * 12000
    assert m["excluded_stop_and_shutdown_frames"] > 0
    assert e["expected_exit_ticks_verified"] == bool(b.get("expectedExitTicks"))
    assert e["actual_stage_count"] == len(b["intendedStateIds"])
    assert e["actual_edge_count"] == len(b["intendedStateIds"]) - 1
    assert e["actual_action_count"] == len(b["intendedStateIds"]) + 1
    return m


def read_pcm16_mono(file):
    with wave.open(str(file), "rb") as w:
        assert w.getnchannels() == 1 and w.getsampwidth() == 2 and w.getframerate() == 48000
        count = w.getnframes()
        samples = struct.unpack("<" + str(count) + "h", w.readframes(count))
    assert any(samples), "An original recording cannot be silent"
    return [x / 32768 for x in samples]


def read_output_stereo(file):
    data = Path(file).read_bytes()
    assert data[:4] == b"RIFF" and data[8:12] == b"WAVE"
    offset, fmt, pcm = 12, None, None
    while offset + 8 <= len(data):
        tag, size = data[offset:offset+4], int.from_bytes(data[offset+4:offset+8], "little")
        block = data[offset+8:offset+8+size]
        assert len(block) == size
        if tag == b"fmt ":
            fmt = struct.unpack("<HHIIHH", block[:16])
        if tag == b"data":
            pcm = block
        offset += 8 + size + size % 2
    assert fmt == (1, 2, 48000, 192000, 4, 16), fmt
    assert pcm is not None and len(pcm) % 4 == 0
    return [x / 32768 for x in struct.unpack("<" + str(len(pcm) // 2) + "h", pcm)]


def verify_unattenuated_reuse(build, selection, intention):
    """Reject the unrequested average/deduplicate counter-model, without fitting.

    The exact PCM qualification remains the pinned oracle's independently
    decoded bank sum. This supplemental comparison uses ORIGINAL PCM, so it
    explicitly permits codec differences and does not claim lossless equality.
    Timing fields were independently validated by both native oracle passes.
    """
    assert intention == {"profile": "ordinary", "stateIndex": 2, "layerCount": 4,
                         "allGainDb": 0, "expectedIndependentSumMultiplier": 4,
                         "automaticNormalizationMultiplier": 1, "missingTrackMultiplier": 3}
    state_index = intention["stateIndex"]
    sources = selection["sources"][state_index*4:state_index*4+4]
    layers = selection["editedLayers"][state_index*4:state_index*4+4]
    assert len({s["sound"] for s in sources}) == len({s["projectPath"] for s in sources}) == 4
    assert len({s["sha256"] for s in sources}) == 1
    assert all(x["gainDb"] == 0 for x in layers)
    originals = read_pcm16_mono(sources[0]["originalFile"])
    output = read_output_stereo(Path(build["render"]) / "output.wav")
    stage = load(Path(build["render"]) / "report.json")["stages"][state_index]
    start, end, entry = stage["compare_start_frame"], stage["compare_end_frame"], stage["entry_frame"]
    assert 0 <= entry < start < end <= len(output) // 2
    full_error, normalized_error, missing_track_error, signal_power = 0.0, 0.0, 0.0, 0.0
    for frame in range(start, end):
        single = originals[(frame-entry) % len(originals)] * math.sqrt(0.5)
        for actual in output[frame*2:frame*2+2]:
            assert math.isfinite(actual)
            full_error += (actual - 4 * single) ** 2
            normalized_error += (actual - single) ** 2
            missing_track_error += (actual - 3 * single) ** 2
            signal_power += actual * actual
    count = (end-start)*2
    full_rms, normalized_rms, missing_track_rms, actual_rms = (math.sqrt(v/count) for v in (full_error, normalized_error, missing_track_error, signal_power))
    assert actual_rms > 0.005, "Repeated original must measurably contribute nonzero PCM"
    assert normalized_rms > max(0.005, full_rms*10), (full_rms, normalized_rms)
    assert missing_track_rms > max(0.005, full_rms*5), (full_rms, missing_track_rms)
    return {"build": build["name"], "state": selection["states"][state_index],
            "distinctSoundIds": 4, "sameOriginalSha256": sources[0]["sha256"],
            "authoredGainDbPerLayer": [0, 0, 0, 0], "comparedSamples": count,
            "expectedSummationMultiplier": 4, "automaticNormalizationCounterModelRejected": True,
            "originalSumRmsError": full_rms, "normalizedCounterModelRmsError": normalized_rms,
            "threeInsteadOfFourTracksCounterModelRejected": True, "missingTrackCounterModelRmsError": missing_track_rms,
            "actualRms": actual_rms, "codecDifferencesPermitted": True,
            "losslessOriginalEqualityClaimed": False, "waveformFit": False}


def main():
    assert len(sys.argv) == 3, __doc__
    report_path, pin_path = map(lambda p: Path(p).resolve(), sys.argv[1:])
    pin, report = load(pin_path), load(report_path)
    executable = Path(pin["path"])
    assert executable.read_bytes()[:4] == b"\x7fELF" and sha(executable) == pin["sha256"]
    assert report["status"] == "passed" and report["recordedIndependentIntentionsBeforeLaunch"] is True
    intentions_path = report_path.parent / "test-intentions.json"
    intentions, freeze = load(intentions_path), load(report_path.parent / "source-freeze.json")
    assert sha(intentions_path) == report["intentionsSha256"] == freeze["intentionsSha256"]
    assert freeze["createdBeforeAnyServer"] is True
    assert sha(freeze["pinsFile"]) == freeze["pinsFileSha256"]
    assert sha(intentions["recipePath"]) == freeze["sourceRecipeFileSha256"]
    assert sha(freeze["nativeSourceFile"]) == freeze["nativeSourceSha256"]
    for role, tool in freeze["pins"].items():
        assert sha(tool["path"]) == tool["sha256"], role
    assert freeze["oracleHarnessSha256"] == sha(__file__), "Oracle changed after integration freeze"
    assert [b["name"] for b in report["builds"]] == intentions["buildNames"]
    selections = {s["label"]: s for s in intentions["selections"]}
    assert selections["ordinary"]["mapping"] != selections["cue"]["mapping"]
    assert set(selections["ordinary"]["states"]).isdisjoint(selections["cue"]["states"])
    root = report_path.parent / "independent-oracles"
    root.mkdir(mode=0o700)
    positives, negatives, archives, source_checks, summation_checks = [], [], [], [], []
    try:
        original_recipe = load(intentions["recipePath"])
        original_stems = [stem for scene in original_recipe["scenes"] for stem in scene["stems"]]
        for profile in report["profiles"]:
            selection = selections[profile["label"]]
            assert len(selection["mapping"]) == selection["nativeSoundCount"] == 16
            assert len(set(selection["mapping"])) == selection["originalRecordingCount"] == (1 if selection["label"] == "ordinary" else 4)
            assert len(selection["trayOriginals"]) == selection["originalRecordingCount"]
            for original in selection["trayOriginals"]:
                assert sha(original["originalFile"]) == original["sha256"]
                read_pcm16_mono(original["originalFile"])
            assert len({s["sha256"] for s in selection["trayOriginals"]}) == selection["originalRecordingCount"]
            assert selection["assignmentMode"] == "explicit-per-slot"
            assert not selection["automaticSilence"] and not selection["automaticGainNormalization"]
            assert selection["slotAssignments"] == [{"slot": i, "originalId": f"original-{v}"} for i, v in enumerate(selection["mapping"])]
            for source, mapping in zip(selection["sources"], selection["mapping"]):
                assert source["originalLicense"] == original_stems[mapping]["license"]
                assert source["license"] == source["originalLicense"] + f'; explicit reuse declaration for {source["scene"]}/{source["stem"]}'
                assert source["filename"] == Path(original_stems[mapping]["path"]).name
                assert source["originalId"] == f"original-{mapping}"
                assert Path(source["originalFile"]) == Path(intentions["recipePath"]).parent / original_stems[mapping]["path"]
            source_checks.append(graph_and_sources(profile["createdProject"], selection, initial=True))
            source_checks.append(graph_and_sources(profile["exportSource"], selection))
            source_checks.append(graph_and_sources(profile["importedProject"], selection))
            captured = Path(profile["createdInput"])
            raw = Path(selection["uploadFile"]).read_bytes()
            assert digest(raw) == selection["uploadSha256"] and raw[:8] == b"BUGUSTM1"
            n = int.from_bytes(raw[8:12], "little")
            assert json.loads(raw[12:12+n]) == selection["manifest"] == load(captured / "stem-upload-manifest.json")
            cursor = 12 + n
            for source in selection["sources"]:
                payload = raw[cursor:cursor+source["bytes"]]
                assert payload == Path(source["originalFile"]).read_bytes() == (captured / source["capturedPath"]).read_bytes()
                cursor += source["bytes"]
            assert cursor == len(raw)
            src, dst = Path(profile["exportSource"]), Path(profile["importedProject"])
            expected_tree = tree(src)
            assert tree(dst) == expected_tree
            archive = Path(profile["archive"])
            assert sha(archive) == profile["archiveSha256"] == profile["export"]["sha256"]
            with zipfile.ZipFile(archive) as z:
                assert z.testzip() is None
                manifest = json.loads(z.read("manifest.json"))
                inventory = {e["path"] + ("/" if e["kind"] == "directory" else ""): e for e in manifest["inventory"]}
                assert set(z.namelist()) == set(inventory) | {"manifest.json"}
                assert len(z.namelist()) == len(inventory) + 1
                for info in z.infolist():
                    assert info.compress_type == zipfile.ZIP_STORED and not info.flag_bits & 1
                    assert not stat.S_ISLNK(info.external_attr >> 16)
                    assert not info.filename.startswith("/") and "\\" not in info.filename
                    assert all(p not in ("", ".", "..") for p in info.filename.rstrip("/").split("/"))
                for name, entry in inventory.items():
                    data = z.read(name)
                    assert len(data) == entry["bytes"] and digest(data) == entry["sha256"]
                    if name.startswith("project/") and entry["kind"] == "file":
                        assert data == (src / name[8:]).read_bytes() == (dst / name[8:]).read_bytes()
                assert manifest["project"]["treeSha256"] == expected_tree[0]
                assert manifest["savedDefaultRoute"]["stateIds"] == selection["defaultRoute"]
                assert manifest["artifact"]["routeAudition"]["stateIds"] == selection["customRoute"]
                source_build = next(b for b in report["builds"] if b["name"] == selection["label"] + "-custom")
                assert z.read("audio/preview.wav") == (Path(source_build["render"]) / "output.wav").read_bytes()
            archives.append({"profile": selection["label"], "archiveSha256": sha(archive), "crcAndEntireInventory": True,
                             "exactExportImportedTree": True, "sourceLicenseHistoryPreserved": True,
                             "defaultAndAuditionRoutesSeparate": True, "byteExactPreview": True})

        for build in report["builds"]:
            selection = selections[build["profile"]]
            assert build["expectedLayers"] == selection["editedLayers"]
            assert build["expectedStateTrackCounts"] == [4, 4, 4, 4]
            assert build.get("expectedExitTicks") == selection.get("expectedExitTicks")
            route = selection["defaultRoute" if build["name"].endswith("-default") else "customRoute"]
            assert build["intendedStateIds"] == route == load(build["expectedRoute"])
            source_checks.append(graph_and_sources(build["project"], selection))
            for index in [0, 4]:
                layer = selection["editedLayers"][index]
                name = f'{build["name"]}-layer-{index}'
                output = root / (name + ".json")
                args = arguments(executable, build, layer, output)
                persist(root / (name + "-command.json"), args)
                custody = invoke(args, root / (name + ".log"))
                assert custody["exitCode"] == 0, (name, custody)
                evidence = load(output)
                metrics = verify_pcm(evidence, build)
                positives.append({"name": name, "report": str(output), "reportSha256": sha(output), "custody": custody,
                                  "wavSha256": evidence["wav_sha256"], "metrics": metrics})
                persist(root / "progress.json", {"positive": positives, "negative": negatives})
                print("PASS independent PCM", name, flush=True)
            if build["name"] == "cue-recovered":
                for kind in ["sound", "count"]:
                    wrong, wrong_layer = dict(build), dict(selection["editedLayers"][0])
                    different_original_rms = None
                    if kind == "sound":
                        wrong_layer["sound"] = selection["initialLayers"][0]["sound"]
                        assert selection["sources"][0]["sha256"] != selection["sources"][4]["sha256"], "Wrong sound must name a genuinely different original"
                        a = read_pcm16_mono(selection["sources"][0]["originalFile"])
                        b = read_pcm16_mono(selection["sources"][4]["originalFile"])
                        assert len(a) == len(b)
                        different_original_rms = math.sqrt(sum((x-y)**2 for x, y in zip(a, b)) / len(a))
                        assert different_original_rms > 0.005, "Metadata-only source changes do not qualify as waveform negatives"
                    else:
                        wrong["expectedStateTrackCounts"] = [3, 4, 4, 4]
                    name = build["name"] + "-wrong-" + kind
                    output = root / (name + ".json")
                    args = arguments(executable, wrong, wrong_layer, output)
                    persist(root / (name + "-command.json"), args)
                    custody = invoke(args, root / (name + ".log"))
                    assert custody["exitCode"] != 0
                    evidence = load(output)
                    assert evidence["result"] == "failed"
                    assert evidence["error_name"] == ("ExpectedTrackCountMismatch" if kind == "count" else "SceneGraphOracleMismatch")
                    negatives.append({"name": name, "error": evidence["error_name"], "custody": custody, "report": str(output), "scope": "native authored source identity or track-count expectation", "wrongSourceHasDifferentOriginalPcm": kind == "sound", "differentOriginalPcmRms": different_original_rms})
            if selection["label"] == "ordinary":
                summation_checks.append(verify_unattenuated_reuse(build, selection, intentions["sameOriginalSummation"]))
        assert len(summation_checks) == 4
        assert len(positives) == 16 and len(negatives) == 2 and len(archives) == 2
        summary = {"status": "passed", "oracle": pin, "independentPcmChecks": 16, "negativeChecks": negatives,
                   "archives": archives, "sourceChecks": source_checks, "results": positives, "sameOriginalSummationChecks": summation_checks,
                   "allBoundaryPcmClaimed": False, "deviceAudioOrListeningClaimed": False,
                   "sourceOriginalPcmLosslessEqualityClaimed": False, "browserExecution": False, "originalRecordingCounts": {k: v["originalRecordingCount"] for k, v in selections.items()}, "nativeSoundCountPerProfile": 16, "licenseGrantsIndependentlyVerified": False}
        persist(root / "summary.json", summary)
        persist(report_path.parent / "qualified-report.json", dict(report, independentPcmOracleRun=True,
                independentPcmChecks=16, independentOracleSummary=str(root / "summary.json")))
        print("PASS: 16 independent native PCM checks, 2 deliberate oracle negatives, 2 exact ZIP/source/license/history checks, 4 unattenuated same-original reuse checks.")
    except BaseException as error:
        persist(root / "failure.json", {"error": repr(error), "positive": positives, "negative": negatives,
                                      "archives": archives, "sourceChecks": source_checks})
        raise


if __name__ == "__main__":
    main()
