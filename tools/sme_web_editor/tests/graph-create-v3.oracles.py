#!/usr/bin/env python3
"""Four independently pinned native PCM checks for completed graph-create runs.

Usage: graph-create-v3.oracles.py INTEGRATION_REPORT ORACLE_EXECUTABLE ORACLE_SHA256
The expected layers, gains, source memberships, route, counts and Cue ticks are
exported by the real HTTP harness. The oracle independently decodes codec PCM.
"""
import hashlib
import json
import os
from pathlib import Path
import signal
import subprocess
import sys


def main():
    assert len(sys.argv) == 4, __doc__
    report_path, executable = map(lambda p: Path(p).resolve(), sys.argv[1:3])
    expected_hash = sys.argv[3]
    binary = executable.read_bytes()
    assert binary[:4] == b"\x7fELF", "Oracle must be the genuine ELF executable."
    assert hashlib.sha256(binary).hexdigest() == expected_hash, "Oracle pin changed."
    report = json.loads(report_path.read_text())
    assert report["status"] == "passed"
    builds = [b for b in report["builds"] if b["name"].endswith("-final")]
    assert {b["name"] for b in builds} == {"ordinary-final", "cue-final"}
    root = report_path.parent / "independent-oracles"
    root.mkdir(mode=0o700)
    results = []
    for build in builds:
        assert build["status"] == "succeeded"
        assert len(build["expectedLayers"]) == 2
        for index, layer in enumerate(build["expectedLayers"]):
            name = f'{build["name"]}-track-{index}'
            output = root / f"{name}.json"
            args = [str(executable), "--bundle", build["bundle"], "--project", build["project"],
                    "--output-dir", build["render"], "--report", str(output),
                    "--expected-route", build["expectedRoute"], "--expected-layer", layer["id"],
                    "--expected-gain-db", str(layer["gainDb"]), "--expected-segment", layer["segment"],
                    "--expected-sound", layer["sound"], "--expected-state-track-counts",
                    ",".join(map(str, build["expectedStateTrackCounts"]))]
            ticks = build.get("expectedExitTicks")
            assert bool(ticks) == (build["name"] == "cue-final")
            if ticks:
                args += ["--expected-exit-ticks", ",".join(map(str, ticks))]
            with (root / f"{name}.log").open("x") as log:
                process = subprocess.Popen(args, stdout=log, stderr=subprocess.STDOUT, start_new_session=True)
                try:
                    returncode = process.wait(timeout=300)
                except subprocess.TimeoutExpired:
                    os.killpg(process.pid, signal.SIGTERM)
                    try:
                        process.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        os.killpg(process.pid, signal.SIGKILL)
                        process.wait(timeout=5)
                    raise
            assert returncode == 0, (name, returncode, str(root / f"{name}.log"))
            evidence = json.loads(output.read_text())
            assert evidence["result"] == "passed", evidence
            assert evidence["wav_sha256"] == build["wavSha256"]
            assert evidence["project_sha256"] == build["sourceSha256"]
            assert evidence["explicit_expected_route_verified"] is True
            assert evidence["expected_layer_gain_verified"] is True
            assert evidence["expected_layer_membership_verified"] is True
            assert evidence["expected_state_track_counts_verified"] is True
            assert evidence["metrics"]["mismatched_samples"] == 0
            if ticks:
                assert evidence["expected_exit_ticks_verified"] is True
            results.append({"name": name, "report": str(output), "command": args,
                            "exitCode": returncode, "wavSha256": evidence["wav_sha256"],
                            "projectSha256": evidence["project_sha256"], "metrics": evidence["metrics"]})
            (root / "progress.json").write_text(json.dumps(results, indent=2) + "\n")
            print(f"PASS: {name} independent codec PCM, exact gain/source membership and route.", flush=True)
    assert len(results) == 4
    summary = {"status": "passed", "independentPcmChecks": 4, "oracle": str(executable),
               "oracleSha256": expected_hash, "integrationReport": str(report_path),
               "sourceOriginalPcmLosslessEqualityClaimed": False, "results": results}
    (root / "summary.json").write_text(json.dumps(summary, indent=2) + "\n")
    qualified = dict(report)
    qualified["independentPcmOracleRun"] = True
    qualified["independentPcmChecks"] = 4
    qualified["independentOracleSummary"] = str(root / "summary.json")
    qualified["builds"] = [dict(build, independentPcmOracleRun=build["name"].endswith("-final"))
                           for build in report["builds"]]
    (report_path.parent / "qualified-report.json").write_text(json.dumps(qualified, indent=2) + "\n")
    print("Four independent native PCM oracle checks passed.")


if __name__ == "__main__":
    main()
