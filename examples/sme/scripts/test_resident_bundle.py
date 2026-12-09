#!/usr/bin/env python3
"""Negative integrity fixtures derived from a real successful resident bundle.

Only test copies are mutated. Rehashed tampering must still fail semantic checks.
This does not produce runtime evidence or replace any Bugu execution.
"""
import argparse
import array
import copy
import hashlib
import json
from pathlib import Path
import shutil
import sys
import tempfile
import unittest
import wave

import verify_resident as verify

BASE = None


class BundleTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="sme-resident-negative-")
        self.root = Path(self.temporary.name) / "copy"
        shutil.copytree(BASE, self.root)
        self.report = json.loads((self.root / "report.json").read_text())
        self.manifest = json.loads((self.root / "artifacts.json").read_text())

    def tearDown(self):
        self.temporary.cleanup()

    def rehash(self):
        # Update every affected declared hash, so these tests are not merely
        # checking the easy outer checksum failure.
        for item in self.report["artifacts"]:
            data = (self.root / item["name"]).read_bytes()
            item.update(bytes=len(data), sha256=hashlib.sha256(data).hexdigest())
        (self.root / "report.json").write_text(json.dumps(self.report, indent=2) + "\n")
        for item in self.manifest["files"]:
            data = (self.root / item["name"]).read_bytes()
            item.update(bytes=len(data), sha256=hashlib.sha256(data).hexdigest())
        self.manifest["listed_bytes"] = sum(item["bytes"] for item in self.manifest["files"])
        (self.root / "artifacts.json").write_text(json.dumps(self.manifest, indent=2) + "\n")

    def reject(self, pattern):
        self.rehash()
        with self.assertRaisesRegex((ValueError, KeyError), pattern):
            verify.verify_bundle(self.root)

    def mutate_capture_pcm(self, transform):
        with wave.open(str(self.root / "output.wav"), "rb") as wav:
            parameters = wav.getparams()
            samples = array.array("h", wav.readframes(wav.getnframes()))
        if sys.byteorder != "little":
            samples.byteswap()
        action = next(a for a in self.report["observed_actions"] if a["capture_ticket"] is not None)
        end = action["deadline_state"]["render_frame"]
        begin = action["post_terminal_frame"]
        samples[begin * 2:end * 2] = array.array("h", (transform(v) for v in samples[begin * 2:end * 2]))
        # Keep whole-file reported metrics consistent with the tampered PCM.
        # Per-action float metrics deliberately retain the original assertion.
        self.report["metrics"].update(
            peak=max(abs(v) for v in samples) / 32767,
            rms=(sum(v * v for v in samples) / len(samples)) ** 0.5 / 32767,
            nonzero_samples=sum(v != 0 for v in samples),
        )
        if sys.byteorder != "little":
            samples.byteswap()
        with wave.open(str(self.root / "output.wav"), "wb") as wav:
            wav.setparams(parameters)
            wav.writeframes(samples.tobytes())

    def test_unmodified_real_bundle(self):
        result = verify.verify_bundle(self.root)
        self.assertEqual(result["frames"], self.report["rendered_frames"])

    def test_false_executed_interval_start(self):
        action = self.report["observed_actions"][0]
        action["post_terminal_frame"] += 256
        action["post_terminal_metrics"]["sample_count"] -= 512
        self.reject("PCM interval is not executed phase frame")

    def test_false_capture_interval_start(self):
        action = next(a for a in self.report["observed_actions"] if a["capture_ticket"] is not None)
        action["post_terminal_frame"] += 256
        action["post_terminal_metrics"]["sample_count"] -= 512
        self.reject("PCM interval is not capture frame")

    def test_silent_interval_despite_non_silent_whole_wav(self):
        self.mutate_capture_pcm(lambda _: 0)
        self.reject("action .* silent/clipped WAV")

    def test_interval_metrics_disagree_after_rehash(self):
        self.mutate_capture_pcm(lambda v: int(v / 2))
        self.reject("action .* float/WAV quantization mismatch")

    def test_summary_pair_count_is_not_trusted(self):
        self.report["planned_execution_pairs"] += 1
        self.reject("schedule summary disagrees")

    def test_summary_command_count_is_not_trusted(self):
        self.report["observed_executed_commands"] += 1
        self.reject("schedule summary disagrees")

    def test_changed_executed_frame_is_detected(self):
        next(r for r in self.report["observed_schedule"] if r["kind"] == "executed")["executed_frame"] += 1
        self.reject("schedule summary disagrees")

    def test_changed_planned_event_pair_is_detected(self):
        planned = copy.deepcopy(next(r for r in self.report["observed_schedule"] if r["kind"] == "executed"))
        planned.update(kind="planned", planned_frame=planned["planned_frame"] + 1)
        self.report["observed_schedule"].append(planned)
        self.reject("schedule summary disagrees")

    def test_duplicate_event_cannot_claim_complete_coverage(self):
        rows = [copy.deepcopy(r) for r in self.report["observed_schedule"] if r["kind"] == "executed"]
        a, b = rows[:2]
        planned_a, planned_b = copy.deepcopy(a), copy.deepcopy(b)
        planned_a["kind"] = planned_b["kind"] = "planned"
        self.report["observed_schedule"] = [planned_a, planned_b, a, copy.deepcopy(a)]
        self.report.update(observed_planned_commands=2, observed_executed_commands=2,
                           planned_execution_pairs=2, schedule_frame_mismatches=0,
                           executed_command_frame_mismatches=0, schedule_duplicate_identities=1,
                           schedule_coverage_complete=True, schedule_coverage="paired_events_complete",
                           all_requested_gates_verified=True, result="passed")
        self.manifest.update(all_requested_gates_verified=True, result="passed")
        self.reject("duplicate schedule identity")

    def test_missing_schedule_array_is_rejected(self):
        del self.report["observed_schedule"]
        self.reject("observed_schedule")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--bundle", required=True, type=Path)
    args, remaining = parser.parse_known_args()
    BASE = args.bundle
    verify.verify_bundle(BASE)
    unittest.main(argv=[sys.argv[0], *remaining])
